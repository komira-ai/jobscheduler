# The arguments of `create`, ported from crates/js-agent/tests/agent/cli_runtime/args.rs and the mount
# checks of cli_runtime/create.rs (`check_submounts`, `has_submount`): the limits, the GPU flags, the
# mounts of Docker (the scratch volume) and of Podman (`nosuid,nodev` binds), the hardening that every
# contained job gets, the labels, the user of a slot and the engine told apart by its version. The
# argument builders are pure, so every case here is a value in and a list of arguments out.
#
# Not ported: the env and run-files arguments (`env_args`, `FILES_TARGET`): the `RunSpec` of
# js_agent_core carries neither; paths that are not UTF-8 (a Mojo `String` cannot hold one).
#
# Catches: a limit missing from the flags, a swap allowance beside a memory limit, a CPU ceiling that
# is not passed or is passed without the share, a GPU named as `all` or in the wrong shape for its
# engine, a mount that loses its `readonly` or its Podman `nosuid,nodev`, a mount path or label key
# that can add an option of its own, a hardening flag that goes missing (capabilities, privileges, the
# network, the root file system, `/tmp`, core dumps, IPC, the pinned syscall filter), a Podman `/var/tmp`
# or `/run` left writable and unbounded, a configured control group that never reaches `create`, a
# submount below a read-only mount that is not seen under an escaped name, and a check that passes when
# it could not look.

from std.testing import assert_equal, assert_false, assert_true

from js_types import CpuCeiling, TextMap

from js_agent_core.runtime import ResolvedMount, RunSpec
from js_agent_engine.engine import Engine
from js_agent_engine.engine_args import (
    DEFAULT_PIDS,
    SCRATCH_TARGET,
    Bind,
    binds_of,
    check_submounts,
    has_submount,
    hardening_args,
    label_args,
    limits_to_args,
    scratch_volume_options,
    user_args,
)
from js_agent_engine.fake import DOCKER_SCRATCH, fake_settings, mount, spec

comptime PROFILE: StaticString = "/scratch-root/seccomp+pinned.json"
comptime DOCKER_RO = "type=bind,src=/srv/data/in,dst=/mnt/data/in,readonly,bind-recursive=readonly,bind-propagation=rprivate"


def _joined(words: List[String]) -> String:
    var out = String()
    for word in words:
        out += word + " "
    return out^


def _same(got: List[String], want: List[String], label: String) raises:
    assert_equal(len(got), len(want), label + ": the arguments are " + _joined(got))
    for i in range(len(want)):
        assert_equal(got[i], want[i], label + ": argument " + String(i))


def _append(mut into: List[String], more: List[String]):
    for item in more:
        into.append(item.copy())


def _values(args: List[String], flag: String) -> List[String]:
    """The value after every `flag` of `args`."""
    var out = List[String]()
    for i in range(len(args) - 1):
        if args[i] == flag:
            out.append(args[i + 1].copy())
    return out^


def _has(args: List[String], word: String) -> Bool:
    for arg in args:
        if arg == word:
            return True
    return False


def _base(shares: String, memory: String, pids: String) -> List[String]:
    var out: List[String] = [
        "--cpu-shares", shares, "--memory", memory, "--memory-swap", memory, "--pids-limit", pids, "--mount",
    ]
    out.append(String(DOCKER_SCRATCH))
    return out^


def _row(cpu_millis: UInt64, memory_bytes: UInt64, pids: Optional[UInt64]) raises -> RunSpec:
    var job = spec("r1")
    job.cpu_millis = cpu_millis
    job.memory_bytes = memory_bytes
    job.pids = pids
    return job^


