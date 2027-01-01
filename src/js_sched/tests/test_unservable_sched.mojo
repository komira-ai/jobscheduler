# =============================================================================
# test_unservable_sched.mojo: the typed reason a request is unservable, through
# the scheduler: each variant is produced by its case, its text is the one callers
# are told, and `waiting` agrees with both.
#
# The port of the nine scheduler tests of crates/js-sched/tests/unservable.rs:
# no_connected_worker, every_connected_worker_cordoned,
# every_connected_worker_held_back, no_worker_serves_the_lease_kind,
# the_platform_matches_no_worker,
# the_platform_matches_no_worker_that_serves_the_kind,
# every_matching_worker_is_smaller_than_the_request,
# only_cordoned_workers_could_run_it and only_a_worker_not_serving_could_run_it.
# `display_of_each_variant_is_pinned` builds its values by hand and is ported in
# test_unservable_display.mojo.
#
# Differences from the Rust tests: the scheduler's `waiting` and `unservable` are
# free functions of `js_sched.scheduler.view`.
#
# Catches: a reason that names the wrong cause (a cordon where the platform is the
# problem), a text that differs from the typed reason, and a wait that is not told
# to its callers.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report, request_from_platform
from js_sched.input import DaemonInstance, Event, Input, Request
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.machine import apply
from js_sched.scheduler.view import unservable, waiting
from js_sched.testing_rig import GIB, entry, key_n, w
from js_sched.unservable import HeldWorker, Unservable
from js_types.sched import (
    Effect,
    FarmTime,
    LeaseKind,
    NodePhase,
    OperationId,
    Qos,
    Resources,
    WaiterId,
)


def _request(kind: LeaseKind, platform: List[CapEntry], var resources: Resources) raises -> Request:
    var r = Request.new(key_n(1), kind, resources^)
    r.qos = Qos.Ci()
    r.needs = request_from_platform(platform)
    return r^


def _caps(os: String, drivers: List[String]) raises -> NodeCaps:
    var arch = String("x86_64")
    if os == "macos":
        arch = "arm64"
    var report = List[CapEntry]()
    report.append(entry("arch", arch))
    report.append(entry("os", os))
    return node_caps_from_report(report).with_drivers(drivers)


def _drivers(first: String) -> List[String]:
    var out = List[String]()
    out.append(first)
    return out^


def _action(platform: List[CapEntry]) raises -> Request:
    return _request(LeaseKind.Action, platform, Resources.new(1_000, GIB))


def _os(family: String) -> List[CapEntry]:
    var out = List[CapEntry]()
    out.append(entry("OSFamily", family))
    return out^


struct Waits(Movable):
    """The typed reason a request waits for and the text its callers are told."""

    var cause: Unservable
    var text: String

    def __init__(out self, var cause: Unservable, var text: String):
        self.cause = cause^
        self.text = text^


struct Harness(Movable):
    var s: Scheduler

    def __init__(out self):
        self.s = Scheduler(1)

    def feed(mut self, var event: Event) -> List[Effect]:
        return apply(self.s, Input.new(FarmTime.default(), event^))

    def worker(mut self, name: String, var caps: NodeCaps):
        _ = self.feed(
            Event.WorkerUp(
                w(name), DaemonInstance.new(name), False, Resources.new(4_000, 8 * GIB), caps^
            )
        )

    def wait_on(mut self, var request: Request) raises -> Waits:
        """Submits `request` and ticks: the typed reason the scheduler records
        for it, and the text its callers are told."""
        _ = self.feed(Event.Submit(WaiterId(value=0), request^))
        var told = self.feed(Event.Tick())
        var op = OperationId(value=0)
        var cause = unservable(self.s, op)
        assert_true(Bool(cause))
        var text = waiting(self.s, op)
        assert_true(Bool(text))
        # One reason, two forms.
        assert_equal(String(cause.value()), text.value())
        var announced = False
        for e in told:
            if e.is_waiting() and Bool(e.waiting.value().reason):
                if e.waiting.value().reason.value() == text.value():
                    announced = True
        assert_true(announced)
        return Waits(cause.take(), text.take())


def test_no_connected_worker() raises:
    var h = Harness()
    var got = h.wait_on(_action(List[CapEntry]()))
    assert_true(got.cause == Unservable.NoWorker())
    assert_equal(got.text, "no worker is connected")


def test_every_connected_worker_cordoned() raises:
    var h = Harness()
    h.worker("a", _caps("linux", _drivers("container")))
    _ = h.feed(Event.Cordon(w("a")))
    # None of them could run it even uncordoned, so the cordon is not the
    # reason.
    var got = h.wait_on(_action(_os("macos")))
    assert_true(got.cause == Unservable.EveryWorkerCordoned())
    assert_equal(got.text, "every connected worker is cordoned")


