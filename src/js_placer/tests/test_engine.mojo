# =============================================================================
# test_engine.mojo: the engine over the scheduler: what a host up, a heartbeat,
# a placement and a release do to what the scheduler books.
#
# Covers js_placer/engine.mojo, engine_hosts.mojo, engine_jobs.mojo and
# engine_whole.mojo; the port of the `tests` of crates/js-sched-placer/src/engine.rs.
#
# Differences from Rust:
#
#   - A reading's lease parts are built with `_reading`, a `NodeLoad` set field
#     by field.
#   - `engine.jobs.keys().next()` is `engine.jobs.key_at(0)`; `engine.jobs.clear()`
#     removes each key.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobId
from js_placer.engine import Engine, Placed, Settings
from js_placer.engine_hosts import (
    heard,
    heard_changed,
    host_gone,
    host_up,
    hosts_kept,
    load_of,
    place_one,
)
from js_placer.engine_jobs import hold_job, job_cpu_used, job_failed, take_job
from js_placer.map import worker
from js_placer.testing import at, host
from js_sched import Prediction, Request
from js_sched.ordered import OrderedMap
from js_sched.scheduler.ids import unplace
from js_sched.scheduler.view import capacity, load_counters, load_view, next_operation
from js_types import HostId, Resources, Shape, TextMap
from js_types.sched import LeaseId, LeaseKind, Qos, WorkKey, WorkerId
from js_types.sched import Resources as SchedResources
from js_types.sched.usage import LeaseClock, LeaseMinute, NodeLoad

comptime MIB: UInt64 = 1 << 20
comptime GIB: UInt64 = 1 << 30


def _shape(arch: Bool) raises -> Shape:
    """A shape of 8 cores and 16 GiB, with an `arch` when `arch` says so."""
    var caps = TextMap()
    if arch:
        _ = caps.insert("arch", "x86_64")
    return Shape.new(Resources.new(8000, 16 * GIB, 0, Optional[String]()), caps^)


def _reading(seq: UInt64, leases: List[LeaseId]) -> NodeLoad:
    """A reading numbered `seq` that names `leases` as covered, with a clock and
    a minute of each."""
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.cpu_usage_usec = seq * 5_000_000
    load.memory_working_set_bytes = GIB
    load.covered = leases.copy()
    for lease in leases:
        load.lease_clocks.append(LeaseClock(lease=lease, started_mono_usec=0))
        load.minutes.append(
            LeaseMinute(
                lease=lease,
                minute=0,
                cpu_mean_millis=500,
                cpu_peak_window_millis=900,
                ws_max_bytes=MIB,
            )
        )
    return load^


def _measured(seq: UInt64, used: UInt64, ws: UInt64) -> NodeLoad:
    """A reading numbered `seq` of a host that has used `used` millicore-windows
    (a window is 5 s) since the agent started, with a working set of `ws` and no
    per-lease parts."""
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.cpu_usage_usec = used * 5_000
    load.memory_working_set_bytes = ws
    return load^


def _holding(n: Int, cpu: UInt64, memory: UInt64) raises -> Tuple[Engine, HostId]:
    """The engine holding `n` jobs `held-<i>` on host `b` of the 8-core, 16 GiB
    shape, each booking `cpu` millicores and `memory` bytes."""
    var engine = Engine.build(Settings(), at(0))
    var b = host("b")
    host_up(engine, b, _shape(True), at(0))
    for i in range(n):
        var job = JobId.parse("held-" + String(i))
        take_job(engine, job, b, Booked.shape(cpu, memory, 0, 0, 0), List[UInt16](), False)
    return (engine^, b^)


def _place(mut engine: Engine, b: HostId, name: String, cpu: UInt64, memory: UInt64) raises -> Bool:
    """Places the job `name` booking `cpu` and `memory` on host `b` as a pass
    does, and holds it: whether the engine placed it."""
    var job = JobId.parse(name)
    var operation = next_operation(engine.sched)
    var request = Request.new(
        WorkKey.new("job", job.as_str()), LeaseKind.Action, SchedResources.new(cpu, memory)
    )
    request.qos = Qos.Batch()
    request.hermetic = False
    request.do_not_cache = True
    request.whole_worker = False
    var charge = Prediction(cpu_millis=cpu, memory_bytes=memory, cold=False, life_minutes=1)
    var only = List[WorkerId]()
    only.append(worker(b))
    var now = engine.now
    var granted = place_one(engine, operation, request^, 3600 * 1_000_000_000, charge, only^, now)
    if not granted:
        return False
    hold_job(engine, job, b, List[UInt16](), Placed(granted.value().lease, operation))
    return True


