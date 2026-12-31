# =============================================================================
# test_snapshot.mojo: the scheduler's snapshot: the leases it holds and the queue
# it keeps, as plain values for the operator API.
#
# The port of crates/js-sched/tests/snapshot.rs: the tests
# a_lease_is_viewed_through_its_phases,
# leases_filter_by_node_and_end_with_their_operation,
# the_queue_is_counted_and_aged_per_platform_and_qos,
# a_requeued_operation_waits_from_its_submission,
# work_nobody_can_run_is_grouped_by_its_reason, queued_work_names_the_workers_it_avoids,
# the_avoided_list_is_capped_and_the_total_is_not and
# a_platform_is_labelled_by_its_properties.
#
# Differences from the Rust tests:
# - A `Duration` is nanoseconds; the shape of the queue groups is checked field by
#   field.
#
# Catches: a lease view that mixes up its fields or its phase, ages measured from
# the wrong moment, a node filter that leaks or drops leases, a queue summary that
# miscounts or orders its groups wrongly, a requeued operation aged from its
# give-up, work nobody can run reported without its reason, an unbounded avoided
# list, and a platform label that loses a requirement.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry
from js_caps import Request as Needs
from js_sched.harness import feed
from js_sched.input import Event
from js_sched.scheduler.snapshot import (
    LeasePhase,
    MAX_AVOIDED,
    QueueGroup,
    lease_snapshot,
    platform_label,
    queue_snapshot,
    snapshot,
)
from js_sched.scheduler.view import avoided, leases_on, queued_len, unservable, waiting
from js_sched.testing_rig import (
    Harness,
    key_n,
    needs_of,
    request_n,
    result_of,
    secs,
    w,
    entry,
)
from js_types.sched import (
    ControlRecord,
    LeaseId,
    Outcome,
    Qos,
    ResultRecord,
    WorkerId,
    WaiterId,
)

comptime NS: UInt64 = 1_000_000_000


def _only[T: Copyable & Movable](items: List[T]) raises -> T:
    assert_equal(len(items), 1)
    return items[0].copy()


def test_a_lease_is_viewed_through_its_phases() raises:
    var h = Harness()
    h.worker("a", 4)
    h.now = 10
    h.submit(3, Qos.Interactive())
    var grant = _only(h.tick())

    h.now = 12
    var lease = _only(snapshot(h.s).leases)
    assert_true(lease.lease == grant.lease)
    assert_true(lease.operation == grant.operation)
    assert_true(lease.key == key_n(3))
    assert_true(lease.node == w("a"))
    assert_true(lease.qos == Qos.Interactive())
    assert_equal(lease.platform, "any")
    assert_true(lease.phase == LeasePhase.Proposed)
    assert_true(lease.granted_at == secs(10))
    assert_false(Bool(lease.started_at))
    # The scheduler's newest input was the tick at 10: ages are as of then.
    assert_equal(lease.age, UInt64(0))

    h.commit(grant)
    lease = _only(snapshot(h.s).leases)
    assert_true(lease.phase == LeasePhase.Granted)

    h.now = 15
    h.start(grant)
    h.now = 30
    h.heartbeat("a")
    var snap = snapshot(h.s)
    assert_equal(snap.term, UInt64(7))
    assert_true(snap.now == secs(30))
    lease = _only(snap.leases)
    assert_true(lease.phase == LeasePhase.Running)
    assert_true(lease.granted_at == secs(10))
    assert_true(lease.started_at.value() == secs(15))
    assert_equal(lease.age, 20 * NS)
    assert_equal(lease.phase_age, 15 * NS)
    assert_equal(String(lease.phase.name()), "running")
    assert_equal(String(LeasePhase.Proposed.name()), "proposed")
    assert_equal(String(LeasePhase.Granted.name()), "granted")


