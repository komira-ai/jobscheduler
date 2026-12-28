# =============================================================================
# test_open_files.mojo: the open-file budget of a Mac's jobs.
#
# Ports the tests of crates/js-mac-pool/tests/open_files.rs, in its order:
# each_slot_gets_its_share_of_half_the_table,
# the_sum_over_the_slots_never_passes_half_the_table,
# the_share_is_held_to_the_agents_own_hard_limit,
# the_share_is_held_to_the_kernels_per_process_cap,
# a_share_below_the_floor_is_refused_by_name, the_report_says_the_budget,
# the_sysctl_answer_reads_as_the_two_limits_or_is_refused_by_name,
# each_job_gets_its_slots_share_of_half_the_table_whatever_holds_each_process,
# the_jobs_shares_over_the_slots_never_pass_half_the_table and
# the_booked_table_is_half_the_table_with_one_job_held_to_what_setrlimit_takes.
#
# Differences from the Rust tests: a share is an `Optional[UInt64]` for the
# agent's hard limit, the slot count is a `NonZeroU32` made with `NonZeroU32.new`,
# and an error is caught in a helper that answers it as an `Optional`.
#
# Tests with no Rust counterpart: a_slot_count_of_zero_is_refused_by_name,
# a_bound_names_what_holds_the_share and
# a_number_with_a_plus_sign_reads_as_Rust_reads_it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import Bound, BudgetError, HostFiles, MIN_PER_PROCESS, NonZeroU32, OpenFiles, ParseError, ZeroSlots, budget


def _farm() -> HostFiles:
    """The limits of the Apple silicon Macs of the farm."""
    return HostFiles(UInt64(491520), UInt64(245760))


def _small() -> HostFiles:
    """The hosted runner's smaller table."""
    return HostFiles(UInt64(122880), UInt64(61440))


def _agent() -> Optional[UInt64]:
    """The hard limit the agent's plist gives it."""
    return Optional[UInt64](UInt64(65536))


def _none() -> Optional[UInt64]:
    return Optional[UInt64]()


def _slots(count: Int) raises -> NonZeroU32:
    return NonZeroU32.new(UInt32(count))


def _got(host: HostFiles, agent: Optional[UInt64], count: Int) raises -> OpenFiles:
    return budget(host, agent, _slots(count))


def _refusal(host: HostFiles, agent: Optional[UInt64], count: Int) raises -> BudgetError:
    """The refusal of the budget; fails the test when there is none."""
    var slots = _slots(count)
    try:
        _ = budget(host, agent, slots)
    except e:
        return e^
    raise Error("the budget was given")


def _is_refused(host: HostFiles, agent: Optional[UInt64], count: Int) raises -> Bool:
    var slots = _slots(count)
    try:
        _ = budget(host, agent, slots)
    except:
        return True
    return False


def _parse_refusal(text: String) -> Optional[ParseError]:
    try:
        _ = HostFiles.parse(text)
    except e:
        return Optional[ParseError](e^)
    return None


def test_each_slot_gets_its_share_of_half_the_table() raises:
    var got = _got(_farm(), _agent(), 100)
    assert_equal(got.per_process(), UInt64(2457))
    assert_true(got.bound() == Bound.Share)
    assert_true(got.slots() == _slots(100))
    assert_equal(got.jobs_total(), UInt64(245700))
    assert_equal(got.host_keeps(), UInt64(245820))