def _fill(mut engine: Engine, b: HostId, cpu: UInt64) raises -> Int:
    """How many jobs of `cpu` millicores and 64 MiB the engine places on `b`
    before one is refused."""
    var placed = 0
    while _place(engine, b, "new-" + String(placed), cpu, 64 * MIB):
        placed += 1
    return placed



def test_a_host_with_no_scheduler_form_is_no_worker() raises:
    var engine = Engine.build(Settings(), at(0))
    host_up(engine, host("a"), _shape(False), at(0))
    host_up(engine, host("b"), _shape(True), at(0))
    assert_false(Bool(capacity(engine.sched, WorkerId.new("a"))))
    assert_true(Bool(capacity(engine.sched, WorkerId.new("b"))))
    assert_equal(len(engine.hosts), 2)


def test_what_the_engine_does_not_know_changes_nothing() raises:
    var engine = Engine.build(Settings(), at(0))
    host_up(engine, host("b"), _shape(True), at(0))
    var stranger = host("z")
    heard(engine, stranger, Optional[NodeLoad](_reading(1, List[LeaseId]())), at(1))
    heard(engine, stranger, Optional[NodeLoad](), at(2))
    host_gone(engine, stranger)
    assert_equal(len(engine.hosts), 1)
    assert_true(Bool(capacity(engine.sched, WorkerId.new("b"))))


def test_a_reading_keeps_no_lease_parts() raises:
    var engine = Engine.build(Settings(), at(0))
    var b = host("b")
    host_up(engine, b, _shape(True), at(0))
    var named = List[LeaseId]()
    named.append(LeaseId.new(1, 2))
    for seq in range(1, 3):
        var changed = heard_changed(
            engine, b, Optional[NodeLoad](_reading(UInt64(seq), named)), at(UInt64(seq) * 5_000)
        )
        assert_false(changed)
    var view = load_view(engine.sched, WorkerId.new("b")).value().copy()
    assert_equal(view.uncovered_cpu_millis, 0)
    host_gone(engine, b)
    assert_equal(hosts_kept(engine), 0)


def test_a_beat_that_gives_nothing_up_is_no_change_with_or_without_a_reading() raises:
    var engine = Engine.build(Settings(), at(0))
    var b = host("b")
    host_up(engine, b, _shape(True), at(0))
    assert_false(heard_changed(engine, b, Optional[NodeLoad](_reading(1, List[LeaseId]())), at(5_000)))
    assert_false(heard_changed(engine, b, Optional[NodeLoad](_reading(2, List[LeaseId]())), at(10_000)))
    assert_false(heard_changed(engine, b, Optional[NodeLoad](), at(11_000)))


def test_jobs_that_use_their_booking_fill_the_host_to_the_slack_limit() raises:
    var held = _holding(8, 1000, 64 * MIB)
    ref engine = held[0]
    var b = held[1].copy()
    heard(engine, b, Optional[NodeLoad](_measured(1, 0, 0)), at(5_000))
    heard(engine, b, Optional[NodeLoad](_measured(2, 8000, 8 * 64 * MIB)), at(10_000))
    var view = load_of(engine, "b").value().copy()
    assert_equal(view.uncovered_cpu_millis, 0)
    assert_equal(view.left_cpu_millis, 8000)
    assert_equal(_fill(engine, b, 100), 8)
    assert_equal(load_of(engine, "b").value().left_cpu_millis, 8800)


