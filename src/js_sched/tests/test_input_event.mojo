# =============================================================================
# test_input_event.mojo: `DaemonInstance`, `Event` and `Input`, what the
# scheduler is fed.
#
# crates/js-sched/src/input.rs has no test of its own for these types. These
# tests run them: `same_as` for the empty id, equal ids and different ids;
# each variant function of `Event` fills the fields it documents and no
# others, tells its variant by `is_<variant>` and writes its name; two events
# are equal when their variant and fields are, and differ in each field; an
# `Input` is its time and event, equal field by field.
#
# Catches: an empty instance id taken as the same daemon as itself; a variant
# that fills a field of another, or leaves one of its own empty; an equality
# that ignores a field or the variant; an `Input` that drops its time.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report
from js_sched.input import DaemonInstance, Event, Input, Request
from js_types.sched import (
    ControlRecord,
    FarmTime,
    Failure,
    LeaseId,
    LeaseKind,
    NodePhase,
    OperationId,
    Outcome,
    RefusalRecord,
    Resources,
    WaiterId,
    WorkKey,
    WorkerId,
)
from js_types.sched.usage import NodeLoad


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _caps_of(arch: String) raises -> NodeCaps:
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), arch.copy()))
    entries.append(CapEntry(String("os"), String("linux")))
    return node_caps_from_report(entries)


def _caps() raises -> NodeCaps:
    return _caps_of("x86_64")


def _cap() -> Resources:
    return Resources.new(8_000, 16 << 30)


def _lease(seq: UInt64) -> LeaseId:
    return LeaseId.new(1, seq)


def _at(ms: UInt64) -> FarmTime:
    return FarmTime.from_millis(ms)


def _up(name: String, instance: String) raises -> Event:
    return Event.WorkerUp(_w(name), DaemonInstance.new(instance), False, _cap(), _caps())


def _request() -> Request:
    return Request.new(WorkKey.new("c", "d"), LeaseKind.Action, Resources.new(1_000, 1 << 30))


def _record() -> ControlRecord:
    return ControlRecord.Refusal(RefusalRecord(operation=OperationId(3), reason=String("no worker")))


def _load(seq: UInt64) -> NodeLoad:
    var n = NodeLoad.default()
    n.seq = seq
    return n^


def _leases(n: Int) -> List[LeaseId]:
    """The leases 1 to `n` of term 1."""
    var out = List[LeaseId]()
    for seq in range(n):
        out.append(_lease(UInt64(seq + 1)))
    return out^


def test_an_empty_instance_is_the_same_as_no_other_itself_included() raises:
    var empty = DaemonInstance()
    assert_equal(empty.as_str(), "")
    assert_false(empty.same_as(empty))
    assert_false(empty.same_as(DaemonInstance.new("a")))
    assert_false(DaemonInstance.new("a").same_as(empty))
    assert_equal(DaemonInstance.new("").as_str(), "")


def test_an_instance_is_the_same_as_another_only_with_an_equal_id() raises:
    var a = DaemonInstance.new("abc")
    assert_true(a.same_as(DaemonInstance.new("abc")))
    assert_true(a.same_as(a))
    assert_false(a.same_as(DaemonInstance.new("abd")))
    assert_equal(a.as_str(), "abc")
    assert_true(a == DaemonInstance.new("abc"))
    assert_true(a != DaemonInstance.new("abd"))
    assert_true(DaemonInstance() == DaemonInstance.new(""))
    assert_equal(String(a), "abc")


def test_worker_up_carries_its_worker_instance_capacity_and_caps() raises:
    var e = _up("a", "i1")
    assert_true(e.is_worker_up())
    assert_equal(e.worker.value().as_str(), "a")
    assert_equal(e.instance.as_str(), "i1")
    assert_false(e.predecessor_stopped)
    assert_true(e.capacity.value() == _cap())
    assert_true(e.caps.value() == _caps())
    assert_false(Bool(e.ends_at))
    assert_equal(len(e.running), 0)
    assert_false(Bool(e.load))
    assert_false(Bool(e.request))
    assert_equal(String(e), "WorkerUp")
    var stopped = Event.WorkerUp(_w("a"), DaemonInstance.new("i1"), True, _cap(), _caps())
    assert_true(stopped.predecessor_stopped)
    assert_true(stopped != e)


