# The types of a job's container and the limits it is given, ported from the tests of
# crates/js-contain/src/container.rs (`the_container_owner_is_the_action_id_in_the_setup_namespace`), the limit tests of
# crates/js-contain/src/oci/parity_tests.rs (`the_default_process_limit_is_high_so_pids_max_is_the_bound`,
# `the_process_limit_never_exceeds_what_the_daemon_may_give`, `the_default_open_file_limit_is_the_kernels_largest_nr_open`,
# `the_open_file_limit_is_the_daemons_hard_limit`, `the_ceilings_are_the_daemons_hard_limits`) and
# `the_container_maps_the_subordinate_range_only` of crates/js-contain/src/oci/spec.rs. The `cpu.max` text is
# test_cpu_ceiling.mojo's.
#
# Differences from the Rust tests:
#   - `the_ceilings_are_the_daemons_hard_limits` read this process's `/proc/self/limits` against `getrlimit`; komira's libc has no
#     `getrlimit` and this package makes no FFI, so `own_hard_limit` takes the value the caller read (`None` for unlimited), and
#     the test gives it the numbers and the `None` a reader would.
#   - The Rust value types derive `Debug`; the Mojo ones write themselves, so the test pins what they write.
#
# Catches: each is named above its test.

from std.testing import assert_equal, assert_false, assert_true

from js_contain import (
    ACTION_ID,
    ACTION_SIZE,
    CONTAINER_OWNER,
    DAEMON_OWNER,
    NOFILE_HIGH,
    NPROC_HIGH,
    U64_MAX,
    ContainerLimits,
    DaemonIds,
    DeviceNode,
    Dirs,
    Ended,
    EnvVar,
    HostMount,
    Isolation,
    SharedMount,
    limits_for,
    own_hard_limit,
)


# Catches: a container owner that is not the action id in the setup namespace, so the job could write nothing under the exec root.
def test_the_container_owner_is_the_action_id_in_the_setup_namespace() raises:
    var setup = ACTION_ID + 1
    assert_equal(String(CONTAINER_OWNER), String(setup) + ":" + String(setup))
    assert_equal(String(DAEMON_OWNER), "0:0")
    assert_equal(ACTION_ID, UInt32(1000))


# Catches: a default limit that is not the documented one, or a default CPU ceiling.
def test_the_default_limits_are_the_documented_ones() raises:
    var limits = ContainerLimits()
    assert_equal(limits.pids, UInt64(8192))
    assert_equal(limits.shm_mib, UInt64(64))
    assert_equal(limits.nofile, NOFILE_HIGH)
    assert_equal(limits.nproc, NPROC_HIGH)
    assert_equal(limits.run_mib, UInt64(64))
    assert_false(Bool(limits.cpu_ceiling_millis), "no ceiling by default")
    assert_equal(NPROC_HIGH, UInt64(4_194_304))
    assert_equal(limits.nproc, UInt64(4_194_304), "the default process limit is high so pids.max is the bound")


# Catches: an open-file default the kernel refuses (above `fs.nr_open`'s largest value).
def test_the_default_open_file_limit_is_the_kernels_largest_nr_open() raises:
    assert_equal(NOFILE_HIGH, UInt64(2_147_483_584))
    assert_equal(NOFILE_HIGH, UInt64(0x7FFF_FFFF) & ~UInt64(63), "i32::MAX rounded down to a multiple of 64")
    assert_equal(ContainerLimits().nofile, NOFILE_HIGH)


# Catches: a ceiling that raises the process limit instead of cutting it, or changes a limit it does not name.
def test_the_process_limit_never_exceeds_what_the_daemon_may_give() raises:
    var cut = ContainerLimits().within_nproc(1000)
    assert_equal(cut.nproc, UInt64(1000))
    assert_equal(cut.pids, UInt64(8192))
    assert_equal(cut.nofile, NOFILE_HIGH)
    assert_equal(cut.run_mib, UInt64(64))
    assert_equal(ContainerLimits().within_nproc(U64_MAX).nproc, NPROC_HIGH, "a ceiling above the default changes nothing")
    var low = ContainerLimits(nproc=10)
    assert_equal(low.within_nproc(1000).nproc, UInt64(10), "a lower limit the caller set is kept")


