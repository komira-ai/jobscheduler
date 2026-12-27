# =============================================================================
# test_admission_plausible.mojo: whether a worker's CPU signal can be believed.
#
# Ports the 12 tests of crates/js-sched/src/admission/plausible_tests.rs under
# their Rust names, in Rust order: the comparison's threshold, a span short of
# sixty core-seconds, the span extending back, leases at the edges of a span, a
# span of at most an hour, CPU time that arrives late, a lease with no
# admission time, a mark that holds through unchecked windows, the idle rule,
# a lease inside a window, a new session, and a worker with no reading. The
# Rust tests read the private fields of `Check` (`marks`, `runs`,
# `awaiting`, `idle_high`); the Mojo tests assert the same facts through the
# public methods (`late_cpu` answering whether a lease is awaited, the verdict
# of later windows). Then tests of what those leave unrun: the constants, a
# fresh check, `Mark` equality field by field, a late report of a lease that
# was never awaited, the runs and awaited leases that pruning lets go of, a
# counter that goes backwards, a monotonic clock that goes backwards, and the
# saturation of the unchecked time and of the lease sum, a second end of an
# awaited lease, and a window with no reading before it.
#
# Catches: a comparison threshold off by one, a span below sixty core-seconds
# compared, a span past an hour, a lease counted at the edge of a span, a late
# report counted from the wrong time, a recovered lease counted, a mark
# cleared or counted twice, an idle rule that marks early or never clears, a
# new session that keeps old readings or clears a mark, a lease kept on a
# worker with no reading, and an overflow that wraps instead of saturating.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.counters import LoadCounters
from js_sched.admission.plausible import (
    IDLE_HIGH_WINDOWS,
    SPAN_CPU_USEC,
    SPAN_MAX_USEC,
    Check,
    Mark,
)
from js_types.sched import FarmTime, LeaseId

comptime W_USEC: UInt64 = 5_000_000
comptime CORE_SEC: UInt64 = 1_000_000
comptime U64_MAX: UInt64 = 0xFFFF_FFFF_FFFF_FFFF


def _at(i: UInt64) -> FarmTime:
    return FarmTime.from_millis(i * 5_000)


def _between(i: UInt64) -> FarmTime:
    return FarmTime.from_millis(i * 5_000 + 2_500)


def _lease(n: UInt64) -> LeaseId:
    return LeaseId.new(1, n)


def _t(t: FarmTime) -> Optional[FarmTime]:
    return Optional[FarmTime](t)


def _no_t() -> Optional[FarmTime]:
    return Optional[FarmTime]()


def _c(c: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](c)


def _no_c() -> Optional[UInt64]:
    return Optional[UInt64]()


struct Rig(Movable):
    var check: Check
    var counters: LoadCounters
    var next: UInt64

    def __init__(out self):
        self.check = Check()
        self.check.baseline(Mark.new(_at(0), 0, 0), False)
        self.counters = LoadCounters()
        self.next = 1

    def read(mut self, cpu: UInt64, busy: UInt32, held: Bool):
        var i = self.next
        self.next += 1
        var mark = Mark.new(_at(i), i * W_USEC, cpu)
        self.check.window(mark, busy, 16_000, held, self.counters)

    def ran(mut self, n: UInt64, frm: UInt64, to: UInt64, cpu: UInt64):
        self.check.ended(_lease(n), _t(_between(frm)), _c(cpu), _between(to))


# Catches: the comparison's threshold off by one either way (half the sum
# agrees, a microsecond less is implausible), or the growth compared with the
# whole sum.
def test_growth_of_half_the_lease_cpu_agrees_and_a_microsecond_less_does_not() raises:
    var r = Rig()
    r.ran(1, 0, 1, 60 * CORE_SEC)
    r.read(10 * CORE_SEC, 0, False)
    r.read(30 * CORE_SEC, 0, False)
    assert_false(r.check.implausible())
    assert_equal(r.counters.signal_checked_windows, 1)
    assert_equal(r.counters.signal_unchecked_windows, 1)

    var r2 = Rig()
    r2.ran(1, 0, 1, 60 * CORE_SEC)
    r2.read(10 * CORE_SEC, 0, False)
    r2.read(30 * CORE_SEC - 1, 0, False)
    assert_true(r2.check.implausible())
    assert_true(r2.check.lease_cpu_implausible())
    assert_false(r2.check.idle_implausible())
    assert_equal(r2.counters.signal_implausible_lease_cpu, 1)


