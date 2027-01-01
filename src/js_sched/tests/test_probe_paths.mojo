# =============================================================================
# test_probe_paths.mojo: probes (`Request.pin`) on the paths a request takes after
# it is admitted: the room and load boundaries of its worker, the kinds and shapes
# it may ask for, memory floors and the memory ladder, reruns and a store outage,
# its worker changing while it waits, and twins. Through the scheduler's public
# inputs.
#
# The port of crates/js-sched/tests/probe_paths.rs: the tests
# a_probe_is_held_to_its_workers_cpu_slack_exactly,
# a_probe_is_held_to_its_workers_lease_cap,
# two_probes_for_the_last_core_of_their_worker_take_it_one_after_the_other,
# a_whole_worker_probe_waits_for_its_worker_to_empty_and_books_all_of_it,
# a_gpu_probe_waits_for_the_gpu_of_its_worker,
# a_vm_probe_runs_on_a_worker_that_serves_vms_and_waits_for_its_slot,
# a_probe_takes_no_memory_floor_of_its_key, a_probe_takes_no_key_floor,
# a_probe_killed_for_memory_climbs_only_to_its_workers_memory,
# a_probe_reruns_on_its_worker_and_is_not_placed_while_the_store_is_down,
# a_waiting_probe_is_refused_when_its_worker_changes,
# a_waiting_probe_is_refused_exactly_when_its_worker_goes_silent and
# a_probe_first_and_probes_for_two_workers_are_operations_of_their_own.
#
# Differences from the Rust tests: the scheduler's methods are free functions of
# `js_sched.scheduler.*`; the rig is `js_sched.testing_probe`; the three changes
# of `a_waiting_probe_is_refused_when_its_worker_changes` are cases numbered in a
# helper; grants are ordered by an insertion sort on the operation id.
#
# Catches: a probe placed past its worker's CPU slack or kept short of it, or past
# its cap on leases; two probes for the last room both placed in one round; a probe
# that asks for a whole worker placed beside a lease; a GPU or VM probe placed past
# the GPUs or slots; a probe raised to a memory floor or a key floor learned on a
# larger worker; a probe killed at its memory limit raised past its worker; a probe
# whose rerun is placed on another worker, or placed while the store is down; a
# waiting probe that is not refused when its worker is opened, drained, not serving,
# smaller or silent, or refused before the lease grace ends; a probe joined to an
# ordinary request or two probes made one operation.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, node_caps_from_report
from js_sched import Cordon
from js_sched.fence import LEASE_GRACE_NS
from js_sched.input import Event, Request
from js_sched.probe import ProbeRefusal
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.memory import restore_floors, restore_key_floors, set_size_key
from js_sched.scheduler.memory_state import Floor, KeyFloor
from js_sched.scheduler.outage import store_available, store_unavailable
from js_sched.scheduler.view import booked, leases_on, next_operation, request as request_of, unservable
from js_sched.state import OpState
from js_sched.testing_probe import GIB, Harness, Ticked, probe, request, secs, w
from js_sched.testing_rig import entry, linux
from js_sched.unservable import Unservable
from js_types.sched import (
    Effect,
    Failure,
    FarmTime,
    LeaseGrant,
    LeaseKind,
    LostWhy,
    NodePhase,
    OperationId,
    Outcome,
    Resources,
)


def _one(grants: List[LeaseGrant]) raises -> LeaseGrant:
    assert_equal(len(grants), 1)
    return grants[0].copy()


def _sorted(grants: List[LeaseGrant]) -> List[LeaseGrant]:
    """`grants` ordered by operation."""
    var out = List[LeaseGrant]()
    for g in grants:
        var at = len(out)
        for i in range(len(out)):
            if g.operation < out[i].operation:
                at = i
                break
        out.insert(at, g.copy())
    return out^


def _fill(mut h: Harness, name: String, from_: Int) raises -> List[LeaseGrant]:
    """Four leases of one core fill a 4-core worker `name`; the grants."""
    for n in range(from_, from_ + 4):
        _ = h.submit(request(UInt8(n)))
    var grants = h.place()
    assert_equal(len(grants), 4)
    for g in grants:
        assert_true(g.worker == w(name))
    return grants^


def _refuses(effects: List[Effect], op: OperationId, why: ProbeRefusal) -> Bool:
    """Whether `effects` propose the refusal of `op` for `why`, and nothing is
    granted."""
    var text = String(why)
    var refused = False
    var granted = False
    for e in effects:
        if e.is_commit():
            var record = e.record.value().copy()
            if record.refusal:
                if record.refusal.value().operation == op and record.refusal.value().reason == text:
                    refused = True
            if record.lease:
                granted = True
    return refused and not granted