def test_leases_filter_by_node_and_end_with_their_operation() raises:
    var h = Harness()
    h.worker("a", 1)
    h.worker("b", 1)
    h.submit(1, Qos.Ci())
    h.submit(2, Qos.Ci())
    var grants = h.tick()
    assert_equal(len(grants), 2)
    for g in grants:
        h.commit(g)
        h.start(g)
    var all = lease_snapshot(h.s, Optional[WorkerId]())
    assert_equal(len(all), len(grants))
    for i in range(len(all)):
        # In lease order.
        assert_true(all[i].lease == grants[i].lease)
    for l in all:
        var node = l.node.copy()
        var own = lease_snapshot(h.s, Optional[WorkerId](node.copy()))
        assert_equal(len(own), 1)
        assert_true(own[0].lease == l.lease)
        var on = leases_on(h.s, node)
        assert_equal(len(on), 1)
        assert_true(on[0] == l.lease)
    assert_equal(len(lease_snapshot(h.s, Optional[WorkerId](w("nobody")))), 0)

    var first = grants[0].copy()
    var done = Outcome.Completed(result_of(99))
    _ = h.feed(Event.Report(first.operation, first.lease, done.copy()))
    _ = h.feed(
        Event.Committed(
            ControlRecord.Result(ResultRecord(lease=first.lease, operation=first.operation, outcome=done^))
        )
    )
    var left = lease_snapshot(h.s, Optional[WorkerId]())
    assert_equal(len(left), 1)
    assert_false(left[0].lease == first.lease)


def _group_is(group: QueueGroup, platform: String, qos: Qos, depth: Int, oldest_secs: UInt64) -> Bool:
    return (
        group.platform == platform
        and group.qos == qos
        and group.depth == depth
        and group.oldest_age // NS == oldest_secs
    )


def test_the_queue_is_counted_and_aged_per_platform_and_qos() raises:
    var h = Harness()
    h.worker("a", 1)
    h.submit(1, Qos.Ci())
    var running = _only(h.tick())
    h.commit(running)
    h.start(running)
    assert_equal(queue_snapshot(h.s).depth, 0)
    assert_false(Bool(queue_snapshot(h.s).oldest_age))
    assert_equal(len(queue_snapshot(h.s).groups), 0)

    h.now = 100
    h.heartbeat("a")
    h.submit(2, Qos.Batch())
    h.now = 110
    h.heartbeat("a")
    h.submit(3, Qos.Ci())
    h.now = 120
    h.heartbeat("a")
    h.submit(4, Qos.Batch())
    h.now = 130
    var needs_x86 = request_n(5, Qos.Ci())
    var report = List[CapEntry]()
    report.append(entry("arch", "x86_64"))
    needs_x86.needs = needs_of(report)
    assert_equal(len(h.feed(Event.Submit(WaiterId(value=5), needs_x86^))), 0)
    h.heartbeat("a")
    h.now = 140
    h.heartbeat("a")
    _ = h.feed(Event.Tick())

    var queue = queue_snapshot(h.s)
    assert_equal(queue.depth, 4)
    assert_equal(queue.depth, queued_len(h.s))
    assert_equal(queue.oldest_age.value(), 40 * NS)
    assert_equal(len(queue.groups), 3)
    assert_true(_group_is(queue.groups[0], "any", Qos.Ci(), 1, 30))
    assert_true(_group_is(queue.groups[1], "any", Qos.Batch(), 2, 40))
    assert_true(_group_is(queue.groups[2], "arch=x86_64", Qos.Ci(), 1, 10))
    # A worker can run all of it.
    assert_equal(len(queue.waiting), 0)
    assert_equal(len(queue.avoided), 0)
    assert_equal(queue.avoided_total, 0)


def test_a_requeued_operation_waits_from_its_submission() raises:
    var h = Harness()
    h.worker("a", 1)
    h.submit(1, Qos.Ci())
    var grant = _only(h.tick())
    h.commit(grant)
    h.start(grant)
    # `a` falls silent; its lease is given up past the lease grace.
    h.now = 120
    _ = h.feed(Event.Tick())
    assert_equal(queued_len(h.s), 1)
    h.now = 150
    _ = h.feed(Event.Tick())
    var queue = queue_snapshot(h.s)
    assert_equal(queue.depth, 1)
    assert_equal(queue.oldest_age.value(), 150 * NS)


