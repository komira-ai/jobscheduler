# =============================================================================
# test_key_floor_b.mojo: the key floor against the nodes: the digest's cap, a
# floor that would book a smaller worker whole, a floor outliving the node that
# made it possible, floors restored from the store, and floors lowered by the
# caller.
#
# The port of the tests of crates/js-sched/tests/key_floor.rs
# `the_cap_counts_only_nodes_with_the_disk`,
# `a_key_floor_never_books_a_smaller_worker_whole`,
# `an_operation_raised_beyond_the_remaining_nodes_is_lowered_not_refused`,
# `an_operation_waits_unraised_for_a_worker_and_is_raised_under_the_one_that_comes`,
# `an_operation_that_already_asks_what_the_workers_can_give_is_left_alone`,
# `a_floor_raised_again_while_an_operation_waits_raises_it_again`,
# `a_lowered_key_floor_is_what_the_next_operation_books` and
# `a_kill_after_a_lowered_floor_raises_it_again`. The others are in
# test_key_floor_a.mojo and test_key_floor_c.mojo. The rig is
# `js_sched.testing_key_floor`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.fence import LEASE_GRACE_NS
from js_sched.input import Event
from js_sched.scheduler.memory import key_floor, key_floor_row, lower_key_floor, restore_key_floors
from js_sched.scheduler.memory_state import KeyFloor
from js_sched.testing_key_floor import (
    KEY,
    cpu_node,
    end_starts,
    farm_with_floor_16,
    node_disk,
    only,
    submit_keyed,
    tick,
)
from js_sched.testing_memory import Farm, GIB, ok, oom, request
from js_sched.testing_whole import rules, w
from js_types.sched import StartLease

comptime MIB: UInt64 = 1 << 20


def _floor(ask_gib: UInt64, stamp: UInt64) -> List[KeyFloor]:
    var out = List[KeyFloor]()
    out.append(KeyFloor(key=KEY, ask=ask_gib * GIB, stamp=stamp))
    return out^


def _the_cap_counts_only_nodes_with_the_disk(rule: LoadConfig) raises:
    # A 64 GiB node with no disk must not lift the cap of an action that asks for
    # disk, so the kill at 4 GiB retries at the 8 GiB of the only node that could
    # run it, not at 16.
    var f = Farm(rule)
    node_disk(f, "a", 8, 8, 10)
    node_disk(f, "b", 8, 64, 0)
    var asks = request(1, 4 * GIB)
    asks.resources = asks.resources.with_disk_bytes(5 * GIB)
    submit_keyed(f, 1, asks^, KEY)
    var first = only(tick(f))
    assert_true(first.worker == w("a"))
    var rerun = f.killed(first, oom())
    assert_equal(rerun.resources.memory_bytes, 8 * GIB, "the cap of node a")


def _a_key_floor_never_books_a_smaller_worker_whole(rule: LoadConfig) raises:
    # A floor equal to a smaller worker's memory would book that worker whole:
    # placement takes the larger worker instead, and with only the smaller one left
    # to run on the operation books what it asked for.
    var f = Farm(rule)
    cpu_node(f, "a-small", 8, 32)
    cpu_node(f, "b-big", 8, 64)
    # A worker with no CPU never counts: it can take nothing.
    cpu_node(f, "c-tiny", 0, 8)
    submit_keyed(f, 1, request(1, 4 * GIB), KEY)
    var first = only(tick(f))
    var second = f.killed(first, oom())
    var third = f.killed(second, oom())
    assert_equal(third.resources.memory_bytes, 32 * GIB)
    assert_equal(len(end_starts(f, third, ok())), 0)
    assert_equal(key_floor(f.s, KEY).value(), 32 * GIB)

    submit_keyed(f, 2, request(2, 4 * GIB), KEY)
    var placed = only(tick(f))
    assert_equal(placed.resources.memory_bytes, 32 * GIB)
    assert_true(placed.worker == w("b-big"), "not the worker it would own whole")
    assert_equal(len(end_starts(f, placed, ok())), 0)

    # The larger worker is cordoned: the smaller cannot hold the raise without being
    # owned whole, so the operation runs there as it asked.
    assert_equal(len(f.feed(Event.Cordon(w("b-big")))), 0)
    submit_keyed(f, 3, request(3, 4 * GIB), KEY)
    assert_equal(len(tick(f)), 0, "the raise is taken back in this round")
    var last = only(tick(f))
    assert_true(last.worker == w("a-small"))
    assert_equal(last.resources.memory_bytes, 4 * GIB)


