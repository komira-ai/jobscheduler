# =============================================================================
# test_host_end_head.mojo: the worker a blocked head of the queue holds when the
# host of one of its candidates ends (`Event.HostEnd`). Every time is farm time
# fed to the scheduler.
#
# The port of crates/js-sched/tests/host_end_head.rs: the test
# `a_head_holds_a_worker_whose_host_lasts_not_one_that_ends_too_soon`.
#
# Differences from the Rust test: the rig is `js_sched.testing_load`; the end of a
# host is given in seconds and the held worker is read as an optional name.
# =============================================================================

from std.testing import assert_equal

from js_sched.backfill import Backfill
from js_sched.input import Event
from js_sched.scheduler.core import Scheduler, with_whole_node
from js_sched.scheduler.gate_ops import with_backfill
from js_sched.scheduler.view import head_hold
from js_sched.scheduler.whole_api import set_max_wall
from js_sched.testing_load import GIB, Rig, w, warm
from js_sched.admission.counters import Prediction
from js_types.sched import FarmTime, OperationId, Resources
from js_whole import WholeNodeConfig

comptime DAY: UInt64 = 86_400 * 1_000_000_000


def _node() -> Resources:
    return Resources.new(8_000, 32 * GIB)


def _place_four(mut r: Rig, worker: String, other: String, wall_s: UInt64) raises:
    """Places four actions of a core on `worker`, each allowed `wall_s` seconds,
    the other worker cordoned for the round."""
    _ = r.feed(Event.Cordon(w(other)))
    for _ in range(4):
        var op = r.action(1_000, 4 * GIB, Optional[Prediction](warm(1_000, 0)))
        set_max_wall(r.s, op, wall_s * 1_000_000_000)
    assert_equal(len(r.tick()), 4)
    _ = r.feed(Event.Uncordon(w(other)))
    assert_equal(len(r.held(worker)), 4)


struct _Blocked(Movable):
    var r: Rig
    var head: OperationId

    def __init__(out self, var r: Rig, head: OperationId):
        self.r = r^
        self.head = head


def _blocked_head(whole_node: Bool, ends_worker: String, ends_s: Optional[UInt64]) raises -> _Blocked:
    """Workers `a` and `b` with four leases each, the host of a worker ending at a
    number of seconds when `ends_s` names one (of `ends_worker`), and a head of 6
    cores that may run 100 s, blocked by the load at 1 s: the head."""
    var r = Rig.on()
    var s = Scheduler(1)
    with_backfill(s, Backfill.enforced(DAY))
    if whole_node:
        with_whole_node(s, WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4))))
    r.s = s^
    r.up("a", _node())
    r.up("b", _node())
    r.baseline("a")
    r.baseline("b")
    _place_four(r, "a", "b", 900)
    _place_four(r, "b", "a", 100)
    if ends_s:
        var ends_at = Optional[FarmTime](FarmTime.from_millis(ends_s.value() * 1_000))
        _ = r.feed(Event.HostEnd(w(ends_worker), ends_at^))
    var head = r.action(6_000, 4 * GIB, Optional[Prediction](warm(6_000, 0)))
    set_max_wall(r.s, head, 100 * 1_000_000_000)
    _ = r.round(1_000)
    return _Blocked(r^, head)


def _hold(whole_node: Bool, worker: String, end_s: UInt64) raises -> String:
    var b = _blocked_head(whole_node, worker, Optional[UInt64](end_s))
    var held = head_hold(b.r.s, b.head)
    if not held:
        return String()
    return String(held.value().as_str())


def test_a_head_holds_a_worker_whose_host_lasts_not_one_that_ends_too_soon() raises:
    for round in range(2):
        var whole_node = round == 0
        var plain = _blocked_head(whole_node, "", Optional[UInt64]())
        var usual = head_hold(plain.r.s, plain.head).value().copy()
        var other = String("b") if usual == w("a") else String("a")
        assert_equal(_hold(whole_node, String(usual.as_str()), 101), String(usual.as_str()), "host lasts")
        assert_equal(_hold(whole_node, String(usual.as_str()), 100), other, "host ends too soon")


def main() raises:
    test_a_head_holds_a_worker_whose_host_lasts_not_one_that_ends_too_soon()
    print("test_host_end_head: PASS")