def _memory_of(h: Harness, op: OperationId) -> UInt64:
    """The memory the request of `op` books, in bytes."""
    var got = request_of(h.s, op)
    if got:
        return got.value().resources.memory_bytes
    return 0


def test_a_probe_is_held_to_its_workers_cpu_slack_exactly() raises:
    var h = Harness()
    h.worker_of("a", Resources.new(10_000, 32 * GIB), linux())
    for n in range(1, 11):
        _ = h.submit(request(UInt8(n)))
    assert_equal(len(h.place()), 10)
    h.cordon("a")
    var within = h.submit(probe(20, "a"))
    var over = h.submit(probe(21, "a"))
    var grants = h.place()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == within)
    assert_true(grants[0].worker == w("a"))
    assert_true(h.state(over) == OpState.Queued())


def test_a_probe_is_held_to_its_workers_lease_cap() raises:
    var h = Harness()
    var capped = Resources.new(4_000, 8 * GIB).with_lease_cap(1)
    h.worker_of("a", capped^, linux())
    _ = h.submit(request(1))
    var held = _one(h.place())
    h.cordon("a")
    var op = h.submit(probe(2, "a"))
    # The one slot is taken.
    assert_equal(len(h.place()), 0)
    assert_true(h.state(op) == OpState.Queued())
    h.finish(held)
    var grant = _one(h.place())
    assert_true(grant.operation == op)
    assert_true(grant.worker == w("a"))


def test_two_probes_for_the_last_core_of_their_worker_take_it_one_after_the_other() raises:
    var h = Harness()
    h.worker("a")
    h.worker("b")
    for n in range(1, 4):
        _ = h.submit(request(UInt8(n)))
    # Spread over two workers: put three on `a` alone by cordoning `b` first.
    h.cordon("b")
    var three = h.place()
    for g in three:
        assert_true(g.worker == w("a"))
    h.cordon("a")
    var first = h.submit(probe(10, "a"))
    var second = h.submit(probe(11, "a"))
    var grants = h.place()
    # One core is left within the slack (4.4 cores), so only one of the two
    # takes it.
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == first)
    assert_true(grants[0].worker == w("a"))
    assert_true(h.state(second) == OpState.Queued())
    h.finish(grants[0])
    # The second takes the freed core.
    var grant = _one(h.place())
    assert_true(grant.operation == second)
    assert_true(grant.worker == w("a"))
    assert_equal(len(leases_on(h.s, w("b"))), 0)


def test_a_whole_worker_probe_waits_for_its_worker_to_empty_and_books_all_of_it() raises:
    var h = Harness()
    h.worker("a")
    h.worker("b")
    h.cordon("b")
    _ = h.submit(request(1))
    var held = _one(h.place())
    _ = h.feed(Event.Uncordon(w("b")))
    h.cordon("a")
    var whole = probe(2, "a")
    whole.whole_worker = True
    var op = h.submit(whole^)
    # a holds a lease.
    assert_equal(len(h.place()), 0)
    h.finish(held)
    var grant = _one(h.place())
    assert_true(grant.operation == op)
    assert_true(grant.worker == w("a"))
    var all = booked(h.s, w("a"))
    assert_true(Bool(all) and all.value() == Resources.new(4_000, 8 * GIB))
    _ = h.submit(request(3))
    # b takes ordinary work.
    var after = _one(h.place())
    assert_true(after.worker == w("b"))


def test_a_gpu_probe_waits_for_the_gpu_of_its_worker() raises:
    var h = Harness()
    var gpu = Resources.new(4_000, 8 * GIB).with_gpus(1)
    h.worker_of("a", gpu^, linux())
    var first = request(1)
    first.resources = Resources.new(1_000, GIB).with_gpus(1)
    _ = h.submit(first^)
    # a takes the GPU lease.
    var held = _one(h.place())
    h.cordon("a")
    var wants = probe(2, "a")
    wants.resources = Resources.new(1_000, GIB).with_gpus(1)
    var op = h.submit(wants^)
    # The GPU is held.
    assert_equal(len(h.place()), 0)
    h.finish(held)
    var grant = _one(h.place())
    assert_true(grant.operation == op)


def _vm(n: UInt8) -> Resources:
    """A VM of 2 cores and 4 GiB, with one slot."""
    return Resources.new(2_000, 4 * GIB).with_vms(1)


def _vm_probe(n: UInt8) -> Request:
    var r = probe(n, "mac")
    r.kind = LeaseKind.Vm
    r.resources = _vm(n)
    return r^


