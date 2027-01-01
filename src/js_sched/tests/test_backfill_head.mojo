# =============================================================================
# test_backfill_head.mojo: backfill on a worker held for a blocked head, and on
# a held worker under placement by load: work after the holder in queue order is
# placed there only if it ends, with a minute to spare, by the holder's start
# time; its end reads the P90 of its key's wall minutes, cut to its max wall
# time. Every time is farm time fed to the scheduler.
#
# The port of crates/js-sched/tests/backfill_head.rs:
# `a_job_ending_before_the_heads_start_backfills_and_one_ending_after_does_not`,
# `without_whole_node_settings_a_heads_hold_takes_backfill_by_its_start`,
# `the_estimate_of_a_job_is_the_p90_of_its_key_not_its_life`,
# `a_job_that_fits_the_heads_start_is_still_held_to_the_load`,
# `a_head_starts_at_its_start_through_a_stream_of_backfill` and
# `a_blocked_heads_record_has_its_holds_start_and_the_backfill_around_it`.
#
# Differences from the Rust tests: a `Duration` is `UInt64` nanoseconds; the rigs
# are `js_sched.testing_load.Rig` and `js_sched.testing_backfill`; the curves of
# the Rust `Curves` fake are the scheduler's own `CurveBook`, set through
# `Rig.set_life`; the closure `keyed` is the function `_keyed`.
#
# Catches: a head's hold closed to all later work, or open to work that ends
# after the head's start time; a head's hold given no start time without
# whole-node settings; the backfill estimate read from the charge's expected life
# or from the max wall time alone instead of the raw P90; a job that fits the
# head's start placed whatever the load; a head delayed past its start by
# backfill; a blocked head's hold left out of the reservation records, or the
# backfill around it not counted.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.counters import Prediction
from js_sched.input import Request
from js_sched.reservation import ReservationEnd, ReservationEvent, ReservationRecord
from js_sched.scheduler.cancel import cancel_whole
from js_sched.scheduler.reservation_ops import recording_reservations, take_reservations
from js_sched.scheduler.view import head_hold, reservation
from js_sched.scheduler.whole_api import set_max_wall
from js_sched.testing_backfill import (
    backfilling,
    events_equal,
    events_of,
    head_node,
    head_on_b,
    small,
    ms_list,
)
from js_sched.testing_load import GIB, Rig, warm
from js_sched.testing_whole import secs, t, w
from js_types.sched import FarmTime, LeaseKind, OperationId, StartLease
from js_types.sched.usage import NodeLoad


def _is(got: Optional[String], name: String) -> Bool:
    return Bool(got) and got.value() == name


def _held_b(r: Rig, head: OperationId) -> Bool:
    var hold = head_hold(r.s, head)
    return Bool(hold) and hold.value() == w("b")


def test_a_job_ending_before_the_heads_start_backfills_and_one_ending_after_does_not() raises:
    var r = Rig.on()
    backfilling(r, True)
    var h = head_on_b(r, False)
    assert_true(not small(r, 40))
    assert_true(_is(small(r, 30), "b"))
    assert_true(_held_b(r, h.head))


def test_without_whole_node_settings_a_heads_hold_takes_backfill_by_its_start() raises:
    var r = Rig.on()
    backfilling(r, False)
    var h = head_on_b(r, True)
    assert_true(not small(r, 40))
    assert_true(_is(small(r, 30), "b"))
    assert_true(_held_b(r, h.head))


def _keyed(mut r: Rig, at: UInt64) raises -> Bool:
    """At `at` ms, submits an action of the key `five` that may run an hour and
    runs a round: whether it was placed."""
    r.ms = at
    _ = r.beat("a", Optional[NodeLoad]())
    var op = r.keyed("five", 1_000, GIB, warm(1_000, 0))
    set_max_wall(r.s, op, secs(3_600))
    for s in r.tick():
        if s.operation == op:
            return True
    return False


