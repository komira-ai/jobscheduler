# =============================================================================
# engine_hosts.mojo: what the engine does with the registry's hosts: a host up,
# a heartbeat heard, a host forgotten, an operation placed once, and the
# figures the metrics read.
#
# The port of the `impl Engine` of crates/js-sched-placer/src/engine.rs
# (`host_gone`, `host_up`, `heard`, `heard_changed`, `release`, `place_one`,
# `place_again`, `telemetry`, `curve_view`, `memory_shadow_view`, `load_of`,
# `hosts_kept`), `recovered_as`, and `host_reshaped` of memory_no_swap.rs.
#
# A heartbeat lists every job allocation and pending grant of a whole-host job
# the engine holds there as running, so none is given up for a beat. The
# per-lease parts of the reading name the leases of the previous release's
# protocol, which the engine holds none of, and are dropped; the reading covers
# instead the job leases the engine held on the host at the previous reading the
# scheduler accepted and still holds, which ran through the whole window between
# the two. A lease the engine took after that reading, a pending grant of a
# whole-host job and a host's first reading after a dropped one cover nothing.
#
# Differences from Rust:
#
#   - Free functions that take the engine first (`mut engine: Engine`).
#     `feed`, `leased`, `pending` and the whole-host rounds are in
#     `engine_whole`; `holds_jobs_on`, `job_leases_on`, `window_opened`,
#     `reading_window`, `knows` and `capacities` are methods of `Engine`.
#   - `place_one` takes the operation and the request, the wall limit
#     (nanoseconds) and the charge, the workers to hold the operation to as a
#     sorted list, and the time, as separate arguments; it answers a `Granted`.
#   - `heard` and `heard_changed` take the reading as an `Optional[NodeLoad]`.
#   - `load_of` takes the host's name as a `String`; `hosts_kept` is the larger
#     of the engine's hosts and its workers.
#   - A shape the scheduler has no form for raises `MapError` in
#     `js_placer.map.host`; here it is caught: the host is remembered and no
#     worker is made, as Rust does.
#   - The test-support methods of Rust (`sched`, `sched_mut`) are the public
#     field `Engine.sched`.
# =============================================================================

from js_sched import LoadView, Prediction, Request
from js_sched.input import DaemonInstance, Event
from js_sched.ordered import set_contains, set_remove
from js_sched.scheduler.handoff import forget_queued, forget_worker
from js_sched.scheduler.ids import unplace
from js_sched.scheduler.recover import Fate, Recovered, RecoveredLease
from js_sched.scheduler.view import capacity as sched_capacity
from js_sched.scheduler.view import leases_held, load_counters, load_view, queued_len
from js_sched.scheduler.whole_api import set_max_wall
from js_sched.scheduler.gate_ops import place_only_on
from js_sched.scheduler.view import set_cost
from js_sched.scheduler.view import state as sched_state
from js_types import HostId, Shape
from js_types.sched import (
    FarmTime,
    LeaseId,
    LeaseKind,
    OperationId,
    Qos,
    WaiterId,
    WorkKey,
    WorkerId,
)
from js_types.sched import Resources as SchedResources
from js_types.sched.usage import LeaseClock, LeaseCost, LeaseMinute, NodeLoad

from .curve_room_book import Granted
from .curves import CurveView, MemoryShadowView
from .engine import AtReading, Engine, Placed
from .engine_curve import curve_view_of
from .engine_memory_shadow import (
    forget_memory_reading,
    forget_no_swap,
    memory_heard,
    memory_shadow_view_of,
)
from .engine_predict import cpu_heard
from .engine_whole import feed, pending_on, unplace_whole_where
from .map import host as map_host
from .map import worker
from .sizes_budget_on import profile_memory
from .sizes_on import curve_checks, run_fit
from .sizes_profile_demand_on import host_forgotten, host_read
from .telemetry import HostLoad, Telemetry


def host_gone(mut engine: Engine, host: HostId):
    """`host` is no longer listed by the registry: it is forgotten, worker and
    all, unless the engine still holds a job's allocation there (which only its
    host's confirmation or the provider's absence frees)."""
    # A whole-host job granted the host and not committed there waits again.
    var gone = worker(host)
    var off = List[WorkerId]()
    off.append(gone.copy())
    unplace_whole_where(engine, off)
    if engine.holds_jobs_on(host):
        return
    _ = forget_worker(engine.sched, gone)
    # Forgetting the worker drops its cordon: a host that comes back still
    # tainted is cordoned again by the next pass.
    _ = set_remove(engine.tainted, host)
    _ = engine.at_reading.remove(host)
    _ = engine.window_from.remove(host)
    engine.refused.forget_terms_said(gone)
    forget_memory_reading(engine, host)
    forget_no_swap(engine, host)
    _ = engine.hosts.remove(host)
    host_forgotten(engine.sizes, host)


