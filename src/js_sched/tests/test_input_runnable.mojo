# =============================================================================
# test_input_runnable.mojo: `Request.runnable_on` and `serves`, the test of
# whether a worker could run a request once its bookings end.
#
# The port of the tests of crates/js-sched/tests/hold_refusal.rs
# `a_worker_runs_a_request_only_if_driver_platform_and_capacity_all_fit` and
# of crates/js-sched/tests/whole_worker.rs
# `runnable_on_ignores_cpu_and_memory_for_a_whole_worker_request`, which call
# `runnable_on` directly and read no scheduler. The rest of those files (the
# scheduler's own tests) come with the scheduler. `serves` has no Rust test of
# its own; `test_serves_needs_a_driver_of_the_kind` runs it for each lease kind.
#
# Differences from the Rust tests: `Request::from_platform` and
# `NodeCaps::from_report` are the functions `request_from_platform` and
# `node_caps_from_report`; the Rust `whole_worker.rs` test runs under both
# admission rules of its `both_rules!` macro, which only the scheduler reads.
#
# Catches: a worker taken to run a request it has no driver for, whose
# platform is not the request's, or that is too small; a worker that serves no
# kind with no driver; a whole-worker request judged by its own CPU and memory;
# GPUs not compared for a whole-worker request.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report, request_from_platform
from js_sched.input import Request, serves
from js_types.sched import LeaseKind, Resources, WorkKey

comptime GIB: UInt64 = 1 << 30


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


def _request(os: String) raises -> Request:
    """An action, one core and 1 GiB, for a worker of operating system `os`."""
    var r = Request.new(
        WorkKey.new("main", "a"), LeaseKind.Action, Resources.new(1_000, GIB)
    )
    r.needs = request_from_platform(_pairs(["OSFamily", os]))
    return r^


def test_a_worker_runs_a_request_only_if_driver_platform_and_capacity_all_fit() raises:
    var linux_action = _request("linux")
    var big = Resources.new(4_000, 8 * GIB)
    var no_driver = node_caps_from_report(
        _pairs(["arch", "x86_64", "os", "linux"])
    )

    assert_true(linux_action.runnable_on(_linux(), big))
    # A worker with no driver for the lease kind.
    assert_false(linux_action.runnable_on(no_driver, big))
    # A worker whose platform is not the action's.
    assert_false(linux_action.runnable_on(_mac(), big))
    # A worker smaller than the request.
    assert_false(linux_action.runnable_on(_linux(), Resources.new(500, GIB)))


def test_runnable_on_ignores_cpu_and_memory_for_a_whole_worker_request() raises:
    var small = Resources.new(4_000, 8 * GIB)
    var caps = node_caps_from_report(
        _pairs(["arch", "x86_64", "os", "linux"])
    ).with_drivers(_drivers("container"))
    var whole = Request.new(
        WorkKey.new("main", "w"),
        LeaseKind.Action,
        Resources.new(1_000, UInt64.MAX),
    )
    whole.whole_worker = True
    assert_true(whole.runnable_on(caps, small))

    var plain = whole.copy()
    plain.whole_worker = False
    assert_false(plain.runnable_on(caps, small))

    var gpu = Request.new(
        WorkKey.new("main", "g"),
        LeaseKind.Action,
        Resources.new(1_000, GIB).with_gpus(1),
    )
    gpu.whole_worker = True
    # GPUs are still compared.
    assert_false(gpu.runnable_on(caps, small))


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
    test_a_worker_runs_a_request_only_if_driver_platform_and_capacity_all_fit()
    test_runnable_on_ignores_cpu_and_memory_for_a_whole_worker_request()
    test_serves_needs_a_driver_of_the_kind()
    print("test_input_runnable: PASS")