def test_every_connected_worker_held_back() raises:
    var h = Harness()
    h.worker("a", _caps("linux", _drivers("container")))
    h.worker("b", _caps("linux", _drivers("container")))
    _ = h.feed(Event.Cordon(w("a")))
    _ = h.feed(Event.Phase(w("b"), NodePhase.Quarantined("probe")))
    var got = h.wait_on(_action(_os("macos")))
    assert_true(got.cause == Unservable.EveryWorkerHeldBack())
    assert_equal(got.text, "every connected worker is cordoned or not serving")


def test_no_worker_serves_the_lease_kind() raises:
    var h = Harness()
    h.worker("a", _caps("linux", _drivers("container")))
    h.worker("b", _caps("linux", _drivers("container")))
    var got = h.wait_on(
        _request(LeaseKind.WholeMachine, List[CapEntry](), Resources.new(1_000, GIB))
    )
    assert_true(got.cause == Unservable.NoDriver(2, LeaseKind.WholeMachine))
    assert_equal(
        got.text,
        "none of the 2 live worker(s) serves lease kind whole_machine: that needs a driver"
        " among native-whole-machine",
    )


def test_the_platform_matches_no_worker() raises:
    var h = Harness()
    h.worker("a", _caps("linux", _drivers("container")))
    var got = h.wait_on(_action(_os("macos")))
    var lacks = List[String]()
    lacks.append("os=macos")
    assert_true(
        got.cause == Unservable.PlatformMismatch(1, False, LeaseKind.Action, w("a"), lacks^)
    )
    assert_equal(
        got.text,
        "none of the 1 live worker(s) satisfies the action's platform; the closest, a,"
        " lacks os=macos",
    )


def test_the_platform_matches_no_worker_that_serves_the_kind() raises:
    var h = Harness()
    h.worker("a", _caps("linux", _drivers("container")))
    h.worker("b", _caps("linux", _drivers("vm")))
    var got = h.wait_on(_action(_os("macos")))
    assert_true(got.cause.is_platform_mismatch())
    assert_equal(got.cause.serving(), 1)
    assert_true(got.cause.some_cannot_serve())
    assert_equal(
        got.text,
        "none of the 1 live worker(s) serving lease kind action satisfies the action's"
        " platform; the closest, a, lacks os=macos",
    )


def test_every_matching_worker_is_smaller_than_the_request() raises:
    var h = Harness()
    h.worker("a", _caps("linux", _drivers("container")))
    h.worker("b", _caps("linux", _drivers("container")))
    h.worker("m", _caps("macos", _drivers("native")))
    var asked = Resources.new(64_000, 128 * GIB)
    var got = h.wait_on(_request(LeaseKind.Action, _os("linux"), asked.copy()))
    assert_true(got.cause == Unservable.TooLarge(2, asked^))
    assert_equal(
        got.text,
        "the 2 live worker(s) that satisfy the action's platform are all smaller than its"
        " request (64000 millicores, "
        + String(128 * GIB)
        + " bytes of memory, 0 GPU(s), 0 VM slot(s))",
    )


def test_only_cordoned_workers_could_run_it() raises:
    var h = Harness()
    h.worker("a", _caps("linux", _drivers("container")))
    h.worker("m", _caps("macos", _drivers("native")))
    _ = h.feed(Event.Cordon(w("m")))
    var got = h.wait_on(_action(_os("macos")))
    var held = List[HeldWorker]()
    held.append(HeldWorker(w("m"), NodePhase.Serving()))
    assert_true(got.cause == Unservable.Cordoned(held^))
    assert_equal(got.text, "every live worker that can run it is cordoned: m")


def test_only_a_worker_not_serving_could_run_it() raises:
    var h = Harness()
    h.worker("a", _caps("linux", _drivers("container")))
    h.worker("m", _caps("macos", _drivers("native")))
    h.worker("n", _caps("macos", _drivers("native")))
    _ = h.feed(Event.Cordon(w("m")))
    _ = h.feed(Event.Phase(w("n"), NodePhase.Quarantined("probe")))
    var got = h.wait_on(_action(_os("macos")))
    var held = List[HeldWorker]()
    held.append(HeldWorker(w("m"), NodePhase.Serving()))
    held.append(HeldWorker(w("n"), NodePhase.Quarantined("probe")))
    assert_true(got.cause == Unservable.Cordoned(held^))
    assert_equal(
        got.text,
        "every live worker that can run it is cordoned or not serving: m, n (quarantined)",
    )


def main() raises:
    test_no_connected_worker()
    test_every_connected_worker_cordoned()
    test_every_connected_worker_held_back()
    test_no_worker_serves_the_lease_kind()
    test_the_platform_matches_no_worker()
    test_the_platform_matches_no_worker_that_serves_the_kind()
    test_every_matching_worker_is_smaller_than_the_request()
    test_only_cordoned_workers_could_run_it()
    test_only_a_worker_not_serving_could_run_it()
    print("test_unservable_sched: PASS")
