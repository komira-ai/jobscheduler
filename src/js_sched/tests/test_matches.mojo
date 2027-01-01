# =============================================================================
# test_matches.mojo: the platform matches a scheduler holds between rounds.
#
# The port of crates/js-sched/src/scheduler/matches_tests.rs: the tests
# held_matches_match_each_live_worker_once_over_the_rounds,
# a_capacity_report_forgets_the_held_matches,
# a_registration_forgets_the_held_matches,
# a_change_of_the_live_workers_matches_again,
# dropped_matches_are_made_again_each_round,
# held_matches_are_kept_per_lease_kind and
# held_matches_place_as_fresh_matches_do_over_generated_runs.
#
# Differences from the Rust tests:
# - A placement is read as the worker names its grants went to, joined by a
#   comma; effects are compared with `Effect.__eq__`.
# - The generator is the same xorshift64 over `UInt64`, which wraps as Rust's
#   shifts discard bits; `seed.wrapping_mul` is the wrapping `*`.
#
# Catches: matches held between rounds still made again in every round, or not
# counted; a held match kept after a worker's capabilities changed, or over a
# change of the live workers; dropped matches still used by the next round; held
# matches keyed by the platform alone and not by the lease kind; a held match
# that outlives what it was made from and changes a placement, a wait or a
# refusal.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report, request_from_platform
from js_sched.input import DaemonInstance, Event, Input, Request
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.machine import apply
from js_sched.scheduler.matches import drop_matches, hold_matches, match_evaluations
from js_types.sched import (
    Effect,
    FarmTime,
    LeaseKind,
    Qos,
    Resources,
    WaiterId,
    WorkKey,
    WorkerId,
)

comptime GIB: UInt64 = 1 << 30


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _caps(report: List[CapEntry], driver: String) raises -> NodeCaps:
    """A node that runs `driver`, reporting `report`."""
    var drivers = List[String]()
    drivers.append(driver.copy())
    return node_caps_from_report(report).with_drivers(drivers)


def _entry(key: String, value: String) -> CapEntry:
    return CapEntry(key.copy(), value.copy())


def _linux() raises -> NodeCaps:
    var report = List[CapEntry]()
    report.append(_entry("arch", "x86_64"))
    report.append(_entry("os", "linux"))
    return _caps(report, "container")


def _mac() raises -> NodeCaps:
    var report = List[CapEntry]()
    report.append(_entry("arch", "arm64"))
    report.append(_entry("os", "macos"))
    return _caps(report, "container")


def _action(n: UInt64, cores: UInt64, gib: UInt64, platform: List[CapEntry]) raises -> Request:
    """Action `n` of `cores` cores and `gib` GiB, needing `platform`."""
    var request = Request.new(
        WorkKey.new("t", String(n)), LeaseKind.Action, Resources.new(cores * 1_000, gib * GIB)
    )
    request.needs = request_from_platform(platform)
    request.hermetic = False
    request.do_not_cache = True
    return request^


def _os_family(family: String) -> List[CapEntry]:
    var out = List[CapEntry]()
    out.append(_entry("OSFamily", family))
    return out^


def _on_linux(n: UInt64) raises -> Request:
    """A one-core, 1 GiB Linux action numbered `n`."""
    return _action(n, 1, 1, _os_family("linux"))


def _names(workers: List[WorkerId]) -> String:
    var out = String()
    for i in range(len(workers)):
        if i > 0:
            out += ","
        out += workers[i].as_str()
    return out^


struct Rig(Movable):
    """A scheduler for term 1 on a clock the test sets."""

    var s: Scheduler
    var now: FarmTime

    def __init__(out self, hold: Bool):
        """A scheduler that holds its matches if `hold` says so."""
        self.s = Scheduler(1)
        if hold:
            hold_matches(self.s)
        self.now = FarmTime.default()

    def feed(mut self, var event: Event) -> List[Effect]:
        return apply(self.s, Input.new(self.now, event^))

    def up(mut self, name: String, var caps: NodeCaps) raises:
        """Registers `name` with 8 cores, 16 GiB and `caps`."""
        self.up_with(name, 8, caps^)

    def up_with(mut self, name: String, cores: UInt64, var caps: NodeCaps) raises:
        """Registers `name` with `cores` cores, 16 GiB and `caps`."""
        var event = Event.WorkerUp(
            _w(name), DaemonInstance.new(name), False, Resources.new(cores * 1_000, 16 * GIB), caps^
        )
        assert_equal(len(self.feed(event^)), 0)

    def round(mut self, n: UInt64, var request: Request) -> List[WorkerId]:
        """Submits `request` as waiter `n` and ticks: one placement round. The
        worker of each lease it granted."""
        var effects = self.feed(Event.Submit(WaiterId(value=n), request^))
        for e in self.feed(Event.Tick()):
            effects.append(e.copy())
        var out = List[WorkerId]()
        for e in effects:
            if e.is_commit() and e.record.value().lease:
                out.append(e.record.value().lease.value().worker.copy())
        return out^

    def evaluations(self) -> UInt64:
        return match_evaluations(self.s)


