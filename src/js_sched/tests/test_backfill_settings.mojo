# =============================================================================
# test_backfill_settings.mojo: the two settings of `Backfill` that time leases
# (`with_backfill`): the margin (`Backfill.with_margin`), which moves both the
# backfill limit and the time a lease past its end is read to end at, and the
# ceiling of enforced bounds, at which a lease with no end known counts when a
# worker is picked to drain. Every time is farm time fed to the scheduler.
#
# The port of crates/js-sched/tests/backfill_settings.rs: the tests
# a_margin_set_moves_the_backfill_limit,
# a_margin_set_moves_the_end_a_late_lease_is_read_at,
# with_bounds_enforced_an_unknown_end_counts_as_the_ceiling,
# an_unknown_end_counts_as_its_start_plus_the_ceiling_exactly,
# without_bounds_enforced_an_unknown_end_ranks_last,
# an_unknown_end_past_the_ceiling_reads_as_ending_the_margin_from_now,
# a_lease_placed_in_the_round_with_no_end_known_counts_as_the_ceiling and
# a_mark_counted_at_the_ceiling_stays_on_a_tie.
#
# Differences from the Rust tests: a `Duration` is `UInt64` nanoseconds; the
# optional `Backfill` is an `Optional[Backfill]`; the rig is `js_sched.testing_whole`.
#
# Catches: a margin set and not kept by the backfill check or by the reading of a
# late lease (the minute kept instead); a lease with no end known ranked after
# every known one though bounds are enforced; the unknown end counted at other than
# its start plus the ceiling, or counted at the ceiling while bounds are not
# enforced, or read as ending then even once that has passed; a lease placed in the
# round of the pick left out of the order's reading of the ceiling; a mark moved on
# a tie.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.backfill import Backfill
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.gate_ops import place_only_on, with_backfill
from js_sched.scheduler.view import next_operation
from js_sched.scheduler.whole_api import set_max_wall, whole_mark
from js_sched.testing_whole import DAY, Farm, booked, request, secs, w
from js_types.sched import LeaseKind, OperationId, WorkerId
from js_whole import WholeNodeConfig


def _farm(backfill: Optional[Backfill]) -> Farm:
    """A scheduler with whole-node settings (four marks may drain at once),
    placing by the booked rule, with `backfill`."""
    var whole = WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4)))
    whole.max_draining = 4
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_whole_node(s, whole^)
    if backfill:
        with_backfill(s, backfill.value())
    return Farm(s^)


def _two_minutes(ceiling: UInt64) -> Optional[Backfill]:
    """Bounds enforced up to `ceiling`, with a margin of two minutes."""
    return Optional[Backfill](Backfill.enforced(ceiling).with_margin(secs(120)))


def _job(mut f: Farm, wall: UInt64) raises -> Optional[WorkerId]:
    """Submits an action that may run `wall` at the farm time now and runs a
    round: the worker it was placed on, if it was."""
    f.next_n += 1
    var operation = next_operation(f.s)
    set_max_wall(f.s, operation, wall)
    f.submit(request(f.next_n, LeaseKind.Action))
    for grant in f.grants():
        if grant.operation == operation:
            f.start(grant)
            return Optional[WorkerId](grant.worker.copy())
    return Optional[WorkerId]()


def _tail_end(f: Farm, operation: OperationId) raises -> Optional[UInt64]:
    """The tail end of `operation`'s mark, in farm milliseconds."""
    var mark = whole_mark(f.s, operation)
    assert_true(Bool(mark))
    var tail = mark.value().tail_end
    if tail:
        return Optional[UInt64](tail.value().as_millis())
    return Optional[UInt64]()


def _held_by(f: Farm, operation: OperationId, name: String) -> Bool:
    var held = f.held_for(operation)
    return Bool(held) and held.value() == w(name)


def _assert_none(placed: Optional[WorkerId]) raises:
    assert_true(not placed)


def test_a_margin_set_moves_the_backfill_limit() raises:
    var f = _farm(_two_minutes(DAY))
    f.worker("a")
    _ = f.lease_on("a", secs(600))
    var whole = f.whole()
    assert_true(_held_by(f, whole, "a"))
    f.at(10_000)
    f.beat()
    _assert_none(_job(f, secs(530)))
    _assert_none(_job(f, 470_001 * 1_000_000))
    var placed = _job(f, secs(470))
    assert_true(Bool(placed) and placed.value() == w("a"))


def _late_a_against_b(backfill: Optional[Backfill], b_wall: UInt64, mut f: Farm) raises -> OperationId:
    """`a` holds a lease of 60 s, past its bound at 100 s; `b` then takes a lease
    of `b_wall` seconds, and a whole-machine request arrives: the farm is `f`,
    answers the request."""
    f = _farm(backfill)
    f.worker("a")
    _ = f.lease_on("a", secs(60))
    f.worker("b")
    assert_equal(len(f.advance(100_000)), 0)
    _ = f.lease_on("b", secs(b_wall))
    return f.whole()


