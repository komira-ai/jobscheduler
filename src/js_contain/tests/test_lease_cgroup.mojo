# =============================================================================
# test_lease_cgroup.mojo: the cgroup of a lease: its name and directory, what
# `create` writes (and never writes), the `cpu.max` of a ceiling, `kill`, the
# `memory.events` reading and the OOM outcome, the removal with its kill and
# retry, and the hand-over of the lease's files to the job user.
#
# Ports these tests of crates/js-contain/src/cgroup_tests.rs:
#   a_busy_cgroup_is_killed_and_retried,
#   retries_end_and_other_errors_are_returned_at_once,
#   removal_goes_deepest_first_and_reports_what_stays,
#   a_listing_error_is_returned, a_cgroup_gone_before_its_rmdir_is_fine,
#   a_kill_is_the_leases_only_when_its_own_cap_ran_the_oom_killer,
#   memory_events_are_parsed_by_whole_key, cpu_weight_is_a_hundred_per_core_
#   within_range;
# these of crates/js-contain/src/cgroup_lease_tests.rs:
#   the_name_is_relative_to_the_mount_and_the_dir_is_under_it,
#   kill_writes_one_to_cgroup_kill_and_a_failed_write_names_the_file,
#   events_are_read_from_memory_events_or_fail_naming_it,
#   the_peak_is_memory_peak_and_garbage_is_invalid_data,
#   the_backstop_count_is_the_parents_local_oom_count,
#   no_oom_kill_is_no_outcome_and_unreadable_events_are_an_error,
#   a_kill_at_the_leases_own_cap_reports_the_cap_and_the_peak,
#   a_busy_node_kill_says_what_the_parents_backstop_did,
#   remove_takes_the_lease_and_the_cgroups_below_it,
#   a_tracked_memory_lease_has_no_memory_or_swap_limit_and_keeps_the_oom_group,
#   a_lease_that_booked_half_a_core_has_no_cpu_ceiling_and_a_weight_of_half_a_core,
#   two_leases_that_booked_one_and_three_cores_share_the_cores_one_to_three,
#   a_tracked_memory_lease_that_booked_nothing_has_no_limits and
#   an_operators_ceiling_holds_a_lease_beside_its_weight.
#
# Differences from the Rust tests:
# - The mount is a scratch directory (`realpath(mkdtemp())`), removed at the
#   end of each test; a cgroup's files are ordinary files there, so a lease
#   made by `create` holds them and a test of `remove` on a lease uses a lease
#   directory made by hand.
# - Errors are komira's `CgroupError`: a test tells the answers apart by its
#   `kind` (`READ`, `WRITE`, `MAKE`, `REMOVE`, `PARSE`, `REFUSED`) and its path,
#   where the Rust tests use `io::ErrorKind` and a substring of the message
#   (`write cgroup.kill`, `read memory.events`); a busy or non-empty directory
#   is a `RemoveFailure` of `remove_pass`.
# - The retry takes a komira `RecordingSleeper`, so no test waits.
# - The policies `BuildHost` and `Vm`, the NUMA pin and the swap watch are not
#   ported (B14 and the step's scope), so their Rust tests are not either:
#   memory_max_*, create_writes_the_cap_.., a_pinned_*, the_swap_*, a_lease_*_
#   swap*, pushes_at_the_cap_*, pages_read_back_*, swap_without_max_*,
#   a_pressure_sample_*, the_watch_skips_*, a_vm_lease_*, only_a_vm_lease_*,
#   a_pinned_vm_lease_*, removing_a_vm_lease_*, the_build_host_policy_*.
# - Tests of what the Rust has no unit test for: the hand-over of the files
#   (`hand_over`, `make_helper_cgroup`, `give_root_files`, `owned_path`), with a
#   recording `Chown`, and the real `hand_over_no_follow` on a file and a link.
# =============================================================================

from std.os import listdir, makedirs, mkdir, remove, rmdir, symlink
from std.os.path import exists, isdir, islink, realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from cgroup import CgroupError, CgroupErrorKind
from libc.process_calls import getegid, geteuid
from retry import RecordingSleeper

from js_contain.cgroup import (
    Chown,
    LeaseCgroup,
    LeaseEvents,
    OomKind,
    OomOutcome,
    RemoveFailure,
    RemoveOnce,
    RemoveOnceError,
    REMOVE_PAUSE_MS,
    REMOVE_TRIES,
    SystemChown,
    classify,
    count_of,
    cpu_weight,
    give_root_files,
    hand_over_no_follow,
    helpers_cgroup_name,
    job_owned_files,
    make_helper_cgroup,
    owned_path,
    parse_lease_events,
    remove_pass,
    retry_busy,
    root_owned_files,
)


def _remove_tree(path: String):
    """Removes `path` and everything under it (a link is removed, not
    followed); what cannot be removed is left."""
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        var names = listdir(path)
        for i in range(len(names)):
            _remove_tree(path + "/" + names[i])
        rmdir(path)
    except:
        pass