def test_the_estimate_of_a_job_is_the_p90_of_its_key_not_its_life() raises:
    var r = Rig.on()
    r.set_life("five", 5)
    backfilling(r, True)
    r.up("a", head_node())
    r.baseline("a")
    var first = r.action(1_000, GIB, Optional[Prediction](warm(1_000, 0)))
    set_max_wall(r.s, first, secs(600))
    assert_equal(len(r.tick()), 1)
    var request = r.request(LeaseKind.Action, 1_000, GIB)
    request.whole_worker = True
    var owner = r.submit(request^)
    assert_equal(len(r.tick()), 0)
    var held = reservation(r.s, owner)
    assert_true(Bool(held) and held.value() == w("a"))
    assert_true(_keyed(r, 240_000))
    assert_true(not _keyed(r, 240_001))


def test_a_job_that_fits_the_heads_start_is_still_held_to_the_load() raises:
    var r = Rig.on()
    backfilling(r, True)
    _ = head_on_b(r, False)
    var heavy = r.action(5_000, GIB, Optional[Prediction](warm(5_000, 0)))
    set_max_wall(r.s, heavy, secs(30))
    for s in r.tick():
        assert_true(s.operation != heavy)
    assert_true(_is(small(r, 30), "b"))


def test_a_head_starts_at_its_start_through_a_stream_of_backfill() raises:
    var r = Rig.on()
    backfilling(r, True)
    var h = head_on_b(r, False)
    var ran = List[StartLease]()
    var times = ms_list(1_000, 5_000, 9_000)
    for at in times:
        r.ms = at
        var op = r.action(1_000, GIB, Optional[Prediction](warm(1_000, 0)))
        set_max_wall(r.s, op, secs(30))
        var found = False
        for start in r.tick():
            if start.operation == op:
                assert_true(start.worker == w("b"))
                ran.append(start.copy())
                found = True
        assert_true(found, "backfilled")
    r.ms = 11_000
    assert_true(not small(r, 30))
    var ends = ms_list(31_000, 35_000, 39_000)
    for i in range(3):
        r.ms = ends[i]
        _ = r.beat("a", Optional[NodeLoad]())
        _ = r.beat("b", Optional[NodeLoad]())
        r.finish(ran[i])
        for s in r.tick():
            assert_true(s.operation != h.head)
    r.ms = 100_000
    _ = r.beat("a", Optional[NodeLoad]())
    _ = r.beat("b", Optional[NodeLoad]())
    for i in range(2):
        r.finish(h.on_b[i])
    var started = False
    for s in r.tick():
        if s.operation == h.head:
            assert_true(s.worker == w("b"))
            started = True
    assert_true(started)


def test_a_blocked_heads_record_has_its_holds_start_and_the_backfill_around_it() raises:
    var r = Rig.on()
    backfilling(r, True)
    recording_reservations(r.s)
    var h = head_on_b(r, False)
    assert_true(_is(small(r, 30), "b"))
    assert_equal(len(r.round(10_000)), 0)
    assert_true(_held_b(r, h.head))
    assert_equal(len(take_reservations(r.s)), 0)
    _ = cancel_whole(r.s, h.head)
    var record = ReservationRecord(
        operation=h.head,
        blocked_at=t(1_000),
        reserved_at=Optional[FarmTime](t(1_000)),
        estimated_start=Optional[FarmTime](t(100_000)),
        last_estimate=Optional[FarmTime](t(100_000)),
        moves=0,
        backfilled_core_seconds=10,
        ended_at=t(11_000),
        end=ReservationEnd.Cancelled(),
    )
    assert_true(
        events_equal(take_reservations(r.s), events_of(ReservationEvent.Ended(record^)))
    )


def main() raises:
    test_a_job_ending_before_the_heads_start_backfills_and_one_ending_after_does_not()
    test_without_whole_node_settings_a_heads_hold_takes_backfill_by_its_start()
    test_the_estimate_of_a_job_is_the_p90_of_its_key_not_its_life()
    test_a_job_that_fits_the_heads_start_is_still_held_to_the_load()
    test_a_head_starts_at_its_start_through_a_stream_of_backfill()
    test_a_blocked_heads_record_has_its_holds_start_and_the_backfill_around_it()
    print("test_backfill_head: PASS")