def _an_operation_raised_beyond_the_remaining_nodes_is_lowered_not_refused(
    rule: LoadConfig,
) raises:
    # The big node leaves while an operation raised to 32 GiB waits, and the only
    # node left has 16: the operation is lowered, not refused after the unservable
    # wait.
    var f = Farm(rule)
    cpu_node(f, "big", 1, 64)
    # A floor of 32 GiB: killed at 4, then 16.
    submit_keyed(f, 1, request(1, 4 * GIB), KEY)
    var first = only(tick(f))
    var second = f.killed(first, oom())
    var third = f.killed(second, oom())
    assert_equal(third.resources.memory_bytes, 32 * GIB)
    assert_equal(len(end_starts(f, third, ok())), 0)
    assert_equal(key_floor(f.s, KEY).value(), 32 * GIB)
    # One core: operation 2 holds it, operation 3 waits, raised to 32 GiB.
    submit_keyed(f, 2, request(2, 4 * GIB), KEY)
    var held = only(tick(f))
    assert_equal(held.resources.memory_bytes, 32 * GIB)
    submit_keyed(f, 3, request(3, 4 * GIB), KEY)
    assert_equal(len(tick(f)), 0)

    # The big node falls silent; a 16 GiB node joins.
    f.now = f.now.saturating_add(LEASE_GRACE_NS + 1_000_000_000)
    cpu_node(f, "small", 8, 16)
    f.heartbeat("small", List[StartLease]())
    var moved = List[StartLease]()
    for _ in range(3):
        for s in tick(f):
            moved.append(s.copy())
    # Both operations run on the small node: the one that lost its lease at its
    # booking (32 GiB does not fit 16, so it is lowered too), the waiting one
    # lowered.
    assert_equal(len(moved), 2)
    for s in moved:
        assert_true(s.resources.memory_bytes < 16 * GIB)
        assert_true(s.resources.memory_bytes >= 4 * GIB)
        assert_true(s.worker == w("small"))


def _an_operation_waits_unraised_for_a_worker_and_is_raised_under_the_one_that_comes(
    rule: LoadConfig,
) raises:
    # With a floor held and no live worker that could run an operation, the
    # operation keeps what it asked for; the first worker that can takes it at the
    # floor, kept under that worker's memory.
    var f = Farm(rule)
    restore_key_floors(f.s, _floor(32, 0))
    submit_keyed(f, 1, request(1, 4 * GIB), KEY)
    assert_equal(len(tick(f)), 0)
    cpu_node(f, "small", 8, 16)
    var start = only(tick(f))
    assert_equal(start.resources.memory_bytes, 16 * GIB - 256 * MIB)


def _an_operation_that_already_asks_what_the_workers_can_give_is_left_alone(
    rule: LoadConfig,
) raises:
    # A floor above an operation's memory that the live workers cannot give leaves
    # the operation as it is.
    var f = Farm(rule)
    cpu_node(f, "small", 8, 16)
    restore_key_floors(f.s, _floor(32, 0))
    submit_keyed(f, 1, request(1, 16 * GIB - 256 * MIB), KEY)
    var start = only(tick(f))
    assert_equal(start.resources.memory_bytes, 16 * GIB - 256 * MIB)


def _a_floor_raised_again_while_an_operation_waits_raises_it_again(rule: LoadConfig) raises:
    # The operation books the larger floor, from what it asked for first.
    var f = Farm(rule)
    cpu_node(f, "one-core", 1, 64)
    assert_equal(len(f.submit(1, request(1, 4 * GIB))), 0)
    var held = only(tick(f))
    restore_key_floors(f.s, _floor(16, 0))
    submit_keyed(f, 2, request(2, 4 * GIB), KEY)
    assert_equal(len(tick(f)), 0)
    restore_key_floors(f.s, _floor(32, 1))
    var next = only(end_starts(f, held, ok()))
    assert_equal(next.resources.memory_bytes, 32 * GIB)