def _mount() raises -> String:
    """A new cgroup mount of this test's own, holding the `actions` cgroup."""
    var mount = realpath(mkdtemp())
    mkdir(mount + "/actions")
    return mount


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _get(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _events(mx: Int, oom: Int, oom_kill: Int) -> String:
    """A `memory.events` as the kernel writes it."""
    return (
        "low 0\nhigh 0\nmax "
        + String(mx)
        + "\noom "
        + String(oom)
        + "\noom_kill "
        + String(oom_kill)
        + "\noom_group_kill 0\n"
    )


def _lease(mount: String) raises -> LeaseCgroup:
    return LeaseCgroup.at(mount, "/actions", "js-x-r1")


def test_the_name_is_relative_to_the_mount_and_the_dir_is_under_it() raises:
    # Catches a name that is not relative to the mount (the bundle's
    # cgroupsPath), a doubled slash from a parent with a trailing one, and a
    # leaf that names another directory.
    var root = realpath(mkdtemp())
    var lease = LeaseCgroup.at(root, "/actions/", "lease")
    assert_equal(lease.name(), "/actions/lease")
    assert_equal(lease.dir(), root + "/actions/lease")
    assert_equal(lease.parent_dir(), root + "/actions")
    var top = LeaseCgroup.at(root, "/", "lease-1-1")
    assert_equal(top.name(), "/lease-1-1", "a parent of / is the root")
    assert_equal(top.dir(), root + "/lease-1-1")
    var slashed = LeaseCgroup.at(root + "/", "/actions//", "lease")
    assert_equal(slashed.dir(), root + "/actions/lease", "trailing slashes dropped")
    var bare = LeaseCgroup.at(root, "a/b", "lease")
    assert_equal(bare.name(), "/a/b/lease", "a parent gets its leading slash")
    assert_equal(String(lease), root + "/actions/lease")
    var bad = List[String]()
    bad.append("")
    bad.append(".")
    bad.append("..")
    bad.append("a/b")
    for i in range(len(bad)):
        var refused = False
        try:
            _ = LeaseCgroup.at(root, "/actions", bad[i])
        except e:
            refused = e.kind == CgroupErrorKind.REFUSED
        assert_true(refused, "a leaf '" + bad[i] + "' is refused")
    assert_false(exists(root + "/actions"), "at touches nothing")
    _remove_tree(root)


def test_the_files_the_job_user_and_the_agent_own_are_named_in_order() raises:
    # Catches cgroup.kill given to the job (only the agent may end a lease), a
    # changed order of the hand-over, and a path with a trailing slash that a
    # no-follow open would not treat as the link it is.
    var files = job_owned_files()
    assert_equal(len(files), 4)
    assert_equal(files[0], "")
    assert_equal(files[1], "cgroup.procs")
    assert_equal(files[2], "cgroup.threads")
    assert_equal(files[3], "cgroup.subtree_control")
    assert_equal(len(root_owned_files()), 1)
    assert_equal(root_owned_files()[0], "cgroup.procs")
    assert_equal(owned_path("/m/l", ""), "/m/l")
    assert_equal(owned_path("/m/l", "cgroup.procs"), "/m/l/cgroup.procs")
    assert_equal(helpers_cgroup_name("/x/actions/"), "/x/actions/helpers")
    assert_equal(helpers_cgroup_name("/x/actions"), "/x/actions/helpers")


def test_cpu_weight_is_a_hundred_per_core_within_range() raises:
    # Catches a weight outside the kernel's 1 to 10000, a booking of less than
    # a tenth of a core given weight 0 (refused by the kernel), and one
    # written for no booking.
    assert_equal(cpu_weight(1000).value(), UInt64(100))
    assert_equal(cpu_weight(2500).value(), UInt64(250))
    assert_equal(cpu_weight(1).value(), UInt64(1))
    assert_equal(cpu_weight(UInt64.MAX).value(), UInt64(10_000))
    assert_false(Bool(cpu_weight(0)))
    assert_equal(cpu_weight(500).value(), UInt64(50))


def test_a_tracked_memory_lease_has_no_memory_or_swap_limit_and_keeps_the_oom_group() raises:
    # Catches any memory limit on a lease (rule B14: memory.max, memory.high,
    # memory.swap.max, memory.zswap.max), a missing oom group, a lease that
    # is made before its parent exists being silent, and a lease made twice.
    var mount = _mount()
    var lease = _lease(mount)
    lease.create(2000)
    var dir = lease.dir()
    assert_equal(_get(dir + "/cgroup.subtree_control"), "+cpu +memory +pids")
    assert_equal(_get(dir + "/memory.oom.group"), "1")
    assert_equal(_get(dir + "/cpu.weight"), "200")
    assert_equal(len(listdir(dir)), 3, "exactly these three files")
    assert_false(exists(dir + "/memory.max"))
    assert_false(exists(dir + "/memory.high"))
    assert_false(exists(dir + "/memory.swap.max"))
    assert_false(exists(dir + "/memory.zswap.max"))
    assert_false(exists(dir + "/memory.zswap.writeback"))
    assert_false(exists(dir + "/cpu.max"))
    var made_twice = False
    try:
        lease.create(2000)
    except e:
        made_twice = e.kind == CgroupErrorKind.MAKE
    assert_true(made_twice, "a lease that exists is not made again")
    _remove_tree(mount)


def test_a_lease_without_a_parent_is_not_made() raises:
    # Catches a lease made by creating the missing actions cgroup (a lease is
    # a leaf of the cgroup the daemon set up).
    var root = realpath(mkdtemp())
    var lease = LeaseCgroup.at(root, "/actions", "lease")
    var failed = False
    try:
        lease.create(1000)
    except e:
        failed = e.kind == CgroupErrorKind.MAKE
    assert_true(failed)
    assert_false(exists(root + "/actions"))
    _remove_tree(root)


def test_a_lease_that_booked_half_a_core_has_no_cpu_ceiling_and_a_weight_of_half_a_core() raises:
    # Catches a cpu.max written for a booking alone (a ceiling is the
    # operator's), and a weight that is not a hundred per core.
    var mount = _mount()
    var lease = _lease(mount)
    lease.create(500)
    assert_equal(_get(lease.dir() + "/cpu.weight"), "50")
    assert_false(exists(lease.dir() + "/cpu.max"))
    assert_false(exists(lease.dir() + "/cpuset.cpus"))
    assert_false(exists(lease.dir() + "/cpuset.mems"))
    _remove_tree(mount)


def test_two_leases_that_booked_one_and_three_cores_share_the_cores_one_to_three() raises:
    # Catches weights that are not in proportion to the cores booked, and a
    # ceiling on either.
    var mount = _mount()
    var one = LeaseCgroup.at(mount, "/actions", "one")
    var three = LeaseCgroup.at(mount, "/actions", "three")
    one.create(1000)
    three.create(3000)
    assert_equal(_get(one.dir() + "/cpu.weight"), "100")
    assert_equal(_get(three.dir() + "/cpu.weight"), "300")
    assert_false(exists(one.dir() + "/cpu.max"))
    assert_false(exists(three.dir() + "/cpu.max"))
    _remove_tree(mount)


def test_a_tracked_memory_lease_that_booked_nothing_has_no_limits() raises:
    # Catches a weight of 0 or 1 written for a run that booked no CPU, and any
    # limit file for an empty booking.
    var mount = _mount()
    var lease = _lease(mount)
    lease.create(0)
    var dir = lease.dir()
    assert_false(exists(dir + "/cpu.weight"))
    assert_false(exists(dir + "/cpu.max"))
    assert_false(exists(dir + "/memory.max"))
    assert_false(exists(dir + "/memory.swap.max"))
    assert_equal(_get(dir + "/memory.oom.group"), "1")
    assert_equal(_get(dir + "/cgroup.subtree_control"), "+cpu +memory +pids")
    _remove_tree(mount)


def test_an_operators_ceiling_holds_a_lease_beside_its_weight() raises:
    # Catches a ceiling of 0 writing a cpu.max, a ceiling that replaces the
    # weight, and a quota that is not the cores per 100 ms.
    var mount = _mount()
    var lease = _lease(mount)
    lease.create(500)
    lease.hold_cpu(0)
    assert_false(exists(lease.dir() + "/cpu.max"), "no ceiling, no cpu.max")
    lease.hold_cpu(1000)
    assert_equal(_get(lease.dir() + "/cpu.max"), "100000 100000")
    assert_equal(_get(lease.dir() + "/cpu.weight"), "50")
    lease.hold_cpu(1500)
    assert_equal(_get(lease.dir() + "/cpu.max"), "150000 100000")
    _remove_tree(mount)


def test_kill_writes_one_to_cgroup_kill_and_a_failed_write_names_the_file() raises:
    # Catches a kill that writes anything but 1, and a kill of a cgroup that is
    # gone that makes the directory (the cgroup mount would make a cgroup).
    var mount = _mount()
    var lease = _lease(mount)
    mkdir(lease.dir())
    lease.kill()
    assert_equal(_get(lease.dir() + "/cgroup.kill"), "1")
    remove(lease.dir() + "/cgroup.kill")
    rmdir(lease.dir())
    var failed = False
    try:
        lease.kill()
    except e:
        failed = e.kind == CgroupErrorKind.WRITE and e.path == lease.dir() + "/cgroup.kill"
    assert_true(failed, "a write error of the file cgroup.kill")
    assert_false(exists(lease.dir()), "no directory made")
    _remove_tree(mount)


def test_events_are_read_from_memory_events_or_fail_naming_it() raises:
    # Catches an unreadable file read as no counters, and a parse that needs
    # the counters the lease does not use (low, high).
    var mount = _mount()
    var lease = _lease(mount)
    mkdir(lease.dir())
    var missing = False
    try:
        _ = lease.events()
    except e:
        missing = e.kind == CgroupErrorKind.READ and e.path == lease.dir() + "/memory.events"
    assert_true(missing, "no file is a read error naming memory.events")
    _put(lease.dir() + "/memory.events", "max 4\noom 2\noom_kill 1\n")
    var events = lease.events()
    assert_equal(events.max, UInt64(4))
    assert_equal(events.oom, UInt64(2))
    assert_equal(events.oom_kill, UInt64(1))
    assert_equal(String(events), "max 4, oom 2, oom_kill 1")
    _remove_tree(mount)


def test_memory_events_are_parsed_by_whole_key() raises:
    # Catches `oom` read from an `oom_kill` or `oom_group_kill` line, a key
    # read from a line that merely starts with it, a missing key taken as 0,
    # and a value that is not a number taken as 0.
    var kernel = parse_lease_events(
        "low 0\nhigh 0\nmax 4\noom 2\noom_kill 7\noom_group_kill 1\n", "f"
    )
    assert_equal(kernel, LeaseEvents(4, 2, 7))
    var reversed = parse_lease_events(
        "oom_group_kill 1\noom_kill 7\nmax 4\noom 2\n", "f"
    )
    assert_equal(reversed, LeaseEvents(4, 2, 7), "oom_kill before oom")
    var no_oom = False
    try:
        _ = parse_lease_events("oom_kill 7\noom_group_kill 1\nmax 4\n", "/f")
    except e:
        no_oom = e.kind == CgroupErrorKind.PARSE and "no oom count" in e.detail
        assert_equal(
            e.detail,
            'memory.events has no oom count: "oom_kill 7\\noom_group_kill'
            + ' 1\\nmax 4\\n"',
        )
        assert_equal(e.path, "/f")
    assert_true(no_oom)
    var many = False
    try:
        _ = parse_lease_events("max 1\noom 1\noom_kill many\n", "/f")
    except e:
        many = "no oom_kill count" in e.detail
    assert_true(many, "a value that is not a number is a missing count")
    assert_equal(count_of("oom_kill 5\noom 3\n", "oom").value(), UInt64(3))
    assert_equal(count_of("oom 3 \n", "oom").value(), UInt64(3), "trimmed")
    assert_false(Bool(count_of("oomx 3\n", "oom")))
    assert_false(Bool(count_of("oom\n", "oom")), "a key with no value")
    assert_false(Bool(count_of("oom 3\noom 4\noom many\n", "oom_kill")))
    assert_false(
        Bool(count_of("oom many\noom 4\n", "oom")),
        "the first line of the key decides",
    )
    assert_equal(count_of("oom +3\n", "oom").value(), UInt64(3), "a plus sign")
    assert_false(Bool(count_of("oom -3\n", "oom")))
    assert_false(Bool(count_of("oom 18446744073709551616\n", "oom")), "overflow")
    assert_equal(count_of("oom 18446744073709551615\n", "oom").value(), UInt64.MAX)


def test_a_kill_is_the_leases_only_when_its_own_cap_ran_the_oom_killer() raises:
    # Catches a busy node's kill (the host or actions/ ran short) reported as
    # the lease's own limit, which would make the caller retry the job with
    # more memory that it did not need.
    var cases = List[List[Int]]()
    cases.append([3, 1, 2, 1])  # max, oom, oom_kill, want: 1 own cap, 2 busy, 0 none
    cases.append([0, 0, 1, 2])
    cases.append([5, 0, 1, 2])
    cases.append([0, 1, 1, 2])
    cases.append([5, 1, 0, 0])
    cases.append([0, 0, 0, 0])
    for i in range(len(cases)):
        var c = cases[i].copy()
        var kind = classify(LeaseEvents(UInt64(c[0]), UInt64(c[1]), UInt64(c[2])))
        if c[3] == 0:
            assert_false(Bool(kind), "case " + String(i))
        elif c[3] == 1:
            assert_true(kind.value() == OomKind.OWN_CAP, "case " + String(i))
        else:
            assert_true(kind.value() == OomKind.BUSY_NODE, "case " + String(i))


def test_the_peak_is_memory_peak_and_garbage_is_a_parse_error() raises:
    # Catches a peak read from the wrong file, a garbled one taken as 0, and a
    # line ending that breaks the number.
    var mount = _mount()
    var lease = _lease(mount)
    mkdir(lease.dir())
    var missing = False
    try:
        _ = lease.peak()
    except e:
        missing = e.kind == CgroupErrorKind.READ
    assert_true(missing)
    _put(lease.dir() + "/memory.peak", "lots\n")
    var garbled = False
    try:
        _ = lease.peak()
    except e:
        garbled = e.kind == CgroupErrorKind.PARSE and e.detail == 'memory.peak "lots\\n"'
    assert_true(garbled)
    _put(lease.dir() + "/memory.peak", "123456\n")
    assert_equal(lease.peak(), UInt64(123456))
    _remove_tree(mount)


def test_the_backstop_count_is_the_parents_local_oom_count() raises:
    # Catches the count read from the lease's own events.local (a lease has no
    # limit of its own: only actions/'s counts here), a missing file read as 0,
    # and an `oom_kill` line read as `oom`.
    var mount = _mount()
    var lease = _lease(mount)
    mkdir(lease.dir())
    var missing = False
    try:
        _ = lease.parent_ooms()
    except e:
        missing = e.kind == CgroupErrorKind.READ
    assert_true(missing, "no events.local is a read error")
    _put(mount + "/actions/memory.events.local", "low 0\nmax 0\n")
    var none = False
    try:
        _ = lease.parent_ooms()
    except e:
        none = e.kind == CgroupErrorKind.PARSE and e.detail == 'no oom count: "low 0\\nmax 0\\n"'
    assert_true(none)
    _put(lease.dir() + "/memory.events.local", "oom 100\n")
    _put(mount + "/actions/memory.events.local", "low 0\nmax 0\noom 3\noom_kill 9")
    assert_equal(lease.parent_ooms(), UInt64(3))
    _remove_tree(mount)


def test_no_oom_kill_is_no_outcome_and_unreadable_events_are_an_error() raises:
    # Catches an unreadable events file reported as "no kill" (the agent would
    # then report a killed lease as an ordinary exit).
    var mount = _mount()
    var lease = _lease(mount)
    mkdir(lease.dir())
    var failed = False
    try:
        _ = lease.oom_outcome(None, None)
    except e:
        failed = e.kind == CgroupErrorKind.READ
    assert_true(failed)
    _put(lease.dir() + "/memory.events", _events(7, 0, 0))
    assert_false(Bool(lease.oom_outcome(None, None)))
    _remove_tree(mount)


def test_a_kill_at_the_leases_own_cap_reports_the_cap_and_the_peak() raises:
    # Catches the cap reported as the use when the peak is known, a missing
    # peak reported as 0 use, and a lease with no cap reported with a limit.
    var mount = _mount()
    var lease = _lease(mount)
    mkdir(lease.dir())
    _put(lease.dir() + "/memory.events", _events(3, 1, 2))
    var cap = UInt64(3) << 30
    var no_peak = lease.oom_outcome(Optional[UInt64](cap), None).value().copy()
    assert_equal(no_peak, OomOutcome.OwnLimit(cap, cap), "the cap is the least it used")
    _put(lease.dir() + "/memory.peak", String(cap + 4096) + "\n")
    var with_peak = lease.oom_outcome(Optional[UInt64](cap), None).value().copy()
    assert_equal(with_peak, OomOutcome.OwnLimit(cap + 4096, cap))
    var uncapped = lease.oom_outcome(None, None).value().copy()
    assert_equal(uncapped, OomOutcome.OwnLimit(cap + 4096, 0), "no cap: limit 0, used the peak")
    assert_true(uncapped.is_own_limit())
    assert_equal(String(uncapped), "OwnLimit(" + String(cap + 4096) + ", 0)")
    _remove_tree(mount)


def test_a_busy_node_kill_says_what_the_parents_backstop_did() raises:
    # Catches a busy node's kill reported without the counters that showed it,
    # a backstop that ran reported as one that did not, and a parent that
    # cannot be read reported as a parent that was quiet.
    var mount = _mount()
    var lease = _lease(mount)
    mkdir(lease.dir())
    _put(lease.dir() + "/memory.events", _events(0, 0, 4))
    var head = String(
        "the kernel OOM killer killed 4 process(es) in the lease cgroup, whose"
    )
    head += " own limit did not run it (memory.events: oom 0, max 0); "
    var unreadable = String(
        "the actions/ cgroup's memory.events.local could not be read"
    )
    var gone = lease.oom_outcome(None, Optional[UInt64](2)).value().copy()
    assert_true(gone.is_busy_node())
    assert_equal(gone.text, head + unreadable, "no events.local")
    _put(mount + "/actions/memory.events.local", "oom 5\n")
    var ran = lease.oom_outcome(None, Optional[UInt64](2)).value().copy()
    assert_equal(
        ran.text,
        head
        + "the OOM killer ran 3 time(s) for the actions/ cgroup's own limit"
        + " during the lease",
    )
    var quiet = lease.oom_outcome(None, Optional[UInt64](5)).value().copy()
    assert_equal(
        quiet.text,
        head
        + "the OOM killer did not run for the actions/ cgroup's own limit"
        + " during the lease: a limit above it, or the host, ran short",
    )
    var later = lease.oom_outcome(None, Optional[UInt64](9)).value().copy()
    assert_true("did not run" in later.text, "a count that fell is not a run")
    var unknown = lease.oom_outcome(None, None).value().copy()
    assert_equal(unknown.text, head + unreadable, "no count at the start")
    assert_equal(String(unknown), "BusyNode(" + head + unreadable + ")")
    _remove_tree(mount)


struct ScriptedRemover(Movable, RemoveOnce):
    """A pass that fails `busy` times with `kind` and then succeeds, or
    always when `always`; it notes whether `cgroup.kill` was there at each
    call."""

    var kind: RemoveFailure
    var busy: Int
    var always: Bool
    var calls: Int
    var kill_seen: List[Bool]

    def __init__(out self, kind: RemoveFailure, busy: Int, always: Bool):
        self.kind = kind
        self.busy = busy
        self.always = always
        self.calls = 0
        self.kill_seen = List[Bool]()

    def remove_once(mut self, dir: String) raises RemoveOnceError:
        self.calls += 1
        self.kill_seen.append(exists(dir + "/cgroup.kill"))
        if self.always or self.calls <= self.busy:
            raise RemoveOnceError(self.kind, "scripted failure")


def test_a_busy_cgroup_is_killed_and_retried() raises:
    # Catches a busy cgroup that is not killed before the retry (a process in
    # it keeps it busy for ever), a retry with no pause, and a wrong number of
    # passes.
    var dir = realpath(mkdtemp())
    var remover = ScriptedRemover(RemoveFailure.BUSY, 2, False)
    var sleeper = RecordingSleeper()
    retry_busy(dir, 5, 50, remover, sleeper)
    assert_equal(remover.calls, 3)
    assert_false(remover.kill_seen[0], "not killed before the first pass")
    assert_true(remover.kill_seen[1], "killed before the second")
    assert_true(remover.kill_seen[2], "killed before the third")
    assert_equal(_get(dir + "/cgroup.kill"), "1")
    assert_equal(len(sleeper.slept), 2)
    assert_equal(sleeper.slept[0], Int64(50))
    _remove_tree(dir)


def test_retries_end_and_other_errors_are_returned_at_once() raises:
    # Catches a busy cgroup retried for ever, a failure that is not busy
    # retried (a permission error never clears), and an error that does not
    # name the cgroup.
    var dir = realpath(mkdtemp())
    var quiet_dir = realpath(mkdtemp())
    var always_busy = ScriptedRemover(RemoveFailure.BUSY, 0, True)
    var sleeper = RecordingSleeper()
    var ended = False
    try:
        retry_busy(dir, 4, 50, always_busy, sleeper)
    except e:
        ended = e.kind == CgroupErrorKind.REMOVE and e.path == dir and "scripted failure" in e.detail
    assert_true(ended)
    assert_equal(always_busy.calls, 4, "exactly `tries` passes")
    assert_equal(len(sleeper.slept), 3, "no pause after the last")
    var other = ScriptedRemover(RemoveFailure.OTHER, 0, True)
    var other_sleeper = RecordingSleeper()
    var returned = False
    try:
        retry_busy(quiet_dir, 4, 50, other, other_sleeper)
    except e:
        returned = e.kind == CgroupErrorKind.REMOVE
    assert_true(returned)
    assert_equal(other.calls, 1, "a failure that is not busy is not retried")
    assert_equal(len(other_sleeper.slept), 0)
    assert_false(exists(quiet_dir + "/cgroup.kill"), "nothing killed when not busy")
    _remove_tree(dir)
    _remove_tree(quiet_dir)


def test_a_lease_is_removed_in_no_more_than_the_tries_and_pause_the_rust_has() raises:
    # Catches a retry budget that is not about five seconds (100 passes, 50 ms).
    assert_equal(REMOVE_TRIES, 100)
    assert_equal(REMOVE_PAUSE_MS, Int64(50))


def test_removal_goes_deepest_first_and_reports_what_stays() raises:
    # Catches a parent removed before its children, a second removal of a gone
    # cgroup that fails, and a directory that still holds a file reported as
    # removed or as busy.
    var dir = realpath(mkdtemp())
    makedirs(dir + "/a/b/c")
    mkdir(dir + "/d")
    remove_pass(dir + "/a")
    remove_pass(dir + "/d")
    assert_false(exists(dir + "/a"))
    assert_false(exists(dir + "/d"))
    remove_pass(dir + "/a")
    _put(dir + "/held", "x")
    mkdir(dir + "/full")
    _put(dir + "/full/file", "x")
    var stays = False
    try:
        remove_pass(dir + "/full")
    except e:
        stays = e.kind == RemoveFailure.NOT_EMPTY
    assert_true(stays)
    assert_true(exists(dir + "/full/file"))
    _remove_tree(dir)


def test_a_listing_error_is_returned() raises:
    # Catches a path that is not a directory swallowed as removed.
    var dir = realpath(mkdtemp())
    _put(dir + "/file", "x")
    var failed = False
    try:
        remove_pass(dir + "/file")
    except e:
        failed = e.kind == RemoveFailure.NOT_A_DIRECTORY
    assert_true(failed)
    assert_true(exists(dir + "/file"))
    _remove_tree(dir)


def test_a_cgroup_gone_before_its_rmdir_is_fine() raises:
    # Catches a last rmdir that finds its directory already gone being an
    # error (the listing names `sub`, whose removal takes `sub/..` out from
    # under the final rmdir of `dir/sub/..`).
    var dir = realpath(mkdtemp())
    mkdir(dir + "/sub")
    remove_pass(dir + "/sub/..")
    assert_false(exists(dir + "/sub"))
    _remove_tree(dir)


def test_remove_takes_the_lease_and_the_cgroups_below_it() raises:
    # Catches a lease left behind with the cgroup the container made in it,
    # and a second removal of a gone lease that fails.
    var mount = _mount()
    var lease = _lease(mount)
    makedirs(lease.dir() + "/container/inner")
    var sleeper = RecordingSleeper()
    lease.remove(sleeper)
    assert_false(exists(lease.dir()))
    assert_true(isdir(mount + "/actions"), "actions/ stays")
    lease.remove(sleeper)
    assert_equal(len(sleeper.slept), 0, "no pause when nothing is busy")
    _remove_tree(mount)


def test_a_lease_that_still_holds_a_file_is_not_removed_and_says_so() raises:
    # Catches a lease whose removal is reported done while its directory stays
    # (a cgroup with a file is one the kernel would not have removed).
    var mount = _mount()
    var lease = _lease(mount)
    lease.create(1000)
    var sleeper = RecordingSleeper()
    var failed = False
    try:
        lease.remove(sleeper)
    except e:
        failed = e.kind == CgroupErrorKind.REMOVE and e.path == lease.dir()
    assert_true(failed)
    assert_true(isdir(lease.dir()))
    assert_equal(len(sleeper.slept), 0, "a directory that is not empty is not busy")
    _remove_tree(mount)


struct RecordingChown(Chown, Movable):
    """A hand-over that records the paths it is given and fails at the
    `fail_at`th (1 for the first; 0 never)."""

    var calls: List[String]
    var fail_at: Int

    def __init__(out self, fail_at: Int = 0):
        self.calls = List[String]()
        self.fail_at = fail_at

    def chown(mut self, path: String, uid: UInt32, gid: UInt32) raises CgroupError:
        self.calls.append(path + " " + String(uid) + ":" + String(gid))
        if len(self.calls) == self.fail_at:
            raise CgroupError(CgroupErrorKind.WRITE, path.copy(), "refused")


def test_the_lease_is_given_to_the_job_user_file_by_file_and_stops_at_the_first_failure() raises:
    # Catches files handed over in another order, cgroup.kill handed over, and
    # a hand-over that goes on after one failed (the job would own part of a
    # lease).
    var mount = _mount()
    var lease = _lease(mount)
    var chown = RecordingChown()
    lease.hand_over(900, 901, chown)
    var dir = lease.dir()
    assert_equal(len(chown.calls), 4)
    assert_equal(chown.calls[0], dir + " 900:901")
    assert_equal(chown.calls[1], dir + "/cgroup.procs 900:901")
    assert_equal(chown.calls[2], dir + "/cgroup.threads 900:901")
    assert_equal(chown.calls[3], dir + "/cgroup.subtree_control 900:901")
    var stopping = RecordingChown(2)
    var failed = False
    try:
        lease.hand_over(900, 901, stopping)
    except e:
        failed = e.kind == CgroupErrorKind.WRITE and e.path == dir + "/cgroup.procs"
    assert_true(failed)
    assert_equal(len(stopping.calls), 2, "the third and fourth are not tried")
    _remove_tree(mount)


def test_the_helper_cgroup_is_kept_rewritten_and_given_to_the_job_user() raises:
    # Catches a helper cgroup recreated when it is there (the helpers running
    # in it are killed), a subtree_control left as found, a hand-over in
    # another order or that goes on after a failure, and a helper cgroup made
    # without its parent.
    var mount = _mount()
    var name = helpers_cgroup_name("/actions/")
    var dir = mount + name
    var chown = RecordingChown()
    make_helper_cgroup(mount, name, 900, 901, chown)
    assert_true(isdir(dir), "made when it is not there")
    assert_equal(_get(dir + "/cgroup.subtree_control"), "+cpu +memory +pids")
    assert_equal(len(chown.calls), 4)
    assert_equal(chown.calls[0], dir + " 900:901")
    assert_equal(chown.calls[3], dir + "/cgroup.subtree_control 900:901")
    _put(dir + "/kept", "x")
    _put(dir + "/cgroup.subtree_control", "+cpu")
    var again = RecordingChown()
    make_helper_cgroup(mount, name, 900, 901, again)
    assert_true(exists(dir + "/kept"), "a helper cgroup that is there is kept")
    assert_equal(_get(dir + "/cgroup.subtree_control"), "+cpu +memory +pids")
    var stopping = RecordingChown(1)
    var failed = False
    try:
        make_helper_cgroup(mount, name, 900, 901, stopping)
    except e:
        failed = e.kind == CgroupErrorKind.WRITE
    assert_true(failed)
    assert_equal(len(stopping.calls), 1)
    var lost = False
    try:
        var none = RecordingChown()
        make_helper_cgroup(mount, "/nowhere/actions/helpers", 1, 1, none)
    except e:
        lost = e.kind == CgroupErrorKind.MAKE
    assert_true(lost, "the parent must be there")
    _remove_tree(mount)


def test_the_agents_own_cgroup_procs_is_given_to_the_job_user() raises:
    # Catches crun (running as the job user) being unable to move its first
    # process out of the agent's cgroup, and a hand-over of more than
    # cgroup.procs.
    var mount = _mount()
    var chown = RecordingChown()
    give_root_files(mount, "/actions", 900, 901, chown)
    assert_equal(len(chown.calls), 1)
    assert_equal(chown.calls[0], mount + "/actions/cgroup.procs 900:901")
    _remove_tree(mount)


def test_a_path_is_given_without_following_a_link() raises:
    # Catches a hand-over that follows a link (what is given is not what was
    # opened, so a path replaced by a link gives away the link's target).
    var mount = _mount()
    _put(mount + "/file", "x")
    var ids = SystemChown()
    ids.chown(mount + "/file", geteuid(), getegid())
    symlink(mount + "/file", mount + "/link")
    var refused = False
    try:
        ids.chown(mount + "/link", geteuid(), getegid())
    except e:
        refused = e.kind == CgroupErrorKind.WRITE and "ELOOP" in e.detail
    assert_true(refused, "a link is refused, not followed")
    var missing = False
    try:
        hand_over_no_follow(mount + "/absent", geteuid(), getegid())
    except e:
        missing = e.kind == CgroupErrorKind.WRITE and "ENOENT" in e.detail
    assert_true(missing)
    hand_over_no_follow(mount + "/actions", geteuid(), getegid())
    _remove_tree(mount)


def main() raises:
    test_the_name_is_relative_to_the_mount_and_the_dir_is_under_it()
    test_the_files_the_job_user_and_the_agent_own_are_named_in_order()
    test_cpu_weight_is_a_hundred_per_core_within_range()
    test_a_tracked_memory_lease_has_no_memory_or_swap_limit_and_keeps_the_oom_group()
    test_a_lease_without_a_parent_is_not_made()
    test_a_lease_that_booked_half_a_core_has_no_cpu_ceiling_and_a_weight_of_half_a_core()
    test_two_leases_that_booked_one_and_three_cores_share_the_cores_one_to_three()
    test_a_tracked_memory_lease_that_booked_nothing_has_no_limits()
    test_an_operators_ceiling_holds_a_lease_beside_its_weight()
    test_kill_writes_one_to_cgroup_kill_and_a_failed_write_names_the_file()
    test_events_are_read_from_memory_events_or_fail_naming_it()
    test_memory_events_are_parsed_by_whole_key()
    test_a_kill_is_the_leases_only_when_its_own_cap_ran_the_oom_killer()
    test_the_peak_is_memory_peak_and_garbage_is_a_parse_error()
    test_the_backstop_count_is_the_parents_local_oom_count()
    test_no_oom_kill_is_no_outcome_and_unreadable_events_are_an_error()
    test_a_kill_at_the_leases_own_cap_reports_the_cap_and_the_peak()
    test_a_busy_node_kill_says_what_the_parents_backstop_did()
    test_a_busy_cgroup_is_killed_and_retried()
    test_retries_end_and_other_errors_are_returned_at_once()
    test_a_lease_is_removed_in_no_more_than_the_tries_and_pause_the_rust_has()
    test_removal_goes_deepest_first_and_reports_what_stays()
    test_a_listing_error_is_returned()
    test_a_cgroup_gone_before_its_rmdir_is_fine()
    test_remove_takes_the_lease_and_the_cgroups_below_it()
    test_a_lease_that_still_holds_a_file_is_not_removed_and_says_so()
    test_the_lease_is_given_to_the_job_user_file_by_file_and_stops_at_the_first_failure()
    test_the_helper_cgroup_is_kept_rewritten_and_given_to_the_job_user()
    test_the_agents_own_cgroup_procs_is_given_to_the_job_user()
    test_a_path_is_given_without_following_a_link()
    print("test_lease_cgroup: PASS")
