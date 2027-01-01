# =============================================================================
# test_session_switch.mojo: node phases and whole-machine leases: a Mac that
# switches its GUI session for a whole-machine lease restarts its daemon, so it
# is silent for minutes. The scheduler keeps that lease for the session switch
# grace instead of the lease grace G, sends its `Start` again to the daemon that
# comes back naming it, and offers a worker that is switching or quarantined no
# lease.
#
# The port of crates/js-sched/tests/session_switch.rs.
#
# Differences from the Rust tests:
# - Durations are milliseconds: the grace constants are divided by 1,000,000.
# - The harness is `js_sched.testing_harness.Harness`, started at 1,000 ms.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.input import Request
from js_sched.fence import LEASE_GRACE_NS, SESSION_SWITCH_GRACE_NS
from js_sched.requeue import RequeueReason
from js_sched.scheduler.core import (
    UNSERVABLE_WAIT_NS,
    Scheduler,
    recording_requeues,
    take_requeues,
)
from js_sched.scheduler.view import leases_on, state
from js_sched.testing import (
    GIB,
    is_queued,
    is_running,
    mac_caps,
    request_kind,
    same_leases,
    work_key,
)
from js_sched.testing_harness import Harness
from js_types.sched import (
    LeaseGrant,
    LeaseId,
    LeaseKind,
    NodePhase,
    Resources,
    WorkerId,
)

comptime _LEASE_GRACE: UInt64 = LEASE_GRACE_NS // 1_000_000
comptime _SWITCH_GRACE: UInt64 = SESSION_SWITCH_GRACE_NS // 1_000_000
comptime _UNSERVABLE_WAIT: UInt64 = UNSERVABLE_WAIT_NS // 1_000_000
comptime _MAC_CPU: UInt64 = 12_000
comptime _NOT_SERVING = "every live worker that can run it is cordoned or not serving: mac ("


def _mac_memory() -> UInt64:
    return 32 * GIB


def _harness() -> Harness:
    """A scheduler for term 1 that records its give-ups, at farm time 1,000 ms."""
    var s = Scheduler(1)
    recording_requeues(s)
    var h = Harness(s^)
    h.now = 1_000
    return h^


def _register(mut h: Harness, name: String, instance: String) raises:
    """Registers `name` as daemon process `instance`, running the native and the
    whole-machine drivers."""
    h.worker_with(
        name, instance, Resources.new(_MAC_CPU, _mac_memory()), mac_caps()
    )


def _request(n: UInt8, kind: LeaseKind) -> Request:
    return request_kind(work_key("main", n), kind, Resources.new(1_000, GIB))


def _held(h: Harness) -> List[LeaseId]:
    return leases_on(h.s, WorkerId.new("mac"))


def _preparing(mut h: Harness) raises -> LeaseGrant:
    """A whole-machine lease placed on `mac`, started, and switching: `Preparing`
    at the current time."""
    _register(h, "mac", "first")
    h.submit(1, _request(1, LeaseKind.WholeMachine))
    var grants = h.tick()
    assert_equal(len(grants), 1)
    var grant = grants[0].copy()
    var start = h.commit_and_start(grant)
    assert_true(start.resources == Resources.new(_MAC_CPU, _mac_memory()))
    assert_equal(len(h.phase("mac", NodePhase.Preparing(grant.lease))), 0)
    return grant^


def _only_requeue(mut h: Harness, lease: LeaseId, reason: RequeueReason) raises:
    var taken = take_requeues(h.s)
    assert_equal(len(taken), 1)
    assert_true(taken[0].lease == lease)
    assert_true(taken[0].reason == reason)


def test_a_switching_lease_outlives_g_while_silent_and_is_requeued_after_the_switch_grace() raises:
    var h = _harness()
    var grant = _preparing(h)
    var since = h.now

    h.at_millis(since + _LEASE_GRACE + 1_000)
    _ = h.tick()
    assert_true(same_leases(_held(h), [grant.lease]))
    h.at_millis(since + _SWITCH_GRACE - 1)
    _ = h.tick()
    assert_true(same_leases(_held(h), [grant.lease]))
    assert_equal(len(take_requeues(h.s)), 0)

    h.at_millis(since + _SWITCH_GRACE)
    _ = h.tick()
    assert_equal(len(_held(h)), 0)
    _only_requeue(h, grant.lease, RequeueReason.SessionSwitch)
    assert_true(is_queued(state(h.s, grant.operation)))


