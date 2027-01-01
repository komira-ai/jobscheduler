# =============================================================================
# test_memory_percent.mojo: `memory_schedulable_percent` in the scheduler: the
# share of a worker's reported memory that admission books against. Each test
# registers a worker of 251 GiB.
#
# The port of crates/js-sched/tests/memory_percent.rs: the tests
# `ninety_percent_admits_exactly_its_floor_and_refuses_one_byte_more`,
# `a_hundred_percent_books_the_whole_capacity`,
# `requests_above_the_effective_capacity_are_placed_nowhere_else`,
# `the_capacity_shown_is_the_cut_one_applied_once_and_only_to_memory`,
# `the_cut_is_a_floor_and_cannot_overflow`,
# `a_percent_outside_one_to_a_hundred_is_refused_naming_the_key`,
# `a_reading_is_judged_plausible_against_the_reported_memory`,
# `the_scheduler_reports_the_share_it_was_built_with` and
# `a_request_is_runnable_on_another_schedulers_worker_only_within_the_cut`.
#
# Differences from the Rust tests: the rig is `js_sched.testing_load`; the wide
# arithmetic is done with a split into hundreds (`_ninety`, and the wide figure of the overflow test) that does
# not share the code under test.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import NodeCaps
from js_sched.admission.config import LoadConfig
from js_sched.headroom import MemoryPercent
from js_sched.input import Event
from js_sched.scheduler.core import Scheduler, memory_percent, with_memory_percent
from js_sched.scheduler.view import capacity, load_counters
from js_sched.testing_load import GIB, Rig, caps as driver_caps, w, warm
from js_types.sched import LeaseId, LeaseKind, Resources
from js_sched.admission.counters import Prediction


def _node() -> Resources:
    """The worker of these tests."""
    var r = Resources.new(96_000, 251 * GIB)
    r.leases = Optional[UInt64](UInt64(64))
    r.gpus = 2
    r.vms = 3
    r.disk_bytes = 40 * GIB
    return r^


def _ninety() -> UInt64:
    """`floor(251 GiB * 90 / 100)`, computed by splitting into hundreds so that
    it does not share the code under test."""
    var total = 251 * GIB
    var hundreds = total // 100
    var rest = total % 100
    return hundreds * 90 + rest * 90 // 100


def _caps() raises -> NodeCaps:
    """A container worker that also runs VMs and whole-machine leases."""
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("vm")
    drivers.append("native-whole-machine")
    return driver_caps("container").with_drivers(drivers)


def _rig(percent: UInt32) raises -> Rig:
    """A rig whose scheduler books `percent` of a worker's memory, with worker `a`
    registered."""
    var r = Rig(LoadConfig.default())
    with_memory_percent(r.s, MemoryPercent.new(percent))
    r.up_with("a", _node(), _caps())
    r.baseline("a")
    return r^


def _started(mut r: Rig, memories: List[UInt64]) -> Int:
    """How many of the actions predicted at `memories` bytes (each limited to 8
    GiB, one core) start in one round."""
    for memory in memories:
        _ = r.action(1_000, 8 * GIB, Optional[Prediction](warm(250, memory)))
    return len(r.tick())