def test_a_job_placed_after_the_previous_reading_is_charged_in_full() raises:
    var held = _holding(8, 1000, 64 * MIB)
    ref engine = held[0]
    var b = held[1].copy()
    heard(engine, b, Optional[NodeLoad](_measured(1, 0, 0)), at(5_000))
    assert_true(_place(engine, b, "late", 500, 64 * MIB))
    heard(engine, b, Optional[NodeLoad](_measured(2, 8000, 0)), at(10_000))
    var view = load_of(engine, "b").value().copy()
    assert_equal(view.uncovered_cpu_millis, 500)
    assert_equal(view.left_cpu_millis, 8500)
    assert_false(_place(engine, b, "over", 400, 64 * MIB))
    assert_true(_place(engine, b, "fits", 300, 64 * MIB))
    heard(engine, b, Optional[NodeLoad](_measured(3, 16_500, 0)), at(15_000))
    view = load_of(engine, "b").value().copy()
    assert_equal(view.uncovered_cpu_millis, 300)
    assert_equal(view.left_cpu_millis, 8800)


def test_jobs_placed_before_a_reading_are_not_charged_again_beside_its_measurement() raises:
    var engine = Engine.build(Settings(), at(0))
    var b = host("b")
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    var shape = Shape.new(Resources.new(88_000, 256 * GIB, 0, Optional[String]()), caps^)
    host_up(engine, b, shape, at(0))
    for i in range(4):
        var job = JobId.parse("held-" + String(i))
        take_job(engine, job, b, Booked.shape(2_500, 64 * MIB, 0, 0, 0), List[UInt16](), False)
    heard(engine, b, Optional[NodeLoad](_measured(1, 0, GIB)), at(5_000))
    heard(engine, b, Optional[NodeLoad](_measured(2, 9_000, GIB)), at(10_000))
    assert_equal(load_of(engine, "b").value().left_cpu_millis, 10_000)
    for i in range(31):
        assert_true(_place(engine, b, "burst-" + String(i), 2_500, 64 * MIB))
    assert_true(_place(engine, b, "burst-last", 250, 64 * MIB))
    assert_equal(load_of(engine, "b").value().left_cpu_millis, 87_750)
    heard(engine, b, Optional[NodeLoad](_measured(3, 9_000 + 38_457, GIB)), at(15_000))
    var view = load_of(engine, "b").value().copy()
    assert_equal(view.uncovered_cpu_millis, 77_750)
    assert_equal(view.left_cpu_millis, 87_750)
    assert_true(_place(engine, b, "after", 250, 64 * MIB))
    assert_equal(load_of(engine, "b").value().left_cpu_millis, 88_000)
    heard(engine, b, Optional[NodeLoad](_measured(4, 47_457 + 95_000, GIB)), at(20_000))
    assert_equal(load_of(engine, "b").value().left_cpu_millis, 95_000)
    assert_true(_place(engine, b, "fits", 1_500, 64 * MIB))
    assert_equal(load_of(engine, "b").value().left_cpu_millis, 96_500)
    assert_false(_place(engine, b, "over", 500, 64 * MIB))
    assert_true(_place(engine, b, "edge", 300, 64 * MIB))


def test_a_dropped_reading_covers_nothing_until_two_are_accepted() raises:
    var held = _holding(2, 1000, 64 * MIB)
    ref engine = held[0]
    var b = held[1].copy()
    heard(engine, b, Optional[NodeLoad](_measured(5, 0, 0)), at(5_000))
    heard(engine, b, Optional[NodeLoad](_measured(6, 2000, 0)), at(10_000))
    assert_equal(load_of(engine, "b").value().uncovered_cpu_millis, 0)
    heard(engine, b, Optional[NodeLoad](_measured(2, 6000, 0)), at(15_000))
    assert_false(engine.at_reading.contains(b))
    assert_false(engine.window_from.contains(b))
    heard(engine, b, Optional[NodeLoad](_measured(7, 4000, 0)), at(20_000))
    assert_equal(load_of(engine, "b").value().uncovered_cpu_millis, 2000)
    heard(engine, b, Optional[NodeLoad](_measured(8, 6000, 0)), at(25_000))
    assert_equal(load_of(engine, "b").value().uncovered_cpu_millis, 0)