# Catches: a span compared below 60 core-seconds (a microsecond short is
# unchecked, not failed, however little the counter grew), and the unchecked
# time not counted.
def test_a_span_short_of_sixty_core_seconds_is_unchecked_and_its_time_counted() raises:
    var r = Rig()
    r.ran(1, 0, 1, 60 * CORE_SEC - 1)
    r.read(0, 0, False)
    r.read(0, 0, False)
    assert_false(r.check.implausible())
    assert_equal(r.counters.signal_checked_windows, 0)
    assert_equal(r.counters.signal_unchecked_windows, 2)
    assert_equal(r.counters.signal_unchecked_usec, 2 * W_USEC)
    assert_equal(r.check.unchecked_usec(), 2 * W_USEC)


# Catches: the span not extended back window by window (only the newest window
# compared, which holds too little), or extended past the nearest mark that
# holds 60 core-seconds (the growth taken from too early a mark, which a stuck
# counter's early growth hides).
def test_the_span_extends_back_to_the_nearest_reading_that_holds_sixty_core_seconds() raises:
    var r = Rig()
    # The counter grows 100 core-seconds in the first window and is stuck after.
    r.read(100 * CORE_SEC, 0, False)
    r.ran(1, 1, 2, 30 * CORE_SEC)
    r.ran(2, 2, 3, 30 * CORE_SEC)
    r.read(100 * CORE_SEC, 0, False)
    r.read(100 * CORE_SEC, 0, False)
    assert_false(r.check.implausible())
    r.read(100 * CORE_SEC, 0, False)
    # From window 1 the span holds both leases (60) and the counter grew by 0;
    # from window 0 it grew by 100, which would agree.
    assert_true(r.check.implausible())
    assert_equal(r.counters.signal_unchecked_windows, 3)
    assert_equal(r.check.unchecked_usec(), 0)


# Catches: a lease counted in a span when it was admitted the moment the span's
# first reading arrived (its run may have begun before the reading: a long
# lease's CPU would land in a short span and fail a healthy node), and a lease
# that ended the very moment the newest reading arrived counted in that span.
def test_only_leases_admitted_after_the_first_reading_and_ended_before_the_newest_count() raises:
    var r = Rig()
    # 800 core-seconds, admitted the moment the baseline arrived; a counter that
    # grows 5 core-seconds a window.
    r.check.ended(
        _lease(1), _t(FarmTime.from_millis(0)), _c(800 * CORE_SEC), _between(1)
    )
    r.read(5 * CORE_SEC, 0, False)
    r.read(10 * CORE_SEC, 0, False)
    assert_false(r.check.implausible())
    assert_equal(r.counters.signal_checked_windows, 0)

    var r2 = Rig()
    r2.read(0, 0, False)
    # Ended the moment window 3 arrived.
    r2.check.ended(_lease(2), _t(_between(1)), _c(60 * CORE_SEC), _at(3))
    r2.read(0, 0, False)
    r2.read(0, 0, False)
    assert_equal(r2.counters.signal_checked_windows, 0)
    r2.read(0, 0, False)
    assert_true(r2.check.implausible())


# Catches: a span longer than an hour (a lease admitted after a reading more
# than an hour before the newest is compared), and readings or leases kept past
# it.
def test_a_span_is_at_most_an_hour_of_the_agents_clock() raises:
    var check = Check()
    var counters = LoadCounters()
    var hour = SPAN_MAX_USEC
    check.baseline(Mark.new(FarmTime.from_millis(0), 0, 0), False)
    check.ended(
        _lease(1),
        _t(FarmTime.from_millis(1)),
        _c(60 * CORE_SEC),
        FarmTime.from_millis(2),
    )
    # Exactly an hour after the baseline: the span from it is an hour long, and
    # counts.
    var probe = check.copy()
    probe.window(
        Mark.new(FarmTime.from_millis(3_600_000), hour, 0),
        0,
        16_000,
        False,
        counters,
    )
    assert_true(probe.implausible())
    assert_equal(counters.signal_checked_windows, 1)
    # A microsecond more: the baseline is let go, and the lease with it.
    check.window(
        Mark.new(FarmTime.from_millis(3_600_000), hour + 1, 0),
        0,
        16_000,
        False,
        counters,
    )
    assert_false(check.implausible())
    assert_equal(counters.signal_checked_windows, 1)