def test_capacity_and_host_end_carry_their_fields() raises:
    var cap = Event.Capacity(_w("a"), _cap(), _caps())
    assert_true(cap.is_capacity())
    assert_false(cap.is_worker_up())
    assert_equal(cap.worker.value().as_str(), "a")
    assert_true(cap.capacity.value() == _cap())
    assert_equal(cap.instance.as_str(), "")
    assert_equal(String(cap), "Capacity")

    var set = Event.HostEnd(_w("a"), Optional[FarmTime](_at(5_000)))
    assert_true(set.is_host_end())
    assert_true(set.ends_at.value() == _at(5_000))
    var cleared = Event.HostEnd(_w("a"), Optional[FarmTime]())
    assert_false(Bool(cleared.ends_at))
    assert_true(set != cleared)
    assert_equal(String(set), "HostEnd")


def test_a_heartbeat_carries_the_leases_it_lists_and_the_load() raises:
    var beat = Event.Heartbeat(_w("a"), _leases(2), Optional[NodeLoad](_load(4)))
    assert_true(beat.is_heartbeat())
    assert_equal(len(beat.running), 2)
    assert_true(beat.running[1] == _lease(2))
    assert_equal(beat.load.value().seq, UInt64(4))
    var bare = Event.Heartbeat(_w("a"), _leases(2), Optional[NodeLoad]())
    assert_false(Bool(bare.load))
    assert_true(beat != bare)
    assert_true(bare != Event.Heartbeat(_w("a"), _leases(1), Optional[NodeLoad]()))
    assert_true(bare == Event.Heartbeat(_w("a"), _leases(2), Optional[NodeLoad]()))
    assert_equal(String(beat), "Heartbeat")


def test_phase_submit_and_committed_carry_their_fields() raises:
    var phase = Event.Phase(_w("a"), NodePhase.Preparing(_lease(3)))
    assert_true(phase.is_phase())
    assert_true(phase.phase.value() == NodePhase.Preparing(_lease(3)))
    assert_true(phase != Event.Phase(_w("a"), NodePhase.Serving()))
    assert_equal(String(phase), "Phase")

    var submit = Event.Submit(WaiterId(7), _request())
    assert_true(submit.is_submit())
    assert_true(submit.waiter.value() == WaiterId(7))
    assert_true(submit.request.value() == _request())
    assert_false(Bool(submit.worker))
    assert_true(submit != Event.Submit(WaiterId(8), _request()))
    assert_equal(String(submit), "Submit")

    var committed = Event.Committed(_record())
    assert_true(committed.is_committed())
    assert_true(committed.record.value() == _record())
    assert_equal(String(committed), "Committed")


def test_started_and_report_carry_the_operation_the_lease_and_the_outcome() raises:
    var started = Event.Started(OperationId(2), _lease(5))
    assert_true(started.is_started())
    assert_true(started.operation.value() == OperationId(2))
    assert_true(started.lease.value() == _lease(5))
    assert_false(Bool(started.outcome))
    assert_equal(String(started), "Started")

    var report = Event.Report(OperationId(2), _lease(5), Outcome.Failed(Failure.Timeout()))
    assert_true(report.is_report())
    assert_true(report.outcome.value() == Outcome.Failed(Failure.Timeout()))
    assert_true(report != Event.Report(OperationId(3), _lease(5), Outcome.Failed(Failure.Timeout())))
    assert_true(report != Event.Report(OperationId(2), _lease(6), Outcome.Failed(Failure.Timeout())))
    assert_equal(String(report), "Report")