def test_only_the_named_lease_outlives_g() raises:
    var h = _harness()
    var grant = _preparing(h)
    var other = LeaseId.new(1, grant.lease.seq + 7)
    _ = h.phase("mac", NodePhase.Preparing(other))
    var since = h.now
    h.at_millis(since + _LEASE_GRACE)
    _ = h.tick()
    assert_equal(len(_held(h)), 0)
    _only_requeue(h, grant.lease, RequeueReason.Silent)


def test_a_restarted_daemon_naming_its_switching_lease_is_sent_the_start_again() raises:
    var h = _harness()
    var grant = _preparing(h)
    var again = h.phase("mac", NodePhase.Preparing(grant.lease))
    assert_equal(len(again), 0)

    var back = h.now + 3 * 60_000
    h.at_millis(back)
    _register(h, "mac", "after the restart")
    var effects = h.phase("mac", NodePhase.Preparing(grant.lease))
    assert_equal(len(effects), 1)
    assert_true(effects[0].is_start())
    var start = effects[0].start.value().copy()
    assert_true(start.lease == grant.lease)
    assert_true(start.operation == grant.operation)
    assert_true(start.kind == LeaseKind.WholeMachine)
    assert_true(start.resources == Resources.new(_MAC_CPU, _mac_memory()))
    assert_equal(len(h.phase("mac", NodePhase.Preparing(grant.lease))), 0)

    var running = List[LeaseId]()
    running.append(grant.lease)
    h.heartbeat_running("mac", running)
    h.at_millis(back + _LEASE_GRACE - 1)
    h.heartbeat_running("mac", running)
    _ = h.tick()
    assert_true(same_leases(_held(h), [grant.lease]))
    assert_equal(len(take_requeues(h.s)), 0)


def test_reporting_the_same_phase_again_does_not_extend_the_grace() raises:
    var h = _harness()
    var grant = _preparing(h)
    var since = h.now
    h.at_millis(since + 5 * 60_000)
    _register(h, "mac", "after the restart")
    _ = h.phase("mac", NodePhase.Preparing(grant.lease))
    var running = List[LeaseId]()
    running.append(grant.lease)
    h.heartbeat_running("mac", running)

    h.at_millis(since + _SWITCH_GRACE)
    _ = h.tick()
    assert_equal(len(_held(h)), 0)
    _only_requeue(h, grant.lease, RequeueReason.SessionSwitch)


def test_restoring_starts_a_grace_of_its_own() raises:
    var h = _harness()
    var grant = _preparing(h)
    var prepared = h.now
    var restoring = prepared + 8 * 60_000
    h.at_millis(restoring)
    _ = h.phase("mac", NodePhase.Restoring(grant.lease))

    h.at_millis(prepared + _SWITCH_GRACE + 1_000)
    _ = h.tick()
    assert_true(same_leases(_held(h), [grant.lease]))
    h.at_millis(restoring + _SWITCH_GRACE)
    _ = h.tick()
    assert_equal(len(_held(h)), 0)
    _only_requeue(h, grant.lease, RequeueReason.SessionSwitch)


def _no_whole_machine_lease_while(var phase: NodePhase) raises:
    var h = _harness()
    _register(h, "mac", "one")
    var name = String(phase.name())
    _ = h.phase("mac", phase^)
    h.submit(1, _request(1, LeaseKind.WholeMachine))
    var ticked = h.tick_full()
    assert_equal(len(ticked.grants), 0)
    assert_equal(len(ticked.reasons), 1)
    assert_equal(ticked.reasons[0], String(_NOT_SERVING) + name + ")")
    _ = h.phase("mac", NodePhase.Serving())
    assert_equal(len(h.tick()), 1)


def test_no_whole_machine_lease_is_placed_on_a_worker_that_prepares_or_restores() raises:
    _no_whole_machine_lease_while(NodePhase.Preparing(LeaseId.new(9, 1)))
    _no_whole_machine_lease_while(NodePhase.Restoring(LeaseId.new(9, 1)))


