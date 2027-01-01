# =============================================================================
# test_reservation.mojo: the values the scheduler reports about reservations:
# the variant of each, the fields it carries and the equality over every field.
#
# crates/js-sched/src/reservation.rs has no test of its own (its values are
# checked through the scheduler, which comes with a later step). These tests
# build each value by hand.
#
# Catches: an `is_` test that names the wrong variant; an equality that
# ignores a field or the variant; a worker read for a variant that has none.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.reservation import (
    LeaseRelease,
    ReservationEnd,
    ReservationEvent,
    ReservationRecord,
)
from js_types.sched import FarmTime, LeaseId, OperationId, WorkerId


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _t(ms: UInt64) -> FarmTime:
    return FarmTime.from_millis(ms)


def _record() -> ReservationRecord:
    return ReservationRecord(
        operation=OperationId(UInt64(4)),
        blocked_at=_t(1_000),
        reserved_at=Optional[FarmTime](_t(2_000)),
        estimated_start=Optional[FarmTime](_t(3_000)),
        last_estimate=Optional[FarmTime](_t(3_500)),
        moves=UInt32(2),
        backfilled_core_seconds=UInt64(90),
        ended_at=_t(4_000),
        end=ReservationEnd.Started(_w("a")),
    )


def _release() -> LeaseRelease:
    return LeaseRelease(
        lease=LeaseId.new(1, 7),
        operation=OperationId(UInt64(4)),
        worker=_w("a"),
        granted_at=_t(1_000),
        released_at=_t(5_000),
        estimate=Optional[UInt64](UInt64(60_000_000_000)),
        backfilled=True,
    )


def test_an_end_is_told_by_its_variant_and_started_names_its_worker() raises:
    var ends = List[ReservationEnd]()
    ends.append(ReservationEnd.Started(_w("a")))
    ends.append(ReservationEnd.Cancelled())
    ends.append(ReservationEnd.Refused())
    ends.append(ReservationEnd.Finished())
    ends.append(ReservationEnd.TakenElsewhere())
    for i in range(len(ends)):
        var flags = List[Bool]()
        flags.append(ends[i].is_started())
        flags.append(ends[i].is_cancelled())
        flags.append(ends[i].is_refused())
        flags.append(ends[i].is_finished())
        flags.append(ends[i].is_taken_elsewhere())
        for j in range(len(flags)):
            assert_equal(flags[j], i == j)
        for j in range(len(ends)):
            assert_equal(ends[i] == ends[j], i == j)
            assert_equal(ends[i] != ends[j], i != j)
        assert_equal(Bool(ends[i].worker()), i == 0)
    assert_true(ends[0].worker().value() == _w("a"))
    assert_true(ReservationEnd.Started(_w("a")) != ReservationEnd.Started(_w("b")))


def test_a_record_equals_another_only_when_every_field_does() raises:
    assert_true(_record() == _record())
    var changed = List[ReservationRecord]()
    var r = _record()
    r.operation = OperationId(UInt64(5))
    changed.append(r^)
    r = _record()
    r.blocked_at = _t(1_001)
    changed.append(r^)
    r = _record()
    r.reserved_at = Optional[FarmTime]()
    changed.append(r^)
    r = _record()
    r.estimated_start = Optional[FarmTime]()
    changed.append(r^)
    r = _record()
    r.last_estimate = Optional[FarmTime]()
    changed.append(r^)
    r = _record()
    r.moves = UInt32(3)
    changed.append(r^)
    r = _record()
    r.backfilled_core_seconds = UInt64(91)
    changed.append(r^)
    r = _record()
    r.ended_at = _t(4_001)
    changed.append(r^)
    r = _record()
    r.end = ReservationEnd.Cancelled()
    changed.append(r^)
    for i in range(len(changed)):
        assert_false(_record() == changed[i])
        assert_true(_record() != changed[i])


def test_a_release_equals_another_only_when_every_field_does() raises:
    assert_true(_release() == _release())
    var changed = List[LeaseRelease]()
    var r = _release()
    r.lease = LeaseId.new(1, 8)
    changed.append(r^)
    r = _release()
    r.operation = OperationId(UInt64(5))
    changed.append(r^)
    r = _release()
    r.worker = _w("b")
    changed.append(r^)
    r = _release()
    r.granted_at = _t(1_001)
    changed.append(r^)
    r = _release()
    r.released_at = _t(5_001)
    changed.append(r^)
    r = _release()
    r.estimate = Optional[UInt64]()
    changed.append(r^)
    r = _release()
    r.backfilled = False
    changed.append(r^)
    for i in range(len(changed)):
        assert_false(_release() == changed[i])
        assert_true(_release() != changed[i])


def test_an_event_holds_a_record_or_a_release_and_compares_by_it() raises:
    var ended = ReservationEvent.Ended(_record())
    var released = ReservationEvent.Released(_release())
    assert_true(ended.is_ended())
    assert_false(ended.is_released())
    assert_true(released.is_released())
    assert_false(released.is_ended())
    assert_true(ended.record().value() == _record())
    assert_false(Bool(ended.release()))
    assert_true(released.release().value() == _release())
    assert_false(Bool(released.record()))
    assert_true(ended == ReservationEvent.Ended(_record()))
    assert_true(ended != released)
    assert_true(released == ReservationEvent.Released(_release()))
    var other = _record()
    other.moves = UInt32(0)
    assert_true(ended != ReservationEvent.Ended(other^))
    var later = _release()
    later.backfilled = False
    assert_true(released != ReservationEvent.Released(later^))


def main() raises:
    test_an_end_is_told_by_its_variant_and_started_names_its_worker()
    test_a_record_equals_another_only_when_every_field_does()
    test_a_release_equals_another_only_when_every_field_does()
    test_an_event_holds_a_record_or_a_release_and_compares_by_it()
    print("test_reservation: PASS")