def test_tick_and_the_operator_events_carry_their_worker_and_deadline() raises:
    var tick = Event.Tick()
    assert_true(tick.is_tick())
    assert_false(Bool(tick.worker))
    assert_true(tick == Event.Tick())
    assert_equal(String(tick), "Tick")

    var cordon = Event.Cordon(_w("a"))
    assert_true(cordon.is_cordon())
    assert_equal(cordon.worker.value().as_str(), "a")
    assert_equal(String(cordon), "Cordon")

    var drain = Event.Drain(_w("a"), _at(9_000))
    assert_true(drain.is_drain())
    assert_true(drain.deadline.value() == _at(9_000))
    assert_true(drain != Event.Drain(_w("a"), _at(9_001)))
    assert_equal(String(drain), "Drain")

    var uncordon = Event.Uncordon(_w("a"))
    assert_true(uncordon.is_uncordon())
    assert_equal(String(uncordon), "Uncordon")


def test_events_of_different_variants_are_never_equal() raises:
    var events = List[Event]()
    events.append(_up("a", "i"))
    events.append(Event.Capacity(_w("a"), _cap(), _caps()))
    events.append(Event.HostEnd(_w("a"), Optional[FarmTime]()))
    events.append(Event.Heartbeat(_w("a"), List[LeaseId](), Optional[NodeLoad]()))
    events.append(Event.Phase(_w("a"), NodePhase.Serving()))
    events.append(Event.Submit(WaiterId(1), _request()))
    events.append(Event.Committed(_record()))
    events.append(Event.Started(OperationId(1), _lease(1)))
    events.append(Event.Report(OperationId(1), _lease(1), Outcome.Failed(Failure.Timeout())))
    events.append(Event.Tick())
    events.append(Event.Cordon(_w("a")))
    events.append(Event.Drain(_w("a"), _at(1)))
    events.append(Event.Uncordon(_w("a")))
    assert_equal(len(events), 13)
    for i in range(len(events)):
        for j in range(len(events)):
            assert_equal(events[i] == events[j], i == j)
            assert_equal(events[i] != events[j], i != j)


def test_worker_up_events_differ_in_each_field() raises:
    var base = _up("a", "i1")
    assert_true(base == _up("a", "i1"))
    assert_true(base != _up("b", "i1"))
    assert_true(base != _up("a", "i2"))
    var smaller = Event.WorkerUp(_w("a"), DaemonInstance.new("i1"), False, Resources.new(1, 1), _caps())
    assert_true(base != smaller)
    var other_caps = _caps_of("arm64")
    var elsewhere = Event.WorkerUp(_w("a"), DaemonInstance.new("i1"), False, _cap(), other_caps^)
    assert_true(base != elsewhere)


def test_an_input_is_its_time_and_its_event() raises:
    var input = Input.new(_at(1_000), Event.Tick())
    assert_true(input.now == _at(1_000))
    assert_true(input.event.is_tick())
    assert_true(input == Input.new(_at(1_000), Event.Tick()))
    assert_true(input != Input.new(_at(1_001), Event.Tick()))
    assert_true(input != Input.new(_at(1_000), Event.Cordon(_w("a"))))
    assert_false(input != Input.new(_at(1_000), Event.Tick()))


def main() raises:
    test_an_empty_instance_is_the_same_as_no_other_itself_included()
    test_an_instance_is_the_same_as_another_only_with_an_equal_id()
    test_worker_up_carries_its_worker_instance_capacity_and_caps()
    test_capacity_and_host_end_carry_their_fields()
    test_a_heartbeat_carries_the_leases_it_lists_and_the_load()
    test_phase_submit_and_committed_carry_their_fields()
    test_started_and_report_carry_the_operation_the_lease_and_the_outcome()
    test_tick_and_the_operator_events_carry_their_worker_and_deadline()
    test_events_of_different_variants_are_never_equal()
    test_worker_up_events_differ_in_each_field()
    test_an_input_is_its_time_and_its_event()
    print("test_input_event: PASS")
