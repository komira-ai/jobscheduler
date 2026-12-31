# =============================================================================
# test_memory_state.mojo: the memory floors, the order they were raised in, and
# the memory state of a scheduler.
#
# The port of the tests of crates/js-sched/src/scheduler/memory/tests.rs that
# read no scheduler: `floors_never_fall_and_the_oldest_goes_first`,
# `restored_floors_keep_their_order_and_the_bound` and
# `floors_with_the_same_rows_differ_in_the_next_stamp_or_the_bound`. The other
# five run a scheduler and come with it (they need `Scheduler`, its `apply`,
# `memory_state` and `memory_floor`):
# `schedulers_fed_one_oom_sequence_hold_equal_memory_states`,
# `sequences_that_differ_in_one_kill_leave_unequal_memory_states`,
# `kills_of_dropped_operations_still_differ`,
# `the_same_kill_of_another_operation_differs` and
# `sequences_that_differ_only_in_raise_order_past_the_bound_are_unequal`.
#
# The Rust tests do not run `MemoryState` on its own; the last four tests here
# do, on the parts of it that read no scheduler: its defaults, its runs, and
# its equality by each of its four parts.
#
# Differences from the Rust tests: `Floors.raise` is `raise_to`; the stored
# rows are `FloorRow`s; `Some(x)` and `None` are compared through helpers.
#
# Catches: a floor that falls when a smaller ask is raised, a bound that is
# not held, and eviction of the newest floor (or of one just raised again)
# instead of the one raised longest ago; floors taken back in the order of
# their keys (or of their asks) instead of their stamps, a new raise that does
# not outrank a stamp the store gave, a bound lower than the store held not
# applied (and its forgotten keys not reported), and the pending report of
# forgotten keys left in equality; equality that ignores the next stamp or the
# bound; a state whose equality leaves out the floors, the key floors, the
# operations' runs or the busy-node counts.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.scheduler import (
    Floor,
    FloorChange,
    FloorRow,
    Floors,
    GIB,
    KeyFloor,
    MEMORY_FLOORS,
    MemoryState,
)
from js_types.sched import MemoryKill, MemoryRun, OperationId, WorkKey, WorkerId


def _key(n: UInt8) -> WorkKey:
    return WorkKey.new("main", "work-" + String(n))


def _is(got: Optional[UInt64], want: UInt64) -> Bool:
    return Bool(got) and got.value() == want


def _none(got: Optional[UInt64]) -> Bool:
    return not Bool(got)


def _keys(*ns: UInt8) -> List[WorkKey]:
    var out = List[WorkKey]()
    for n in ns:
        out.append(_key(n))
    return out^