def _a_lowered_key_floor_is_what_the_next_operation_books(rule: LoadConfig) raises:
    # The caller lowers a floor it has decided is no longer needed: a queued
    # operation then books the lower floor, the lowered floor keeps its place in the
    # order and is handed back to write down, and a floor is never raised this way
    # or invented for an unknown key.
    var f = farm_with_floor_16(rule)
    assert_false(Bool(lower_key_floor(f.s, KEY + 1, 8 * GIB)), "no such floor")
    assert_false(Bool(lower_key_floor(f.s, KEY, 32 * GIB)), "never raised")
    assert_false(Bool(lower_key_floor(f.s, KEY, 16 * GIB)), "no change")
    var row = lower_key_floor(f.s, KEY, 8 * GIB).value()
    assert_equal(row.key, KEY)
    assert_equal(row.ask, 8 * GIB)
    assert_true(key_floor_row(f.s, KEY).value() == row, "as the store keeps it")
    assert_false(Bool(key_floor_row(f.s, KEY + 1)))
    assert_equal(key_floor(f.s, KEY).value(), 8 * GIB)
    submit_keyed(f, 2, request(2, 4 * GIB), KEY)
    assert_equal(only(tick(f)).resources.memory_bytes, 8 * GIB)
    # A floor lowered to nothing is forgotten and leaves the order.
    var gone = lower_key_floor(f.s, KEY, 0).value()
    assert_equal(gone.ask, 0)
    assert_false(Bool(key_floor(f.s, KEY)))
    submit_keyed(f, 3, request(3, 4 * GIB), KEY)
    assert_equal(only(tick(f)).resources.memory_bytes, 4 * GIB)


def _a_kill_after_a_lowered_floor_raises_it_again(rule: LoadConfig) raises:
    # A kill after a floor was lowered raises it again from where it stands: the
    # ladder's rung above the booking that was killed.
    var f = farm_with_floor_16(rule)
    _ = lower_key_floor(f.s, KEY, 8 * GIB).value()
    submit_keyed(f, 2, request(2, 4 * GIB), KEY)
    var start = only(tick(f))
    assert_equal(start.resources.memory_bytes, 8 * GIB)
    var rerun = f.killed(start, oom())
    assert_equal(rerun.resources.memory_bytes, 16 * GIB)
    assert_equal(key_floor(f.s, KEY).value(), 16 * GIB)


def test_the_cap_counts_only_nodes_with_the_disk() raises:
    for rule in rules():
        _the_cap_counts_only_nodes_with_the_disk(rule)


def test_a_key_floor_never_books_a_smaller_worker_whole() raises:
    for rule in rules():
        _a_key_floor_never_books_a_smaller_worker_whole(rule)


def test_an_operation_raised_beyond_the_remaining_nodes_is_lowered_not_refused() raises:
    for rule in rules():
        _an_operation_raised_beyond_the_remaining_nodes_is_lowered_not_refused(rule)


def test_an_operation_waits_unraised_for_a_worker_and_is_raised_under_the_one_that_comes() raises:
    for rule in rules():
        _an_operation_waits_unraised_for_a_worker_and_is_raised_under_the_one_that_comes(rule)


def test_an_operation_that_already_asks_what_the_workers_can_give_is_left_alone() raises:
    for rule in rules():
        _an_operation_that_already_asks_what_the_workers_can_give_is_left_alone(rule)


def test_a_floor_raised_again_while_an_operation_waits_raises_it_again() raises:
    for rule in rules():
        _a_floor_raised_again_while_an_operation_waits_raises_it_again(rule)


def test_a_lowered_key_floor_is_what_the_next_operation_books() raises:
    for rule in rules():
        _a_lowered_key_floor_is_what_the_next_operation_books(rule)


def test_a_kill_after_a_lowered_floor_raises_it_again() raises:
    for rule in rules():
        _a_kill_after_a_lowered_floor_raises_it_again(rule)


def main() raises:
    test_the_cap_counts_only_nodes_with_the_disk()
    test_a_key_floor_never_books_a_smaller_worker_whole()
    test_an_operation_raised_beyond_the_remaining_nodes_is_lowered_not_refused()
    test_an_operation_waits_unraised_for_a_worker_and_is_raised_under_the_one_that_comes()
    test_an_operation_that_already_asks_what_the_workers_can_give_is_left_alone()
    test_a_floor_raised_again_while_an_operation_waits_raises_it_again()
    test_a_lowered_key_floor_is_what_the_next_operation_books()
    test_a_kill_after_a_lowered_floor_raises_it_again()
    print("test_key_floor_b: PASS")