def test_a_released_job_leaves_the_covered_set_and_a_forgotten_host_its_record() raises:
    var held = _holding(2, 1000, 64 * MIB)
    ref engine = held[0]
    var b = held[1].copy()
    heard(engine, b, Optional[NodeLoad](_measured(1, 0, 0)), at(5_000))
    var at_reading = engine.at_reading.get(b)
    assert_true(Bool(at_reading))
    assert_equal(len(at_reading.value().leases), 2)
    assert_false(Bool(engine.window_opened(b)))
    var gone = engine.jobs.key_at(0)
    var lease = engine.job_leases_on(b)[0]
    _ = engine.jobs.remove(gone)
    assert_true(Bool(unplace(engine.sched, lease)))
    heard(engine, b, Optional[NodeLoad](_measured(2, 1000, 0)), at(10_000))
    var opened = engine.window_opened(b)
    assert_true(Bool(opened))
    assert_equal(opened.value(), 5_000)
    var view = load_of(engine, "b").value().copy()
    assert_equal(view.predicted_cpu_millis, 1000)
    assert_equal(view.uncovered_cpu_millis, 0)
    while len(engine.jobs) > 0:
        _ = engine.jobs.remove(engine.jobs.key_at(0))
    host_gone(engine, b)
    assert_true(engine.at_reading.is_empty())
    assert_true(engine.window_from.is_empty())


def test_a_freed_jobs_cpu_time_reaches_the_plausibility_check() raises:
    var engine = Engine.build(Settings(), at(0))
    var b = host("b")
    host_up(engine, b, _shape(True), at(0))
    heard(engine, b, Optional[NodeLoad](_measured(1, 0, 0)), at(5_000))
    heard(engine, b, Optional[NodeLoad](), at(6_000))
    assert_true(_place(engine, b, "busy", 4_000, 64 * MIB))
    var busy = JobId.parse("busy")
    var stranger = JobId.parse("stranger")
    job_cpu_used(engine, stranger, 600_000_000)
    job_cpu_used(engine, busy, 60_000_000)
    job_failed(engine, busy)
    var view = load_of(engine, "b").value().copy()
    assert_false(view.implausible_lease_cpu)
    heard(engine, b, Optional[NodeLoad](_measured(2, 0, 0)), at(10_000))
    view = load_of(engine, "b").value().copy()
    assert_true(view.implausible_lease_cpu)
    assert_true(view.fallback)
    assert_equal(load_counters(engine.sched).signal_implausible_lease_cpu, 1)


def test_memory_is_filled_to_the_bookings_and_a_larger_working_set_still_refuses() raises:
    var first = _holding(3, 1000, 4 * GIB)
    ref engine = first[0]
    var b = first[1].copy()
    heard(engine, b, Optional[NodeLoad](_measured(1, 0, 0)), at(5_000))
    heard(engine, b, Optional[NodeLoad](_measured(2, 3000, 12 * GIB)), at(10_000))
    assert_false(_place(engine, b, "big", 500, 5 * GIB))
    assert_true(_place(engine, b, "exact", 500, 4 * GIB))
    assert_false(_place(engine, b, "more", 500, 64 * MIB))

    var second = _holding(2, 1000, 4 * GIB)
    ref engine2 = second[0]
    var b2 = second[1].copy()
    heard(engine2, b2, Optional[NodeLoad](_measured(1, 0, 0)), at(5_000))
    heard(engine2, b2, Optional[NodeLoad](_measured(2, 2000, 12 * GIB)), at(10_000))
    assert_false(_place(engine2, b2, "over", 500, 5 * GIB))
    assert_true(_place(engine2, b2, "fits", 500, 4 * GIB))


def main() raises:
    test_a_host_with_no_scheduler_form_is_no_worker()
    test_what_the_engine_does_not_know_changes_nothing()
    test_a_reading_keeps_no_lease_parts()
    test_a_beat_that_gives_nothing_up_is_no_change_with_or_without_a_reading()
    test_jobs_that_use_their_booking_fill_the_host_to_the_slack_limit()
    test_a_job_placed_after_the_previous_reading_is_charged_in_full()
    test_jobs_placed_before_a_reading_are_not_charged_again_beside_its_measurement()
    test_a_dropped_reading_covers_nothing_until_two_are_accepted()
    test_a_released_job_leaves_the_covered_set_and_a_forgotten_host_its_record()
    test_a_freed_jobs_cpu_time_reaches_the_plausibility_check()
    test_memory_is_filled_to_the_bookings_and_a_larger_working_set_still_refuses()
    print("test_engine: PASS")