# Catches: a lease that left the ledger before its CPU time arrived never
# counted, or counted as ended when it left rather than when its CPU arrived (a
# run whose CPU is reported after the next reading must wait for the one
# after), a second report of it counted again, and a report for a lease the
# check does not wait for taken.
def test_cpu_time_that_arrives_after_the_lease_ended_counts_from_its_arrival() raises:
    var r = Rig()
    r.check.ended(_lease(1), _t(_between(0)), _no_c(), _between(0))
    r.read(0, 0, False)
    assert_true(r.check.late_cpu(_lease(1), 60 * CORE_SEC, _at(2)))
    assert_false(r.check.late_cpu(_lease(1), 60 * CORE_SEC, _at(2)))
    assert_false(r.check.late_cpu(_lease(9), 60 * CORE_SEC, _at(2)))
    # It arrived at the moment window 2 did: not before it.
    r.read(0, 0, False)
    assert_false(r.check.implausible())
    r.read(0, 0, False)
    assert_true(r.check.implausible())


# Catches: a recovered lease (no admission time: its run may have started long
# before the span) counted.
def test_a_lease_with_no_admission_time_is_not_counted() raises:
    var r = Rig()
    r.check.ended(_lease(1), _no_t(), _c(600 * CORE_SEC), _between(0))
    r.check.ended(_lease(2), _no_t(), _no_c(), _between(0))
    assert_false(r.check.late_cpu(_lease(2), 600 * CORE_SEC, _between(0)))
    r.read(0, 0, False)
    r.read(0, 0, False)
    assert_false(r.check.implausible())
    assert_equal(r.counters.signal_checked_windows, 0)


# Catches: a mark never cleared once the counter agrees again, cleared by a
# window that compares nothing, or counted again while it stands; and the
# unchecked time not reset by a window that was checked.
def test_a_mark_holds_through_unchecked_windows_and_clears_when_the_counter_agrees() raises:
    var r = Rig()
    r.ran(1, 0, 1, 60 * CORE_SEC)
    r.read(0, 0, False)
    r.read(0, 0, False)
    assert_true(r.check.implausible())
    r.read(0, 0, False)
    assert_equal(r.counters.signal_implausible_lease_cpu, 1)
    # The baseline and lease 1 drop out after an hour; windows with nothing to
    # compare.
    var i = r.next
    var cpu: UInt64 = 0
    while i * W_USEC <= SPAN_MAX_USEC + W_USEC:
        r.check.window(
            Mark.new(_at(i), i * W_USEC, cpu), 0, 16_000, False, r.counters
        )
        i += 1
    assert_true(r.check.implausible())
    assert_true(r.check.unchecked_usec() > 0)
    # A lease whose CPU the counter now shows.
    r.check.ended(
        _lease(2), _t(_between(i - 1)), _c(60 * CORE_SEC), _between(i)
    )
    cpu += 60 * CORE_SEC
    for _ in range(2):
        i += 1
        r.check.window(
            Mark.new(_at(i), i * W_USEC, cpu), 0, 16_000, False, r.counters
        )
    assert_false(r.check.implausible())
    assert_equal(r.check.unchecked_usec(), 0)


# Catches: the idle rule marking before the third window, or at exactly half
# the cores ("more than half"); a window with a lease not ending the run; an
# idle window at half or below not clearing the mark; and a mark counted again
# while it stands.
def test_an_idle_worker_over_half_its_cores_for_three_windows_is_marked() raises:
    var r = Rig()
    r.read(0, 8_001, False)
    r.read(0, 8_001, False)
    assert_false(r.check.implausible())
    r.read(0, 8_001, False)
    assert_true(r.check.idle_implausible())
    assert_false(r.check.lease_cpu_implausible())
    r.read(0, 16_000, False)
    assert_equal(r.counters.signal_implausible_idle, 1)
    # A window with a lease says nothing about the mark.
    r.check.lease_present()
    r.read(0, 0, False)
    assert_true(r.check.implausible())
    r.read(0, 8_000, False)
    assert_false(r.check.implausible())

    # Two high, a busy window, two high: no run of three.
    var r2 = Rig()
    r2.read(0, 9_000, False)
    r2.read(0, 9_000, True)
    r2.read(0, 9_000, False)
    r2.read(0, 9_000, False)
    r2.read(0, 9_000, False)
    assert_false(r2.check.implausible())
    r2.read(0, 9_000, False)
    assert_true(r2.check.implausible())


