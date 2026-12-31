# =============================================================================
# test_backfill_reservation_record.mojo: the reservation records
# (`recording_reservations`): one record per large request when it leaves the
# queue, and one release per lease, with what placement expected of it. Every
# time is farm time fed to the scheduler; each test takes the events and
# compares them whole.
#
# The port of crates/js-sched/tests/backfill/reservation_record.rs:
# `a_start_emits_one_record_with_its_estimates_and_its_actual_start`,
# `a_cancel_emits_one_record_and_a_second_cancel_none`,
# `a_move_counts_one_move_and_emits_no_record`,
# `a_backfilled_lease_says_so_on_release_and_an_ordinary_one_does_not`,
# `backfill_still_running_counts_up_to_the_record_and_not_again`,
# `a_request_that_fits_at_once_has_no_record`,
# `a_request_taken_elsewhere_emits_one_record_that_says_so`,
# `a_refused_request_emits_one_record_when_its_refusal_commits`,
# `a_request_ended_by_an_earlier_runs_result_while_it_waits_emits_finished`,
# `backfill_counted_to_one_reservation_is_not_counted_to_the_next`,
# `a_lease_on_a_worker_held_from_outside_is_backfilled` and
# `a_scheduler_not_recording_keeps_nothing`.
#
# Differences from the Rust tests: a `Duration` is `UInt64` nanoseconds; the
# rigs are `js_sched.testing_backfill` and `js_sched.testing_whole`; the result
# a worker reports is `done_ref()`, the digest of 200 repeated 32 times with size
# 200, as in the Rust test; events are compared whole by `events_equal`.
#
# Catches: a start that emits no record, emits one per placement round the
# request waits in, or one with the wrong times; a cancel that emits no record,
# or a second cancel that emits another; a move that emits a record, is not
# counted, or overwrites the first estimate; a backfilled lease whose release
# does not say so, an ordinary one that says it was, or backfill not counted to
# the request it went around; backfill still running when the request leaves the
# queue left out of its record, or counted again when it ends; a request that
# fits at once taken for a large one; a request another scheduler took left
# tracked, or recorded as a start or a cancel; a refused request left tracked, or
# recorded at its proposal rather than its commit; a request that waits again
# after its lease was given up taken for the reservation it had; backfill counted
# to one reservation counted again in the next; a lease placed on a worker held
# from outside not reported as backfill; events kept by a scheduler not asked to
# record them.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.input import Event
from js_sched.reservation import (
    ReservationEnd,
    ReservationEvent,
    ReservationRecord,
)
from js_sched.scheduler.cancel import Cancelled, cancel_whole
from js_sched.scheduler.core import with_unservable_wait
from js_sched.scheduler.gate_ops import reserve_outside
from js_sched.scheduler.handoff import forget_queued
from js_sched.scheduler.reservation_ops import take_reservations
from js_sched.testing_backfill import (
    advance_none,
    drop_worker,
    enforced,
    events_equal,
    events_of,
    events_of2,
    held_on,
    job_of,
    marked_record,
    recording,
    recording_marked,
    released,
    secs_opt,
)
from js_sched.testing_whole import (
    Farm,
    capacity,
    done_ref,
    ordinary_caps,
    secs,
    t,
    w,
)
from js_types.sched import (
    ControlRecord,
    FarmTime,
    LeaseGrant,
    Outcome,
    Qos,
    RefusalRecord,
    ResultRecord,
)


def _taken(mut f: Farm, want: List[ReservationEvent]) raises:
    """Asserts the events taken now are `want`."""
    assert_true(events_equal(take_reservations(f.s), want), "the reservation events taken")


def _none(mut f: Farm) raises:
    """Asserts there is nothing to take."""
    assert_equal(len(take_reservations(f.s)), 0)


def _job(mut f: Farm, wall: UInt64) raises -> Optional[LeaseGrant]:
    """Submits an action that may run `wall` at the farm time now and runs a
    round: its grant, started, if it was placed."""
    return job_of(f, Qos.Ci(), Optional[UInt64](wall)).grant.copy()


def _est(n: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](secs(n))


def test_a_start_emits_one_record_with_its_estimates_and_its_actual_start() raises:
    var f = recording()
    var m = recording_marked(f)
    advance_none(f, 599_000)
    _none(f)
    f.at(600_000)
    f.finish(m.lease)
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == m.whole)
    var want = events_of2(
        released(m.lease, 0, 600_000, _est(600), False),
        marked_record(m.whole, 0, 600_000, ReservationEnd.Started(w("a"))),
    )
    _taken(f, want)
    _none(f)
    f.start(grants[0])
    advance_none(f, 700_000)
    f.finish(grants[0])
    _taken(f, events_of(released(grants[0], 600_000, 700_000, Optional[UInt64](), False)))