def test_each_limit_is_a_flag_and_the_cpu_is_a_share_alone() raises:
    var gib = UInt64(1) << 30
    var default_pids = String(DEFAULT_PIDS)
    var rows = List[RunSpec]()
    var wants = List[List[String]]()
    rows.append(_row(1000, gib, Optional[UInt64](100)))
    wants.append(_base("1024", "1073741824", "100"))
    rows.append(_row(250, gib, Optional[UInt64](100)))
    wants.append(_base("256", "1073741824", "100"))
    rows.append(_row(64_000, gib, Optional[UInt64](100)))
    wants.append(_base("65536", "1073741824", "100"))
    rows.append(_row(1, gib, Optional[UInt64](100)))
    wants.append(_base("2", "1073741824", "100"))
    rows.append(_row(1_000_000, gib, Optional[UInt64](100)))
    wants.append(_base("262144", "1073741824", "100"))
    rows.append(_row(1500, UInt64(6) << 20, Optional[UInt64](1)))
    wants.append(_base("1536", "6291456", "1"))
    rows.append(_row(1500, gib, None))
    wants.append(_base("1536", "1073741824", default_pids))
    for i in range(len(rows)):
        var docker = limits_to_args(Engine.DOCKER, rows[i], True, None)
        _same(docker, wants[i], "docker row " + String(i))
        var podman = limits_to_args(Engine.PODMAN, rows[i], True, None)
        var podman_want = wants[i].copy()
        podman_want[len(podman_want) - 1] = "type=bind,src=/work/scratch/r1,dst=/scratch,nosuid,nodev"
        _same(podman, podman_want, "podman row " + String(i))
    assert_equal(DEFAULT_PIDS, UInt64(32_768))
    assert_false(_has(limits_to_args(Engine.DOCKER, rows[0], True, None), "--cpus"))


def _limits_said(engine: Engine, job: RunSpec) -> String:
    try:
        _ = limits_to_args(engine, job, True, None)
    except e:
        return e.message.copy()
    return String("accepted")


def test_a_limit_of_zero_is_refused_on_both_engines() raises:
    var zero = String("a limit of 0 means no limit to the engine: cpu, memory and pids must be above zero")
    var gib = UInt64(1) << 30
    var jobs = List[RunSpec]()
    jobs.append(_row(0, gib, Optional[UInt64](100)))
    jobs.append(_row(1000, 0, Optional[UInt64](100)))
    jobs.append(_row(1000, gib, Optional[UInt64](0)))
    for job in jobs:
        assert_equal(_limits_said(Engine.DOCKER, job), zero)
        assert_equal(_limits_said(Engine.PODMAN, job), zero)


def test_the_hardening_every_job_gets_on_each_engine() raises:
    var settings = fake_settings()
    var common: List[String] = [
        "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--security-opt",
        "seccomp=/scratch-root/seccomp+pinned.json", "--network", "none", "--read-only", "--tmpfs",
        "/tmp:rw,noexec,nosuid,nodev,size=64m",
    ]
    var rest: List[String] = ["--ulimit", "core=0", "--ipc", "private", "--cgroupns", "private"]
    var docker_log: List[String] = [
        "--log-driver", "json-file", "--log-opt", "max-size=1048576", "--log-opt", "max-file=2",
    ]
    var tail: List[String] = ["--pull", "never"]
    var docker_want = common.copy()
    _append(docker_want, rest)
    _append(docker_want, docker_log)
    _append(docker_want, tail)
    var docker = hardening_args(settings, Engine.DOCKER, PROFILE)
    _same(docker, docker_want, "docker")
    assert_false(_has(docker, "--rm"), "the lifecycle removes the container after it read the result")
    assert_false(_has(docker, "--pid"), "Docker takes no private PID namespace")

    var podman_want = common.copy()
    podman_want.append("--tmpfs")
    podman_want.append("/var/tmp:rw,noexec,nosuid,nodev,size=64m")
    podman_want.append("--tmpfs")
    podman_want.append("/run:rw,noexec,nosuid,nodev,size=64m")
    _append(podman_want, rest)
    podman_want.append("--pid")
    podman_want.append("private")
    var podman_log: List[String] = ["--log-driver", "k8s-file", "--log-opt", "max-size=1048576"]
    _append(podman_want, podman_log)
    _append(podman_want, tail)
    _same(hardening_args(settings, Engine.PODMAN, PROFILE), podman_want, "podman")


def test_podman_hardens_var_tmp_and_run_like_tmp_and_docker_only_tmp() raises:
    var settings = fake_settings().with_tmp_size(String("2g"))
    var podman = _values(hardening_args(settings, Engine.PODMAN, PROFILE), "--tmpfs")
    var want: List[String] = [
        "/tmp:rw,noexec,nosuid,nodev,size=2g",
        "/var/tmp:rw,noexec,nosuid,nodev,size=2g",
        "/run:rw,noexec,nosuid,nodev,size=2g",
    ]
    _same(podman, want, "podman tmpfs")
    var docker: List[String] = ["/tmp:rw,noexec,nosuid,nodev,size=2g"]
    _same(_values(hardening_args(settings, Engine.DOCKER, PROFILE), "--tmpfs"), docker, "docker tmpfs")
    for arg in hardening_args(settings, Engine.PODMAN, PROFILE):
        assert_false(arg.startswith("--read-only-tmpfs"))