def test_a_vm_probe_runs_on_a_worker_that_serves_vms_and_waits_for_its_slot() raises:
    var h = Harness()
    var report = List[CapEntry]()
    report.append(entry("arch", "arm64"))
    report.append(entry("os", "macos"))
    var drivers = List[String]()
    drivers.append("vm")
    var caps = node_caps_from_report(report).with_drivers(drivers)
    var one_slot = Resources.new(8_000, 16 * GIB).with_vms(1)
    h.worker_of("mac", one_slot^, caps^)
    h.cordon("mac")
    var first = h.submit(_vm_probe(1))
    var second = h.submit(_vm_probe(2))
    var grants = h.place()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == first)
    assert_true(h.state(second) == OpState.Queued())
    h.finish(grants[0])
    var grant = _one(h.place())
    assert_true(grant.operation == second)


def test_a_probe_takes_no_memory_floor_of_its_key() raises:
    var h = Harness()
    h.worker_of("big", Resources.new(4_000, 32 * GIB), linux())
    h.worker("a")
    h.cordon("a")
    var floors = List[Floor]()
    floors.append(Floor(request(1).key.copy(), 16 * GIB, 1))
    restore_floors(h.s, floors^)
    var ordinary = h.submit(request(1))
    var probing = h.submit(probe(1, "a"))
    var grants = _sorted(h.place())
    assert_equal(len(grants), 2)
    assert_true(grants[0].operation == ordinary)
    assert_true(grants[0].worker == w("big"))
    assert_true(grants[1].operation == probing)
    assert_true(grants[1].worker == w("a"))
    assert_equal(_memory_of(h, ordinary), 16 * GIB)
    assert_equal(_memory_of(h, probing), GIB)


def test_a_probe_takes_no_key_floor() raises:
    comptime KEY: UInt64 = 7
    var h = Harness()
    h.worker_of("big", Resources.new(4_000, 32 * GIB), linux())
    h.worker("a")
    h.cordon("a")
    var floors = List[KeyFloor]()
    floors.append(KeyFloor(KEY, 8 * GIB, 1))
    restore_key_floors(h.s, floors^)
    var op = next_operation(h.s)
    set_size_key(h.s, op, KEY)
    _ = h.submit(probe(1, "a"))
    # Placed at what it asks.
    var grant = _one(h.place())
    assert_true(grant.operation == op)
    assert_true(grant.worker == w("a"))
    assert_equal(_memory_of(h, op), GIB)


