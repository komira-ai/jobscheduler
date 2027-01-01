# The configuration of a job's container, ported from crates/js-contain/src/oci/spec.rs (tests: `the_bytes_are_the_same_every_time`,
# `the_action_runs_as_the_child_of_a_reaping_init`, `configured_names_are_the_only_names_in_the_config`,
# `exec_root_and_init_path_must_be_normalized_absolute_paths`, `the_working_directory_is_the_exec_root_or_below_it`,
# `the_action_runs_as_an_unprivileged_id_its_namespace_maps`, `the_name_files_are_read_only_binds_of_the_leases_own`,
# `shared_mounts_are_read_only_inside_the_overlay`, `the_environment_is_the_commands_then_the_two_defaults`,
# `the_cgroup_is_a_child_of_the_lease_with_no_memory_or_cpu_limit`,
# `neither_the_lease_nor_the_containers_cgroup_has_a_memory_swap_or_cpu_max`, `an_operators_ceiling_is_repeated_on_the_containers_cgroup`),
# crates/js-contain/src/oci/parity_tests.rs (every test but the limit tests of test_container.mojo and the filter tests of
# test_hardening.mojo) and crates/js-contain/src/oci/rootfs_spec_tests.rs.
#
# Differences from the Rust tests:
#   - The Rust tests read the config as JSON values (`serde_json`); these read komira's typed `Spec`, and the text where the
#     absence of a key is the point (`"memory.max"`, `"memory"`, `"cpu"`).
#   - The cgroup half of `neither_the_lease_nor_the_containers_cgroup_has_a_memory_swap_or_cpu_max` (the files of the lease cgroup)
#     is in the tests of the lease cgroup.
#   - The tests of a host job, of the FUSE device, of the limits a job starts with, of the init's arguments and of the file of a
#     bundle are test_spec_host.mojo's.
#
# Catches: each is named above its test.

from std.testing import assert_equal, assert_false, assert_true

from oci_runtime import (
    DeviceKind,
    Mount,
    NamespaceKind,
    RlimitKind,
    Spec,
)

from js_contain import (
    ContainerLimits,
    ContainerSpec,
    DaemonIds,
    DeviceNode,
    EnvVar,
    HostMount,
    Isolation,
    Placement,
    SharedMount,
    SpecError,
    SpecErrorKind,
    action_config,
    config_text,
    environment,
    host_config,
)