# Catches: a window idle at both readings counted idle though a lease was placed
# and ended inside it, and a worker with no cores marked by the idle rule.
def test_a_lease_inside_a_window_makes_it_not_idle_and_no_cores_marks_nothing() raises:
    var r = Rig()
    for _ in range(3):
        r.check.lease_present()
        r.read(0, 9_000, False)
    assert_false(r.check.implausible())

    var check = Check()
    var counters = LoadCounters()
    check.baseline(Mark.new(_at(0), 0, 0), False)
    for i in range(1, 4):
        var n = UInt64(i)
        check.window(Mark.new(_at(n), n * W_USEC, 0), 1, 0, False, counters)
    assert_false(check.implausible())


# Catches: a new session that keeps the old session's readings or leases (its
# counter started again, so a span across sessions compares two counters),
# clears a mark (a restarted agent believed at once), or keeps the idle run.
def test_a_new_session_starts_the_spans_again_and_keeps_the_mark() raises:
    var r = Rig()
    r.ran(1, 0, 1, 60 * CORE_SEC)
    r.check.ended(_lease(2), _t(_between(0)), _no_c(), _between(1))
    r.read(0, 0, False)
    r.read(0, 0, False)
    assert_true(r.check.implausible())
    r.read(0, 9_000, False)
    r.read(0, 9_000, False)
    r.check.new_session()
    # The awaited lease is forgotten.
    assert_false(r.check.late_cpu(_lease(2), 60 * CORE_SEC, _between(5)))
    assert_true(r.check.implausible())
    # The idle run starts again: two high windows after the new baseline do not
    # mark (with a run of two kept, the first would).
    r.check.baseline(Mark.new(_at(10), 10 * W_USEC, 0), False)
    var counters = LoadCounters()
    r.check.window(Mark.new(_at(11), 11 * W_USEC, 0), 9_000, 16_000, False, counters)
    assert_equal(counters.signal_implausible_idle, 0)
    # No reading of the old session is left: the first window of the new one
    # holds no lease, so it compares nothing.
    assert_equal(counters.signal_checked_windows, 0)
    assert_equal(counters.signal_unchecked_windows, 1)


# Catches: a worker with no accepted reading (one that sends none, or whose
# readings are all dropped) keeping every lease that ends on it, which nothing
# would ever let go.
def test_a_worker_with_no_reading_keeps_no_lease() raises:
    var check = Check()
    check.ended(_lease(1), _t(_between(0)), _c(60 * CORE_SEC), _between(1))
    check.ended(_lease(2), _t(_between(0)), _no_c(), _between(1))
    assert_false(check.late_cpu(_lease(2), 60 * CORE_SEC, _between(2)))
    var counters = LoadCounters()
    check.baseline(Mark.new(_at(2), 2 * W_USEC, 0), False)
    check.window(Mark.new(_at(3), 3 * W_USEC, 0), 0, 16_000, False, counters)
    assert_equal(counters.signal_checked_windows, 0)
    assert_false(check.implausible())


# Catches: constants changed from the design's sixty core-seconds, an hour, and
# three windows.
def test_the_constants_are_sixty_core_seconds_an_hour_and_three_windows() raises:
    assert_equal(SPAN_CPU_USEC, 60_000_000)
    assert_equal(SPAN_MAX_USEC, 3_600_000_000)
    assert_equal(IDLE_HIGH_WINDOWS, 3)


# Catches: a fresh check that starts marked, or with unchecked time.
def test_a_fresh_check_is_plausible_with_no_unchecked_time() raises:
    var check = Check()
    assert_false(check.implausible())
    assert_false(check.lease_cpu_implausible())
    assert_false(check.idle_implausible())
    assert_equal(check.unchecked_usec(), 0)


