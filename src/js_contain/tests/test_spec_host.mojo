# The configuration of a host job's container, of a job given the FUSE device, the limits a job starts with, the init's
# arguments and the file of a bundle, ported from crates/js-contain/src/oci/host_spec_tests.rs (every test but the golden one, which is
# test_spec_goldens.mojo's, and `crun_runs_as_the_job_user_unless_the_lease_is_the_daemons`, which is of the lease),
# crates/js-contain/src/oci/fuse_spec_tests.rs (every test but the golden and the filter ones, which are test_spec_goldens.mojo's and
# test_hardening.mojo's), crates/js-contain/src/oci/rlimit_tests.rs (the spec half: `limits_for` and `action_config`, without an `Oci`)
# and crates/js-contain/src/oci/loopback_tests.rs (the init's arguments for a route wait and listen ports).
#
# Differences from the Rust tests:
#   - The Rust tests read the config as JSON values (`serde_json`); these read komira's typed `Spec`.
#   - Rust tests that start a backend (`Oci::create`, `Oci::on_with`, `create_loopback`) are tested at the spec they write; the
#     bundle, the name files and the daemon are js_agent_crun's.
#   - `write_config` is new in this port (the write of `Oci::write_config`): the tests give it a scratch directory, and the text of its
#     `IO` error is `<path>: <errno name>` (komira's libc names the errno; it does not print the OS's message).
#
# Catches: each is named above its test.

from std.os import mkdir, remove, rmdir
from std.os.path import exists, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from oci_runtime import (
    Capability,
    DeviceKind,
    Mount,
    Resources,
    Spec,
    config_json,
)

