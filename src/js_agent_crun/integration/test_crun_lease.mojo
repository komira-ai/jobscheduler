# =============================================================================
# test_crun_lease.mojo: a crun lease on a real host
# =============================================================================
#
# The named target `crun_lease_integration`, run on the farm on the release
# commit as root, never in the pull request check. It is the one test of the
# package that touches `/proc` and `/sys/fs/cgroup`; the tests of the library
# run over plain directories. It makes a lease with `CrunRuntime` over the real
# `crun`, the real supervisor, the real cgroup v2 and the real hand-over of
# paths, and checks, in one test:
#
# - the container starts and `poll` reads it as running;
# - `stop` ends it (the TERM, then the cgroup's kill after the grace) and
#   `poll` reads it as exited;
# - `remove` takes it apart, and afterwards the ledger holds no sidecar, the
#   lease directory is gone and so is the lease's cgroup.
#
# What it needs, and what it does when the host lacks it:
# - root, `crun` in a standard directory, and a cgroup v2 mount in which a
#   child of the process's own cgroup can be made; without one it prints the
#   reason and passes without making anything. The cgroup it makes is named
#   for the scratch directory, which is new for each run, so a cgroup that
#   is already there is an error and never a skip;
# - whatever the test made (the cgroup, its processes, the scratch directory)
#   is removed when it ends, whether its checks held or not;
# - three programs no Mojo build makes yet (the Rust init cannot be built for
#   musl, komira-ai/buildrules#179): the init (`--init=<path>`), the agent
#   binary the supervisor runs as `__supervise-run` (`--daemon=<path>`) and a
#   static program for the image's root (`--program=<path>`, run as
#   `<program> sleep 600`, so a static busybox does). They are arguments of
#   the test (`buck2 test ... -- --test-arg --init=<path> ...`), never
#   environment variables; a run that lacks one prints that and passes.
#
# Differences from the Rust tests: the Rust privileged test
# (crates/js-agent/tests/native_privileged) runs a whole agent; this one runs
# the lease alone, and its image is a root of one program made in a scratch
# directory, whose config names it as the entrypoint.
# =============================================================================

from std.os import listdir, makedirs, mkdir, remove, rmdir
from std.os.path import exists, isdir, realpath
from std.sys import argv
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import MonotonicClock
from js_agent_core.runtime import (
    ResolvedMount,
    LABEL_DISK_BYTES,
    LABEL_LEASE,
    LABEL_RUN,
    LABEL_WALL_MS,
    RunHandle,
    RunSpec,
)
from js_agent_crun import (
    CrunRuntime,
    CrunSettings,
    SystemContainers,
    SystemProcesses,
    SystemWallClock,
)
from js_contain import (
    CrunDriver,
    DaemonIds,
    SupervisorStart,
    SystemChown,
    SystemCrunProcess,
)
from js_types import TextMap
from js_wire import Isolation
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fchmod
from libc.process_calls import geteuid
from retry import SystemSleeper

comptime _DIGEST = "sha256:0000000000000000000000000000000000000000000000000000000000000001"
comptime _HEX = "0000000000000000000000000000000000000000000000000000000000000001"


def _flag(name: String) -> String:
    """The value of the test argument `--<name>=<value>`, or empty."""
    var prefix = "--" + name + "="
    var args = argv()
    for i in range(len(args)):
        var arg = String(args[i])
        if arg.startswith(prefix):
            return String(arg[byte = prefix.byte_length() :])
    return String()


def _crun() -> String:
    """The `crun` in a standard directory, or empty."""
    for dir in ["/usr/bin", "/usr/local/bin", "/bin", "/usr/sbin"]:
        var path = String(dir) + "/crun"
        if exists(path):
            return path^
    return String()


def _own_cgroup() raises -> String:
    """The path of the process's own cgroup below the mount (`0::<path>`), or
    empty."""
    with open("/proc/self/cgroup", "r") as f:
        for line in f.read().split("\n"):
            if line.startswith("0::"):
                return String(line[byte=3:])
    return String()


def _copy_program(from_path: String, to_path: String) raises:
    """Copies the file `from_path` to `to_path` with the mode `0755`."""
    with open(from_path, "r") as src:
        var bytes = src.read_bytes()
        with open(to_path, "w") as dst:
            dst.write_bytes(bytes)
    var fd = openat(at_cwd(), to_path, OpenFlags.READ_ONLY)
    fchmod(fd.raw(), 0o755)
    _ = fd^


def _remove_tree(path: String):
    """Removes `path` and what is below it; what cannot be removed is left."""
    try:
        if not isdir(path):
            return
        for name in listdir(path):
            var child = path + "/" + name
            if isdir(child):
                _remove_tree(child)
            else:
                try:
                    remove(child)
                except:
                    pass
        rmdir(path)
    except:
        pass


def _skip(why: String):
    print("test_crun_lease: SKIP: " + why)


def _leaf(path: String) -> String:
    """The last part of `path`."""
    var parts = path.split("/")
    return String(parts[len(parts) - 1])