def test_the_log_is_bounded_on_both_engines() raises:
    var docker = hardening_args(fake_settings(), Engine.DOCKER, PROFILE)
    var driver: List[String] = ["json-file"]
    _same(_values(docker, "--log-driver"), driver, "docker driver")
    var docker_opts: List[String] = ["max-size=1048576", "max-file=2"]
    _same(_values(docker, "--log-opt"), docker_opts, "docker options")
    var podman = hardening_args(fake_settings(), Engine.PODMAN, PROFILE)
    var podman_driver: List[String] = ["k8s-file"]
    _same(_values(podman, "--log-driver"), podman_driver, "podman driver")
    var podman_opts: List[String] = ["max-size=1048576"]
    _same(_values(podman, "--log-opt"), podman_opts, "podman options")


def test_hardening_pins_privileges_and_the_syscall_filter() raises:
    var engines: List[Engine] = [Engine.DOCKER, Engine.PODMAN]
    for engine in engines:
        var args = hardening_args(fake_settings(), engine, PROFILE)
        var drops: List[String] = ["ALL"]
        _same(_values(args, "--cap-drop"), drops, "capabilities")
        var options = _values(args, "--security-opt")
        assert_true(_has(options, "no-new-privileges"))
        var profiles = List[String]()
        for option in options:
            if option.startswith("seccomp="):
                profiles.append(option.copy())
        assert_equal(len(profiles), 1, "exactly one seccomp profile")
        assert_equal(profiles[0], "seccomp=" + String(PROFILE))


def test_the_settings_reach_the_hardening_and_the_network_stays_none() raises:
    var settings = fake_settings().with_pull(String("missing")).with_tmp_size(String("2g"))
    var args = hardening_args(settings, Engine.DOCKER, PROFILE)
    assert_equal(_values(args, "--network")[0], "none")
    assert_equal(_values(args, "--pull")[0], "missing")
    assert_equal(_values(args, "--tmpfs")[0], "/tmp:rw,noexec,nosuid,nodev,size=2g")
    assert_false(_has(args, "--user"), "the user is the slot's, not part of the hardening")


def test_the_actions_cgroup_becomes_the_cgroup_parent_last() raises:
    var slice = fake_settings().with_actions_cgroup(String("/sys/fs/cgroup/jobscheduler.slice"))
    var path = fake_settings().with_actions_cgroup(String("/sys/fs/cgroup/js/actions"))
    var engines: List[Engine] = [Engine.DOCKER, Engine.PODMAN]
    for engine in engines:
        var a = hardening_args(slice, engine, PROFILE)
        assert_equal(a[len(a) - 2], "--cgroup-parent")
        assert_equal(a[len(a) - 1], "jobscheduler.slice")
        var b = hardening_args(path, engine, PROFILE)
        assert_equal(b[len(b) - 2], "--cgroup-parent")
        assert_equal(b[len(b) - 1], "/js/actions")
    assert_false(_has(hardening_args(fake_settings(), Engine.DOCKER, PROFILE), "--cgroup-parent"))


def test_a_gpu_flag_lists_exact_indices_and_never_all() raises:
    var job = spec("r1")
    job.gpu_indices = [UInt32(0), UInt32(2)]
    var docker = limits_to_args(Engine.DOCKER, job, True, None)
    assert_equal(_values(docker, "--gpus")[0], "\"device=0,2\"")
    for arg in docker:
        assert_false("all" in arg, "no spelling of all: " + arg)
    assert_false(_has(docker, "--device"))
    var podman = limits_to_args(Engine.PODMAN, job, False, None)
    var devices: List[String] = ["nvidia.com/gpu=0", "nvidia.com/gpu=2"]
    _same(_values(podman, "--device"), devices, "podman devices")
    assert_false(_has(podman, "--gpus"))
    job.gpu_indices = [UInt32(1)]
    assert_true(_has(limits_to_args(Engine.DOCKER, job, True, None), "\"device=1\""))
    job.gpu_indices = List[UInt32]()
    var engines: List[Engine] = [Engine.DOCKER, Engine.PODMAN]
    for engine in engines:
        var none = limits_to_args(engine, job, True, None)
        assert_false(_has(none, "--gpus") or _has(none, "--device"))