# Catches: Mark equality that ignores one of its three fields, or that is never
# equal.
def test_marks_are_equal_only_when_every_field_is() raises:
    var a = Mark.new(_at(1), 5, 7)
    assert_true(a == Mark.new(_at(1), 5, 7))
    assert_false(a == Mark.new(_at(2), 5, 7))
    assert_false(a == Mark.new(_at(1), 6, 7))
    assert_true(a != Mark.new(_at(1), 6, 7))
    assert_false(a != Mark.new(_at(1), 5, 7))
    assert_false(a == Mark.new(_at(1), 5, 8))


# Catches: a late report for a lease that left no admission time or no mark
# creating a run, and a late report of a lease whose CPU was already known
# taken as awaited.
def test_a_late_report_is_taken_only_for_an_awaited_lease() raises:
    var r = Rig()
    r.ran(1, 0, 1, 10 * CORE_SEC)
    assert_false(r.check.late_cpu(_lease(1), 60 * CORE_SEC, _between(2)))
    r.check.ended(_lease(2), _t(_between(0)), _no_c(), _between(1))
    assert_true(r.check.late_cpu(_lease(2), 60 * CORE_SEC, _at(3)))


# Catches: pruning that keeps an awaited lease admitted at or before the
# oldest kept mark, or lets go of one admitted after it.
def test_pruning_lets_go_of_runs_and_awaited_leases_admitted_before_the_oldest_mark() raises:
    var check = Check()
    var counters = LoadCounters()
    check.baseline(Mark.new(_at(0), 0, 0), False)
    # Admitted before the second mark (at 5 s) and after it.
    check.ended(_lease(1), _t(FarmTime.from_millis(1_000)), _no_c(), _at(1))
    check.ended(_lease(2), _t(FarmTime.from_millis(6_000)), _no_c(), _at(2))
    check.ended(
        _lease(3), _t(FarmTime.from_millis(1_000)), _c(60 * CORE_SEC), _at(1)
    )
    check.ended(
        _lease(4), _t(FarmTime.from_millis(5_000)), _c(60 * CORE_SEC), _at(1)
    )
    check.window(Mark.new(_at(1), 5_000_000, 0), 0, 16_000, False, counters)
    # The newest reading is an hour and a microsecond after the baseline: the
    # baseline is let go, the second mark (at 5 s) stays.
    check.window(
        Mark.new(_at(2), SPAN_MAX_USEC + 1, 0), 0, 16_000, False, counters
    )
    # Leases admitted at or before the oldest kept mark are gone; one admitted
    # after it is still awaited.
    assert_false(check.late_cpu(_lease(1), 1, _at(3)))
    assert_true(check.late_cpu(_lease(2), 1, _at(3)))
    assert_false(check.implausible())


# Catches: a counter that goes backwards (a restart the session did not
# announce) read as huge growth through an unsigned wrap, so the signal is
# believed when it should not be.
def test_a_counter_that_goes_backwards_grows_by_nothing() raises:
    var r = Rig()
    r.read(500 * CORE_SEC, 0, False)
    r.ran(1, 1, 2, 60 * CORE_SEC)
    r.read(10 * CORE_SEC, 0, False)
    r.read(0, 0, False)
    assert_true(r.check.lease_cpu_implausible())
    assert_equal(r.counters.signal_implausible_lease_cpu, 1)


# Catches: an agent clock that goes backwards making an unsigned wrap of the
# window's length, and the unchecked time of such windows not saturating at
# the top of the range.
def test_the_unchecked_time_saturates_and_a_backward_clock_adds_nothing() raises:
    var check = Check()
    var counters = LoadCounters()
    check.baseline(Mark.new(_at(0), 0, 0), False)
    check.window(Mark.new(_at(1), U64_MAX, 0), 0, 16_000, False, counters)
    assert_equal(check.unchecked_usec(), U64_MAX)
    check.window(Mark.new(_at(2), 0, 0), 0, 16_000, False, counters)
    assert_equal(check.unchecked_usec(), U64_MAX)
    assert_equal(counters.signal_unchecked_usec, U64_MAX)
    check.window(Mark.new(_at(3), U64_MAX, 0), 0, 16_000, False, counters)
    assert_equal(check.unchecked_usec(), U64_MAX)
    assert_equal(counters.signal_unchecked_usec, U64_MAX)
    assert_equal(counters.signal_unchecked_windows, 3)
    assert_equal(counters.signal_checked_windows, 0)