def host_up(mut engine: Engine, host: HostId, shape: Shape, now: FarmTime):
    """`host` said hello, booked as `shape`: a worker up, of the capacity and
    caps the shape gives. A shape with no scheduler form is remembered, and the
    host is no worker: the jobs are never offered it."""
    try:
        var node = map_host(shape)
        _ = feed(
            engine,
            now,
            Event.WorkerUp(
                worker(host),
                DaemonInstance.new(host.as_str()),
                False,
                node[0].copy(),
                node[1].copy(),
            ),
        )
    except e:
        _ = e
    engine.hosts.insert(host.copy(), shape.copy())


def host_reshaped(mut engine: Engine, host: HostId, shape: Shape, now: FarmTime):
    """`host`, listed since its hello, is now placed as `shape`: a heartbeat
    changed the swap facts it is placed by. A host the engine does not know is
    taken up as at a hello (`host_up`)."""
    if not engine.hosts.contains(host):
        host_up(engine, host, shape, now)
        return
    try:
        var node = map_host(shape)
        _ = feed(engine, now, Event.Capacity(worker(host), node[0].copy(), node[1].copy()))
    except e:
        _ = e
    engine.hosts.insert(host.copy(), shape.copy())


def heard(mut engine: Engine, host: HostId, load: Optional[NodeLoad], now: FarmTime):
    """A heartbeat of `host` the registry accepted, with the reading it brought
    (`heard_changed` says what it does)."""
    _ = heard_changed(engine, host, load, now)


def heard_changed(
    mut engine: Engine, host: HostId, load: Optional[NodeLoad], now: FarmTime
) -> Bool:
    """`heard`, answering whether the heartbeat changed the bookings a pass over
    the queued jobs reads of the engine: the scheduler gave an allocation up for
    it (moved it back to its queue, or answered with an effect). A load reading
    alone is not such a change: a busy host's load moves with every beat, so
    counting each would bring back a pass over the whole queue for every beat of
    every host; the room a lower reading leaves is taken by the next pass that
    runs, at the latest the tick's."""
    memory_heard(engine, host, load, now)
    var on = worker(host)
    if load:
        var cores = UInt64(0)
        var capacity = sched_capacity(engine.sched, on)
        if capacity:
            cores = capacity.value().cpu_millis
        host_read(engine.sizes, host, load.value(), cores, now)
    var before_leases = leases_held(engine.sched)
    var before_queued = queued_len(engine.sched)
    var jobs = engine.job_leases_on(host)
    var running = jobs.copy()
    var grants = pending_on(engine, on)
    for lease in grants:
        running.append(lease)
    var covered = List[LeaseId]()
    var earlier = engine.at_reading.get(host)
    if earlier:
        for lease in earlier.value().leases:
            if set_contains(jobs, lease):
                covered.append(lease)
    var translated = Optional[NodeLoad]()
    if load:
        var reading = load.value().copy()
        reading.covered = covered^
        reading.lease_clocks = List[LeaseClock]()
        reading.minutes = List[LeaseMinute]()
        translated = Optional[NodeLoad](reading^)
    var accepted = load_counters(engine.sched).readings_accepted
    var effects = feed(engine, now, Event.Heartbeat(on^, running^, translated^))
    var after_leases = leases_held(engine.sched)
    var after_queued = queued_len(engine.sched)
    if load:
        if load_counters(engine.sched).readings_accepted > accepted:
            cpu_heard(engine, host, now)
            var before = engine.at_reading.get(host)
            engine.at_reading.insert(host.copy(), AtReading(now, jobs^))
            # The reading just accepted covers the leases held at the one before
            # it, so its window opened then; after a first or dropped reading it
            # covers nothing.
            _ = engine.window_from.remove(host)
            if before:
                engine.window_from.insert(host.copy(), before.value().at)
        else:
            _ = engine.at_reading.remove(host)
            _ = engine.window_from.remove(host)
    return len(effects) > 0 or before_leases != after_leases or before_queued != after_queued


def release(mut engine: Engine, placed: Placed):
    """Lets go of what `placed` holds in the scheduler: its booking and its
    operation."""
    var queued = unplace(engine.sched, placed.lease)
    var operation = placed.operation
    if queued:
        operation = queued.value()
    _ = forget_queued(engine.sched, operation)


