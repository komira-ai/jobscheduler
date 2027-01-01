# =============================================================================
# test_whole_order.mojo: the ends of the leases a whole-machine round reads
# (`lease_ends`): a lease placed in the round and a lease taken up after a
# restart.
#
# The port of the two tests of crates/js-sched/src/scheduler/whole.rs that run a
# scheduler: `a_lease_placed_this_round_ends_at_now_plus_its_wall_time` and
# `a_lease_taken_up_ends_its_wall_time_after_the_start_named`. The others of that
# file are in test_whole_drain.mojo.
#
# Differences from the Rust tests: `lease_ends` answers a list of (lease, end)
# where Rust answers a map, so a lease is looked up in the list.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.head import LeaseEnd
from js_sched.input import Event, Input, Request
from js_sched.scheduler.reservation_log import Placement
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.machine import apply
from js_sched.scheduler.recover import Fate, Recovered, RecoveredLease, recover
from js_sched.scheduler.servable.servable import Placed
from js_sched.scheduler.view import next_operation
from js_sched.scheduler.whole_api import restore_start, set_max_wall
from js_sched.scheduler.whole_order import PlacedOp, lease_ends
from js_sched.testing_whole import GIB, secs, t, w
from js_types.sched import LeaseId, LeaseKind, OperationId, Qos, Resources, WaiterId, WorkKey
from js_types.sched.usage import LeaseCost


def _end_of(ends: List[LeaseEnd], lease: LeaseId) -> Optional[UInt64]:
    for entry in ends:
        if entry.lease == lease:
            return entry.end
    return Optional[UInt64]()


def test_a_lease_placed_this_round_ends_at_now_plus_its_wall_time() raises:
    var s = Scheduler(1)
    var op = next_operation(s)
    var request = Request.new(WorkKey.new("c", "k"), LeaseKind.Action, Resources.new(1_000, GIB))
    request.qos = Qos.Ci()
    _ = apply(s, Input.new(t(5_000), Event.Submit(WaiterId(1), request^)))
    set_max_wall(s, op, secs(100))
    var placed = Placed(
        w("a"),
        Resources.new(1_000, GIB),
        Optional[String](),
        LeaseCost(
            cpu_millis=1_000,
            memory_bytes=0,
            limit_bytes=0,
            cold=False,
            retry=False,
            key_hash=0,
        ),
        Placement.default(),
    )
    var round = List[PlacedOp]()
    round.append(PlacedOp(op, placed^))
    var ends = lease_ends(s, round)
    assert_equal(len(ends), 1)
    assert_true(ends[0].lease == LeaseId.new(1, 0))
    assert_equal(ends[0].end.value(), UInt64(105_000))


def test_a_lease_taken_up_ends_its_wall_time_after_the_start_named() raises:
    var s = Scheduler(1)
    _ = apply(s, Input.new(t(50_000), Event.Tick()))
    var op = OperationId(1)
    var lease = LeaseId.new(0, 1)
    var request = Request.new(WorkKey.new("held", "1"), LeaseKind.Action, Resources.new(1_000, GIB))
    request.qos = Qos.Batch()
    request.hermetic = False
    request.do_not_cache = True
    var recovered = Recovered(
        op,
        request^,
        WaiterId(1),
        Optional[RecoveredLease](RecoveredLease(lease, w("a"), Optional[LeaseCost]())),
        0,
        Optional[Fate](),
    )
    var ops = List[Recovered]()
    ops.append(recovered^)
    recover(s, 1, OperationId(2), 2, ops^)
    set_max_wall(s, op, secs(100))
    assert_equal(_end_of(lease_ends(s, List[PlacedOp]()), lease).value(), UInt64(150_000))
    restore_start(s, lease, t(10_000))
    assert_equal(_end_of(lease_ends(s, List[PlacedOp]()), lease).value(), UInt64(110_000))
    restore_start(s, lease, t(0))
    assert_equal(_end_of(lease_ends(s, List[PlacedOp]()), lease).value(), UInt64(110_000))
    restore_start(s, LeaseId.new(0, 9), t(0))
    assert_equal(len(lease_ends(s, List[PlacedOp]())), 1)


def main() raises:
    test_a_lease_placed_this_round_ends_at_now_plus_its_wall_time()
    test_a_lease_taken_up_ends_its_wall_time_after_the_start_named()
    print("test_whole_order: PASS")