def test_docker_gets_the_gpu_indices_as_one_quoted_argument() raises:
    var job = spec("r1")
    job.gpu_indices = [UInt32(1)]
    var one = limits_to_args(Engine.DOCKER, job, True, None)
    assert_equal(len(_values(one, "--gpus")), 1)
    assert_equal(_values(one, "--gpus")[0], "\"device=1\"")
    job.gpu_indices = [UInt32(0), UInt32(1)]
    var two = limits_to_args(Engine.DOCKER, job, True, None)
    assert_equal(_values(two, "--gpus")[0], "\"device=0,1\"")
    var quoted = 0
    for arg in two:
        if arg.startswith("\"device="):
            quoted += 1
    assert_equal(quoted, 1, "the scratch volume's `volume-opt=device=` is another option")


def _mounts(args: List[String]) -> List[String]:
    return _values(args, "--mount")


def test_a_readonly_mount_is_readonly_and_recursive_only_where_the_engine_takes_it() raises:
    var job = spec("r1")
    job.mounts = [mount("/srv/data/in", "/mnt/data/in", True), mount("/srv/data/out", "/mnt/data/out", False)]
    var recursive = limits_to_args(Engine.DOCKER, job, True, None)
    var want: List[String] = [
        String(DOCKER_SCRATCH), String(DOCKER_RO), "type=bind,src=/srv/data/out,dst=/mnt/data/out",
    ]
    _same(_mounts(recursive), want, "recursive")
    assert_equal(String(SCRATCH_TARGET), "/scratch")
    assert_false(_has(recursive, "-v") or _has(recursive, "--volume"))
    var plain = limits_to_args(Engine.DOCKER, job, False, None)
    var old: List[String] = [
        String(DOCKER_SCRATCH), "type=bind,src=/srv/data/in,dst=/mnt/data/in,readonly",
        "type=bind,src=/srv/data/out,dst=/mnt/data/out",
    ]
    _same(_mounts(plain), old, "plain")


def test_podman_mounts_are_nosuid_nodev_and_docker_scratch_is_a_volume() raises:
    var job = spec("r1")
    job.mounts = [mount("/srv/data/in", "/mnt/data/in", True), mount("/srv/data/out", "/mnt/data/out", False)]
    var podman = limits_to_args(Engine.PODMAN, job, False, None)
    var want: List[String] = [
        "type=bind,src=/work/scratch/r1,dst=/scratch,nosuid,nodev",
        "type=bind,src=/srv/data/in,dst=/mnt/data/in,readonly,nosuid,nodev",
        "type=bind,src=/srv/data/out,dst=/mnt/data/out,nosuid,nodev",
    ]
    _same(_mounts(podman), want, "podman")
    var docker = _mounts(limits_to_args(Engine.DOCKER, job, False, None))
    assert_equal(docker[0], String(DOCKER_SCRATCH))
    assert_false("nosuid" in docker[1] or "nosuid" in docker[2], "Docker's bind takes neither option")


def _mount_said(engine: Engine, host: String, target: String, scratch: String = "/work/scratch/r1") raises -> String:
    var job = spec("r1")
    job.scratch = scratch
    job.mounts = [mount(host, target, False)]
    try:
        _ = limits_to_args(engine, job, True, None)
    except e:
        return e.message.copy()
    return String("accepted")


def test_a_path_that_could_add_a_mount_option_is_refused() raises:
    var refused = String(
        "a mount path must be absolute UTF-8 without a comma, a colon, a quote or a control character"
    )
    var hosts: List[String] = [
        "/srv/a,src=/etc", "/srv/a\",readonly=false", "/srv/a\nb", "srv/relative", "/srv/a,", "/srv/a:b",
    ]
    for host in hosts:
        assert_equal(_mount_said(Engine.DOCKER, host, "/mnt/data/a"), refused, host)
    var targets: List[String] = ["/mnt/a,dst=/etc", "/mnt/a\"", "/mnt/a" + chr(0), "mnt/relative", "/mnt/a:b"]
    for target in targets:
        assert_equal(_mount_said(Engine.PODMAN, "/srv/a", target), refused, target)
    assert_equal(_mount_said(Engine.DOCKER, "/srv/a", "/mnt/a", "/work/scratch,x=y/r1"), refused)
    assert_equal(_mount_said(Engine.DOCKER, "/srv/a", "/mnt/a", "/work/scratch:x/r1"), refused)
    assert_equal(_mount_said(Engine.PODMAN, "/srv/a", "/mnt/a", "/work/scratch,x=y/r1"), refused)
    assert_equal(_mount_said(Engine.DOCKER, "/srv/a", "/mnt/a"), "accepted")