# Catches: a ceiling that raises the open-file limit, drops a lower limit the caller set, or changes a limit it does not name.
def test_the_open_file_limit_is_the_daemons_hard_limit() raises:
    assert_equal(ContainerLimits().within_nofile(1048576).nofile, UInt64(1048576))
    assert_equal(ContainerLimits().within_nofile(524288).nofile, UInt64(524288))
    assert_equal(ContainerLimits().within_nofile(NOFILE_HIGH).nofile, NOFILE_HIGH)
    assert_equal(ContainerLimits().within_nofile(U64_MAX).nofile, NOFILE_HIGH)
    var kept = ContainerLimits(nofile=4096)
    assert_equal(kept.within_nofile(1048576).nofile, UInt64(4096))
    assert_equal(kept.within_nofile(4096).nofile, UInt64(4096))
    var other = ContainerLimits().within_nofile(1048576)
    assert_equal(other.pids, UInt64(8192))
    assert_equal(other.nproc, NPROC_HIGH)
    assert_equal(other.shm_mib, UInt64(64))


# Catches: a hard limit of none read as 0 (or of 0 read as none), and limits cut by the wrong resource.
def test_the_ceilings_are_the_daemons_hard_limits() raises:
    assert_equal(own_hard_limit(Optional[UInt64](UInt64(1_029_574))), UInt64(1_029_574))
    assert_equal(own_hard_limit(Optional[UInt64](UInt64(0))), UInt64(0), "a hard limit of 0 is 0, not none")
    assert_equal(own_hard_limit(None), U64_MAX, "unlimited is the largest number")
    var both = limits_for(
        ContainerLimits(), Optional[UInt64](UInt64(1_029_574)), Optional[UInt64](UInt64(1_048_576))
    )
    assert_equal(both.nproc, UInt64(1_029_574))
    assert_equal(both.nofile, UInt64(1_048_576))
    var none = limits_for(ContainerLimits(), None, None)
    assert_equal(none.nproc, NPROC_HIGH)
    assert_equal(none.nofile, NOFILE_HIGH)
    assert_equal(none, ContainerLimits(), "no limit cuts nothing")


# Catches: limits that compare equal when one field differs, and a text that leaves a field out.
def test_the_limits_compare_and_write_every_field() raises:
    var a = ContainerLimits(pids=1, shm_mib=2, nofile=3, nproc=4, run_mib=5, cpu_ceiling_millis=Optional[UInt64](UInt64(6)))
    assert_equal(a, a.copy())
    assert_true(a != ContainerLimits(pids=9, shm_mib=2, nofile=3, nproc=4, run_mib=5, cpu_ceiling_millis=Optional[UInt64](UInt64(6))))
    assert_true(a != ContainerLimits(pids=1, shm_mib=9, nofile=3, nproc=4, run_mib=5, cpu_ceiling_millis=Optional[UInt64](UInt64(6))))
    assert_true(a != ContainerLimits(pids=1, shm_mib=2, nofile=9, nproc=4, run_mib=5, cpu_ceiling_millis=Optional[UInt64](UInt64(6))))
    assert_true(a != ContainerLimits(pids=1, shm_mib=2, nofile=3, nproc=9, run_mib=5, cpu_ceiling_millis=Optional[UInt64](UInt64(6))))
    assert_true(a != ContainerLimits(pids=1, shm_mib=2, nofile=3, nproc=4, run_mib=9, cpu_ceiling_millis=Optional[UInt64](UInt64(6))))
    assert_true(a != ContainerLimits(pids=1, shm_mib=2, nofile=3, nproc=4, run_mib=5, cpu_ceiling_millis=Optional[UInt64](UInt64(7))))
    assert_true(a != ContainerLimits(pids=1, shm_mib=2, nofile=3, nproc=4, run_mib=5))
    assert_equal(
        String(a),
        "ContainerLimits(pids=1, shm_mib=2, nofile=3, nproc=4, run_mib=5, cpu_ceiling_millis=6)",
    )
    assert_equal(
        String(ContainerLimits(pids=1, shm_mib=2, nofile=3, nproc=4, run_mib=5)),
        "ContainerLimits(pids=1, shm_mib=2, nofile=3, nproc=4, run_mib=5, cpu_ceiling_millis=none)",
    )