def test_a_margin_set_moves_the_end_a_late_lease_is_read_at() raises:
    var f = _farm(None)
    var whole = _late_a_against_b(_two_minutes(DAY), 119, f)
    assert_true(_held_by(f, whole, "b"))
    var f2 = _farm(None)
    var whole2 = _late_a_against_b(_two_minutes(DAY), 120, f2)
    assert_true(_held_by(f2, whole2, "a"))
    assert_true(_tail_end(f2, whole2).value() == 220_000)


def _unknown_a_against_b(
    backfill: Optional[Backfill], b_wall: UInt64, mut f: Farm
) raises -> OperationId:
    """Worker `a` with a lease of no wall time and no estimate from 0, worker
    `b` with one of `b_wall` from 0, and a whole-machine request: the farm is
    `f`, answers the request."""
    f = _farm(backfill)
    f.worker("a")
    _ = f.place_on("a", None)
    f.worker("b")
    _ = f.lease_on("b", b_wall)
    return f.whole()


def test_with_bounds_enforced_an_unknown_end_counts_as_the_ceiling() raises:
    var f = _farm(None)
    var whole = _unknown_a_against_b(Optional[Backfill](Backfill.enforced(DAY)), 2 * DAY, f)
    assert_true(_held_by(f, whole, "a"))
    assert_true(not _tail_end(f, whole))


def test_an_unknown_end_counts_as_its_start_plus_the_ceiling_exactly() raises:
    var ceiling = Optional[Backfill](Backfill.enforced(secs(600)))
    var f = _farm(None)
    var whole = _unknown_a_against_b(ceiling, secs(599), f)
    assert_true(_held_by(f, whole, "b"))
    var f2 = _farm(None)
    var whole2 = _unknown_a_against_b(ceiling, secs(600), f2)
    assert_true(_held_by(f2, whole2, "a"))
    assert_true(not _tail_end(f2, whole2))


def test_without_bounds_enforced_an_unknown_end_ranks_last() raises:
    var f = _farm(None)
    var whole = _unknown_a_against_b(None, 2 * DAY, f)
    assert_true(_held_by(f, whole, "b"))
    var off = Optional[Backfill](Backfill.default().with_margin(secs(120)))
    var f2 = _farm(None)
    var whole2 = _unknown_a_against_b(off, 2 * DAY, f2)
    assert_true(_held_by(f2, whole2, "b"))


def test_an_unknown_end_past_the_ceiling_reads_as_ending_the_margin_from_now() raises:
    var f = _farm(_two_minutes(secs(60)))
    f.worker("a")
    _ = f.place_on("a", None)
    f.worker("b")
    assert_equal(len(f.advance(100_000)), 0)
    _ = f.lease_on("b", secs(90))
    var whole = f.whole()
    assert_true(_held_by(f, whole, "b"))


def test_a_lease_placed_in_the_round_with_no_end_known_counts_as_the_ceiling() raises:
    var f = _farm(Optional[Backfill](Backfill.enforced(DAY)))
    f.worker("a")
    _ = f.lease_on("a", 2 * DAY)
    f.worker("b")
    _ = f.lease_on("b", 3 * DAY)
    f.next_n += 1
    var action = next_operation(f.s)
    f.submit(request(f.next_n, LeaseKind.Action))
    var only = List[WorkerId]()
    only.append(w("a"))
    place_only_on(f.s, action, only^)
    var whole = f.submit_whole(None)
    var grants = f.grants()
    var found = False
    for g in grants:
        if g.operation == action:
            found = True
            assert_true(g.worker == w("a"))
    assert_true(found)
    assert_true(_held_by(f, whole, "a"))
    assert_true(not _tail_end(f, whole))


def test_a_mark_counted_at_the_ceiling_stays_on_a_tie() raises:
    var f = _farm(Optional[Backfill](Backfill.enforced(secs(600))))
    f.worker("a")
    var long = f.lease_on("a", secs(900))
    _ = f.lease_on("a", secs(600))
    f.worker("b")
    _ = f.place_on("b", None)
    var whole = f.whole()
    assert_true(_held_by(f, whole, "b"))
    f.at(100_000)
    f.finish(long)
    f.beat()
    assert_equal(len(f.grants()), 0)
    assert_true(_held_by(f, whole, "b"))


def main() raises:
    test_a_margin_set_moves_the_backfill_limit()
    test_a_margin_set_moves_the_end_a_late_lease_is_read_at()
    test_with_bounds_enforced_an_unknown_end_counts_as_the_ceiling()
    test_an_unknown_end_counts_as_its_start_plus_the_ceiling_exactly()
    test_without_bounds_enforced_an_unknown_end_ranks_last()
    test_an_unknown_end_past_the_ceiling_reads_as_ending_the_margin_from_now()
    test_a_lease_placed_in_the_round_with_no_end_known_counts_as_the_ceiling()
    test_a_mark_counted_at_the_ceiling_stays_on_a_tie()
    print("test_backfill_settings: PASS")
