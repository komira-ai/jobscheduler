# =============================================================================
# test_key_floor_c.mojo: the key floor over generated farms, after a leader
# change, and in the memory state.
#
# The port of the tests of crates/js-sched/tests/key_floor.rs
# `generated_farms_never_book_a_whole_host_from_a_key_floor`,
# `a_recovered_lease_books_what_the_store_holds_and_its_kill_is_no_new_event` and
# `key_floors_are_in_the_memory_state_and_the_floor_change`. The others are in
# test_key_floor_a.mojo and test_key_floor_b.mojo. The rig is
# `js_sched.testing_key_floor`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`; the generated farms draw from
# the xorshift generator of `js_sched.testing_sim_aa` (`Rng`) where Rust draws from
# `SimRng`, so a seed names other farms.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.scheduler.core import Scheduler, with_load_config, with_memory_floors
from js_sched.scheduler.memory import (
    key_floor,
    memory_state,
    restore_key_floors,
    set_size_key,
    take_floor_change,
)
from js_sched.scheduler.memory_state import FloorChange, KeyFloor
from js_sched.scheduler.recover import Fate, Recovered, RecoveredLease, recover
from js_sched.scheduler.view import booked, capacity
from js_sched.testing_key_floor import (
    KEY,
    cpu_node,
    end_starts,
    farm_with_floor_16,
    only,
    submit_keyed,
    tick,
)
from js_sched.testing_memory import Farm, GIB, ok, oom, request
from js_sched.testing_sim_aa import Rng
from js_sched.testing_whole import rules, w
from js_types.sched import OperationId, StartLease, WaiterId
from js_types.sched.usage import LeaseCost

# The seed of the generated farms.
comptime SEED: UInt64 = 0x0F417BD3