# Catches: a job's id map that names the daemon user, a setup map that leaves the daemon user out, and ids compared by fewer than all four numbers.
def test_the_container_maps_the_subordinate_range_only() raises:
    var ids = DaemonIds(990, 991, 100000, 200000)
    var uids = ids.action_uid_map()
    var gids = ids.action_gid_map()
    assert_equal(len(uids), 1)
    assert_equal(uids[0].container_id, UInt32(0))
    assert_equal(uids[0].host_id, UInt32(100000))
    assert_equal(uids[0].size, ACTION_SIZE)
    assert_equal(len(gids), 1)
    assert_equal(gids[0].container_id, UInt32(0))
    assert_equal(gids[0].host_id, UInt32(200000))
    assert_equal(gids[0].size, UInt32(65536))
    var setup_uids = ids.setup_uid_map()
    var setup_gids = ids.setup_gid_map()
    assert_equal(len(setup_uids), 2)
    assert_equal(setup_uids[0].container_id, UInt32(0))
    assert_equal(setup_uids[0].host_id, UInt32(990))
    assert_equal(setup_uids[0].size, UInt32(1))
    assert_equal(setup_uids[1].container_id, UInt32(1))
    assert_equal(setup_uids[1].host_id, UInt32(100000))
    assert_equal(setup_uids[1].size, UInt32(65536))
    assert_equal(len(setup_gids), 2)
    assert_equal(setup_gids[0].host_id, UInt32(991))
    assert_equal(setup_gids[1].container_id, UInt32(1))
    assert_equal(setup_gids[1].host_id, UInt32(200000))
    assert_equal(String(ids), "DaemonIds(990, 991, 100000, 200000)")
    assert_equal(ids, DaemonIds(990, 991, 100000, 200000))
    assert_true(ids != DaemonIds(1, 991, 100000, 200000))
    assert_true(ids != DaemonIds(990, 1, 100000, 200000))
    assert_true(ids != DaemonIds(990, 991, 1, 200000))
    assert_true(ids != DaemonIds(990, 991, 100000, 1))


# Catches: a host isolation read as contained, an exit of 0 read as a run that did not happen, and ends that compare equal across cases.
def test_isolation_and_ended_tell_their_cases_apart() raises:
    assert_equal(Isolation.CONTAINED, Isolation(0))
    assert_true(Isolation.CONTAINED != Isolation.HOST)
    assert_equal(String(Isolation.CONTAINED), "Contained")
    assert_equal(String(Isolation.HOST), "Host")
    assert_equal(Ended.Exited(7), Ended.Exited(7))
    assert_true(Ended.Exited(7) != Ended.Exited(8))
    assert_true(Ended.Exited(0) != Ended.NotRun(String()), "an exit of 0 is not a run that did not happen")
    assert_equal(Ended.NotRun(String("exited 1")), Ended.NotRun(String("exited 1")))
    assert_true(Ended.NotRun(String("a")) != Ended.NotRun(String("b")))
    assert_equal(String(Ended.Exited(7)), "Exited(7)")
    assert_equal(String(Ended.NotRun(String("exited 1"))), "NotRun(exited 1)")


