# =============================================================================
# test_capacity_view.mojo: `capacity`, the view a node page reads beside `booked`.
#
# The port of crates/js-sched/tests/capacity_view.rs: the test
# capacity_is_the_newest_report_and_none_for_a_stranger.
#
# Differences from the Rust tests: `capacity` and `booked` are free functions of
# `js_sched.scheduler.view`.
#
# Catches: a capacity read from the wrong place (the booking, the first `Hello`'s
# rather than the newest, zero for a registered worker), and a worker that never
# registered given a capacity of zero instead of none.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.input import DaemonInstance, Event, Input
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.machine import apply
from js_sched.scheduler.view import booked, capacity
from js_sched.testing_rig import GIB, linux
from js_types.sched import FarmTime, Resources, WorkerId


def _apply(mut s: Scheduler, var event: Event) raises:
    assert_equal(len(apply(s, Input.new(FarmTime.default(), event^))), 0)


def test_capacity_is_the_newest_report_and_none_for_a_stranger() raises:
    var s = Scheduler(1)
    var node = WorkerId.new("a")
    assert_false(Bool(capacity(s, node)))
    _apply(
        s,
        Event.WorkerUp(
            node.copy(),
            DaemonInstance.new("a"),
            False,
            Resources.new(4_000, 8 * GIB),
            linux(),
        ),
    )
    assert_true(capacity(s, node).value() == Resources.new(4_000, 8 * GIB))
    assert_true(booked(s, node).value() == Resources.default())
    _apply(s, Event.Capacity(node.copy(), Resources.new(2_000, 4 * GIB), linux()))
    assert_true(capacity(s, node).value() == Resources.new(2_000, 4 * GIB))
    assert_false(Bool(capacity(s, WorkerId.new("b"))))


def main() raises:
    test_capacity_is_the_newest_report_and_none_for_a_stranger()
    print("test_capacity_view: PASS")