def test_a_probe_killed_for_memory_climbs_only_to_its_workers_memory() raises:
    var h = Harness()
    h.worker_of("big", Resources.new(4_000, 64 * GIB), linux())
    h.worker("a")
    h.cordon("a")
    var op = h.submit(probe(1, "a"))
    var booked_gib = List[UInt64]()
    for _ in range(10):
        var grant = _one(h.place())
        assert_true(grant.worker == w("a"))
        booked_gib.append(_memory_of(h, op) // GIB)
        h.report(grant, Outcome.Failed(Failure.OutOfMemory()))
        if h.state(op).is_done():
            break
    # 1 GiB asked, then the ladder's 4 GiB, then a's whole 8 GiB; killed there
    # it ends.
    assert_equal(len(booked_gib), 3)
    assert_equal(booked_gib[0], UInt64(1))
    assert_equal(booked_gib[1], UInt64(4))
    assert_equal(booked_gib[2], UInt64(8))
    assert_true(h.state(op).is_done())


def test_a_probe_reruns_on_its_worker_and_is_not_placed_while_the_store_is_down() raises:
    var h = Harness()
    h.worker("a")
    h.worker("b")
    h.cordon("a")
    var op = h.submit(probe(1, "a"))
    var grant = _one(h.place())
    h.report(grant, Outcome.Failed(Failure.Lost(LostWhy.DaemonRestarted)))
    assert_true(h.state(op) == OpState.Queued())
    store_unavailable(h.s)
    # Nothing is placed while the store is down.
    assert_equal(len(h.place()), 0)
    store_available(h.s, h.now)
    var rerun = _one(h.place())
    assert_true(rerun.operation == op)
    assert_true(rerun.worker == w("a"))
    assert_equal(len(leases_on(h.s, w("b"))), 0)


def _change(mut h: Harness, kase: Int, deadline: FarmTime) raises -> ProbeRefusal:
    """Changes worker `a` as case `kase` says (drained, not serving, made
    smaller); the refusal that follows."""
    if kase == 0:
        _ = h.feed(Event.Drain(w("a"), deadline))
        return ProbeRefusal.Draining(w("a"), Cordon.Draining(deadline))
    if kase == 1:
        _ = h.feed(Event.Phase(w("a"), NodePhase.MemoryPressure()))
        return ProbeRefusal.NotServing(w("a"), NodePhase.MemoryPressure())
    _ = h.feed(Event.Capacity(w("a"), Resources.new(500, GIB), linux()))
    return ProbeRefusal.TooLarge(w("a"), Resources.new(1_000, GIB))


def test_a_waiting_probe_is_refused_when_its_worker_changes() raises:
    # Opened: the uncordon's own round refuses it.
    var h = Harness()
    h.worker("a")
    h.worker("b")
    h.cordon("b")
    _ = _fill(h, "a", 1)
    h.cordon("a")
    var op = h.submit(probe(9, "a"))
    assert_equal(len(h.place()), 0)
    var effects = h.feed(Event.Uncordon(w("a")))
    assert_true(_refuses(effects, op, ProbeRefusal.NotCordoned(w("a"))))

    # Drained, not serving, made smaller: the next round refuses it.
    var deadline = secs(500)
    for kase in range(3):
        var h2 = Harness()
        h2.worker("a")
        h2.worker("b")
        h2.cordon("b")
        _ = _fill(h2, "a", 1)
        h2.cordon("a")
        var op2 = h2.submit(probe(UInt8(10 + kase), "a"))
        assert_equal(len(h2.place()), 0)
        var why = _change(h2, kase, deadline)
        var ticked = h2.tick()
        assert_equal(len(ticked.grants), 0)
        assert_true(_refuses(ticked.other, op2, why))
        var cause = unservable(h2.s, op2)
        assert_true(Bool(cause))
        assert_true(cause.value() == Unservable.Probe(why^))


def test_a_waiting_probe_is_refused_exactly_when_its_worker_goes_silent() raises:
    var h = Harness()
    h.worker("a")
    _ = _fill(h, "a", 1)
    h.cordon("a")
    var op = h.submit(probe(9, "a"))
    var grace = LEASE_GRACE_NS // 1_000_000
    h.now = FarmTime.from_millis(grace - 1)
    var ticked = h.tick()
    assert_equal(len(ticked.grants), 0)
    # Still live.
    for e in ticked.other:
        assert_false(e.is_commit() and Bool(e.record.value().refusal))
    h.now = FarmTime.from_millis(grace)
    var later = h.tick()
    assert_true(_refuses(later.other, op, ProbeRefusal.UnknownHost(w("a"))))


def test_a_probe_first_and_probes_for_two_workers_are_operations_of_their_own() raises:
    var h = Harness()
    h.worker("a")
    h.worker("b")
    h.worker("c")
    h.cordon("a")
    h.cordon("b")
    var on_a = h.submit(probe(1, "a"))
    var ordinary = h.submit(request(1))
    var on_b = h.submit(probe(1, "b"))
    assert_equal(on_a.value, UInt64(0))
    assert_equal(ordinary.value, UInt64(1))
    assert_equal(on_b.value, UInt64(2))
    var grants = _sorted(h.place())
    assert_equal(len(grants), 3)
    assert_true(grants[0].operation == on_a and grants[0].worker == w("a"))
    assert_true(grants[1].operation == ordinary and grants[1].worker == w("c"))
    assert_true(grants[2].operation == on_b and grants[2].worker == w("b"))
    h.finish(grants[0])
    var done = h.state(on_a)
    assert_true(done.is_done())
    var running = h.state(on_b)
    var holding = running.holding()
    assert_true(Bool(holding))
    assert_true(running == OpState.Running(holding.value().lease, w("b")))


def main() raises:
    test_a_probe_is_held_to_its_workers_cpu_slack_exactly()
    test_a_probe_is_held_to_its_workers_lease_cap()
    test_two_probes_for_the_last_core_of_their_worker_take_it_one_after_the_other()
    test_a_whole_worker_probe_waits_for_its_worker_to_empty_and_books_all_of_it()
    test_a_gpu_probe_waits_for_the_gpu_of_its_worker()
    test_a_vm_probe_runs_on_a_worker_that_serves_vms_and_waits_for_its_slot()
    test_a_probe_takes_no_memory_floor_of_its_key()
    test_a_probe_takes_no_key_floor()
    test_a_probe_killed_for_memory_climbs_only_to_its_workers_memory()
    test_a_probe_reruns_on_its_worker_and_is_not_placed_while_the_store_is_down()
    test_a_waiting_probe_is_refused_when_its_worker_changes()
    test_a_waiting_probe_is_refused_exactly_when_its_worker_goes_silent()
    test_a_probe_first_and_probes_for_two_workers_are_operations_of_their_own()
    print("test_probe_paths: PASS")