def test_a_cancel_emits_one_record_and_a_second_cancel_none() raises:
    var f = recording()
    var m = recording_marked(f)
    f.at(10_000)
    f.beat()
    assert_true(cancel_whole(f.s, m.whole).is_queued())
    _taken(f, events_of(marked_record(m.whole, 0, 10_000, ReservationEnd.Cancelled())))
    assert_true(cancel_whole(f.s, m.whole) == Cancelled.Nothing())
    _none(f)


def test_a_move_counts_one_move_and_emits_no_record() raises:
    var f = recording()
    f.worker("a")
    f.worker("b")
    _ = f.lease_on("a", secs(600))
    _ = f.lease_on("b", secs(900))
    var whole = f.whole()
    assert_true(held_on(f, whole, "a"))
    f.at(10_000)
    _ = f.feed(Event.Cordon(w("a")))
    f.beat()
    assert_equal(len(f.grants()), 0)
    assert_true(held_on(f, whole, "b"))
    _none(f)
    f.at(20_000)
    f.beat()
    assert_equal(len(f.grants()), 0)
    _ = cancel_whole(f.s, whole)
    var record = ReservationRecord(
        operation=whole,
        blocked_at=t(0),
        reserved_at=Optional[FarmTime](t(0)),
        estimated_start=Optional[FarmTime](t(600_000)),
        last_estimate=Optional[FarmTime](t(900_000)),
        moves=1,
        backfilled_core_seconds=0,
        ended_at=t(20_000),
        end=ReservationEnd.Cancelled(),
    )
    _taken(f, events_of(ReservationEvent.Ended(record^)))


def test_a_backfilled_lease_says_so_on_release_and_an_ordinary_one_does_not() raises:
    var f = recording()
    var m = recording_marked(f)
    f.at(10_000)
    f.beat()
    var backfill = _job(f, secs(300))
    assert_true(Bool(backfill) and backfill.value().worker == w("a"))
    var grant = backfill.value().copy()
    advance_none(f, 310_000)
    f.finish(grant)
    _taken(f, events_of(released(grant, 10_000, 310_000, _est(300), True)))
    advance_none(f, 599_000)
    f.at(600_000)
    f.finish(m.lease)
    assert_equal(len(f.grants()), 1)
    var want = events_of2(
        released(m.lease, 0, 600_000, _est(600), False),
        marked_record(m.whole, 300, 600_000, ReservationEnd.Started(w("a"))),
    )
    _taken(f, want)


def test_backfill_still_running_counts_up_to_the_record_and_not_again() raises:
    var f = recording()
    var m = recording_marked(f)
    f.at(10_000)
    f.beat()
    var backfill = _job(f, secs(300))
    assert_true(Bool(backfill) and backfill.value().worker == w("a"))
    var grant = backfill.value().copy()
    advance_none(f, 110_000)
    _ = cancel_whole(f.s, m.whole)
    _taken(f, events_of(marked_record(m.whole, 100, 110_000, ReservationEnd.Cancelled())))
    advance_none(f, 310_000)
    f.finish(grant)
    _taken(f, events_of(released(grant, 10_000, 310_000, _est(300), True)))


def test_a_request_that_fits_at_once_has_no_record() raises:
    var f = recording()
    f.worker("a")
    var whole = f.submit_whole(Optional[UInt64]())
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == whole)
    f.start(grants[0])
    _none(f)
    f.at(5_000)
    f.finish(grants[0])
    _taken(f, events_of(released(grants[0], 0, 5_000, Optional[UInt64](), False)))


def test_a_request_taken_elsewhere_emits_one_record_that_says_so() raises:
    var f = recording()
    var m = recording_marked(f)
    f.at(10_000)
    f.beat()
    assert_true(Bool(forget_queued(f.s, m.whole)))
    _taken(f, events_of(marked_record(m.whole, 0, 10_000, ReservationEnd.TakenElsewhere())))


def test_a_refused_request_emits_one_record_when_its_refusal_commits() raises:
    var f = recording()
    with_unservable_wait(f.s, secs(30))
    var m = recording_marked(f)
    f.at(10_000)
    _ = f.feed(Event.Capacity(w("a"), capacity(), ordinary_caps()))
    f.beat()
    assert_equal(len(f.grants()), 0)
    f.at(40_000)
    f.beat()
    var refusal = Optional[RefusalRecord]()
    for e in f.feed(Event.Tick()):
        if e.is_commit() and e.record.value().is_refusal():
            var r = e.record.value().refusal.value().copy()
            if r.operation == m.whole:
                refusal = Optional[RefusalRecord](r^)
    assert_true(Bool(refusal), "the request is refused")
    _none(f)
    _ = f.feed(Event.Committed(ControlRecord.Refusal(refusal.take())))
    _taken(f, events_of(marked_record(m.whole, 0, 40_000, ReservationEnd.Refused())))