def test_the_sum_over_the_slots_never_passes_half_the_table() raises:
    var hosts = List[HostFiles]()
    hosts.append(_farm())
    hosts.append(_small())
    for h in range(len(hosts)):
        var host = hosts[h].copy()
        for count in range(1, 4001):
            if _is_refused(host, _agent(), count):
                var refused = _refusal(host, _agent(), count)
                assert_equal(refused.per_process, host.max_files // 2 // UInt64(count))
                assert_true(refused.per_process < MIN_PER_PROCESS)
            else:
                var got = _got(host, _agent(), count)
                assert_true(got.jobs_total() <= host.max_files // 2)
                assert_equal(got.jobs_total(), got.per_process() * UInt64(count))
                assert_true(got.per_process() >= MIN_PER_PROCESS)


def test_the_share_is_held_to_the_agents_own_hard_limit() raises:
    var got = _got(_farm(), _agent(), 1)
    assert_equal(got.per_process(), UInt64(65536))
    assert_true(got.bound() == Bound.Agent)
    assert_equal(got.jobs_total(), UInt64(65536))
    # An agent limit equal to the share or to the per-process cap holds nothing: the share, or the cap, is named.
    var equal = _got(_farm(), Optional[UInt64](UInt64(61440)), 4)
    assert_equal(equal.per_process(), UInt64(61440))
    assert_true(equal.bound() == Bound.Share)
    var capped = HostFiles(_farm().max_files, UInt64(10240))
    var at_cap = _got(capped, Optional[UInt64](UInt64(10240)), 1)
    assert_equal(at_cap.per_process(), UInt64(10240))
    assert_true(at_cap.bound() == Bound.PerProcess)


def test_the_share_is_held_to_the_kernels_per_process_cap() raises:
    var capped = HostFiles(_farm().max_files, UInt64(10240))
    var got = _got(capped, _none(), 2)
    assert_equal(got.per_process(), UInt64(10240))
    assert_true(got.bound() == Bound.PerProcess)
    var share = _got(_farm(), _none(), 4)
    assert_equal(share.per_process(), UInt64(61440))
    assert_true(share.bound() == Bound.Share)
    var one = _got(_farm(), _none(), 1)
    assert_equal(one.per_process(), UInt64(245760))
    assert_true(one.bound() == Bound.Share)


def test_a_share_below_the_floor_is_refused_by_name() raises:
    var refused = _refusal(_farm(), _agent(), 961)
    assert_true(refused == BudgetError(UInt64(255), Bound.Share, _slots(961), UInt64(491520)))
    assert_equal(
        String(refused),
        "961 slots leave each process of a job 255 open files (the slots' share of half of kern.maxfiles 491520),"
        " below the 256 launchd gives a program: give fewer slots",
    )
    var low_cap = HostFiles(_farm().max_files, UInt64(100))
    assert_equal(
        String(_refusal(low_cap, _agent(), 1)),
        "1 slots leave each process of a job 100 open files (kern.maxfilesperproc), below the 256 launchd gives a"
        " program: give fewer slots",
    )
    assert_equal(
        String(_refusal(_farm(), Optional[UInt64](UInt64(255)), 1)),
        "1 slots leave each process of a job 255 open files (the agent's own hard limit), below the 256 launchd"
        " gives a program: give fewer slots",
    )
    var empty = HostFiles(UInt64(0), UInt64(0))
    var nothing = _refusal(empty, _none(), 1)
    assert_equal(nothing.per_process, UInt64(0))


def test_the_report_says_the_budget() raises:
    assert_equal(
        String(_got(_farm(), _agent(), 100)),
        "2457 open files for each process of a job (RLIMIT_NOFILE, soft and hard), held by the slots' share of"
        " half of kern.maxfiles: 100 slots x 2457 = 245700 of kern.maxfiles 491520; the host keeps 245820",
    )
    assert_equal(
        String(_got(_farm(), _agent(), 1)),
        "65536 open files for each process of a job (RLIMIT_NOFILE, soft and hard), held by the agent's own hard"
        " limit: 1 slots x 65536 = 65536 of kern.maxfiles 491520; the host keeps 425984",
    )


def test_the_sysctl_answer_reads_as_the_two_limits_or_is_refused_by_name() raises:
    assert_true(HostFiles.parse("491520\n245760\n") == _farm())
    assert_true(HostFiles.parse(" 491520 \n245760") == _farm())
    var bad = List[String]()
    bad.append("491520\n")
    bad.append("491520\n245760\n1\n")
    bad.append("many\n245760\n")
    bad.append("-1\n245760\n")
    bad.append("")
    for i in range(len(bad)):
        var refused = _parse_refusal(bad[i])
        assert_true(Bool(refused), bad[i])
        assert_true(refused.value() == ParseError(bad[i]), bad[i])
    assert_equal(
        String(_parse_refusal("491520\n").value()),
        'not kern.maxfiles and kern.maxfilesperproc, two numbers on two lines: "491520\\n"',
    )


def test_each_job_gets_its_slots_share_of_half_the_table_whatever_holds_each_process() raises:
    var farm_100 = _got(_farm(), _agent(), 100)
    assert_equal(farm_100.per_process(), UInt64(2457))
    assert_equal(farm_100.per_job(), UInt64(2457))
    var farm_1 = _got(_farm(), _agent(), 1)
    assert_equal(farm_1.per_process(), UInt64(65536))
    assert_equal(farm_1.per_job(), UInt64(245760))
    var unheld = _got(_farm(), _none(), 1)
    assert_equal(unheld.per_process(), UInt64(245760))
    assert_equal(unheld.per_job(), UInt64(245760))
    var runner = _got(_small(), _agent(), 1)
    assert_equal(runner.per_process(), UInt64(61440))
    assert_equal(runner.per_job(), UInt64(61440))


def test_the_jobs_shares_over_the_slots_never_pass_half_the_table() raises:
    var hosts = List[HostFiles]()
    hosts.append(_farm())
    hosts.append(_small())
    for h in range(len(hosts)):
        var host = hosts[h].copy()
        for count in range(1, 4001):
            if _is_refused(host, _agent(), count):
                continue
            var got = _got(host, _agent(), count)
            assert_true(got.per_job() * UInt64(count) <= host.max_files // 2)
            assert_true(got.per_job() >= got.per_process())


def test_the_booked_table_is_half_the_table_with_one_job_held_to_what_setrlimit_takes() raises:
    var got = _got(_farm(), _agent(), 100)
    assert_equal(got.jobs_budget(), UInt64(245760))
    assert_equal(got.most_per_job(), UInt64(65536))
    assert_equal(got.per_process(), UInt64(2457))
    var unheld = _got(_farm(), _none(), 100)
    assert_equal(unheld.most_per_job(), UInt64(245760))
    var small = _got(_small(), _none(), 10)
    assert_equal(small.jobs_budget(), UInt64(61440))
    assert_equal(small.most_per_job(), UInt64(61440))
    var wide = HostFiles(UInt64(1000), UInt64(900))
    var half = _got(wide, _none(), 1)
    assert_equal(half.jobs_budget(), UInt64(500))
    assert_equal(half.most_per_job(), UInt64(500))


def test_a_slot_count_of_zero_is_refused_by_name() raises:
    var message = String()
    try:
        _ = NonZeroU32.new(UInt32(0))
    except e:
        message = String(e)
    assert_equal(message, "the slot count is zero")
    assert_true(ZeroSlots() == ZeroSlots())
    assert_equal(_slots(7).get(), UInt32(7))


def test_a_bound_names_what_holds_the_share() raises:
    assert_equal(String(Bound.Share), "the slots' share of half of kern.maxfiles")
    assert_equal(String(Bound.PerProcess), "kern.maxfilesperproc")
    assert_equal(String(Bound.Agent), "the agent's own hard limit")
    assert_true(Bound.Share != Bound.Agent)
    assert_true(Bound.PerProcess != Bound.Share)
    assert_equal(MIN_PER_PROCESS, UInt64(256))


def test_a_number_with_a_plus_sign_reads_as_Rust_reads_it() raises:
    var plus = HostFiles.parse("+491520\n+245760\n")
    assert_true(plus == _farm())
    # A lone sign and a number that overflows 64 bits are not numbers.
    assert_true(Bool(_parse_refusal("+\n1\n")))
    assert_true(Bool(_parse_refusal("99999999999999999999999\n1\n")))
    assert_true(Bool(_parse_refusal("18446744073709551616\n1\n")))
    var top = HostFiles.parse("18446744073709551615\n0\n")
    assert_equal(top.max_files, ~UInt64(0))
    assert_equal(top.max_files_per_proc, UInt64(0))


def main() raises:
    test_each_slot_gets_its_share_of_half_the_table()
    test_the_sum_over_the_slots_never_passes_half_the_table()
    test_the_share_is_held_to_the_agents_own_hard_limit()
    test_the_share_is_held_to_the_kernels_per_process_cap()
    test_a_share_below_the_floor_is_refused_by_name()
    test_the_report_says_the_budget()
    test_the_sysctl_answer_reads_as_the_two_limits_or_is_refused_by_name()
    test_each_job_gets_its_slots_share_of_half_the_table_whatever_holds_each_process()
    test_the_jobs_shares_over_the_slots_never_pass_half_the_table()
    test_the_booked_table_is_half_the_table_with_one_job_held_to_what_setrlimit_takes()
    test_a_slot_count_of_zero_is_refused_by_name()
    test_a_bound_names_what_holds_the_share()
    test_a_number_with_a_plus_sign_reads_as_Rust_reads_it()
    print("test_open_files: PASS")