def test_held_matches_match_each_live_worker_once_over_the_rounds() raises:
    var placed = List[String]()
    var counts = List[UInt64]()
    var sizes_ok = True
    for hold in range(2):
        var rig = Rig(hold == 0)
        rig.up("a", _linux())
        rig.up("b", _linux())
        rig.up("c", _linux())
        var rounds = String()
        for n in range(4):
            var got = rig.round(UInt64(n), _on_linux(UInt64(n)))
            if len(got) != 1:
                sizes_ok = False
            rounds += "[" + _names(got) + "]"
        placed.append(rounds^)
        counts.append(rig.evaluations())
    assert_equal(placed[0], placed[1])
    assert_true(sizes_ok)
    assert_equal(counts[0], UInt64(3))
    assert_equal(counts[1], UInt64(12))


def test_a_capacity_report_forgets_the_held_matches() raises:
    var rig = Rig(True)
    rig.up("a", _linux())
    rig.up("b", _linux())
    assert_equal(len(rig.round(0, _on_linux(0))), 1)
    assert_equal(rig.evaluations(), UInt64(2))
    var report = Event.Capacity(_w("a"), Resources.new(8_000, 16 * GIB), _mac())
    assert_equal(len(rig.feed(report^)), 0)
    for n in range(1, 4):
        assert_equal(_names(rig.round(UInt64(n), _on_linux(UInt64(n)))), "b")
    assert_equal(rig.evaluations(), UInt64(4))


def test_a_registration_forgets_the_held_matches() raises:
    var rig = Rig(True)
    rig.up("a", _linux())
    rig.up_with("b", 1, _linux())
    assert_equal(_names(rig.round(0, _action(0, 2, 1, _os_family("linux")))), "a")
    rig.up("a", _mac())
    rig.up("c", _linux())
    for n in range(1, 4):
        assert_equal(_names(rig.round(UInt64(n), _action(UInt64(n), 2, 1, _os_family("linux")))), "c")
    assert_equal(rig.evaluations(), UInt64(2 + 3))


def test_a_change_of_the_live_workers_matches_again() raises:
    var rig = Rig(True)
    rig.up("a", _linux())
    rig.up_with("b", 1, _linux())
    assert_equal(_names(rig.round(0, _action(0, 2, 1, _os_family("linux")))), "a")
    assert_equal(rig.evaluations(), UInt64(2))
    assert_equal(len(rig.feed(Event.Cordon(_w("a")))), 0)
    assert_equal(_names(rig.round(1, _on_linux(1))), "b")
    assert_equal(rig.evaluations(), UInt64(3))
    assert_equal(len(rig.feed(Event.Uncordon(_w("a")))), 0)
    # An uncordon with nothing queued matches nothing.
    assert_equal(rig.evaluations(), UInt64(3))
    assert_equal(_names(rig.round(2, _on_linux(2))), "a")
    assert_equal(rig.evaluations(), UInt64(5))


def test_dropped_matches_are_made_again_each_round() raises:
    var rig = Rig(True)
    rig.up("a", _linux())
    _ = rig.round(0, _on_linux(0))
    _ = rig.round(1, _on_linux(1))
    assert_equal(rig.evaluations(), UInt64(1))
    drop_matches(rig.s)
    _ = rig.round(2, _on_linux(2))
    _ = rig.round(3, _on_linux(3))
    assert_equal(rig.evaluations(), UInt64(3))


def test_held_matches_are_kept_per_lease_kind() raises:
    var rig = Rig(True)
    rig.up("a", _linux())
    var report = List[CapEntry]()
    report.append(_entry("arch", "x86_64"))
    report.append(_entry("os", "linux"))
    rig.up("v", _caps(report, "vm"))
    assert_equal(_names(rig.round(0, _on_linux(0))), "a")
    var vm = _on_linux(1)
    vm.kind = LeaseKind.Vm
    assert_equal(_names(rig.round(1, vm^)), "v")
    assert_equal(rig.evaluations(), UInt64(2 + 2))