def _stamps(*stamps: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for stamp in stamps:
        out.append(stamp)
    return out^


def test_floors_never_fall_and_the_oldest_goes_first() raises:
    var floors = Floors[WorkKey](2)
    floors.raise_to(_key(1), 4 * GIB)
    floors.raise_to(_key(1), 2 * GIB)
    assert_true(_is(floors.get(_key(1)), 4 * GIB), "a floor fell")
    floors.raise_to(_key(2), GIB)
    # key(1) raised again: key(2) is now the oldest.
    floors.raise_to(_key(1), 8 * GIB)
    floors.raise_to(_key(3), GIB)
    assert_true(_is(floors.get(_key(1)), 8 * GIB))
    assert_true(_none(floors.get(_key(2))), "the oldest is kept")
    assert_true(_is(floors.get(_key(3)), GIB))
    assert_equal(len(floors.asks), 2)
    assert_equal(len(floors.order), 2)


def _floor(n: UInt8, ask: UInt64, stamp: UInt64) -> Floor:
    return Floor(key=_key(n), ask=ask * GIB, stamp=stamp)


def _stored() -> List[Floor]:
    # Stamps 30, 10, 20 for keys 1, 2, 3.
    var out = List[Floor]()
    out.append(_floor(1, 4, 30))
    out.append(_floor(2, 8, 10))
    out.append(_floor(3, 16, 20))
    return out^


def _rows(stored: List[Floor]) -> List[FloorRow[WorkKey]]:
    var out = List[FloorRow[WorkKey]]()
    for f in stored:
        out.append(FloorRow[WorkKey](f.key.copy(), f.ask, f.stamp))
    return out^


def _row(floors: Floors[WorkKey], k: WorkKey) -> Optional[Floor]:
    var stamped = floors.stamped(k)
    if not stamped:
        return Optional[Floor]()
    return Optional[Floor](
        Floor(key=k.copy(), ask=stamped.value().ask, stamp=stamped.value().stamp)
    )


def test_restored_floors_keep_their_order_and_the_bound() raises:
    var stored = _stored()
    var floors = Floors[WorkKey](3)
    floors.restore(_rows(stored))
    var got = _row(floors, _key(2))
    assert_true(Bool(got) and got.value() == _floor(2, 8, 10))
    assert_false(Bool(_row(floors, _key(9))))
    assert_true(floors.order.keys() == _stamps(10, 20, 30))
    floors.raise_to(_key(4), GIB)
    assert_true(_none(floors.get(_key(2))), "the oldest stamp goes first")
    var fresh = _row(floors, _key(4))
    assert_true(Bool(fresh) and fresh.value().stamp == 31)
    assert_true(floors.evicted == _keys(2))

    var small = Floors[WorkKey](1)
    small.restore(_rows(stored))
    assert_true(_is(small.get(_key(1)), 4 * GIB), "the newest stamp stays")
    assert_equal(len(small.asks), 1)
    assert_true(small.evicted == _keys(2, 3))

    var a = Floors[WorkKey](2)
    a.raise_to(_key(1), GIB)
    var b = a.copy()
    b.raise_to(_key(2), GIB)
    b.raise_to(_key(3), GIB)
    b.evicted.clear()
    var c = b.copy()
    assert_true(b == c)
    c.evicted.append(_key(7))
    assert_true(b == c, "the report of forgotten keys is not state")


def test_floors_with_the_same_rows_differ_in_the_next_stamp_or_the_bound() raises:
    var a = Floors[WorkKey](4)
    a.raise_to(_key(1), GIB)
    var same = a.copy()
    assert_true(a == same)

    var later = a.copy()
    later.next += 1
    assert_equal(len(later.asks), len(a.asks))
    assert_true(later.order.keys() == a.order.keys())
    assert_true(a != later, "the next stamp is state")

    var wider = a.copy()
    wider.bound += 1
    assert_equal(len(wider.asks), len(a.asks))
    assert_true(wider.order.keys() == a.order.keys())
    assert_true(a != wider, "the bound is state")


def test_floors_lower_keeps_the_place_and_never_raises() raises:
    var floors = Floors[WorkKey](4)
    floors.raise_to(_key(1), 8 * GIB)
    floors.raise_to(_key(2), 8 * GIB)
    assert_true(_none(floors.lower(_key(9), GIB)), "no floor, nothing to lower")
    assert_true(_none(floors.lower(_key(1), 8 * GIB)), "the same ask")
    assert_true(_none(floors.lower(_key(1), 9 * GIB)), "never raises")
    assert_true(_is(floors.lower(_key(1), 2 * GIB), 0), "the stamp it keeps")
    assert_true(_is(floors.get(_key(1)), 2 * GIB))
    assert_true(floors.order.keys() == _stamps(0, 1))
    assert_true(_is(floors.lower(_key(2), 0), 1), "0 forgets the floor")
    assert_true(_none(floors.get(_key(2))))
    assert_true(floors.order.keys() == _stamps(0))
    assert_equal(len(floors.asks), 1)


def test_floors_hand_over_what_they_evicted_once() raises:
    var floors = Floors[UInt64](1)
    floors.raise_to(1, GIB)
    floors.raise_to(2, GIB)
    floors.raise_to(3, GIB)
    assert_true(floors.take_evicted() == _stamps(1, 2))
    assert_equal(len(floors.take_evicted()), 0)
    assert_true(_is(floors.get(3), GIB))
    var big = Floors[UInt64](4)
    var top = List[FloorRow[UInt64]]()
    top.append(FloorRow[UInt64](5, GIB, UInt64.MAX))
    big.restore(top^)
    assert_equal(big.next, UInt64.MAX, "the next stamp saturates")
    assert_true(_is(big.get(5), GIB))


def _run(name: String, booked: UInt64) -> MemoryRun:
    return MemoryRun(
        worker=WorkerId.new(name), booked=booked, kill=MemoryKill.NodePressure()
    )


def _runs(*names: String) -> List[MemoryRun]:
    var out = List[MemoryRun]()
    for name in names:
        out.append(_run(name, GIB))
    return out^


def test_a_new_state_keeps_the_default_number_of_floors() raises:
    var state = MemoryState()
    assert_equal(state.floors.bound, MEMORY_FLOORS)
    assert_equal(state.key_floors.bound, MEMORY_FLOORS)
    assert_equal(MemoryState(7).floors.bound, 7)
    assert_equal(MemoryState(7).key_floors.bound, 7)
    assert_true(state.ops.is_empty())
    assert_true(state.pressure.is_empty())
    assert_true(state == MemoryState())
    assert_true(state != MemoryState(7))
    var change = FloorChange()
    assert_false(Bool(change.raised))
    assert_false(Bool(change.key_raised))
    assert_equal(len(change.evicted), 0)
    assert_equal(len(change.key_evicted), 0)
    assert_true(change == FloorChange())
    var raised = FloorChange()
    raised.key_raised = Optional[KeyFloor](KeyFloor(key=1, ask=GIB, stamp=0))
    assert_true(raised != change)


def test_a_state_holds_the_runs_of_the_operations_it_took_up() raises:
    var state = MemoryState()
    state.restore(OperationId(1), List[MemoryRun]())
    assert_true(state.ops.is_empty(), "no runs, nothing held")
    state.restore(OperationId(2), _runs("a", "b"))
    state.restore(OperationId(1), _runs("c"))
    assert_true(state.runs(OperationId(2)) == _runs("a", "b"))
    assert_true(state.runs(OperationId(1)) == _runs("c"))
    assert_equal(len(state.runs(OperationId(3))), 0)
    var by = state.runs_by_operation()
    assert_equal(len(by), 2)
    assert_true(by.key_at(0) == OperationId(1))
    assert_true(by.value_at(0) == _runs("c"))
    assert_true(by.value_at(1) == _runs("a", "b"))
    state.forget(OperationId(3))
    assert_equal(len(state.ops), 2)
    state.forget(OperationId(1))
    assert_equal(len(state.runs(OperationId(1))), 0)
    assert_equal(len(state.runs_by_operation()), 1)


def test_the_state_differs_in_each_of_its_parts() raises:
    var base = MemoryState(3)
    base.restore(OperationId(1), _runs("a"))
    var same = base.copy()
    assert_true(base == same)

    var floor = base.copy()
    floor.floors.raise_to(_key(1), GIB)
    assert_true(base != floor, "the floors are state")

    var key_floor = base.copy()
    key_floor.key_floors.raise_to(1, GIB)
    assert_true(base != key_floor, "the key floors are state")

    var other_op = base.copy()
    other_op.forget(OperationId(1))
    other_op.restore(OperationId(2), _runs("a"))
    assert_true(base != other_op, "which operation holds a run is state")

    var other_run = base.copy()
    other_run.restore(OperationId(1), _runs("b"))
    assert_true(base != other_run, "the runs are state")

    var pressure = base.copy()
    pressure.pressure.insert(WorkerId.new("a"), 1)
    assert_true(base != pressure, "the busy-node counts are state")
    var counted = pressure.copy()
    counted.pressure.insert(WorkerId.new("a"), 2)
    assert_true(pressure != counted, "a count of another size is state")
    var other_node = pressure.copy()
    _ = other_node.pressure.remove(WorkerId.new("a"))
    other_node.pressure.insert(WorkerId.new("b"), 1)
    assert_true(pressure != other_node, "the node that counts is state")


def main() raises:
    test_floors_never_fall_and_the_oldest_goes_first()
    test_restored_floors_keep_their_order_and_the_bound()
    test_floors_with_the_same_rows_differ_in_the_next_stamp_or_the_bound()
    test_floors_lower_keeps_the_place_and_never_raises()
    test_floors_hand_over_what_they_evicted_once()
    test_a_new_state_keeps_the_default_number_of_floors()
    test_a_state_holds_the_runs_of_the_operations_it_took_up()
    test_the_state_differs_in_each_of_its_parts()