def test_labels_are_pairs_in_key_order_and_keys_are_checked() raises:
    var labels = TextMap()
    _ = labels.insert("b", "x=y z")
    _ = labels.insert("a", "1")
    var want: List[String] = ["--label", "a=1", "--label", "b=x=y z"]
    _same(label_args(labels), want, "labels")
    var bad: List[String] = ["", "a=b"]
    for key in bad:
        var only = TextMap()
        _ = only.insert(key, "v")
        var said = String("accepted")
        try:
            _ = label_args(only)
        except e:
            said = e.message.copy()
        assert_equal(said, "a label key must not be empty or hold '='", key)
    assert_equal(len(label_args(TextMap())), 0)


def test_each_add_host_reaches_create_in_order_and_none_by_default() raises:
    assert_false(_has(hardening_args(fake_settings(), Engine.PODMAN, PROFILE), "--add-host"))
    var entries: List[String] = ["store.example:192.0.2.10", "kbf.example:2001:db8::1"]
    var settings = fake_settings().with_add_hosts(entries)
    var engines: List[Engine] = [Engine.DOCKER, Engine.PODMAN]
    for engine in engines:
        var pairs = _values(hardening_args(settings, engine, PROFILE), "--add-host")
        _same(pairs, entries, "add-host")


def test_an_operators_ceiling_adds_cpus_of_the_booking_times_it() raises:
    var job = _row(1500, UInt64(1) << 30, Optional[UInt64](100))
    var engines: List[Engine] = [Engine.DOCKER, Engine.PODMAN]
    var multiples: List[String] = ["1", "2", "1.001"]
    var cpus: List[String] = ["1.500", "3.000", "1.502"]
    for engine in engines:
        var none = limits_to_args(engine, job, True, None)
        assert_false(_has(none, "--cpus"))
        for i in range(len(multiples)):
            var ceiling = CpuCeiling.parse(multiples[i])
            var held = limits_to_args(engine, job, True, Optional[CpuCeiling](ceiling))
            assert_equal(_values(held, "--cpus")[0], cpus[i], multiples[i])
            assert_equal(held[0], "--cpu-shares")
            assert_equal(held[1], "1536")
            assert_equal(len(held), len(none) + 2, "only --cpus is added")


def test_the_binds_asked_for_are_the_scratch_first_then_each_mount() raises:
    var job = spec("r1")
    job.mounts = [mount("/srv/in", "/mnt/in", True), mount("/srv/out", "/mnt/out", False)]
    var binds = binds_of(job)
    assert_equal(len(binds), 3)
    assert_true(binds[0] == Bind("/work/scratch/r1", "/scratch", True))
    assert_true(binds[1] == Bind("/srv/in", "/mnt/in", False), "a read-only mount is not writable")
    assert_true(binds[2] == Bind("/srv/out", "/mnt/out", True))


def test_the_scratch_volume_options_name_the_directory_nosuid_nodev() raises:
    assert_equal(
        scratch_volume_options("/work/scratch/r1"),
        '{"device":"/work/scratch/r1","o":"bind,nosuid,nodev","type":"none"}',
    )


def test_a_slot_runs_as_its_own_user() raises:
    var settings = fake_settings()
    var first: List[String] = ["--user", "1000:1000"]
    _same(user_args(settings, 0), first, "slot 0")
    var seventh: List[String] = ["--user", "1007:1007"]
    _same(user_args(settings, 7), seventh, "slot 7")


def test_the_engine_is_told_apart_by_what_version_prints() raises:
    assert_true(Engine.of_version("Docker version 27.3.1, build ce12230").value() == Engine.DOCKER)
    assert_true(Engine.of_version("podman version 5.2.1").value() == Engine.PODMAN)
    assert_true(
        Engine.of_version("Emulate Docker CLI using podman.\npodman version 5").value() == Engine.PODMAN,
        "Podman emulating Docker still says Podman",
    )
    assert_false(Bool(Engine.of_version("nerdctl version 2.0.0")))
    assert_false(Bool(Engine.of_version("")))
    assert_true(Engine.of_version("DOCKER VERSION 1").value() == Engine.DOCKER, "the match ignores case")
    assert_false(Engine.DOCKER == Engine.PODMAN)


# ---- the submount check ----------------------------------------------------


def _mountinfo(points: List[String]) -> String:
    var out = String()
    for point in points:
        out += "36 25 0:30 / " + point + " rw,relatime shared:1 - ext4 /dev/sda1 rw\n"
    return out^


def _read_only(host: String) raises -> RunSpec:
    var job = spec("r1")
    job.mounts = [mount(host, "/mnt/data/in", True)]
    return job^