def test_work_nobody_can_run_is_grouped_by_its_reason() raises:
    var h = Harness()
    h.worker("a", 4)
    var systems = List[String]()
    systems.append("macos")
    systems.append("macos")
    systems.append("windows")
    for i in range(3):
        var n = UInt8(i + 1)
        var r = request_n(n, Qos.Ci())
        var os = List[CapEntry]()
        os.append(entry("os", systems[i]))
        r.needs = needs_of(os)
        _ = h.feed(Event.Submit(WaiterId(value=UInt64(n)), r^))
    h.submit(4, Qos.Ci())
    h.now = 5
    var grant = _only(h.tick())
    assert_true(grant.operation == snapshot(h.s).leases[0].operation)

    var queue = queue_snapshot(h.s)
    # The runnable one was granted.
    assert_equal(queue.depth, 3)
    var total = 0
    for g in queue.waiting:
        total += g.count
    assert_equal(total, 3)
    # Two reasons: macos and windows.
    assert_equal(len(queue.waiting), 2)
    var found = False
    for g in queue.waiting:
        if g.count == 2:
            found = True
            assert_true("macos" in g.reason)
            # The first in queue order.
            assert_true(g.example_key == key_n(1))
            assert_equal(g.example.value, UInt64(0))
    assert_true(found)
    for g in queue.waiting:
        var text = waiting(h.s, g.example)
        assert_true(Bool(text) and text.value() == g.reason)
        var cause = unservable(h.s, g.example)
        assert_true(Bool(cause) and cause.value() == g.cause)
        assert_equal(String(g.cause), g.reason)
    # In reason order.
    for i in range(1, len(queue.waiting)):
        assert_true(queue.waiting[i - 1].reason < queue.waiting[i].reason)


def _avoiding(n: UInt8) raises -> Harness:
    """A scheduler where `n` operations were granted to `a`, never started, and
    given up as not started, so placement avoids `a` for each; `a` is then
    cordoned so they stay queued."""
    var h = Harness()
    h.worker("a", UInt64(n))
    for i in range(Int(n)):
        h.submit(UInt8(i), Qos.Ci())
    var grants = h.tick()
    assert_equal(len(grants), Int(n))
    for g in grants:
        h.commit(g)
    # The node heartbeats past the start grace without ever listing them.
    h.now = 61
    _ = h.feed(Event.Heartbeat(w("a"), List[LeaseId](), None))
    _ = h.feed(Event.Cordon(w("a")))
    h.now = 62
    _ = h.feed(Event.Tick())
    return h^


def test_queued_work_names_the_workers_it_avoids() raises:
    var h = _avoiding(3)
    var queue = queue_snapshot(h.s)
    assert_equal(queue.depth, 3)
    assert_equal(queue.avoided_total, 3)
    assert_equal(len(queue.avoided), 3)
    for i in range(len(queue.avoided)):
        # In operation order.
        assert_equal(queue.avoided[i].operation.value, UInt64(i))
        assert_equal(len(queue.avoided[i].nodes), 1)
        assert_true(queue.avoided[i].nodes[0] == w("a"))
        assert_true(queue.avoided[i].key == key_n(UInt8(i)))
    # The same data the scheduler's own accessor holds.
    assert_equal(len(avoided(h.s)), 3)
    # They wait for the cordon, which is a reason too.
    assert_equal(len(queue.waiting), 1)
    assert_equal(queue.waiting[0].count, 3)


def test_the_avoided_list_is_capped_and_the_total_is_not() raises:
    var h = _avoiding(UInt8(MAX_AVOIDED + 5))
    var queue = queue_snapshot(h.s)
    assert_equal(queue.avoided_total, MAX_AVOIDED + 5)
    assert_equal(len(queue.avoided), MAX_AVOIDED)
    assert_equal(queue.avoided[len(queue.avoided) - 1].operation.value, UInt64(MAX_AVOIDED - 1))
    assert_equal(queue.depth, MAX_AVOIDED + 5)


def test_a_platform_is_labelled_by_its_properties() raises:
    assert_equal(platform_label(Needs()), "any")
    var parts = List[CapEntry]()
    parts.append(entry("os", "linux"))
    parts.append(entry("arch", "x86_64"))
    assert_equal(platform_label(Needs.parse(parts)), "arch=x86_64,os=linux")


def main() raises:
    test_a_lease_is_viewed_through_its_phases()
    test_leases_filter_by_node_and_end_with_their_operation()
    test_the_queue_is_counted_and_aged_per_platform_and_qos()
    test_a_requeued_operation_waits_from_its_submission()
    test_work_nobody_can_run_is_grouped_by_its_reason()
    test_queued_work_names_the_workers_it_avoids()
    test_the_avoided_list_is_capped_and_the_total_is_not()
    test_a_platform_is_labelled_by_its_properties()
    print("test_snapshot: PASS")