def test_a_quarantined_worker_is_offered_nothing_and_its_work_waits() raises:
    var h = _harness()
    _register(h, "mac", "one")
    _ = h.phase("mac", NodePhase.Quarantined("user-delete failed"))
    h.submit(1, _request(1, LeaseKind.WholeMachine))
    h.submit(2, _request(2, LeaseKind.Action))
    var ticked = h.tick_full()
    assert_equal(len(ticked.grants), 0)
    var expect = String(_NOT_SERVING) + "quarantined)"
    assert_equal(len(ticked.reasons), 2)
    assert_equal(ticked.reasons[0], expect)
    assert_equal(ticked.reasons[1], expect)

    var later = h.now + _UNSERVABLE_WAIT + 1_000
    h.at_millis(later)
    h.heartbeat("mac")
    var refused_or_placed = h.tick_full()
    assert_equal(len(refused_or_placed.grants), 0)
    assert_equal(len(refused_or_placed.reasons), 0)
    _ = h.phase("mac", NodePhase.Serving())
    assert_equal(len(h.tick()), 1)


def test_a_draining_worker_keeps_its_leases_while_it_heartbeats_and_is_offered_nothing() raises:
    var h = _harness()
    _register(h, "mac", "one")
    h.submit(1, _request(1, LeaseKind.Action))
    var grant = h.one_grant()
    _ = h.commit_and_start(grant)
    assert_equal(len(h.phase("mac", NodePhase.Draining())), 0)
    h.submit(2, _request(2, LeaseKind.Action))

    var begun = h.now
    var running = List[LeaseId]()
    running.append(grant.lease)
    for beat in range(1, 41):
        # Ten times the lease grace in all, a heartbeat every quarter of it.
        h.at_millis(begun + UInt64(beat) * _LEASE_GRACE // 4)
        h.heartbeat_running("mac", running)
        var ticked = h.tick_full()
        assert_equal(len(ticked.grants), 0)
        # The reason is given when it first holds, not again at every tick.
        if beat == 1:
            assert_equal(len(ticked.reasons), 1)
            assert_equal(ticked.reasons[0], String(_NOT_SERVING) + "draining)")
        else:
            assert_equal(len(ticked.reasons), 0)
        assert_true(same_leases(_held(h), [grant.lease]))
    assert_equal(len(take_requeues(h.s)), 0)
    assert_true(is_running(state(h.s, grant.operation)))


def test_every_connected_worker_quarantined_says_so() raises:
    var h = _harness()
    _register(h, "mac", "one")
    _ = h.phase("mac", NodePhase.Quarantined("scan dirty"))
    h.submit(1, _request(1, LeaseKind.Vm))
    var ticked = h.tick_full()
    assert_equal(len(ticked.reasons), 1)
    assert_equal(
        ticked.reasons[0], "every connected worker is cordoned or not serving"
    )


def test_a_phase_naming_another_worker_s_lease_sends_nothing() raises:
    var h = _harness()
    var grant = _preparing(h)
    _register(h, "other", "two")
    _register(h, "other", "three")
    assert_equal(len(h.phase("other", NodePhase.Preparing(grant.lease))), 0)
    assert_equal(len(h.phase("ghost", NodePhase.Preparing(grant.lease))), 0)
    assert_true(same_leases(_held(h), [grant.lease]))


def test_a_phase_before_the_commit_sends_no_start() raises:
    var h = _harness()
    _register(h, "mac", "one")
    h.submit(1, _request(1, LeaseKind.WholeMachine))
    var grant = h.one_grant()
    _register(h, "mac", "two")
    assert_equal(len(h.phase("mac", NodePhase.Preparing(grant.lease))), 0)
    assert_true(h.commit_and_start(grant).lease == grant.lease)


def main() raises:
    test_a_switching_lease_outlives_g_while_silent_and_is_requeued_after_the_switch_grace()
    test_only_the_named_lease_outlives_g()
    test_a_restarted_daemon_naming_its_switching_lease_is_sent_the_start_again()
    test_reporting_the_same_phase_again_does_not_extend_the_grace()
    test_restoring_starts_a_grace_of_its_own()
    test_no_whole_machine_lease_is_placed_on_a_worker_that_prepares_or_restores()
    test_a_quarantined_worker_is_offered_nothing_and_its_work_waits()
    test_a_draining_worker_keeps_its_leases_while_it_heartbeats_and_is_offered_nothing()
    test_every_connected_worker_quarantined_says_so()
    test_a_phase_naming_another_worker_s_lease_sends_nothing()
    test_a_phase_before_the_commit_sends_no_start()
