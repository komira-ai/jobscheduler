# =============================================================================
# test_probe.mojo: probes (`Request.pin`): a request pinned to one named worker,
# the only new work a worker cordoned without a drain takes. Through the
# scheduler's public inputs.
#
# The port of the ten scheduler tests of crates/js-sched/tests/probe.rs:
# a_probe_lands_on_its_cordoned_worker_and_an_ordinary_job_of_its_shape_does_not,
# a_probe_waits_for_room_on_its_own_full_worker_and_leaves_the_cordon_as_it_was,
# a_probe_for_an_open_worker_is_refused_at_once,
# a_probe_for_an_unknown_or_silent_worker_is_refused_at_once,
# a_probe_for_a_draining_drained_or_paused_worker_is_refused_at_once,
# a_probe_for_a_cordoned_worker_that_is_not_serving_is_refused_at_once,
# a_probe_larger_than_its_worker_after_the_memory_cut_is_refused_at_once,
# a_probe_its_worker_cannot_run_is_refused_at_once,
# a_probe_is_never_joined_to_a_twin_nor_a_twin_to_it and
# a_probe_with_no_lease_number_left_waits_for_the_next_round.
# `admit_probe_checks_in_order_and_admits_a_cordoned_serving_worker_that_fits` and
# `every_probe_refusal_names_its_worker_with_its_code_and_sentence` call no
# scheduler and are ported in test_probe_admit.mojo.
#
# Differences from the Rust tests: the scheduler's methods are free functions of
# `js_sched.scheduler.*`; the rig is `js_sched.testing_probe`; grants are sorted by
# an insertion sort on the operation id.
#
# Catches: a cordon that keeps a probe off the worker it names; a probe that opens
# the cordoned worker to ordinary work; a probe placed on another worker when its
# own is full, one that oversubscribes a full worker, or one that never gets its
# worker once a lease there ends; a probe whose run changes or lifts the cordon; a
# probe placed on an open worker, refused only after the unservable wait, or with a
# reason that is not the probe's; a probe that waits for a worker that never
# registered or went silent; a probe admitted to a draining, drained, paused or not
# serving worker; a probe larger than its worker left waiting, or sized against the
# worker's raw memory; a probe placed on a worker that cannot run it; a probe joined
# to a twin or a twin to it; a probe dropped when the round has no lease number.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry
from js_caps import Request as Needs
from js_sched import Cordon
from js_sched.headroom import MemoryPercent
from js_sched.input import Event
from js_sched.probe import ProbeRefusal
from js_sched.scheduler.core import with_memory_percent
from js_sched.scheduler.ids import use_seq_block
from js_sched.scheduler.view import capacity, cordon, leases_on, twin, unservable
from js_sched.state import OpState
from js_sched.testing_probe import GIB, Harness, Ticked, probe, request, secs, w
from js_sched.testing_rig import entry, result_of
from js_types.sched.usage import NodeLoad
from js_types.sched import (
    Effect,
    LeaseGrant,
    LeaseId,
    LeaseKind,
    NodePhase,
    OperationId,
    Resources,
    Waiting,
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


def test_a_probe_lands_on_its_cordoned_worker_and_an_ordinary_job_of_its_shape_does_not() raises:
    var h = Harness()
    h.worker("a")
    h.cordon("a")
    var ordinary = h.submit(request(1))
    var probing = h.submit(probe(2, "a"))
    var ticked = h.tick()
    var grant = _one(ticked.grants)
    assert_true(grant.operation == probing)
    assert_true(grant.worker == w("a"))
    assert_equal(len(ticked.other), 1)
    assert_true(
        ticked.other[0]
        == Effect.Waiting(
            Waiting(
                operation=ordinary,
                reason=Optional[String]("every live worker that can run it is cordoned: a"),
            )
        )
    )
    assert_true(h.state(ordinary) == OpState.Queued())
    var held = cordon(h.s, w("a"))
    assert_true(Bool(held) and held.value() == Cordon.Cordoned)


def test_a_probe_waits_for_room_on_its_own_full_worker_and_leaves_the_cordon_as_it_was() raises:
    var h = Harness()
    h.worker("a")
    # Four one-core leases fill `a`'s 4 cores: a fifth is past its CPU slack.
    for n in range(1, 5):
        _ = h.submit(request(UInt8(n)))
    var filling = h.place()
    assert_equal(len(filling), 4)
    for g in filling:
        assert_true(g.worker == w("a"))
    h.worker("b")
    h.cordon("a")
    var probing = h.submit(probe(9, "a"))
    for _ in range(3):
        var ticked = h.tick()
        # Never on b, never past a's room.
        assert_equal(len(ticked.grants), 0)
        # It waits with no reason.
        assert_equal(len(ticked.other), 0)
    assert_true(h.state(probing) == OpState.Queued())
    assert_false(Bool(unservable(h.s, probing)))
    assert_equal(len(leases_on(h.s, w("b"))), 0)

    h.finish(filling[0])
    # The probe takes the freed core.
    var grant = _one(h.place())
    assert_true(grant.operation == probing)
    assert_true(grant.worker == w("a"))
    assert_equal(len(leases_on(h.s, w("a"))), 4)
    h.finish(grant)
    assert_true(h.state(probing) == OpState.Completed(grant.lease, result_of(200)))
    assert_true(Bool(cordon(h.s, w("a"))) and cordon(h.s, w("a")).value() == Cordon.Cordoned)
    # The cordon still keeps ordinary work off `a`.
    _ = h.submit(request(10))
    var after = _one(h.place())
    assert_true(after.worker == w("b"))


def test_a_probe_for_an_open_worker_is_refused_at_once() raises:
    var h = Harness()
    h.worker("a")
    var op = h.submit(probe(1, "a"))
    h.refused_at_once(op, ProbeRefusal.NotCordoned(w("a")))
    # Ordinary work still places there.
    _ = h.submit(request(2))
    assert_equal(len(h.place()), 1)


def test_a_probe_for_an_unknown_or_silent_worker_is_refused_at_once() raises:
    var h = Harness()
    h.worker("a")
    h.cordon("a")
    var op = h.submit(probe(1, "nowhere"))
    h.refused_at_once(op, ProbeRefusal.UnknownHost(w("nowhere")))
    assert_equal(len(leases_on(h.s, w("a"))), 0)

    # `a` is cordoned but silent past the lease grace: no longer a live worker.
    h.at(100)
    var op2 = h.submit(probe(2, "a"))
    h.refused_at_once(op2, ProbeRefusal.UnknownHost(w("a")))


def test_a_probe_for_a_draining_drained_or_paused_worker_is_refused_at_once() raises:
    var h = Harness()
    h.worker("a")
    h.worker("b")
    _ = h.submit(request(1))
    var held = _one(h.place())
    assert_true(held.worker == w("a"))
    var deadline = secs(10)
    _ = h.feed(Event.Drain(w("a"), deadline))
    var op = h.submit(probe(2, "a"))
    h.refused_at_once(op, ProbeRefusal.Draining(w("a"), Cordon.Draining(deadline)))

    # Past the deadline with the lease still running, the drain pauses.
    h.at(11)
    var running = List[LeaseId]()
    running.append(held.lease)
    _ = h.feed(Event.Heartbeat(w("a"), running^, Optional[NodeLoad]()))
    _ = h.tick()
    var paused = cordon(h.s, w("a"))
    assert_true(Bool(paused) and paused.value() == Cordon.Paused(deadline))
    var op2 = h.submit(probe(3, "a"))
    h.refused_at_once(op2, ProbeRefusal.Draining(w("a"), Cordon.Paused(deadline)))

    # `b` holds nothing, so its drain is done at once.
    _ = h.feed(Event.Drain(w("b"), secs(50)))
    _ = h.tick()
    var drained = cordon(h.s, w("b"))
    assert_true(Bool(drained) and drained.value() == Cordon.Drained)
    var op3 = h.submit(probe(4, "b"))
    h.refused_at_once(op3, ProbeRefusal.Draining(w("b"), Cordon.Drained))


def test_a_probe_for_a_cordoned_worker_that_is_not_serving_is_refused_at_once() raises:
    var h = Harness()
    h.worker("a")
    h.cordon("a")
    var phase = NodePhase.Quarantined("disk check failed")
    _ = h.feed(Event.Phase(w("a"), phase.copy()))
    var op = h.submit(probe(1, "a"))
    h.refused_at_once(op, ProbeRefusal.NotServing(w("a"), phase^))


def test_a_probe_larger_than_its_worker_after_the_memory_cut_is_refused_at_once() raises:
    # Half of `a`'s 8 GiB is schedulable: a 6 GiB probe is too large for it.
    var percent = MemoryPercent.new(50)
    var h = Harness()
    with_memory_percent(h.s, percent)
    h.worker("a")
    h.cordon("a")
    var big = probe(1, "a")
    big.resources = Resources.new(1_000, 6 * GIB)
    var op = h.submit(big^)
    var cap = capacity(h.s, w("a"))
    assert_true(Bool(cap))
    assert_equal(cap.value().memory_bytes, 4 * GIB)
    h.refused_at_once(op, ProbeRefusal.TooLarge(w("a"), Resources.new(1_000, 6 * GIB)))

    # Within the cut it places.
    var fits = probe(2, "a")
    fits.resources = Resources.new(1_000, 4 * GIB)
    var op2 = h.submit(fits^)
    var grant = _one(h.place())
    assert_true(grant.operation == op2)


def test_a_probe_its_worker_cannot_run_is_refused_at_once() raises:
    var h = Harness()
    h.worker("a")
    h.cordon("a")
    var mac = probe(1, "a")
    var properties = List[CapEntry]()
    properties.append(entry("os", "macos"))
    mac.needs = Needs.parse(properties)
    var op = h.submit(mac^)
    var lacks = List[String]()
    lacks.append("os=macos")
    h.refused_at_once(op, ProbeRefusal.PlatformMismatch(w("a"), lacks^))

    var vm = probe(2, "a")
    vm.kind = LeaseKind.Vm
    var op2 = h.submit(vm^)
    h.refused_at_once(op2, ProbeRefusal.NoDriver(w("a"), LeaseKind.Vm))


def test_a_probe_is_never_joined_to_a_twin_nor_a_twin_to_it() raises:
    var h = Harness()
    h.worker("a")
    h.worker("b")
    h.cordon("a")
    var ordinary = h.submit(request(1))
    var probing = h.submit(probe(1, "a"))
    var twin_op = h.submit(request(1))
    # Two ordinary requests still join.
    assert_true(twin_op == ordinary)
    assert_true(probing != ordinary)
    assert_false(probe(1, "a").joinable())
    assert_false(Bool(twin(h.s, probe(1, "a"))))
    var grants = _sorted(h.place())
    assert_equal(len(grants), 2)
    assert_true(grants[0].operation == ordinary)
    assert_true(grants[0].worker == w("b"))
    assert_true(grants[1].operation == probing)
    assert_true(grants[1].worker == w("a"))


def test_a_probe_with_no_lease_number_left_waits_for_the_next_round() raises:
    var h = Harness()
    use_seq_block(h.s, 1, 1)
    h.worker("a")
    h.cordon("a")
    var op = h.submit(probe(1, "a"))
    var ticked = h.tick()
    assert_equal(len(ticked.grants), 0)
    assert_equal(len(ticked.other), 0)
    assert_true(h.state(op) == OpState.Queued())
    use_seq_block(h.s, 1, 10)
    # Placed once numbers are there.
    var grant = _one(h.place())
    assert_true(grant.operation == op)
    assert_true(grant.worker == w("a"))


def main() raises:
    test_a_probe_lands_on_its_cordoned_worker_and_an_ordinary_job_of_its_shape_does_not()
    test_a_probe_waits_for_room_on_its_own_full_worker_and_leaves_the_cordon_as_it_was()
    test_a_probe_for_an_open_worker_is_refused_at_once()
    test_a_probe_for_an_unknown_or_silent_worker_is_refused_at_once()
    test_a_probe_for_a_draining_drained_or_paused_worker_is_refused_at_once()
    test_a_probe_for_a_cordoned_worker_that_is_not_serving_is_refused_at_once()
    test_a_probe_larger_than_its_worker_after_the_memory_cut_is_refused_at_once()
    test_a_probe_its_worker_cannot_run_is_refused_at_once()
    test_a_probe_is_never_joined_to_a_twin_nor_a_twin_to_it()
    test_a_probe_with_no_lease_number_left_waits_for_the_next_round()
    print("test_probe: PASS")