def _repeat(c: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += c
    return out^


def _spec() -> ContainerSpec:
    """`spec()` of crates/js-contain/src/container.rs's tests."""
    var digest = "sha256:" + _repeat("a", 64)
    var env: List[EnvVar] = [EnvVar(String("PATH"), String("/bin"))]
    var argv: List[String] = ["tool", "--flag", "a b"]
    var mounts = List[HostMount]()
    mounts.append(HostMount(String("/scratch"), String("/scratch/lease-1-2/job"), False, True, False))
    mounts.append(HostMount(String("/tmp"), String("/scratch/.tmp-lease-1-2/tmp"), False, False, True))
    mounts.append(HostMount(String("/var/tmp"), String("/scratch/.tmp-lease-1-2/var-tmp"), False, False, True))
    mounts.append(HostMount(String("/workspace"), String("/srv/mount-root"), False, True, False))
    mounts.append(HostMount(String("/run/js-files"), String("/run/js-agent/files/1-2"), True, True, False))
    return ContainerSpec(
        name=String("lease-1-2"),
        image="docker.io/library/busybox@" + digest,
        image_digest=digest.copy(),
        dir=String("/scratch/lease-1-2"),
        mounted_root=None,
        cgroup_parent=String("/js.slice/actions/lease-1-2"),
        isolation=Isolation.CONTAINED,
        exec_root=String("/job/root"),
        input_root=String("/scratch/lease-1-2/root"),
        upper=String("/scratch/lease-1-2/upper"),
        overlay_work=String("/scratch/lease-1-2/work"),
        working_directory=String("pkg"),
        env=env^,
        argv=argv^,
        limits=ContainerLimits(pids=101, shm_mib=102, nofile=103, nproc=104, run_mib=106),
        shared=List[SharedMount](),
        mounts=mounts^,
        devices=List[DeviceNode](),
        fuse=False,
        fuse_device=False,
        listen_ports=List[UInt16](),
    )


def _host() -> ContainerSpec:
    """`host()` of crates/js-contain/src/oci/host_spec_tests.rs."""
    var spec = _spec()
    spec.isolation = Isolation.HOST
    spec.exec_root = String("/scratch/runs/r1")
    spec.working_directory = String()
    spec.mounts = List[HostMount]()
    return spec^


def _placement() -> Placement:
    """`config_of`'s placement in crates/js-contain/src/oci/spec.rs."""
    return Placement(
        rootfs=String("/scratch/oci-images/aaaa/rootfs"),
        cgroup=String("/js.slice/actions/lease-1-2"),
        ids=DaemonIds(990, 991, 100000, 200000),
        arch=String("amd64"),
        init=String("/scratch/oci-bin/js-init"),
        init_dest=String("/dev/js-init"),
        route_wait_secs=0,
    )


def _gpus() -> List[DeviceNode]:
    """The three GPU nodes of `gpu_job` in parity_tests.rs."""
    var out = List[DeviceNode]()
    out.append(DeviceNode(String("/dev/nvidiactl"), 195, 255, 0, 0, 0o666))
    out.append(DeviceNode(String("/dev/nvidia1"), 195, 1, 0, 44, 0o660))
    out.append(DeviceNode(String("/dev/nvidia3"), 195, 3, 0, 44, 0o660))
    return out^


def _config(spec: ContainerSpec) raises -> Spec:
    return action_config(spec, _placement())


def _refusal(spec: ContainerSpec, placement: Placement) -> Optional[SpecError]:
    try:
        _ = action_config(spec, placement)
    except e:
        return Optional[SpecError](SpecError(e.kind, e.message.copy()))
    return None


def _message(spec: ContainerSpec, placement: Placement) raises -> String:
    var refused = _refusal(spec, placement)
    assert_true(Bool(refused), "the config is refused")
    return String(refused.value())


def _has(names: List[String], name: String) -> Bool:
    for n in names:
        if n == name:
            return True
    return False


def _same(got: List[String], want: List[String], what: String) raises:
    assert_equal(len(got), len(want), what)
    for i in range(len(want)):
        assert_equal(got[i], want[i], what)


def _dests(cfg: Spec) -> List[String]:
    var out = List[String]()
    for m in cfg.mounts:
        out.append(m.destination.copy())
    return out^


def _count_at(cfg: Spec, dest: String) -> Int:
    var n = 0
    for m in cfg.mounts:
        if m.destination == dest:
            n += 1
    return n


def _index_of(cfg: Spec, dest: String) raises -> Int:
    for i in range(len(cfg.mounts)):
        if cfg.mounts[i].destination == dest:
            return i
    raise Error("no mount at " + dest)


def _mount_at(cfg: Spec, dest: String) raises -> Mount:
    assert_equal(_count_at(cfg, dest), 1, "exactly one mount at " + dest)
    return cfg.mounts[_index_of(cfg, dest)].copy()


def _no_capability(cfg: Spec) raises:
    assert_equal(len(cfg.process.capabilities.bounding), 0)
    assert_equal(len(cfg.process.capabilities.effective), 0)
    assert_equal(len(cfg.process.capabilities.inheritable), 0)
    assert_equal(len(cfg.process.capabilities.permitted), 0)
    assert_equal(len(cfg.process.capabilities.ambient), 0)


def _rlimit_of(cfg: Spec, kind: RlimitKind) raises -> Int:
    for i in range(len(cfg.process.rlimits)):
        if cfg.process.rlimits[i].kind == kind:
            return i
    raise Error("no such rlimit")


# Catches: a config that changes between two writes of the same job (an unordered capability set or map), the way the Rust one did
# with hash sets.
def test_the_bytes_are_the_same_every_time() raises:
    var first = config_text(_spec(), _placement())
    for _ in range(31):
        assert_equal(config_text(_spec(), _placement()), first)
    assert_true(first.endswith("}\n"), "a newline ends the file")


# Catches: a job that is its own first process (no init to reap what it leaves), an init mounted before `/dev` (which hides it),
# one that is `noexec` (so it cannot run), or one that is writable.
def test_the_action_runs_as_the_child_of_a_reaping_init() raises:
    var spec = _spec()
    var argv: List[String] = ["/bin/tool", "-c", "true"]
    spec.argv = argv^
    var cfg = _config(spec)
    _same(cfg.process.args, ["/dev/js-init", "--", "/bin/tool", "-c", "true"], "args")
    var dev = _index_of(cfg, "/dev")
    var init = _index_of(cfg, "/dev/js-init")
    assert_true(init > dev, "the init is mounted into the /dev made before it")
    var m = cfg.mounts[init].copy()
    assert_equal(m.kind, "bind")
    assert_equal(m.source, "/scratch/oci-bin/js-init")
    assert_true(_has(m.options, "ro"))
    assert_false(_has(m.options, "noexec"), "it is a program")
    assert_true(_has(m.options, "nosuid"))
    assert_true(_has(m.options, "nodev"))


# Catches: a path of the job's configuration that is still the default after the caller named another.
def test_configured_names_are_the_only_names_in_the_config() raises:
    var spec = _spec()
    spec.exec_root = String("/other/root")
    spec.shared.append(SharedMount(String("lib"), String("/scratch/trees/bb")))
    var placement = _placement()
    placement.init_dest = String("/dev/other-init")
    var text = config_text(spec, placement)
    assert_false("/job/root" in text)
    assert_false("/dev/js-init" in text)
    var cfg = action_config(spec, placement)
    assert_equal(cfg.process.cwd, "/other/root/pkg")
    assert_equal(cfg.process.args[0], "/dev/other-init")
    var dests = _dests(cfg)
    assert_true(_has(dests, "/other/root"))
    assert_true(_has(dests, "/other/root/lib"))
    assert_true(_has(dests, "/dev/other-init"))


# Catches: an exec root, an init path, a mount target or a device path that is empty, relative, outside `/dev` where it must be
# inside, or holds an empty, `.` or `..` part, and a good path that is refused.
def test_exec_root_and_init_path_must_be_normalized_absolute_paths() raises:
    var bad_roots: List[String] = ["", "/", "root", "/a/../b", "/a/./b", "/a//b", "/a/", "/.."]
    for bad in bad_roots:
        var spec = _spec()
        spec.exec_root = bad.copy()
        var text = _message(spec, _placement())
        assert_true(text.startswith("exec_root "), bad + ": " + text)
    var bad_inits: List[String] = ["/dev/../x", "js-init", "/tmp/init", "/dev/", "/dev"]
    for bad in bad_inits:
        var placement = _placement()
        placement.init_dest = bad.copy()
        var text = _message(_spec(), placement)
        assert_true(text.startswith("init path "), bad + ": " + text)
    var good = _placement()
    good.init_dest = String("/dev/a/b-init")
    _ = action_config(_spec(), good)
    var spec = _spec()
    spec.exec_root = String("")
    var refused = _refusal(spec, _placement())
    assert_true(refused.value().kind == SpecErrorKind.PATH)
    assert_equal(
        String(refused.value()),
        'exec_root "" is not an absolute path without empty, `.` or `..` parts',
    )


# Catches: a working directory that leaves the exec root, or an empty one that is not the exec root itself.
def test_the_working_directory_is_the_exec_root_or_below_it() raises:
    var spec = _spec()
    spec.working_directory = String()
    assert_equal(_config(spec).process.cwd, "/job/root")
    spec.working_directory = String("pkg/sub")
    assert_equal(_config(spec).process.cwd, "/job/root/pkg/sub")


# Catches: a job that runs as root, a user namespace that maps more than the subordinate range (or too few ids), and a map that
# names the daemon's own ids.
def test_the_action_runs_as_an_unprivileged_id_its_namespace_maps() raises:
    var cfg = _config(_spec())
    assert_equal(cfg.process.user.uid, UInt32(1000))
    assert_equal(cfg.process.user.gid, UInt32(1000))
    var uids = cfg.linux.uid_mappings.value().copy()
    var gids = cfg.linux.gid_mappings.value().copy()
    assert_equal(len(uids), 1)
    assert_equal(len(gids), 1)
    assert_equal(uids[0].container_id, UInt32(0))
    assert_equal(uids[0].host_id, UInt32(100000))
    assert_true(uids[0].size > 1000, "the job's id is inside the range")
    assert_equal(gids[0].container_id, UInt32(0))
    assert_equal(gids[0].host_id, UInt32(200000))
    assert_true(gids[0].size > 1000)
    var spaces = cfg.linux.namespaces.copy()
    assert_equal(len(spaces), 7)
    assert_true(spaces[0] == NamespaceKind.PID)
    assert_true(spaces[1] == NamespaceKind.NETWORK)
    assert_true(spaces[2] == NamespaceKind.IPC)
    assert_true(spaces[3] == NamespaceKind.UTS)
    assert_true(spaces[4] == NamespaceKind.USER)
    assert_true(spaces[5] == NamespaceKind.CGROUP)
    assert_true(spaces[6] == NamespaceKind.MOUNT)
    assert_equal(cfg.hostname.value(), "localhost")
    assert_equal(cfg.oci_version, "1.0.0")
    assert_equal(len(cfg.annotations.value()), 0)
    assert_equal(cfg.process.oom_score_adj.value(), Int32(0))
    assert_false(cfg.process.terminal)


# Catches: a name file that is writable or mounted from another lease's directory.
def test_the_name_files_are_read_only_binds_of_the_leases_own() raises:
    var cfg = _config(_spec())
    var names: List[String] = ["hosts", "hostname", "resolv.conf"]
    for name in names:
        var m = _mount_at(cfg, "/etc/" + name)
        assert_equal(m.kind, "bind")
        assert_equal(m.source, "/scratch/lease-1-2/etc/" + name)
        assert_true(_has(m.options, "ro"))
        assert_true(_has(m.options, "noexec"))
        assert_true(_has(m.options, "nosuid"))
        assert_true(_has(m.options, "nodev"))


# Catches: a shared tree that is writable, mounted before the overlay it is inside (so the overlay hides it), or missing the flags
# a child user namespace cannot relax; and a mount under the exec root when none is shared.
def test_shared_mounts_are_read_only_inside_the_overlay() raises:
    var spec = _spec()
    spec.shared.append(SharedMount(String("external/toolchain"), String("/scratch/trees/aa")))
    spec.shared.append(SharedMount(String("lib"), String("/scratch/trees/bb")))
    var cfg = _config(spec)
    var overlay = _index_of(cfg, "/job/root")
    assert_equal(cfg.mounts[overlay].kind, "overlay")
    var first = _index_of(cfg, "/job/root/external/toolchain")
    var second = _index_of(cfg, "/job/root/lib")
    assert_true(first > overlay and second > first, "after the overlay, in order")
    assert_equal(cfg.mounts[first].source, "/scratch/trees/aa")
    assert_equal(cfg.mounts[second].source, "/scratch/trees/bb")
    for i in [first, second]:
        var m = cfg.mounts[i].copy()
        assert_equal(m.kind, "bind")
        _same(m.options, ["rbind", "ro", "nosuid", "nodev"], m.destination)
    for d in _dests(_config(_spec())):
        assert_false(d.startswith("/job/root/"), "nothing is mounted inside the exec root when none is shared: " + d)


# Catches: a command's variable overridden by a default, a default that is missing, `HOME` or `HOSTNAME` set twice, and the
# command's order changed.
def test_the_environment_is_the_commands_then_the_two_defaults() raises:
    _same(environment(List[EnvVar]()), ["HOSTNAME=localhost", "HOME=/root"], "none")
    var ordered: List[EnvVar] = [EnvVar(String("B"), String("2")), EnvVar(String("A"), String("1"))]
    _same(environment(ordered), ["B=2", "A=1", "HOSTNAME=localhost", "HOME=/root"], "ordered")
    var home: List[EnvVar] = [EnvVar(String("HOME"), String("/w"))]
    _same(environment(home), ["HOME=/w", "HOSTNAME=localhost"], "home")
    var both: List[EnvVar] = [EnvVar(String("HOSTNAME"), String("h")), EnvVar(String("HOME"), String("/w"))]
    _same(environment(both), ["HOSTNAME=h", "HOME=/w"], "both")
    var lower: List[EnvVar] = [EnvVar(String("home"), String("/w"))]
    _same(environment(lower), ["home=/w", "HOSTNAME=localhost", "HOME=/root"], "names are case-sensitive")
    _same(_config(_spec()).process.env, ["PATH=/bin", "HOSTNAME=localhost", "HOME=/root"], "in the config")


# Catches: a lease cgroup used as the container's own, a memory or CPU limit on the container, a pids limit that is not the
# spec's, and an OOM kill that takes one process.
def test_the_cgroup_is_a_child_of_the_lease_with_no_memory_or_cpu_limit() raises:
    var cfg = _config(_spec())
    assert_equal(cfg.linux.cgroups_path, "/js.slice/actions/lease-1-2/ctr")
    assert_equal(cfg.linux.resources.value().pids_limit.value(), Int64(101))
    var unified = cfg.linux.resources.value().unified.value().copy()
    assert_equal(len(unified), 1)
    assert_equal(unified.get("memory.oom.group").value(), "1")
    var text = config_text(_spec(), _placement())
    assert_false('"memory"' in text, "no resources.memory")
    assert_false('"cpu"' in text, "no resources.cpu")
    assert_false('"memory.max"' in text)
    assert_false('"memory.high"' in text)
    assert_false('"memory.swap.max"' in text)
    assert_false('"memory.zswap.max"' in text)
    assert_false('"cpu.max"' in text)


# Catches: a memory or swap limit written for a job in the unified files, of a job or of a host job (rule B14: the booking is no
# limit).
def test_neither_the_lease_nor_the_containers_cgroup_has_a_memory_swap_or_cpu_max() raises:
    var spec = _spec()
    spec.limits = ContainerLimits(pids=101, shm_mib=102, nofile=103, nproc=104, run_mib=106)
    for config in [_config(spec), host_config(_host(), _placement())]:
        var unified = config.linux.resources.value().unified.value().copy()
        assert_equal(len(unified), 1)
        assert_true(Bool(unified.get("memory.oom.group")))
        assert_false(Bool(unified.get("memory.max")))
        assert_false(Bool(unified.get("memory.swap.max")))
        assert_false(Bool(unified.get("memory.high")))
        assert_false(Bool(unified.get("cpu.max")))


# Catches: an operator's CPU ceiling missing from the container's cgroup, written for a ceiling of 0, or written as other than
# the quota per period.
def test_an_operators_ceiling_is_repeated_on_the_containers_cgroup() raises:
    var spec = _spec()
    spec.limits.cpu_ceiling_millis = Optional[UInt64](UInt64(1500))
    var unified = _config(spec).linux.resources.value().unified.value().copy()
    assert_equal(len(unified), 2)
    assert_equal(unified.get("memory.oom.group").value(), "1")
    assert_equal(unified.get("cpu.max").value(), "150000 100000")
    spec.limits.cpu_ceiling_millis = Optional[UInt64](UInt64(0))
    var none = _config(spec).linux.resources.value().unified.value().copy()
    assert_equal(len(none), 1)
    assert_false(Bool(none.get("cpu.max")))


# Catches: a capability in any of the five sets of a job that is given none (the ambient set included).
def test_every_capability_set_is_empty() raises:
    _no_capability(_config(_spec()))
    var text = config_text(_spec(), _placement())
    assert_true('"ambient": []' in text and '"bounding": []' in text and '"effective": []' in text)
    assert_true('"inheritable": []' in text and '"permitted": []' in text, "all five written out")


# Catches: a job that may gain privileges through a set-uid program.
def test_no_new_privileges_is_set() raises:
    assert_true(_config(_spec()).process.no_new_privileges)


# Catches: `/tmp` or `/var/tmp` as a memory tmpfs, or as an executable or other mount than the caller's directory.
def test_tmp_and_var_tmp_are_noexec_binds_of_the_callers_directories_not_tmpfs() raises:
    var cfg = _config(_spec())
    var tmp = _mount_at(cfg, "/tmp")
    var var_tmp = _mount_at(cfg, "/var/tmp")
    assert_equal(tmp.kind, "bind")
    assert_equal(var_tmp.kind, "bind")
    assert_equal(tmp.source, "/scratch/.tmp-lease-1-2/tmp")
    assert_equal(var_tmp.source, "/scratch/.tmp-lease-1-2/var-tmp")
    _same(tmp.options, ["bind", "rw", "nosuid", "nodev", "noexec"], "/tmp")
    _same(var_tmp.options, ["bind", "rw", "nosuid", "nodev", "noexec"], "/var/tmp")


# Catches: a `/tmp` the caller did not ask for.
def test_without_a_callers_directory_tmp_and_var_tmp_get_no_mount() raises:
    var spec = _spec()
    var kept = List[HostMount]()
    for m in spec.mounts:
        if m.target != "/tmp" and m.target != "/var/tmp":
            kept.append(m.copy())
    spec.mounts = kept^
    var cfg = _config(spec)
    assert_equal(_count_at(cfg, "/tmp"), 0)
    assert_equal(_count_at(cfg, "/var/tmp"), 0)


# Catches: a `/run` that may run programs, has no size, or is not a memory tmpfs of the spec's size.
def test_run_is_a_noexec_tmpfs_with_a_size() raises:
    var run = _mount_at(_config(_spec()), "/run")
    assert_equal(run.kind, "tmpfs")
    assert_equal(run.source, "tmpfs")
    for option in ["noexec", "nosuid", "nodev", "mode=1777", "size=106m"]:
        assert_true(_has(run.options, option), option)
    var shm = _mount_at(_config(_spec()), "/dev/shm")
    assert_equal(shm.source, "shm")
    assert_true(_has(shm.options, "size=102m"))


# Catches: a core dump that is not off, another limit lost or changed, and limits in another order than open files, processes,
# core.
def test_core_dumps_are_off_and_the_other_limits_stay() raises:
    var cfg = _config(_spec())
    assert_equal(len(cfg.process.rlimits), 3)
    var core = cfg.process.rlimits[_rlimit_of(cfg, RlimitKind.CORE)].copy()
    assert_equal(core.hard, UInt64(0))
    assert_equal(core.soft, UInt64(0))
    var nofile = cfg.process.rlimits[_rlimit_of(cfg, RlimitKind.NOFILE)].copy()
    assert_equal(nofile.hard, UInt64(103))
    assert_equal(nofile.soft, UInt64(103))
    var nproc = cfg.process.rlimits[_rlimit_of(cfg, RlimitKind.NPROC)].copy()
    assert_equal(nproc.hard, UInt64(104))
    assert_equal(nproc.soft, UInt64(104))
    assert_equal(_rlimit_of(cfg, RlimitKind.NOFILE), 0)
    assert_equal(_rlimit_of(cfg, RlimitKind.NPROC), 1)
    assert_equal(_rlimit_of(cfg, RlimitKind.CORE), 2)


# Catches: a bind that a job can use to run a set-uid program or open a device, whoever asked for it.
def test_every_bind_is_nosuid_and_nodev() raises:
    var spec = _spec()
    spec.shared.append(SharedMount(String("lib"), String("/scratch/trees/bb")))
    var cfg = _config(spec)
    var binds = 0
    for m in cfg.mounts:
        if m.kind == "bind":
            binds += 1
            assert_true(_has(m.options, "nosuid"), m.destination)
            assert_true(_has(m.options, "nodev"), m.destination)
    assert_equal(binds, 11, "the init, three name files, one shared, home and five host mounts")
    assert_equal(len(cfg.mounts), 20)
    var home = _mount_at(cfg, "/root")
    assert_equal(home.source, "/scratch/lease-1-2/rw/home")
    _same(home.options, ["rbind", "rw", "nosuid", "nodev"], "home")


# Catches: a host mount bound at another place, with the other access, not recursive when it says so, or placed before the
# standard mounts it may sit on.
def test_host_mounts_are_binds_at_their_targets_with_their_access() raises:
    var cfg = _config(_spec())
    var home = _index_of(cfg, "/root")
    var cases: List[String] = ["/scratch", "/workspace", "/run/js-files"]
    var sources: List[String] = ["/scratch/lease-1-2/job", "/srv/mount-root", "/run/js-agent/files/1-2"]
    var access: List[String] = ["rw", "rw", "ro"]
    var other: List[String] = ["ro", "ro", "rw"]
    for i in range(len(cases)):
        var m = _mount_at(cfg, cases[i])
        assert_equal(m.kind, "bind")
        assert_equal(m.source, sources[i])
        assert_true(_has(m.options, "rbind"), cases[i])
        assert_true(_has(m.options, access[i]), cases[i])
        assert_false(_has(m.options, other[i]), cases[i])
        assert_true(_index_of(cfg, cases[i]) > home, cases[i] + " comes after /root")


# Catches: a mount target that is empty, relative, has a `.`, `..` or empty part, or a trailing slash, and is mounted anyway.
def test_host_mount_targets_must_be_normalized_absolute_paths() raises:
    var bad: List[String] = ["", "/", "work", "/a/../b", "/a/./b", "/a//b", "/a/"]
    for target in bad:
        var spec = _spec()
        spec.mounts.append(HostMount(target.copy(), String("/srv/x"), False, True, False))
        var text = _message(spec, _placement())
        assert_true(text.startswith("mount target "), target + ": " + text)


# Catches: a mount that is a plain bind when it asked for a recursive one or the reverse, and one that is writable when it
# asked for read-only.
def test_a_mount_that_is_not_recursive_is_a_plain_bind() raises:
    var spec = _spec()
    spec.mounts.append(HostMount(String("/usr/local/driver"), String("/opt/driver"), True, False, False))
    var cfg = _config(spec)
    _same(_mount_at(cfg, "/usr/local/driver").options, ["bind", "ro", "nosuid", "nodev"], "plain")
    _same(_mount_at(cfg, "/run/js-files").options, ["rbind", "ro", "nosuid", "nodev"], "recursive")


# Catches: device nodes that are not the booked ones (in order, with their numbers, owners and at most 0666), rules that allow
# more than those nodes, and a pids limit or cgroup file that the devices disturb.
def test_a_container_given_devices_gets_their_nodes_and_rules_that_allow_only_them() raises:
    var spec = _spec()
    spec.devices = _gpus()
    var cfg = _config(spec)
    var nodes = cfg.linux.devices.value().copy()
    assert_equal(len(nodes), 3)
    var paths: List[String] = ["/dev/nvidiactl", "/dev/nvidia1", "/dev/nvidia3"]
    var minors: List[Int64] = [Int64(255), Int64(1), Int64(3)]
    var modes: List[UInt32] = [UInt32(438), UInt32(432), UInt32(432)]
    var gids: List[UInt32] = [UInt32(0), UInt32(44), UInt32(44)]
    for i in range(3):
        assert_equal(nodes[i].path, paths[i])
        assert_true(nodes[i].kind == DeviceKind.CHAR)
        assert_equal(nodes[i].major, Int64(195))
        assert_equal(nodes[i].minor, minors[i])
        assert_equal(nodes[i].file_mode.value(), modes[i])
        assert_equal(nodes[i].uid.value(), UInt32(0))
        assert_equal(nodes[i].gid.value(), gids[i])
    var rules = cfg.linux.resources.value().devices.value().copy()
    assert_equal(len(rules), 4)
    assert_false(rules[0].allow)
    assert_equal(rules[0].access, "rwm")
    assert_false(Bool(rules[0].kind))
    assert_false(Bool(rules[0].major))
    assert_false(Bool(rules[0].minor))
    for i in range(3):
        assert_true(rules[i + 1].allow)
        assert_true(rules[i + 1].kind.value() == DeviceKind.CHAR)
        assert_equal(rules[i + 1].major.value(), Int64(195))
        assert_equal(rules[i + 1].minor.value(), minors[i])
        assert_equal(rules[i + 1].access, "rw")
    assert_equal(cfg.linux.resources.value().pids_limit.value(), Int64(101))
    assert_equal(len(cfg.linux.resources.value().unified.value()), 1)


# Catches: a node given more than read and write for everyone (the setuid and sticky bits included), or a narrower mode widened.
def test_a_device_node_is_given_at_most_read_and_write() raises:
    var modes: List[UInt32] = [UInt32(0o7777), UInt32(0o666), UInt32(0o640), UInt32(0o600), UInt32(0)]
    var want: List[UInt32] = [UInt32(0o666), UInt32(0o666), UInt32(0o640), UInt32(0o600), UInt32(0)]
    for i in range(len(modes)):
        var spec = _spec()
        spec.devices.append(DeviceNode(String("/dev/nvidia0"), 195, 0, 0, 44, modes[i]))
        var nodes = _config(spec).linux.devices.value().copy()
        assert_equal(nodes[0].file_mode.value(), want[i])


# Catches: a device section for a container that was given no device.
def test_a_container_given_no_device_has_no_device_section() raises:
    var cfg = _config(_spec())
    assert_false(Bool(cfg.linux.devices))
    assert_false(Bool(cfg.linux.resources.value().devices))
    var text = config_text(_spec(), _placement())
    assert_false('"devices"' in text)


# Catches: a device path outside `/dev`, relative, or with an empty, `.` or `..` part accepted, or refused without naming it.
def test_a_device_path_outside_dev_is_refused() raises:
    var bad: List[String] = ["/tmp/nvidia0", "dev/nvidia0", "/dev/../etc/x", "/dev/", "/dev", "/dev//x"]
    for path in bad:
        var spec = _spec()
        spec.devices.append(DeviceNode(path.copy(), 195, 0, 0, 0, 0o666))
        var text = _message(spec, _placement())
        assert_true(text.startswith('device path "' + path + '" '), path + ": " + text)


# Catches: a capability given to a job because it is given GPUs.
def test_a_container_given_devices_still_holds_no_capability() raises:
    var spec = _spec()
    spec.devices = _gpus()
    var cfg = _config(spec)
    _no_capability(cfg)
    assert_true(cfg.process.no_new_privileges)


# Catches: a root that is writable when it is the shared image tree, or read-only when the caller mounted it.
def test_a_mounted_root_is_the_containers_writable_root() raises:
    var spec = _spec()
    spec.mounted_root = Optional[String](String("/run/js-agent/mounts/lease-1-2/rootfs"))
    var cfg = _config(spec)
    assert_equal(cfg.root.path, "/run/js-agent/mounts/lease-1-2/rootfs")
    assert_false(cfg.root.readonly)
    var plain = _config(_spec())
    assert_equal(plain.root.path, "/scratch/oci-images/aaaa/rootfs")
    assert_true(plain.root.readonly)


# Catches: a host mount that is `noexec` when it did not ask, or not when it did.
def test_a_host_mount_is_noexec_only_when_it_asks() raises:
    var spec = _spec()
    spec.mounts = List[HostMount]()
    spec.mounts.append(HostMount(String("/data/in"), String("/m/in"), True, True, True))
    spec.mounts.append(HostMount(String("/data/out"), String("/m/out"), False, True, True))
    spec.mounts.append(HostMount(String("/data/tools"), String("/m/tools"), True, True, False))
    var cfg = _config(spec)
    _same(_mount_at(cfg, "/data/in").options, ["rbind", "ro", "nosuid", "nodev", "noexec"], "in")
    _same(_mount_at(cfg, "/data/out").options, ["rbind", "rw", "nosuid", "nodev", "noexec"], "out")
    _same(_mount_at(cfg, "/data/tools").options, ["rbind", "ro", "nosuid", "nodev"], "tools")
    assert_equal(_mount_at(cfg, "/data/in").kind, "bind")


# Catches: an overlay mounted over the copy-on-write mount the caller made at the exec root, or the caller's mount bound twice or
# after the mounts below it.
def test_a_host_mount_at_the_exec_root_takes_the_overlays_place() raises:
    var spec = _spec()
    spec.mounts = List[HostMount]()
    spec.mounts.append(HostMount(String("/scratch"), String("/scratch/lease-1-2/job"), False, True, False))
    spec.mounts.append(HostMount(String("/job/root/sdk"), String("/m/l/src/1"), True, True, False))
    spec.mounts.append(HostMount(String("/job/root"), String("/m/l/cow/0"), False, True, True))
    var cfg = _config(spec)
    var root = _mount_at(cfg, "/job/root")
    assert_equal(root.kind, "bind")
    assert_equal(root.source, "/m/l/cow/0")
    _same(root.options, ["rbind", "rw", "nosuid", "nodev", "noexec"], "root")
    for m in cfg.mounts:
        assert_true(m.kind != "overlay", "no overlay")
    var at_root = _index_of(cfg, "/job/root")
    var run = _index_of(cfg, "/run")
    var scratch = _index_of(cfg, "/scratch")
    var sdk = _index_of(cfg, "/job/root/sdk")
    assert_true(at_root < run and run < scratch and scratch < sdk, "the exec root, /run, then the other mounts in order")
    var plain = _config(_spec())
    assert_equal(_mount_at(plain, "/job/root").kind, "overlay")


# Catches: an overlay over a root the caller mounted (which hides its files), a shared tree lost with it, and the overlay lost
# from a plain job.
def test_a_mounted_root_has_no_exec_root_overlay_and_keeps_its_shared_mounts() raises:
    var spec = _spec()
    spec.mounted_root = Optional[String](String("/run/js-agent/mounts/lease-1-2/rootfs"))
    spec.shared.append(SharedMount(String("lib"), String("/scratch/trees/bb")))
    var cfg = _config(spec)
    assert_equal(_count_at(cfg, "/job/root"), 0)
    for m in cfg.mounts:
        assert_true(m.kind != "overlay")
    var lib = _mount_at(cfg, "/job/root/lib")
    assert_equal(lib.kind, "bind")
    assert_equal(lib.source, "/scratch/trees/bb")
    assert_equal(cfg.process.cwd, "/job/root/pkg")
    var plain = _spec()
    plain.shared.append(SharedMount(String("lib"), String("/scratch/trees/bb")))
    var overlay = _mount_at(_config(plain), "/job/root")
    assert_equal(overlay.kind, "overlay")
    assert_equal(overlay.source, "overlay")
    _same(
        overlay.options,
        [
            "lowerdir=/scratch/lease-1-2/root,upperdir=/scratch/lease-1-2/upper,workdir=/scratch/lease-1-2/work,"
            "userxattr,metacopy=off,redirect_dir=nofollow,index=off,xino=off",
            "nosuid",
            "nodev",
        ],
        "overlay",
    )


def main() raises:
    test_the_bytes_are_the_same_every_time()
    test_the_action_runs_as_the_child_of_a_reaping_init()
    test_configured_names_are_the_only_names_in_the_config()
    test_exec_root_and_init_path_must_be_normalized_absolute_paths()
    test_the_working_directory_is_the_exec_root_or_below_it()
    test_the_action_runs_as_an_unprivileged_id_its_namespace_maps()
    test_the_name_files_are_read_only_binds_of_the_leases_own()
    test_shared_mounts_are_read_only_inside_the_overlay()
    test_the_environment_is_the_commands_then_the_two_defaults()
    test_the_cgroup_is_a_child_of_the_lease_with_no_memory_or_cpu_limit()
    test_neither_the_lease_nor_the_containers_cgroup_has_a_memory_swap_or_cpu_max()
    test_an_operators_ceiling_is_repeated_on_the_containers_cgroup()
    test_every_capability_set_is_empty()
    test_no_new_privileges_is_set()
    test_tmp_and_var_tmp_are_noexec_binds_of_the_callers_directories_not_tmpfs()
    test_without_a_callers_directory_tmp_and_var_tmp_get_no_mount()
    test_run_is_a_noexec_tmpfs_with_a_size()
    test_core_dumps_are_off_and_the_other_limits_stay()
    test_every_bind_is_nosuid_and_nodev()
    test_host_mounts_are_binds_at_their_targets_with_their_access()
    test_host_mount_targets_must_be_normalized_absolute_paths()
    test_a_mount_that_is_not_recursive_is_a_plain_bind()
    test_a_container_given_devices_gets_their_nodes_and_rules_that_allow_only_them()
    test_a_device_node_is_given_at_most_read_and_write()
    test_a_container_given_no_device_has_no_device_section()
    test_a_device_path_outside_dev_is_refused()
    test_a_container_given_devices_still_holds_no_capability()
    test_a_mounted_root_is_the_containers_writable_root()
    test_a_host_mount_is_noexec_only_when_it_asks()
    test_a_host_mount_at_the_exec_root_takes_the_overlays_place()
    test_a_mounted_root_has_no_exec_root_overlay_and_keeps_its_shared_mounts()
    print("test_spec: PASS")