def _submount_said(job: RunSpec, mountinfo: Optional[String]) -> String:
    try:
        check_submounts(job, mountinfo)
    except e:
        return e.message.copy()
    return String("accepted")


comptime NESTED = "a read-only mount holds another mount, which this engine would leave writable: use Docker 25 or later, or mount a directory without mount points"


def test_a_readonly_mount_with_a_submount_is_refused_and_neighbours_are_not() raises:
    var below = _mountinfo(["/", "/srv/in/sub", "/srv/input"])
    assert_equal(_submount_said(_read_only("/srv/in"), Optional[String](below.copy())), NESTED)
    var beside = _mountinfo(["/", "/srv/in", "/srv/input", "/srv"])
    assert_equal(_submount_said(_read_only("/srv/in"), Optional[String](beside.copy())), "accepted")
    var rw = spec("r1")
    rw.mounts = [mount("/srv/in", "/mnt/data/in", False)]
    assert_equal(_submount_said(rw, Optional[String](below.copy())), "accepted", "read-write is not refused")
    assert_true(has_submount(below, "/srv/in"))
    assert_false(has_submount(beside, "/srv/in"), "the mount point itself and a prefix of its name are no submount")


def test_a_submount_is_found_under_a_name_with_a_space() raises:
    var info = _mountinfo(["/", "/srv/my\\040data/sub"])
    assert_equal(_submount_said(_read_only("/srv/my data"), Optional[String](info.copy())), NESTED)


def test_a_submount_is_found_under_any_escaped_name() raises:
    var info = _mountinfo(["/", "/srv/in\\0431/sub", "/srv/a\\011b/sub", "/srv/odd/\\777"])
    var hosts: List[String] = ["/srv/in#1", "/srv/a\tb", "/srv/odd"]
    for host in hosts:
        assert_equal(_submount_said(_read_only(host), Optional[String](info.copy())), NESTED, host)
    var stray = _mountinfo(["/", "/srv/odd/x\\"])
    assert_equal(_submount_said(_read_only("/srv/odd"), Optional[String](stray.copy())), NESTED)


def test_an_unreadable_mountinfo_refuses_a_readonly_mount_only() raises:
    var said = _submount_said(_read_only("/srv/in"), None)
    assert_equal(
        said,
        "/proc/self/mountinfo cannot be read, so a read-only mount cannot be checked for mounts below it",
    )
    var rw = spec("r1")
    rw.mounts = [mount("/srv/in", "/mnt/data/in", False)]
    assert_equal(_submount_said(rw, None), "accepted", "a job without a read-only mount does not need the file")
    assert_equal(_submount_said(spec("r1"), None), "accepted")


def main() raises:
    test_each_limit_is_a_flag_and_the_cpu_is_a_share_alone()
    test_a_limit_of_zero_is_refused_on_both_engines()
    test_the_hardening_every_job_gets_on_each_engine()
    test_podman_hardens_var_tmp_and_run_like_tmp_and_docker_only_tmp()
    test_the_log_is_bounded_on_both_engines()
    test_hardening_pins_privileges_and_the_syscall_filter()
    test_the_settings_reach_the_hardening_and_the_network_stays_none()
    test_the_actions_cgroup_becomes_the_cgroup_parent_last()
    test_a_gpu_flag_lists_exact_indices_and_never_all()
    test_docker_gets_the_gpu_indices_as_one_quoted_argument()
    test_a_readonly_mount_is_readonly_and_recursive_only_where_the_engine_takes_it()
    test_podman_mounts_are_nosuid_nodev_and_docker_scratch_is_a_volume()
    test_a_path_that_could_add_a_mount_option_is_refused()
    test_labels_are_pairs_in_key_order_and_keys_are_checked()
    test_each_add_host_reaches_create_in_order_and_none_by_default()
    test_an_operators_ceiling_adds_cpus_of_the_booking_times_it()
    test_the_binds_asked_for_are_the_scratch_first_then_each_mount()
    test_the_scratch_volume_options_name_the_directory_nosuid_nodev()
    test_a_slot_runs_as_its_own_user()
    test_the_engine_is_told_apart_by_what_version_prints()
    test_a_readonly_mount_with_a_submount_is_refused_and_neighbours_are_not()
    test_a_submount_is_found_under_a_name_with_a_space()
    test_a_submount_is_found_under_any_escaped_name()
    test_an_unreadable_mountinfo_refuses_a_readonly_mount_only()
    print("test_engine_args: PASS")