def _pair(first: UInt64, second: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    out.append(first)
    out.append(second)
    return out^


def test_ninety_percent_admits_exactly_its_floor_and_refuses_one_byte_more() raises:
    var limit = _ninety()
    var a = _rig(90)
    assert_equal(_started(a, _pair(limit - 4096, 4096)), 2)
    var b = _rig(90)
    assert_equal(_started(b, _pair(limit - 4096, 4097)), 1)
    var c = _rig(100)
    assert_equal(_started(c, _pair(limit - 4096, 4097)), 2)


def test_a_hundred_percent_books_the_whole_capacity() raises:
    var all = 251 * GIB
    assert_equal(Int(MemoryPercent.default().get()), 100)
    var a = _rig(100)
    assert_equal(_started(a, _pair(all - 4096, 4096)), 2)
    var b = _rig(100)
    assert_equal(_started(b, _pair(all - 4096, 4097)), 1)


def _place(percent: UInt32, kind: LeaseKind, memory: UInt64) raises -> Int:
    var r = _rig(percent)
    var request = r.request(kind, 1_000, memory)
    request.resources = request.resources.with_vms(UInt64(1) if kind == LeaseKind.Vm else UInt64(0))
    _ = r.submit(request^)
    return len(r.tick())


def test_requests_above_the_effective_capacity_are_placed_nowhere_else() raises:
    var kinds = List[LeaseKind]()
    kinds.append(LeaseKind.Action)
    kinds.append(LeaseKind.WholeMachine)
    kinds.append(LeaseKind.Vm)
    for kind in kinds:
        var memory = 230 * GIB if kind == LeaseKind.Action else 251 * GIB
        assert_equal(_place(90, kind, memory), 0, "over the effective capacity")
        assert_equal(_place(100, kind, memory), 1, "at 100%")
    assert_equal(_place(90, LeaseKind.Action, 8 * GIB), 1, "a small action is placed")


def test_the_capacity_shown_is_the_cut_one_applied_once_and_only_to_memory() raises:
    var r = _rig(90)
    var cut = _node()
    cut.memory_bytes = _ninety()
    assert_true(capacity(r.s, w("a")).value() == cut)
    for _ in range(2):
        _ = r.feed(Event.Capacity(w("a"), _node(), _caps()))
        assert_true(capacity(r.s, w("a")).value() == cut, "a report is cut from itself")
    var smaller = Resources.new(8_000, 100 * GIB)
    _ = r.feed(Event.Capacity(w("a"), smaller^, _caps()))
    assert_true(
        capacity(r.s, w("a")).value() == Resources.new(8_000, 90 * GIB), "a changed report"
    )


def _p(n: UInt32) raises -> MemoryPercent:
    return MemoryPercent.new(n)


def test_the_cut_is_a_floor_and_cannot_overflow() raises:
    assert_equal(_p(90).of_bytes(251 * GIB), _ninety())
    assert_equal(_p(1).of_bytes(199), UInt64(1))
    assert_equal(_p(1).of_bytes(99), UInt64(0))
    assert_equal(_p(100).of_bytes(UInt64.MAX), UInt64.MAX)
    # `floor(u64::MAX * 99 / 100)`, split into hundreds.
    var wide = UInt64.MAX // 100 * 99 + UInt64.MAX % 100 * 99 // 100
    assert_equal(_p(99).of_bytes(UInt64.MAX), wide)
    assert_equal(Int(MemoryPercent.clamped(0).get()), 1)
    assert_equal(Int(MemoryPercent.clamped(101).get()), 100)
    assert_equal(Int(MemoryPercent.clamped(70).get()), 70)


def test_a_percent_outside_one_to_a_hundred_is_refused_naming_the_key() raises:
    var bad = List[UInt32]()
    bad.append(0)
    bad.append(101)
    bad.append(255)
    bad.append(256)
    bad.append(100_000)
    for value in bad:
        var refused = False
        try:
            _ = MemoryPercent.new(value)
        except e:
            refused = True
            var text = String(e)
            assert_true("memory_schedulable_percent" in text)
            assert_true(String(value) in text)
        assert_true(refused)
    assert_equal(Int(MemoryPercent.new(1).get()), 1)
    assert_equal(Int(MemoryPercent.new(100).get()), 100)


def test_a_reading_is_judged_plausible_against_the_reported_memory() raises:
    var r = _rig(20)
    var accepted = load_counters(r.s).readings_accepted

    r.window("a", 1_000, 251 * GIB, List[LeaseId]())
    var counters = load_counters(r.s)
    assert_equal(counters.readings_dropped, UInt64(0), "the whole machine in use")
    assert_equal(counters.readings_accepted, accepted + 1)

    r.window("a", 1_000, 4 * 251 * GIB, List[LeaseId]())
    assert_equal(load_counters(r.s).readings_dropped, UInt64(0), "exactly four times")
    r.window("a", 1_000, 4 * 251 * GIB + 1, List[LeaseId]())
    assert_equal(load_counters(r.s).readings_dropped, UInt64(1), "a byte more")


def test_the_scheduler_reports_the_share_it_was_built_with() raises:
    assert_true(memory_percent(Scheduler(1)) == MemoryPercent.FULL)
    var p = _p(90)
    var s = Scheduler(1)
    with_memory_percent(s, p)
    assert_true(memory_percent(s) == p)


def test_a_request_is_runnable_on_another_schedulers_worker_only_within_the_cut() raises:
    var r = _rig(90)
    var ninety_percent = _p(90)
    var fits = r.request(LeaseKind.Action, 1_000, _ninety())
    var over = r.request(LeaseKind.Action, 1_000, _ninety() + 1)
    assert_true(ninety_percent.runnable_on(fits, _caps(), _node()))
    assert_false(ninety_percent.runnable_on(over, _caps(), _node()))
    assert_true(MemoryPercent.FULL.runnable_on(over, _caps(), _node()))

    var vm = r.request(LeaseKind.Vm, 1_000, GIB)
    var containers_only = driver_caps("container")
    assert_true(MemoryPercent.FULL.runnable_on(vm, _caps(), _node()))
    assert_false(MemoryPercent.FULL.runnable_on(vm, containers_only, _node()))


def main() raises:
    test_ninety_percent_admits_exactly_its_floor_and_refuses_one_byte_more()
    test_a_hundred_percent_books_the_whole_capacity()
    test_requests_above_the_effective_capacity_are_placed_nowhere_else()
    test_the_capacity_shown_is_the_cut_one_applied_once_and_only_to_memory()
    test_the_cut_is_a_floor_and_cannot_overflow()
    test_a_percent_outside_one_to_a_hundred_is_refused_naming_the_key()
    test_a_reading_is_judged_plausible_against_the_reported_memory()
    test_the_scheduler_reports_the_share_it_was_built_with()
    test_a_request_is_runnable_on_another_schedulers_worker_only_within_the_cut()
    print("test_memory_percent: PASS")