def _exercise(
    crun: String,
    init: String,
    daemon: String,
    program: String,
    own: String,
    name: String,
    scratch: String,
    root_dir: String,
) raises:
    """Makes, starts, stops and removes a lease in the cgroup `name` below the
    process's own cgroup `own`, with the store in `scratch`."""
    var runs = scratch + "/runs"
    var store = scratch + "/store"
    makedirs(runs)
    makedirs(store + "/oci-images/" + String(_HEX) + "/rootfs/bin")
    makedirs(store + "/oci-configs")
    _copy_program(program, store + "/oci-images/" + String(_HEX) + "/rootfs/bin/prog")
    with open(store + "/oci-configs/" + String(_HEX) + ".json", "w") as f:
        f.write(
            '{"config":{"Entrypoint":["/bin/prog","sleep","600"],"Env":[]},"rootfs":{"diff_ids":[]}}'
        )
    var rel = own if own != "/" else String()
    var settings = CrunSettings(
        store.copy(),
        String("integration-host"),
        String("/sys/fs/cgroup"),
        rel + "/" + name,
        rel + "/" + name + "/actions",
        DaemonIds(0, 0, 100000, 100000),
        CrunDriver(crun.copy()),
        String("amd64"),
        init.copy(),
    )
    var containers = SystemContainers(
        settings.driver.copy(),
        SystemCrunProcess(MonotonicClock(), SystemSleeper()),
        MonotonicClock(),
        SystemSleeper(),
    )
    var supervisor = SupervisorStart(daemon.copy(), String("__supervise-run"), crun.copy(), 1048576, 4096, 2000)
    var runtime = CrunRuntime.open(
        settings^,
        SystemCrunProcess(MonotonicClock(), SystemSleeper()),
        SystemChown(),
        SystemSleeper(),
        MonotonicClock(),
        SystemProcesses(supervisor^, MonotonicClock()),
        containers^,
        SystemWallClock(),
    )
    var labels = TextMap()
    _ = labels.insert(String(LABEL_RUN), String("lease-test"))
    _ = labels.insert(String(LABEL_LEASE), String("lease-lease-test"))
    _ = labels.insert(String(LABEL_WALL_MS), String("60000"))
    _ = labels.insert(String(LABEL_DISK_BYTES), String("1048576"))
    var spec = RunSpec(
        String("lease-test"),
        "registry.example/job:1@" + String(_DIGEST),
        List[String](),
        1000,
        268435456,
        None,
        List[UInt32](),
        List[ResolvedMount](),
        runs + "/lease-test",
        0,
        Isolation.Contained,
        labels^,
    )
    var id = runtime.create_and_start(spec)
    assert_true(runtime.poll(id).is_running(), "a started container runs")
    assert_equal(len(runtime.list_labelled()), 1)
    runtime.stop(id, 3000)
    assert_true(runtime.poll(id).is_exited(), "a stopped container has exited")
    runtime.remove(id)
    assert_true(runtime.poll(id).is_gone())
    assert_equal(len(runtime.list_labelled()), 0)
    assert_equal(len(listdir(store + "/oci-labels")), 0, "the ledger is empty")
    assert_false(exists(root_dir + "/actions/" + id.id), "the lease's cgroup is gone")
    assert_false(exists(store + "/" + id.id), "the lease directory is gone")


def _clean_up(root_dir: String, scratch: String):
    """Ends what still runs in the cgroup `root_dir` and removes it and the
    scratch directory; what cannot be removed is left."""
    try:
        if exists(root_dir + "/cgroup.kill"):
            with open(root_dir + "/cgroup.kill", "w") as f:
                f.write("1")
    except:
        pass  # A cgroup that cannot be killed is removed as it is.
    _remove_tree(root_dir)
    _remove_tree(scratch)


def test_a_crun_lease_starts_and_stops() raises:
    # Catches: a lease that cannot be started or stopped under the real `crun`
    # and supervisor, and a removal that leaves its sidecar, directory or
    # cgroup behind.
    if geteuid() != 0:
        _skip("the test is not run as root")
        return
    var crun = _crun()
    if crun.byte_length() == 0:
        _skip("no crun in /usr/bin, /usr/local/bin, /bin or /usr/sbin")
        return
    var init = _flag("init")
    var daemon = _flag("daemon")
    var program = _flag("program")
    if init.byte_length() == 0 or daemon.byte_length() == 0 or program.byte_length() == 0:
        _skip("the test is given no --init, --daemon or --program (the Rust init cannot be built for musl yet)")
        return
    if not (exists(init) and exists(daemon) and exists(program)):
        _skip("a program named by --init, --daemon or --program is not there")
        return
    var own = _own_cgroup()
    if own.byte_length() == 0 or not exists("/sys/fs/cgroup/cgroup.controllers"):
        _skip("no cgroup v2 mount")
        return
    var scratch = realpath(mkdtemp())
    var name = "js-crun-lease-" + _leaf(scratch)
    var base = "/sys/fs/cgroup" + (String() if own == "/" else own)
    var root_dir = base + "/" + name
    if exists(root_dir):
        _remove_tree(scratch)
        raise Error("the cgroup " + root_dir + " is already there, and its name is new for each run")
    try:
        mkdir(root_dir)
        mkdir(root_dir + "/actions")
        with open(base + "/cgroup.subtree_control", "w") as f:
            f.write("+cpu +memory +pids")
        with open(root_dir + "/cgroup.subtree_control", "w") as f:
            f.write("+cpu +memory +pids")
    except e:
        _clean_up(root_dir, scratch)
        _skip("no cgroup below the process's own can be made: " + String(e))
        return
    var failure = Optional[String]()
    try:
        _exercise(crun, init, daemon, program, own, name, scratch, root_dir)
    except e:
        failure = Optional[String](String(e))
    _clean_up(root_dir, scratch)
    if failure:
        raise Error(failure.value())


def main() raises:
    test_a_crun_lease_starts_and_stops()
    print("test_crun_lease: PASS")