from js_contain import (
    ContainerLimits,
    ContainerSpec,
    DaemonIds,
    DeviceNode,
    EnvVar,
    HostMount,
    Isolation,
    NOFILE_HIGH,
    NPROC_HIGH,
    Placement,
    SharedMount,
    SpecError,
    SpecErrorKind,
    action_config,
    config_text,
    host_capabilities,
    host_config,
    init_argv,
    limits_for,
    write_config,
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


def _same(got: List[String], want: List[String], what: String) raises:
    assert_equal(len(got), len(want), what)
    for i in range(len(want)):
        assert_equal(got[i], want[i], what)


def _same_mount(a: Mount, b: Mount, what: String) raises:
    assert_equal(a.destination, b.destination, what)
    assert_equal(a.kind, b.kind, what)
    assert_equal(a.source, b.source, what)
    _same(a.options, b.options, what)


def _no_capability(cfg: Spec) raises:
    assert_equal(len(cfg.process.capabilities.bounding), 0)
    assert_equal(len(cfg.process.capabilities.effective), 0)
    assert_equal(len(cfg.process.capabilities.inheritable), 0)
    assert_equal(len(cfg.process.capabilities.permitted), 0)
    assert_equal(len(cfg.process.capabilities.ambient), 0)


def _only_admin(cfg: Spec) raises:
    var sets = [
        cfg.process.capabilities.bounding.copy(),
        cfg.process.capabilities.effective.copy(),
        cfg.process.capabilities.inheritable.copy(),
        cfg.process.capabilities.permitted.copy(),
        cfg.process.capabilities.ambient.copy(),
    ]
    for held in sets:
        assert_equal(len(held), 1)
        assert_true(held[0] == Capability.SYS_ADMIN)


def _scratch() raises -> String:
    return realpath(mkdtemp())


# Catches: a host job that has a namespace of its own, an id mapping, a non-root user, or the contained job's root.
def test_a_host_container_has_no_namespace_and_no_id_mapping() raises:
    var cfg = host_config(_host(), _placement())
    assert_equal(len(cfg.linux.namespaces), 0)
    assert_false(Bool(cfg.linux.uid_mappings))
    assert_false(Bool(cfg.linux.gid_mappings))
    assert_equal(cfg.root.path, "/")
    assert_false(cfg.root.readonly)
    assert_equal(cfg.process.user.uid, UInt32(0))
    assert_equal(cfg.process.user.gid, UInt32(0))
    assert_true(config_text(_host(), _placement()).find('"namespaces": []').__bool__())


# Catches: a host job that mounts, masks, remounts read-only or renames anything of the host it shares, or holds a filter.
def test_a_host_container_mounts_masks_and_renames_nothing() raises:
    var cfg = host_config(_host(), _placement())
    assert_equal(len(cfg.mounts), 0)
    assert_equal(len(cfg.linux.masked_paths), 0)
    assert_equal(len(cfg.linux.readonly_paths), 0)
    assert_false(Bool(cfg.hostname))
    assert_false(Bool(cfg.annotations))
    assert_false(Bool(cfg.linux.seccomp))
    assert_false(Bool(cfg.linux.devices))
    assert_false(Bool(cfg.linux.resources.value().devices))


# Catches: a host job that lacks a capability of the 41, holds one twice or in an unpinned list, or has the contained job's
# `noNewPrivileges`.
def test_a_host_job_holds_every_capability() raises:
    var names: List[String] = [
        "CAP_AUDIT_CONTROL", "CAP_AUDIT_READ", "CAP_AUDIT_WRITE", "CAP_BLOCK_SUSPEND", "CAP_BPF",
        "CAP_CHECKPOINT_RESTORE", "CAP_CHOWN", "CAP_DAC_OVERRIDE", "CAP_DAC_READ_SEARCH", "CAP_FOWNER",
        "CAP_FSETID", "CAP_IPC_LOCK", "CAP_IPC_OWNER", "CAP_KILL", "CAP_LEASE", "CAP_LINUX_IMMUTABLE",
        "CAP_MAC_ADMIN", "CAP_MAC_OVERRIDE", "CAP_MKNOD", "CAP_NET_ADMIN", "CAP_NET_BIND_SERVICE",
        "CAP_NET_BROADCAST", "CAP_NET_RAW", "CAP_PERFMON", "CAP_SETFCAP", "CAP_SETGID", "CAP_SETPCAP",
        "CAP_SETUID", "CAP_SYSLOG", "CAP_SYS_ADMIN", "CAP_SYS_BOOT", "CAP_SYS_CHROOT", "CAP_SYS_MODULE",
        "CAP_SYS_NICE", "CAP_SYS_PACCT", "CAP_SYS_PTRACE", "CAP_SYS_RAWIO", "CAP_SYS_RESOURCE", "CAP_SYS_TIME",
        "CAP_SYS_TTY_CONFIG", "CAP_WAKE_ALARM",
    ]
    assert_equal(len(names), 41)
    var held = host_capabilities()
    assert_equal(len(held), 41)
    for i in range(41):
        assert_equal(held[i].name(), names[i])
    var cfg = host_config(_host(), _placement())
    var sets = [
        cfg.process.capabilities.bounding.copy(),
        cfg.process.capabilities.effective.copy(),
        cfg.process.capabilities.inheritable.copy(),
        cfg.process.capabilities.permitted.copy(),
        cfg.process.capabilities.ambient.copy(),
    ]
    for held_set in sets:
        assert_equal(len(held_set), 41)
        for i in range(41):
            assert_equal(held_set[i].name(), names[i])
    assert_false(cfg.process.no_new_privileges)


# Catches: a host job outside its lease's cgroup, with other limits than the contained job's, or a cpu ceiling written for the
# contained job only.
def test_a_host_container_is_in_its_leases_cgroup_with_the_contained_limits() raises:
    var host = host_config(_host(), _placement())
    var contained = _config(_spec())
    assert_equal(host.linux.cgroups_path, "/js.slice/actions/lease-1-2/ctr")
    assert_equal(host.linux.cgroups_path, contained.linux.cgroups_path)
    assert_equal(host.linux.resources.value().pids_limit.value(), Int64(101))
    assert_equal(len(host.linux.resources.value().unified.value()), 1)
    assert_equal(host.linux.resources.value().unified.value().get("memory.oom.group").value(), "1")
    assert_equal(len(host.process.rlimits), len(contained.process.rlimits))
    for i in range(len(host.process.rlimits)):
        assert_true(host.process.rlimits[i].kind == contained.process.rlimits[i].kind)
        assert_equal(host.process.rlimits[i].hard, contained.process.rlimits[i].hard)
        assert_equal(host.process.rlimits[i].soft, contained.process.rlimits[i].soft)
    assert_equal(host.process.oom_score_adj.value(), Int32(0))


# Catches: a host container whose cgroup files are not those of a contained one for the same ceiling.
def test_a_host_container_gets_the_cgroup_files_of_a_contained_one() raises:
    var host = _host()
    host.limits.cpu_ceiling_millis = Optional[UInt64](UInt64(3000))
    var contained = _spec()
    contained.limits.cpu_ceiling_millis = Optional[UInt64](UInt64(3000))
    var a = host_config(host, _placement()).linux.resources.value().unified.value().copy()
    var b = _config(contained).linux.resources.value().unified.value().copy()
    assert_equal(len(a), 2)
    assert_equal(len(b), 2)
    assert_equal(a.get("cpu.max").value(), "300000 100000")
    assert_equal(a.get("memory.oom.group").value(), "1")
    assert_equal(b.get("cpu.max").value(), a.get("cpu.max").value())
    assert_equal(b.get("memory.oom.group").value(), a.get("memory.oom.group").value())


# Catches: a host job that starts elsewhere than the exec root or runs the job itself with no init, and a wait for a route or
# listeners that a host container has no use for.
def test_a_host_job_runs_under_the_init_at_its_host_path_in_its_exec_root() raises:
    var spec = _host()
    spec.working_directory = String("pkg")
    spec.listen_ports.append(5432)
    var placement = _placement()
    placement.route_wait_secs = 7
    var cfg = host_config(spec, placement)
    assert_equal(cfg.process.cwd, "/scratch/runs/r1")
    _same(
        cfg.process.args,
        ["/scratch/oci-bin/js-init", "--end-descendants", "--", "tool", "--flag", "a b"],
        "args",
    )
    assert_equal(cfg.process.args[0], placement.init)
    var through = action_config(spec, placement)
    assert_equal(through.process.args[1], "--end-descendants", "the action config hands a host job to host_config")


# Catches: a host job's environment that holds `HOSTNAME`, or a `HOME` that replaces the command's own.
def test_a_host_jobs_environment_is_the_commands_and_a_home() raises:
    _same(host_config(_host(), _placement()).process.env, ["PATH=/bin", "HOME=/root"], "default")
    var spec = _host()
    spec.env.append(EnvVar(String("HOME"), String("/home/build")))
    _same(host_config(spec, _placement()).process.env, ["PATH=/bin", "HOME=/home/build"], "own home")


# Catches: a host container that is given a mount, a shared tree or a device, or refused with another text, and the FUSE refusal
# coming after the mount one.
def test_a_host_container_with_a_mount_a_tree_or_a_device_is_refused() raises:
    var with_mount = _host()
    with_mount.mounts.append(HostMount(String("/workspace"), String("/srv/w"), True, True, False))
    var with_tree = _host()
    with_tree.shared.append(SharedMount(String("lib"), String("/scratch/trees/bb")))
    var with_device = _host()
    with_device.devices.append(DeviceNode(String("/dev/nvidia0"), 195, 0, 0, 0, 0o666))
    for spec in [with_mount^, with_tree^, with_device^]:
        var refused = _refusal(spec, _placement())
        assert_true(refused.value().kind == SpecErrorKind.HOST_MOUNTS)
        assert_equal(String(refused.value()), "a host container is given no mount, shared tree or device")
    var both = _host()
    both.fuse = True
    both.mounts.append(HostMount(String("/workspace"), String("/srv/w"), True, True, False))
    assert_true(_refusal(both, _placement()).value().kind == SpecErrorKind.HOST_FUSE, "fuse is refused first")


# Catches: a host job given the FUSE device, in either mode, or refused with another text.
def test_a_host_container_given_fuse_is_refused() raises:
    var fuse = _host()
    fuse.fuse = True
    var device = _host()
    device.fuse_device = True
    for spec in [fuse^, device^]:
        var refused = _refusal(spec, _placement())
        assert_true(refused.value().kind == SpecErrorKind.HOST_FUSE)
        assert_equal(
            String(refused.value()),
            "a host container is not given the FUSE device: it sees the host's own",
        )


# Catches: a host job's exec root or init path that is not a normalized absolute path accepted, and the init's path read from the
# place a contained job's is (`init_dest`).
def test_a_host_containers_exec_root_and_init_must_be_normalized() raises:
    var bad: List[String] = ["", "/", "runs/r1", "/a/../b", "/a/"]
    for root in bad:
        var spec = _host()
        spec.exec_root = root.copy()
        assert_true(_message(spec, _placement()).startswith("exec_root "), root)
    var placement = _placement()
    placement.init = String("oci-bin/js-init")
    assert_true(_message(_host(), placement).startswith("init path "))
    var elsewhere = _placement()
    elsewhere.init_dest = String("relative")
    _ = host_config(_host(), elsewhere)


# Catches: a fuse job whose five sets are not `CAP_SYS_ADMIN` alone, or that loses the contained job's no-new-privileges.
def test_a_fuse_job_holds_cap_sys_admin_alone_in_all_five_sets() raises:
    var spec = _spec()
    spec.fuse = True
    var cfg = _config(spec)
    _only_admin(cfg)
    assert_true(cfg.process.no_new_privileges)


def _assert_fuse_node(cfg: Spec) raises:
    var nodes = cfg.linux.devices.value().copy()
    assert_equal(len(nodes), 1)
    assert_equal(nodes[0].path, "/dev/fuse")
    assert_true(nodes[0].kind == DeviceKind.CHAR)
    assert_equal(nodes[0].major, Int64(10))
    assert_equal(nodes[0].minor, Int64(229))
    assert_equal(nodes[0].file_mode.value(), UInt32(0o666))
    assert_equal(nodes[0].uid.value(), UInt32(0))
    assert_equal(nodes[0].gid.value(), UInt32(0))
    var rules = cfg.linux.resources.value().devices.value().copy()
    assert_equal(len(rules), 2)
    assert_false(rules[0].allow)
    assert_equal(rules[0].access, "rwm")
    assert_true(rules[1].allow)
    assert_true(rules[1].kind.value() == DeviceKind.CHAR)
    assert_equal(rules[1].major.value(), Int64(10))
    assert_equal(rules[1].minor.value(), Int64(229))
    assert_equal(rules[1].access, "rw")


# Catches: `/dev/fuse` missing, made with the wrong numbers or mode, or allowed more than read and write.
def test_a_fuse_job_is_given_dev_fuse_and_a_rule_that_allows_only_it() raises:
    var spec = _spec()
    spec.fuse = True
    _assert_fuse_node(_config(spec))


# Catches: the booked GPUs lost when fuse is given, or `/dev/fuse` before them.
def test_a_fuse_job_with_gpus_is_given_them_and_dev_fuse() raises:
    var spec = _spec()
    spec.fuse = True
    spec.devices.append(DeviceNode(String("/dev/nvidia0"), 195, 0, 0, 44, 0o660))
    var cfg = _config(spec)
    var nodes = cfg.linux.devices.value().copy()
    assert_equal(len(nodes), 2)
    assert_equal(nodes[0].path, "/dev/nvidia0")
    assert_equal(nodes[1].path, "/dev/fuse")
    assert_equal(len(cfg.linux.resources.value().devices.value()), 3)


def _assert_same_but_devices(a: Spec, b: Spec) raises:
    """`a` and `b` agree on everything the FUSE device does not change."""
    assert_equal(len(a.linux.namespaces), len(b.linux.namespaces))
    for i in range(len(a.linux.namespaces)):
        assert_true(a.linux.namespaces[i] == b.linux.namespaces[i])
    assert_equal(a.linux.uid_mappings.value()[0].host_id, b.linux.uid_mappings.value()[0].host_id)
    assert_equal(a.linux.gid_mappings.value()[0].host_id, b.linux.gid_mappings.value()[0].host_id)
    _same(a.linux.masked_paths, b.linux.masked_paths, "masked")
    _same(a.linux.readonly_paths, b.linux.readonly_paths, "readonly")
    assert_equal(a.linux.cgroups_path, b.linux.cgroups_path)
    assert_equal(len(a.mounts), len(b.mounts))
    for i in range(len(a.mounts)):
        _same_mount(a.mounts[i], b.mounts[i], a.mounts[i].destination)
    assert_equal(a.hostname.value(), b.hostname.value())
    assert_equal(a.root.path, b.root.path)
    assert_equal(a.root.readonly, b.root.readonly)
    assert_equal(a.process.user.uid, b.process.user.uid)
    assert_equal(len(a.process.rlimits), len(b.process.rlimits))
    for i in range(len(a.process.rlimits)):
        assert_equal(a.process.rlimits[i].hard, b.process.rlimits[i].hard)
    _same(a.process.args, b.process.args, "args")
    assert_equal(a.linux.resources.value().pids_limit.value(), b.linux.resources.value().pids_limit.value())


# Catches: a fuse job that differs from a plain one in its namespaces, maps, paths, mounts, user, limits or arguments.
def test_a_fuse_job_keeps_the_namespaces_paths_and_mounts_of_a_contained_job() raises:
    var spec = _spec()
    spec.fuse = True
    _assert_same_but_devices(_config(spec), _config(_spec()))


# Catches: a fuse job that is not refused on a node the profile has no filter for.
def test_a_fuse_job_on_an_unknown_architecture_is_refused() raises:
    var spec = _spec()
    spec.fuse = True
    var placement = _placement()
    placement.arch = String("riscv64")
    var refused = _refusal(spec, placement)
    assert_true(refused.value().kind == SpecErrorKind.SECCOMP)
    assert_equal(String(refused.value()), 'the seccomp profile has no filter for architecture "riscv64"')
    var plain = _refusal(_spec(), placement)
    assert_equal(String(plain.value()), 'the seccomp profile has no filter for architecture "riscv64"')


# Catches: a job given the device alone that also holds a capability.
def test_a_device_only_job_holds_no_capability_in_any_set() raises:
    var spec = _spec()
    spec.fuse_device = True
    var cfg = _config(spec)
    _no_capability(cfg)
    assert_true(cfg.process.no_new_privileges)


# Catches: a device-only job that is given no node, or one with a rule that allows more than it.
def test_a_device_only_job_is_given_dev_fuse_and_a_rule_that_allows_only_it() raises:
    var spec = _spec()
    spec.fuse_device = True
    _assert_fuse_node(_config(spec))


# Catches: a device-only job given the fuse filter (`io_uring`, `bpf`) in place of a plain job's.
def test_a_device_only_job_has_the_seccomp_filter_of_a_plain_job() raises:
    var device = _spec()
    device.fuse_device = True
    var a = _config(device)
    var b = _config(_spec())
    assert_equal(len(a.linux.seccomp.value().syscalls), 26)
    assert_equal(len(b.linux.seccomp.value().syscalls), 26)
    var placement = _placement()
    placement.arch = String("arm64")
    var c = action_config(device, placement)
    var d = action_config(_spec(), placement)
    assert_equal(len(c.linux.seccomp.value().syscalls), len(d.linux.seccomp.value().syscalls))
    for config in [c.copy(), a.copy()]:
        for call in config.linux.seccomp.value().syscalls:
            for name in call.names:
                assert_false(name.startswith("io_uring"), name)
                assert_true(name != "bpf" or call.errno_ret.value() == UInt32(1), "bpf is never allowed")


# Catches: a device-only job that differs from a plain one by more than the device node and its rule.
def test_a_device_only_job_differs_from_a_plain_job_only_by_the_device() raises:
    var spec = _spec()
    spec.fuse_device = True
    var cfg = _config(spec)
    cfg.linux.devices = None
    var resources = cfg.linux.resources.take()
    resources.devices = None
    cfg.linux.resources = Optional[Resources](resources^)
    assert_equal(config_json(cfg), config_text(_spec(), _placement()))


# Catches: a job given both modes that is not the capability mode with one node.
def test_a_job_given_both_modes_is_the_capability_mode_with_one_node() raises:
    var both = _spec()
    both.fuse = True
    both.fuse_device = True
    var fuse = _spec()
    fuse.fuse = True
    assert_equal(config_text(both, _placement()), config_text(fuse, _placement()))
    assert_equal(len(_config(both).linux.devices.value()), 1)


# Catches: a job that is not given a node it asked for, and one that is given `/dev/fuse` without asking.
def test_a_job_not_given_fuse_has_no_io_uring_and_no_dev_fuse() raises:
    var cfg = _config(_spec())
    assert_false(Bool(cfg.linux.devices))
    for call in cfg.linux.seccomp.value().syscalls:
        for name in call.names:
            assert_false(name.startswith("io_uring"), name)


# Catches: a process limit or open-file limit that is not the agent's hard limit cut (or the kernel's largest when it has none),
# a lower limit the caller set that is raised, and a limit that does not reach the bundle.
def test_a_job_starts_with_the_agents_hard_limits() raises:
    var spec = _spec()
    spec.limits = ContainerLimits()
    spec.limits = limits_for(spec.limits, Optional[UInt64](UInt64(1_029_574)), Optional[UInt64](UInt64(1_048_576)))
    var cfg = _config(spec)
    var nofile = cfg.process.rlimits[0].copy()
    var nproc = cfg.process.rlimits[1].copy()
    assert_equal(nofile.hard, UInt64(1_048_576))
    assert_equal(nofile.soft, UInt64(1_048_576))
    assert_equal(nproc.hard, UInt64(1_029_574))
    assert_equal(nproc.soft, UInt64(1_029_574))
    spec.limits = limits_for(ContainerLimits(), None, Optional[UInt64](UInt64(524_288)))
    var lower = _config(spec)
    assert_equal(lower.process.rlimits[0].hard, UInt64(524_288), "the agent's hard limit, not its soft one")
    spec.limits = limits_for(ContainerLimits(), None, None)
    var none = _config(spec)
    assert_equal(none.process.rlimits[0].hard, NOFILE_HIGH)
    assert_equal(none.process.rlimits[0].soft, NOFILE_HIGH)
    assert_equal(none.process.rlimits[1].hard, NPROC_HIGH)
    spec.limits = limits_for(ContainerLimits(nofile=4096), None, Optional[UInt64](UInt64(1_048_576)))
    assert_equal(_config(spec).process.rlimits[0].hard, UInt64(4096), "a lower limit the caller sets is kept")


# Catches: a route wait or listen wait that is written when it is not asked for, in the wrong order, with the wrong number of
# seconds, or with the ports not in the spec's order.
def test_the_init_waits_for_the_route_then_the_listeners() raises:
    var argv: List[String] = ["tool", "--flag", "a b"]
    var ports: List[UInt16] = [UInt16(5432), UInt16(8080)]
    _same(
        init_argv("/dev/js-init", 7, ports, argv),
        ["/dev/js-init", "--wait-route", "7", "--wait-listen", "30", "5432,8080", "--", "tool", "--flag", "a b"],
        "both",
    )
    _same(
        init_argv("/dev/js-init", 7, List[UInt16](), argv),
        ["/dev/js-init", "--wait-route", "7", "--", "tool", "--flag", "a b"],
        "route only",
    )
    _same(
        init_argv("/dev/js-init", 0, ports, argv),
        ["/dev/js-init", "--wait-listen", "30", "5432,8080", "--", "tool", "--flag", "a b"],
        "listeners only",
    )
    _same(init_argv("/dev/js-init", 0, List[UInt16](), argv), ["/dev/js-init", "--", "tool", "--flag", "a b"], "neither")
    var spec = _spec()
    spec.listen_ports = ports.copy()
    var placement = _placement()
    placement.route_wait_secs = 7
    _same(
        action_config(spec, placement).process.args,
        ["/dev/js-init", "--wait-route", "7", "--wait-listen", "30", "5432,8080", "--", "tool", "--flag", "a b"],
        "in the config",
    )
    spec.listen_ports = List[UInt16]()
    _same(
        _config(spec).process.args,
        ["/dev/js-init", "--", "tool", "--flag", "a b"],
        "a loopback container has no route wait",
    )


# Catches: a config written to another file than `<bundle>/config.json`, a bundle directory that is not made, a file that is not
# the bytes of the config, and an existing file that is kept.
def test_the_config_is_written_into_the_bundle() raises:
    var dir = _scratch()
    var bundle = dir + "/lease/bundle"
    var cfg = _config(_spec())
    write_config(bundle, cfg)
    with open(bundle + "/config.json", "r") as f:
        assert_equal(f.read(), config_json(cfg))
    var other = _spec()
    other.name = String("lease-1-3")
    other.limits.pids = 7
    var changed = _config(other)
    write_config(bundle, changed)
    with open(bundle + "/config.json", "r") as f:
        var text = f.read()
        assert_equal(text, config_json(changed))
        assert_true(text != config_json(cfg), "the file is replaced")
    remove(bundle + "/config.json")
    rmdir(bundle)
    rmdir(dir + "/lease")
    rmdir(dir)
    assert_false(exists(dir))


# Catches: a bundle that cannot be made, or a file that cannot be written, reported as success, or with no path in the text.
def test_a_config_that_cannot_be_written_names_the_path() raises:
    var dir = _scratch()
    with open(dir + "/file", "w") as f:
        f.write("x")
    var cfg = _config(_spec())
    var under_file = dir + "/file/bundle"
    var first = String()
    var first_kind = SpecErrorKind.PATH
    try:
        write_config(under_file, cfg)
    except e:
        first = String(e)
        first_kind = e.kind
    assert_true(first_kind == SpecErrorKind.IO)
    assert_true(first.startswith(under_file + ": "), first)
    mkdir(dir + "/bundle")
    mkdir(dir + "/bundle/config.json")
    var second = String()
    var second_kind = SpecErrorKind.PATH
    try:
        write_config(dir + "/bundle", cfg)
    except e:
        second = String(e)
        second_kind = e.kind
    assert_true(second_kind == SpecErrorKind.IO)
    assert_true(second.startswith(dir + "/bundle/config.json: "), second)
    rmdir(dir + "/bundle/config.json")
    rmdir(dir + "/bundle")
    remove(dir + "/file")
    rmdir(dir)


def main() raises:
    test_a_host_container_has_no_namespace_and_no_id_mapping()
    test_a_host_container_mounts_masks_and_renames_nothing()
    test_a_host_job_holds_every_capability()
    test_a_host_container_is_in_its_leases_cgroup_with_the_contained_limits()
    test_a_host_container_gets_the_cgroup_files_of_a_contained_one()
    test_a_host_job_runs_under_the_init_at_its_host_path_in_its_exec_root()
    test_a_host_jobs_environment_is_the_commands_and_a_home()
    test_a_host_container_with_a_mount_a_tree_or_a_device_is_refused()
    test_a_host_container_given_fuse_is_refused()
    test_a_host_containers_exec_root_and_init_must_be_normalized()
    test_a_fuse_job_holds_cap_sys_admin_alone_in_all_five_sets()
    test_a_fuse_job_is_given_dev_fuse_and_a_rule_that_allows_only_it()
    test_a_fuse_job_with_gpus_is_given_them_and_dev_fuse()
    test_a_fuse_job_keeps_the_namespaces_paths_and_mounts_of_a_contained_job()
    test_a_fuse_job_on_an_unknown_architecture_is_refused()
    test_a_device_only_job_holds_no_capability_in_any_set()
    test_a_device_only_job_is_given_dev_fuse_and_a_rule_that_allows_only_it()
    test_a_device_only_job_has_the_seccomp_filter_of_a_plain_job()
    test_a_device_only_job_differs_from_a_plain_job_only_by_the_device()
    test_a_job_given_both_modes_is_the_capability_mode_with_one_node()
    test_a_job_not_given_fuse_has_no_io_uring_and_no_dev_fuse()
    test_a_job_starts_with_the_agents_hard_limits()
    test_the_init_waits_for_the_route_then_the_listeners()
    test_the_config_is_written_into_the_bundle()
    test_a_config_that_cannot_be_written_names_the_path()
    print("test_spec_host: PASS")