# Catches: a sum of leases' CPU that wraps past the top of the range and so
# falls below the threshold, leaving a span unchecked that holds far more than
# sixty core-seconds.
def test_the_sum_of_lease_cpu_saturates() raises:
    var r = Rig()
    r.ran(1, 0, 1, U64_MAX)
    r.ran(2, 0, 1, U64_MAX)
    r.ran(3, 0, 1, 2)
    r.read(0, 0, False)
    r.read(0, 0, False)
    assert_true(r.check.lease_cpu_implausible())
    assert_equal(r.counters.signal_checked_windows, 1)


# Catches: a second end of an awaited lease kept as a second entry (a late
# report taken twice), or the first admission time kept instead of the later
# one (the run counted from the wrong mark, so a counter that stopped growing
# is believed).
def test_a_second_end_of_an_awaited_lease_replaces_the_first() raises:
    var r = Rig()
    r.check.ended(_lease(1), _t(_between(0)), _no_c(), _between(0))
    r.check.ended(_lease(1), _t(_between(1)), _no_c(), _between(1))
    r.read(100 * CORE_SEC, 0, False)
    r.read(100 * CORE_SEC, 0, False)
    r.read(100 * CORE_SEC, 0, False)
    assert_true(r.check.late_cpu(_lease(1), 60 * CORE_SEC, _at(3)))
    assert_false(r.check.late_cpu(_lease(1), 60 * CORE_SEC, _at(3)))
    r.read(100 * CORE_SEC, 0, False)
    assert_true(r.check.lease_cpu_implausible())
    assert_equal(r.counters.signal_checked_windows, 1)


# Catches: a window with no reading before it (no baseline) reading a length
# from nothing, so unchecked time is counted that no span holds.
def test_a_window_with_no_earlier_reading_is_unchecked_with_no_length() raises:
    var check = Check()
    var counters = LoadCounters()
    check.window(Mark.new(_at(1), 9 * W_USEC, 0), 0, 16_000, False, counters)
    assert_equal(check.unchecked_usec(), 0)
    assert_equal(counters.signal_unchecked_windows, 1)
    assert_equal(counters.signal_unchecked_usec, 0)
    assert_false(check.implausible())


def main() raises:
    test_growth_of_half_the_lease_cpu_agrees_and_a_microsecond_less_does_not()
    test_a_span_short_of_sixty_core_seconds_is_unchecked_and_its_time_counted()
    test_the_span_extends_back_to_the_nearest_reading_that_holds_sixty_core_seconds()
    test_only_leases_admitted_after_the_first_reading_and_ended_before_the_newest_count()
    test_a_span_is_at_most_an_hour_of_the_agents_clock()
    test_cpu_time_that_arrives_after_the_lease_ended_counts_from_its_arrival()
    test_a_lease_with_no_admission_time_is_not_counted()
    test_a_mark_holds_through_unchecked_windows_and_clears_when_the_counter_agrees()
    test_an_idle_worker_over_half_its_cores_for_three_windows_is_marked()
    test_a_lease_inside_a_window_makes_it_not_idle_and_no_cores_marks_nothing()
    test_a_new_session_starts_the_spans_again_and_keeps_the_mark()
    test_a_worker_with_no_reading_keeps_no_lease()
    test_the_constants_are_sixty_core_seconds_an_hour_and_three_windows()
    test_a_fresh_check_is_plausible_with_no_unchecked_time()
    test_marks_are_equal_only_when_every_field_is()
    test_a_late_report_is_taken_only_for_an_awaited_lease()
    test_pruning_lets_go_of_runs_and_awaited_leases_admitted_before_the_oldest_mark()
    test_a_counter_that_goes_backwards_grows_by_nothing()
    test_the_unchecked_time_saturates_and_a_backward_clock_adds_nothing()
    test_the_sum_of_lease_cpu_saturates()
    test_a_second_end_of_an_awaited_lease_replaces_the_first()
    test_a_window_with_no_earlier_reading_is_unchecked_with_no_length()
    print("test_admission_plausible: PASS")