struct _Gen(Movable):
    """A generator of test events: xorshift64, seeded."""

    var state: UInt64

    def __init__(out self, seed: UInt64):
        self.state = seed

    def below(mut self, n: UInt64) -> UInt64:
        self.state ^= self.state << 13
        self.state ^= self.state >> 7
        self.state ^= self.state << 17
        return self.state % n


def _platform(n: UInt64) -> List[CapEntry]:
    """The platforms the generated actions ask for."""
    if n == 1:
        return _os_family("linux")
    if n == 2:
        return _os_family("Darwin")
    var out = List[CapEntry]()
    if n == 3:
        out.append(_entry("ISA", "x86-64"))
    return out^


def _node(g: UInt64) raises -> NodeCaps:
    if g == 0:
        return _linux()
    return _mac()


def _event(mut g: _Gen, n: UInt64) raises -> Optional[Event]:
    """The event numbered `n` the generator picks: a worker of the four names
    registering or reporting new capabilities, a cordon or an uncordon, an action
    submitted, a tick, or the clock moved on (the caller's to do: empty)."""
    var names = List[String]()
    names.append("a")
    names.append("b")
    names.append("c")
    names.append("d")
    var name = names[Int(g.below(4))].copy()
    var node = _node(g.below(2))
    var pick = g.below(10)
    if pick == 0:
        var cores = 1 + g.below(8)
        var gib = 1 + g.below(16)
        return Optional[Event](
            Event.WorkerUp(
                _w(name),
                DaemonInstance.new(name),
                False,
                Resources.new(cores * 1_000, gib * GIB),
                node^,
            )
        )
    if pick == 1:
        var cores = 1 + g.below(8)
        var gib = 1 + g.below(16)
        return Optional[Event](
            Event.Capacity(_w(name), Resources.new(cores * 1_000, gib * GIB), node^)
        )
    if pick == 2:
        return Optional[Event](Event.Cordon(_w(name)))
    if pick == 3:
        return Optional[Event](Event.Uncordon(_w(name)))
    if pick >= 4 and pick <= 6:
        var cores = 1 + g.below(4)
        var gib = 1 + g.below(8)
        var platform = _platform(g.below(4))
        return Optional[Event](
            Event.Submit(WaiterId(value=n), _action(n, cores, gib, platform))
        )
    if pick == 7 or pick == 8:
        return Optional[Event](Event.Tick())
    return Optional[Event]()


def _same(a: List[Effect], b: List[Effect]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def test_held_matches_place_as_fresh_matches_do_over_generated_runs() raises:
    var grants = 0
    var held_total = UInt64(0)
    var fresh_total = UInt64(0)
    for seed in range(1, 65):
        var g = _Gen(UInt64(seed) * UInt64(11400714819323198485))
        var held = Rig(True)
        var fresh = Rig(False)
        for n in range(200):
            var event = _event(g, UInt64(n))
            if not event:
                # On by up to 20 s: past the lease grace, a worker not heard
                # from falls silent.
                var by = g.below(20_000)
                held.now = FarmTime.from_millis(held.now.as_millis() + by)
                fresh.now = FarmTime.from_millis(fresh.now.as_millis() + by)
                continue
            var effects = held.feed(event.value().copy())
            for e in effects:
                if e.is_commit() and e.record.value().lease:
                    grants += 1
            var other = fresh.feed(event.take())
            assert_true(_same(effects, other), "seed " + String(seed) + ", event " + String(n))
        assert_true(held.evaluations() <= fresh.evaluations(), "seed " + String(seed))
        held_total += held.evaluations()
        fresh_total += fresh.evaluations()
    assert_true(grants > 0)
    assert_true(held_total < fresh_total)


def main() raises:
    test_held_matches_match_each_live_worker_once_over_the_rounds()
    test_a_capacity_report_forgets_the_held_matches()
    test_a_registration_forgets_the_held_matches()
    test_a_change_of_the_live_workers_matches_again()
    test_dropped_matches_are_made_again_each_round()
    test_held_matches_are_kept_per_lease_kind()
    test_held_matches_place_as_fresh_matches_do_over_generated_runs()
    print("test_matches: PASS")