def test_a_request_ended_by_an_earlier_runs_result_while_it_waits_emits_finished() raises:
    var f = recording()
    f.worker("a")
    f.worker("b")
    _ = f.lease_on("b", secs(900))
    var whole = f.submit_whole(Optional[UInt64]())
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].worker == w("a"))
    f.start(grants[0])
    drop_worker(f, "a")
    advance_none(f, 70_000)
    assert_true(held_on(f, whole, "b"))
    _taken(f, events_of(released(grants[0], 0, 60_000, Optional[UInt64](), False)))
    f.at(80_000)
    _ = f.feed(
        Event.Committed(
            ControlRecord.Result(
                ResultRecord(
                    lease=grants[0].lease,
                    operation=whole,
                    outcome=Outcome.Completed(done_ref()),
                )
            )
        )
    )
    var record = ReservationRecord(
        operation=whole,
        blocked_at=t(60_000),
        reserved_at=Optional[FarmTime](t(60_000)),
        estimated_start=Optional[FarmTime](t(900_000)),
        last_estimate=Optional[FarmTime](t(900_000)),
        moves=0,
        backfilled_core_seconds=0,
        ended_at=t(80_000),
        end=ReservationEnd.Finished(),
    )
    _taken(f, events_of(ReservationEvent.Ended(record^)))


def test_backfill_counted_to_one_reservation_is_not_counted_to_the_next() raises:
    var f = recording()
    f.worker("a")
    f.worker("b")
    _ = f.lease_on("a", secs(600))
    var on_b = f.lease_on("b", secs(900))
    var whole = f.whole()
    assert_true(held_on(f, whole, "a"))
    f.at(10_000)
    f.beat()
    var backfill = _job(f, secs(300))
    assert_true(Bool(backfill) and backfill.value().worker == w("a"))
    _ = f.feed(Event.Cordon(w("a")))
    f.beat()
    assert_equal(len(f.grants()), 0)
    assert_true(held_on(f, whole, "b"))
    f.at(20_000)
    f.beat()
    f.finish(on_b)
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == whole)
    f.start(grants[0])
    var first = ReservationRecord(
        operation=whole,
        blocked_at=t(0),
        reserved_at=Optional[FarmTime](t(0)),
        estimated_start=Optional[FarmTime](t(600_000)),
        last_estimate=Optional[FarmTime](t(900_000)),
        moves=1,
        backfilled_core_seconds=10,
        ended_at=t(20_000),
        end=ReservationEnd.Started(w("b")),
    )
    _taken(
        f,
        events_of2(
            released(on_b, 0, 20_000, _est(900), False),
            ReservationEvent.Ended(first^),
        ),
    )
    _ = f.feed(Event.Uncordon(w("a")))
    drop_worker(f, "b")
    advance_none(f, 90_000)
    assert_true(held_on(f, whole, "a"))
    _ = cancel_whole(f.s, whole)
    var second = ReservationRecord(
        operation=whole,
        blocked_at=t(80_000),
        reserved_at=Optional[FarmTime](t(80_000)),
        estimated_start=Optional[FarmTime](t(600_000)),
        last_estimate=Optional[FarmTime](t(600_000)),
        moves=0,
        backfilled_core_seconds=0,
        ended_at=t(90_000),
        end=ReservationEnd.Cancelled(),
    )
    _taken(
        f,
        events_of2(
            released(grants[0], 20_000, 80_000, Optional[UInt64](), False),
            ReservationEvent.Ended(second^),
        ),
    )


def test_a_lease_on_a_worker_held_from_outside_is_backfilled() raises:
    var f = recording()
    f.worker("a")
    reserve_outside(f.s, w("a"), Optional[FarmTime](t(600_000)))
    f.at(10_000)
    f.beat()
    var backfill = _job(f, secs(300))
    assert_true(Bool(backfill) and backfill.value().worker == w("a"))
    var grant = backfill.value().copy()
    advance_none(f, 310_000)
    f.finish(grant)
    _taken(f, events_of(released(grant, 10_000, 310_000, _est(300), True)))


def test_a_scheduler_not_recording_keeps_nothing() raises:
    var f = enforced()
    f.worker("a")
    var lease = f.lease_on("a", secs(600))
    var whole = f.whole()
    advance_none(f, 599_000)
    f.at(600_000)
    f.finish(lease)
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == whole)
    _none(f)


def main() raises:
    test_a_start_emits_one_record_with_its_estimates_and_its_actual_start()
    test_a_cancel_emits_one_record_and_a_second_cancel_none()
    test_a_move_counts_one_move_and_emits_no_record()
    test_a_backfilled_lease_says_so_on_release_and_an_ordinary_one_does_not()
    test_backfill_still_running_counts_up_to_the_record_and_not_again()
    test_a_request_that_fits_at_once_has_no_record()
    test_a_request_taken_elsewhere_emits_one_record_that_says_so()
    test_a_refused_request_emits_one_record_when_its_refusal_commits()
    test_a_request_ended_by_an_earlier_runs_result_while_it_waits_emits_finished()
    test_backfill_counted_to_one_reservation_is_not_counted_to_the_next()
    test_a_lease_on_a_worker_held_from_outside_is_backfilled()
    test_a_scheduler_not_recording_keeps_nothing()
    print("test_backfill_reservation_record: PASS")