def leased(engine: Engine, operation: OperationId) -> Optional[Granted]:
    """The lease `operation` holds and the worker it is on, once the scheduler
    granted one."""
    var state = sched_state(engine.sched, operation)
    if not state:
        return Optional[Granted]()
    var holding = state.value().holding()
    if not holding:
        return Optional[Granted]()
    return Optional[Granted](Granted(holding.value().lease, holding.value().worker.copy()))


def place_one(
    mut engine: Engine,
    operation: OperationId,
    var request: Request,
    max_wall_ns: UInt64,
    charge: Prediction,
    var only: List[WorkerId],
    now: FarmTime,
) -> Optional[Granted]:
    """Submits `request` as `operation`, which ends at the latest `max_wall_ns`
    nanoseconds after it starts and is charged `charge`, held to the workers
    `only` (a sorted set), and runs one placement round: the lease and the
    worker it was placed on, or nothing when it was placed nowhere (it is then
    still queued, and the caller forgets it)."""
    set_max_wall(engine.sched, operation, max_wall_ns)
    _ = feed(engine, now, Event.Submit(WaiterId(value=operation.value), request^))
    set_cost(engine.sched, operation, charge)
    place_only_on(engine.sched, operation, only^)
    _ = feed(engine, now, Event.Tick())
    return leased(engine, operation)


def place_again(
    mut engine: Engine, operation: OperationId, var only: List[WorkerId], now: FarmTime
) -> Optional[Granted]:
    """Places `operation`, submitted by `place_one` at `now` and placed nowhere,
    again at `now`, held to `only` now: the lease the scheduler granted and the
    worker it is on."""
    place_only_on(engine.sched, operation, only^)
    _ = feed(engine, now, Event.Tick())
    return leased(engine, operation)


def recovered_as(
    placed: Placed,
    host: HostId,
    key: WorkKey,
    kind: LeaseKind,
    booked: SchedResources,
    whole: Bool,
) -> Recovered:
    """The recovered operation named `key` that stands for a booking of `booked`
    on `host`, the whole host when `whole`, numbered as `placed` says, a lease of
    `kind` (a VM job's is `LeaseKind.Vm`, whose `booked` holds its VM slot):
    charged its CPU and memory as it books them."""
    var request = Request.new(key.copy(), kind, booked.copy())
    request.qos = Qos.Batch()
    request.hermetic = False
    request.do_not_cache = True
    request.whole_worker = whole
    var cost = LeaseCost(
        cpu_millis=booked.cpu_millis,
        memory_bytes=booked.memory_bytes,
        limit_bytes=booked.memory_bytes,
        cold=False,
        retry=False,
        key_hash=0,
    )
    return Recovered(
        placed.operation,
        request^,
        WaiterId(value=placed.operation.value),
        Optional[RecoveredLease](RecoveredLease(placed.lease, worker(host), Optional[LeaseCost](cost))),
        0,
        Optional[Fate](),
    )


def telemetry(engine: Engine) -> Telemetry:
    """What `/metrics` reads of the placement: the scheduler's admission
    counters, how it charges each host that is its worker, and the fit and the
    checks of the runs freed while serving."""
    var out = Telemetry()
    out.counters = load_counters(engine.sched)
    for i in range(len(engine.hosts)):
        var host = engine.hosts.key_at(i)
        var on = worker(host)
        var capacity = sched_capacity(engine.sched, on)
        var view = load_view(engine.sched, on)
        if capacity and view:
            out.hosts.insert(
                host^,
                HostLoad(capacity.value().cpu_millis, capacity.value().memory_bytes, view.take()),
            )
    out.fit = run_fit(engine.sizes)
    out.checks = curve_checks(engine.sizes)
    out.profiles = profile_memory(engine.sizes)
    return out^


def curve_view(engine: Engine) -> Optional[CurveView]:
    """What `/metrics` reads of the curve mode: the class counts under
    `Curves.Shadow` and `Curves.On` (with no host peak under shadow, which books
    nothing by curve); nothing under `Curves.Off`."""
    return curve_view_of(engine)


def memory_shadow_view(engine: Engine) -> Optional[MemoryShadowView]:
    """What `/metrics` reads of the memory shadow; nothing under
    `Curves.Off`."""
    return memory_shadow_view_of(engine)


def load_of(engine: Engine, host: String) -> Optional[LoadView]:
    """The scheduler's load view of the host named `host`."""
    return load_view(engine.sched, WorkerId.new(host))


def hosts_kept(engine: Engine) -> Int:
    """How many hosts the engine keeps, as hosts and workers: the larger."""
    var workers = 0
    for i in range(len(engine.hosts)):
        if sched_capacity(engine.sched, worker(engine.hosts.key_at(i))):
            workers += 1
    if len(engine.hosts) > workers:
        return len(engine.hosts)
    return workers
