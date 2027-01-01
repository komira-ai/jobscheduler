# =============================================================================
# test_input_runnable.mojo: `Request.runnable_on` and `serves`, the test of
# whether a worker could run a request once its bookings end.
#
# `serves` has no Rust test of its own; `test_serves_needs_a_driver_of_the_kind`
# runs it for each lease kind. The Rust tests that call `runnable_on` directly
# (hold_refusal.rs `a_worker_runs_a_request_only_if_driver_platform_and_capacity_all_fit`
# and whole_worker.rs `runnable_on_ignores_cpu_and_memory_for_a_whole_worker_request`)
# are ported in test_hold_refusal.mojo and test_whole_worker.mojo.
#
# Catches: a worker that serves no kind with no driver.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report
from js_sched.input import serves
from js_types.sched import LeaseKind


def _pairs(items: List[String]) -> List[CapEntry]:
    var out = List[CapEntry]()
    var i = 0
    while i + 1 < len(items):
        out.append(CapEntry(items[i].copy(), items[i + 1].copy()))
        i += 2
    return out^


def _drivers(name: String) -> List[String]:
    var out = List[String]()
    out.append(name)
    return out^


def _linux() raises -> NodeCaps:
    var entries = _pairs(["arch", "x86_64", "os", "linux"])
    return node_caps_from_report(entries).with_drivers(_drivers("container"))


def _mac() raises -> NodeCaps:
    var entries = _pairs(["arch", "arm64", "os", "macos"])
    return node_caps_from_report(entries).with_drivers(_drivers("native"))


def test_serves_needs_a_driver_of_the_kind() raises:
    var container = _linux()
    var native = _mac()
    var none = node_caps_from_report(_pairs(["arch", "x86_64", "os", "linux"]))
    var whole_machine = node_caps_from_report(
        _pairs(["arch", "arm64", "os", "macos"])
    ).with_drivers(_drivers("native-whole-machine"))
    assert_true(serves(container, LeaseKind.Action))
    assert_true(serves(native, LeaseKind.Action))
    assert_false(serves(container, LeaseKind.WholeMachine))
    assert_true(serves(whole_machine, LeaseKind.WholeMachine))
    assert_false(serves(whole_machine, LeaseKind.Action))
    var kinds = LeaseKind.all()
    for kind in kinds:
        assert_false(serves(none, kind))
    assert_false(serves(container, LeaseKind.Vm))


def main() raises:
    test_serves_needs_a_driver_of_the_kind()
    print("test_input_runnable: PASS")