# Catches: a mount, node, shared tree, directory set or variable that compares equal when one field differs, or writes less than all of them.
def test_the_mounts_nodes_and_directories_compare_and_write_every_field() raises:
    var node = DeviceNode(String("/dev/nvidia0"), 195, 0, 0, 44, 0o660)
    assert_equal(node, node.copy())
    assert_true(node != DeviceNode(String("/dev/nvidia1"), 195, 0, 0, 44, 0o660))
    assert_true(node != DeviceNode(String("/dev/nvidia0"), 1, 0, 0, 44, 0o660))
    assert_true(node != DeviceNode(String("/dev/nvidia0"), 195, 1, 0, 44, 0o660))
    assert_true(node != DeviceNode(String("/dev/nvidia0"), 195, 0, 1, 44, 0o660))
    assert_true(node != DeviceNode(String("/dev/nvidia0"), 195, 0, 0, 1, 0o660))
    assert_true(node != DeviceNode(String("/dev/nvidia0"), 195, 0, 0, 44, 0o666))
    assert_equal(String(node), "/dev/nvidia0 195:0 0:44 mode 432")

    var mount = HostMount(String("/work"), String("/src"), True, False, True)
    assert_equal(mount, mount.copy())
    assert_true(mount != HostMount(String("/other"), String("/src"), True, False, True))
    assert_true(mount != HostMount(String("/work"), String("/other"), True, False, True))
    assert_true(mount != HostMount(String("/work"), String("/src"), False, False, True))
    assert_true(mount != HostMount(String("/work"), String("/src"), True, True, True))
    assert_true(mount != HostMount(String("/work"), String("/src"), True, False, False))
    assert_equal(String(mount), "/work <- /src ro=True recursive=False no_exec=True")

    var shared = SharedMount(String("lib"), String("/trees/a"))
    assert_equal(shared, shared.copy())
    assert_true(shared != SharedMount(String("bin"), String("/trees/a")))
    assert_true(shared != SharedMount(String("lib"), String("/trees/b")))
    assert_equal(String(shared), "lib <- /trees/a")

    var plain = Dirs(String("/l"), String("/l/root"), String("/l/upper"), String("/l/work"), None)
    var helped = Dirs(
        String("/l"), String("/l/root"), String("/l/upper"), String("/l/work"), Optional[String](String("/bin/js"))
    )
    assert_equal(plain, plain.copy())
    assert_equal(helped, helped.copy())
    assert_true(plain != helped)
    assert_true(plain != Dirs(String("/x"), String("/l/root"), String("/l/upper"), String("/l/work"), None))
    assert_true(plain != Dirs(String("/l"), String("/x"), String("/l/upper"), String("/l/work"), None))
    assert_true(plain != Dirs(String("/l"), String("/l/root"), String("/x"), String("/l/work"), None))
    assert_true(plain != Dirs(String("/l"), String("/l/root"), String("/l/upper"), String("/x"), None))
    assert_true(
        helped
        != Dirs(String("/l"), String("/l/root"), String("/l/upper"), String("/l/work"), Optional[String](String("/bin/other")))
    )
    assert_equal(String(plain), "Dirs(lease=/l, root=/l/root, upper=/l/upper, work=/l/work)")
    assert_equal(String(helped), "Dirs(lease=/l, root=/l/root, upper=/l/upper, work=/l/work, helper=/bin/js)")

    var variable = EnvVar(String("PATH"), String("/bin"))
    assert_equal(variable, variable.copy())
    assert_true(variable != EnvVar(String("HOME"), String("/bin")))
    assert_true(variable != EnvVar(String("PATH"), String("/usr/bin")))
    assert_equal(String(variable), "PATH=/bin")


def main() raises:
    test_the_container_owner_is_the_action_id_in_the_setup_namespace()
    test_the_default_limits_are_the_documented_ones()
    test_the_default_open_file_limit_is_the_kernels_largest_nr_open()
    test_the_process_limit_never_exceeds_what_the_daemon_may_give()
    test_the_open_file_limit_is_the_daemons_hard_limit()
    test_the_ceilings_are_the_daemons_hard_limits()
    test_the_limits_compare_and_write_every_field()
    test_the_container_maps_the_subordinate_range_only()
    test_isolation_and_ended_tell_their_cases_apart()
    test_the_mounts_nodes_and_directories_compare_and_write_every_field()
    print("test_container: PASS")