def _generated_farms_never_book_a_whole_host_from_a_key_floor(rule: LoadConfig) raises:
    # Over generated farms (node memories from 6 to 200 GiB, CPUs from 1 to 16) and
    # generated kill chains, a key floor is never at or above the memory of the
    # largest node that matches, so no booking it makes owns a host; and a new
    # digest of the key starts at the floor, at the raised size, or at its own,
    # never above the floor.
    var rng = Rng(SEED)
    var floors = 0
    for r in range(300):
        var f = Farm(rule)
        var nodes = 1 + rng.below(3)
        var largest = 0
        for i in range(nodes):
            var memory: Int
            if rng.below(2) == 0:
                var pick = rng.below(3)
                if pick == 0:
                    memory = 16
                elif pick == 1:
                    memory = 32
                else:
                    memory = 64
            else:
                memory = 6 + rng.below(195)
            largest = max(largest, memory)
            cpu_node(f, "n" + String(i), UInt64(1 + rng.below(16)), UInt64(memory))
        submit_keyed(f, 1, request(1, 4 * GIB), KEY)
        var start = only(tick(f))
        # Kill it until the farm has no larger rung, or a few times.
        for _ in range(rng.below(5)):
            var next = Optional[StartLease]()
            for s in end_starts(f, start, oom()):
                if s.operation == start.operation:
                    next = Optional[StartLease](s.copy())
                    break
            if not next:
                break
            start = next.take()
            var floor = key_floor(f.s, KEY)
            if floor:
                floors += 1
                assert_true(
                    floor.value() < UInt64(largest) * GIB,
                    "round " + String(r) + ": floor " + String(floor.value()) + " >= " + String(largest),
                )
        # Whatever the chain, a fresh digest of the key books under the largest node.
        submit_keyed(f, 2, request(2, 4 * GIB), KEY)
        for s in tick(f):
            if s.operation != start.operation:
                assert_true(
                    s.resources.memory_bytes < UInt64(largest) * GIB,
                    "round " + String(r) + ": " + String(s.resources.memory_bytes // GIB) + " >= " + String(largest) + " GiB",
                )
                # And no worker is owned whole by it, whichever the farm placed it on.
                var node = capacity(f.s, s.worker).value().memory_bytes
                assert_true(
                    s.resources.memory_bytes < node,
                    "round " + String(r) + ": " + String(s.resources.memory_bytes // GIB) + " GiB on a " + String(node // GIB) + " GiB worker",
                )
    assert_true(floors > 100, "the property is vacuous: " + String(floors) + " floors")


def _a_recovered_lease_books_what_the_store_holds_and_its_kill_is_no_new_event(
    rule: LoadConfig,
) raises:
    # After a leader change a recovered lease books the request the store holds, not
    # the key floor: a sibling's kill may have set the floor after the lease was
    # granted, and the lease runs under its own limit. Its kill then steps the
    # ladder from there and is part of the event that set the floor (the floor does
    # not rise again), and a queued operation is raised at the successor's first
    # round.
    var f = Farm(rule)
    cpu_node(f, "big", 8, 64)
    submit_keyed(f, 1, request(1, 4 * GIB), KEY)
    submit_keyed(f, 2, request(2, 4 * GIB), KEY)
    submit_keyed(f, 3, request(3, 4 * GIB), KEY)
    var running = tick(f)
    assert_equal(len(running), 3)
    for s in running:
        assert_equal(s.resources.memory_bytes, 4 * GIB)
    # A sibling's kill sets the floor after the others were granted.
    var rerun = f.killed(running[0], oom())
    assert_equal(rerun.resources.memory_bytes, 16 * GIB)
    assert_equal(key_floor(f.s, KEY).value(), 16 * GIB)

    # What the state store holds: the submitted requests, the lease of the second,
    # the key floor; the third is queued.
    var successor = Scheduler(2)
    with_load_config(successor, rule.copy())
    var rows = List[KeyFloor]()
    rows.append(KeyFloor(key=KEY, ask=16 * GIB, stamp=0))
    restore_key_floors(successor, rows^)
    var held = running[1].copy()
    var queued = running[2].copy()
    var operations = List[Recovered]()
    operations.append(
        Recovered(
            held.operation,
            request(2, 4 * GIB),
            WaiterId(2),
            Optional[RecoveredLease](RecoveredLease(held.lease, w("big"), Optional[LeaseCost]())),
            0,
            Optional[Fate](),
        )
    )
    operations.append(
        Recovered(
            queued.operation,
            request(3, 4 * GIB),
            WaiterId(3),
            Optional[RecoveredLease](),
            0,
            Optional[Fate](),
        )
    )
    recover(successor, 7, OperationId(value=10), 20, operations^)
    set_size_key(successor, held.operation, KEY)
    set_size_key(successor, queued.operation, KEY)
    var g = Farm(rule)
    g.s = successor^
    cpu_node(g, "big", 8, 64)
    assert_equal(
        booked(g.s, w("big")).value().memory_bytes,
        4 * GIB,
        "the adopted lease books its stored request",
    )
    var beat = List[StartLease]()
    beat.append(held.copy())
    g.heartbeat("big", beat)
    var next = only(tick(g))
    assert_true(next.operation == queued.operation)
    assert_equal(next.resources.memory_bytes, 16 * GIB)

    # The adopted lease is killed at its own limit: one rung up, the floor unchanged.
    var again = g.killed(held, oom())
    assert_equal(again.resources.memory_bytes, 16 * GIB)
    assert_equal(key_floor(g.s, KEY).value(), 16 * GIB)


def _key_floors_are_in_the_memory_state_and_the_floor_change(rule: LoadConfig) raises:
    # A key floor is in the value two schedulers are compared by, and is handed to
    # the state store with the requeue: the memory state differs when only a key
    # floor differs; the change names the raised key floor and the evicted keys
    # once; and rows given back to a successor floor a new request.
    var f = farm_with_floor_16(rule)
    var same = farm_with_floor_16(rule)
    assert_true(memory_state(f.s) == memory_state(same.s))
    assert_true(
        take_floor_change(f.s, OperationId(value=99)) == FloorChange(),
        "an operation the scheduler does not hold",
    )
    # A third scheduler with one more raise differs only by its key floor.
    submit_keyed(same, 9, request(9, 4 * GIB), KEY + 1)
    var nine = only(tick(same))
    var again = same.killed(nine, oom())
    assert_equal(again.resources.memory_bytes, 16 * GIB)
    assert_false(memory_state(f.s) == memory_state(same.s))

    # The change of the first kill of a farm with room for one key floor.
    var g = Farm(rule)
    var bounded = Scheduler(1)
    with_load_config(bounded, rule.copy())
    with_memory_floors(bounded, 1)
    g.s = bounded^
    cpu_node(g, "big", 8, 64)
    var ops = List[OperationId]()
    for n in range(1, 3):
        submit_keyed(g, UInt64(n), request(UInt8(n), 4 * GIB), KEY + UInt64(n))
        var start = only(tick(g))
        ops.append(start.operation)
        var next = g.killed(start, oom())
        assert_equal(len(end_starts(g, next, ok())), 0)
    var first = take_floor_change(g.s, ops[0])
    assert_false(Bool(first.key_raised), "key 1 was forgotten")
    assert_equal(len(first.key_evicted), 1)
    assert_equal(first.key_evicted[0], KEY + 1)
    var second = take_floor_change(g.s, ops[1])
    assert_true(second.key_raised.value() == KeyFloor(key=KEY + 2, ask=16 * GIB, stamp=1))
    assert_equal(len(second.key_evicted), 0)
    # Given back, it floors a fresh request.
    var successor = Scheduler(2)
    with_load_config(successor, rule.copy())
    var rows = List[KeyFloor]()
    rows.append(second.key_raised.value())
    restore_key_floors(successor, rows^)
    assert_equal(key_floor(successor, KEY + 2).value(), 16 * GIB)
    assert_false(Bool(key_floor(successor, KEY + 1)))
    var h = Farm(rule)
    h.s = successor^
    cpu_node(h, "big", 8, 64)
    submit_keyed(h, 1, request(1, 4 * GIB), KEY + 2)
    assert_equal(only(tick(h)).resources.memory_bytes, 16 * GIB)


def test_generated_farms_never_book_a_whole_host_from_a_key_floor() raises:
    for rule in rules():
        _generated_farms_never_book_a_whole_host_from_a_key_floor(rule)


def test_a_recovered_lease_books_what_the_store_holds_and_its_kill_is_no_new_event() raises:
    for rule in rules():
        _a_recovered_lease_books_what_the_store_holds_and_its_kill_is_no_new_event(rule)


def test_key_floors_are_in_the_memory_state_and_the_floor_change() raises:
    for rule in rules():
        _key_floors_are_in_the_memory_state_and_the_floor_change(rule)


def main() raises:
    test_generated_farms_never_book_a_whole_host_from_a_key_floor()
    test_a_recovered_lease_books_what_the_store_holds_and_its_kill_is_no_new_event()
    test_key_floors_are_in_the_memory_state_and_the_floor_change()
    print("test_key_floor_c: PASS")
