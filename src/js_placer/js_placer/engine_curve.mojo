# =============================================================================
# engine_curve.mojo: the CPU-curve booking of a walk: each host's table of the jobs' CPU curves, the hosts a job's curve fits, and the start it is held for.
#
# The port of the `impl Engine` parts of crates/js-sched-placer/src/curve_room.rs (`commit_capacity`, `curve_view_of`, `sync_live_curves`,
# `read_live_curve`, `room_for`, `limit_of`, `table_of`, `live_curve`, `shaped`, `by_curve`, `fit_tables`, `cpu_start`, `judge_cpu`), of
# crates/js-sched-placer/src/curve_fill.rs (`start_on`, `fill_of`), of crates/js-sched-placer/src/curve_shadow.rs (`ShadowRound`,
# `judge_in_shadow`, `curve_host`) and of crates/js-sched-placer/src/curve_oldest.rs (`watch_oldest`, `note_oldest`, `take_oldest_room`).
# The types `LiveJob`, `Ended`, `Curved`, `CpuStart`, `Fill` and the rest are in `curve_room_book`; `memory_start` is in `engine_memory`;
# the start and the end of a walk (`begin_curve_walk`, `end_curve_walk`, `placed_by_curve`) are in `engine_curve_walk`, and
# `or_on_the_rest` in `engine_try`.
#
# A host the settings book by curve has, for each walk, a table over `js_sizing.HostSum` (`table_of`): a term for each of its live jobs
# but those its host reported ended, each held to the host's cores, what the scheduler holds beyond the jobs, and the host's reading as
# one signed term faded into the sum. A job fits a curve host when its curve, held to the host's cores, fits the sum at every point
# above 0 (`by_curve`, `HostTable.first_over`); it is offered the curve host it fits best first, and the other hosts only when that one
# does not take it (`Curved.rest`). Under `Curves.Shadow` the same tables only judge the flat placement (`judge_in_shadow`).
#
# Differences from Rust:
#
#   - Free functions that take the engine first (`mut engine: Engine`).
#   - `Curved` is `curve_room_book.Curved`; `Fitted`, the private result of `fit_tables`, is two local lists of `by_curve`.
#   - `ShadowRound` owns its lists, where Rust borrows them; `offered` is a sorted `List[WorkerId]`.
#   - `walker` takes the engine's log (`engine.sizes.log`) for the warning of a job whose constraints are no platform requirements.
#   - The line of `judge_in_shadow` is said to `engine.sizes.log` (INFO, target `js_sched_placer::sizes::profile`) with the fields
#     `job`, `class`, `flat_host`, `curve_host` and `offset_ms`, each of the last three left out when it is none.
#   - `by_curve`, `cpu_start` and `fill_of` read a host's table (the held one, else its own) where it is kept (`_fit_on`), as Rust borrows it; `Engine.cpu_table` is the copy.
#   - `sync_live_curves` and `table_of` keep the sets of Rust (`BTreeSet`, `BTreeMap`) as sorted lists and `OrderedMap`s.
# =============================================================================

from js_jobs import AllocationRecord, AllocationStep, Capacity, JobRecord
from js_sched.refusal import Refusal, RefusalKind
from js_sched.ordered import OrderedMap, set_contains, set_insert
from js_sched.scheduler.gate_ops import set_cpu_judged
from js_sched.scheduler.view import capacity as sched_capacity
from js_sched.scheduler.view import load_view
from js_sizing import HostSum, JobCurve, JobTerm
from js_types import HostId, JobId
from js_types.sched import FarmTime, OperationId, WorkerId

from ._arith import sat_add, sat_sub, scale
from .curve_reading import (
    ended_in_reading,
    host_term as reading_host_term,
    in_reading,
    leases_of,
    ran_in,
    ran_ms,
    reading_of,
)
from .curve_room_book import CpuStart, Curved, Ended, Fill, KindCurve, LiveJob, Shaped, fill_of_table, leaves_cpu, leaves_memory
from .curve_table import HostTable
from .curves import CurveView, TermSource, TermTotals, term_offsets_ms
from .engine import Engine
from .engine_memory import judges_memory, memory_fill, memory_start, queued_memory
from .engine_open_files import open_bounds, sized_job
from .engine_predict import book_refusal
from .log import LogField, LogLevel
from .map import worker as worker_of
from .memory_room import FOR_LIFE_MS
from .oldest import OldestRoom, OldestWatch
from .room import OpenHost
from .sizes_base import class_name, day_of, key_of, millis
from .sizes_budget_on import name_in_use
from .sizes_class import Curves
from .sizes_mean import MeanKeys, mean_keys_of
from .sizes_profile_ahead import FLAT_TERM_MS, Resource, prediction_slots
from .sizes_profile_ahead_on import ahead_of, kind_curve_of
from .sizes_profile_on import cpu_basis, curve_counts, memory_curve_counts
from .walker import Walker
from .walker import walker as walker_of
from js_types import CpuBasis, SIZE_FALLBACK_LABEL
from js_jobs import AllocationId
from js_sizing import Key
from js_types import Slots
from .sizes_profile_ahead import Ahead


struct ShadowRound(Copyable, Movable):
    """The flat placement round of one queued job, as the shadow judges it."""

    var open: List[HostId]
    """The hosts open to the job: capable, allowed by the walk and with no port of it held."""
    var offered: List[WorkerId]
    """The hosts the round offered the scheduler, a sorted set."""
    var placed: Optional[HostId]
    """The host the flat placement placed the job on."""
    var refused: List[Tuple[WorkerId, RefusalKind]]
    """The refusals of the round's hosts, by kind."""

    def __init__(out self, var open: List[HostId], var offered: List[WorkerId], var placed: Optional[HostId], var refused: List[Tuple[WorkerId, RefusalKind]]):
        """The round over `open` that offered `offered`, placed the job on `placed` and in which the scheduler refused as `refused` says."""
        self.open = open^
        self.offered = offered^
        self.placed = placed^
        self.refused = refused^

    def kinds(self, host: HostId) -> List[RefusalKind]:
        """The kinds the scheduler refused `host` for in the round."""
        var worker = worker_of(host)
        var out = List[RefusalKind]()
        for i in range(len(self.refused)):
            if self.refused[i][0] == worker:
                out.append(self.refused[i][1])
        return out^


def commit_capacity(engine: Engine, host: HostId, capacity: Optional[Capacity]) -> Optional[Capacity]:
    """The capacity the store holds a placement on `host` to, which `capacity` is: the CPU lifted off a host that books by curve (rule 1 judged it, on a table of every live allocation the store holds there), the memory lifted off a host whose memory the walk judges by the sum of its jobs' memory curves, the rest as it is (`Engine::commit_capacity`)."""
    if not capacity:
        return Optional[Capacity]()
    var held = engine.room.capacity(host)
    var out = capacity.value().copy()
    if held:
        out.memory_bytes = held.value().memory_bytes
    if engine.books_by_curve(host):
        out.cpu_millis = UInt64.MAX
    return Optional[Capacity](out^)


def curve_view_of(engine: Engine) -> Optional[CurveView]:
    """What `/metrics` reads of the curve mode: under `Curves.On` the class counts and the hosts' peaks, under `Curves.Shadow` the class counts alone (nothing is booked by curve, so no host has a peak), and none under `Curves.Off` (`Engine::curve_view_of`)."""
    if engine.curves == Curves.Off:
        return Optional[CurveView]()
    var counts = curve_counts(engine.sizes)
    var memory_counts = memory_curve_counts(engine.sizes)
    var view = CurveView()
    view.curve_classes = counts[0]
    view.flat_classes = counts[1]
    view.checks = counts[2]
    if engine.curves == Curves.On:
        view.host_sums = engine.book.sums.copy()
        view.host_terms = engine.book.terms.copy()
        for i in range(len(engine.book.sums)):
            view.host_peaks.insert(engine.book.sums.key_at(i), engine.book.sums.value_ref(i).max)
    view.predictions = engine.records.view.copy()
    view.memory_curve_classes = memory_counts[0]
    view.memory_flat_classes = memory_counts[1]
    view.memory_checks = memory_counts[2]
    return Optional[CurveView](view^)


def sync_live_curves(mut engine: Engine, live: List[AllocationRecord]) -> List[JobId]:
    """Brings the live curve jobs to `live`, the live allocations of the job table: an entry whose allocation is gone (or placed again) is dropped, each share allocation not held is taken up, and the jobs to be read are answered: those not known to have ended whose start is not known, or whose allocation is releasing. Nothing under `Curves.Off` (`Engine::sync_live_curves`)."""
    var unread = List[JobId]()
    if engine.curves == Curves.Off:
        return unread^
    # The share allocations not freed, by job: the last of a job's wins.
    var shares = OrderedMap[JobId, Int]()
    for i in range(len(live)):
        if live[i].step == AllocationStep.Freed:
            continue
        if live[i].booked.is_shape():
            shares.insert(live[i].job.copy(), i)
    var gone = List[JobId]()
    for i in range(len(engine.book.live)):
        var job = engine.book.live.key_at(i)
        var share = shares.get(job)
        if not share or live[share.value()].allocation_id != engine.book.live.value_ref(i).allocation:
            gone.append(job^)
    for job in gone:
        _ = engine.book.live.remove(job)
    for i in range(len(shares)):
        var job = shares.key_at(i)
        if engine.book.live.contains(job):
            continue
        ref allocation = live[shares.value_ref(i)]
        engine.book.live.insert(
            job^,
            LiveJob(
                allocation.allocation_id.copy(),
                allocation.host.copy(),
                allocation.booked.cpu_millis,
                allocation.booked.memory_bytes,
                Optional[MeanKeys](),
                Optional[Key](),
                Optional[MeanKeys](),
                Optional[UInt64](),
                Optional[Ended](),
            ),
        )
    var releasing = List[AllocationId]()
    for i in range(len(live)):
        if live[i].step == AllocationStep.Releasing:
            releasing.append(live[i].allocation_id.copy())
    for i in range(len(engine.book.live)):
        ref held = engine.book.live.value_ref(i)
        if Bool(held.ended):
            continue
        var is_releasing = False
        for r in releasing:
            if r == held.allocation:
                is_releasing = True
                break
        if not held.started_ms or is_releasing:
            unread.append(engine.book.live.key_at(i))
    return unread^


def read_live_curve(mut engine: Engine, job: JobRecord):
    """Records what the record of a live job says: its class and kind, when it started and how it ended (`Engine::read_live_curve`)."""
    var started = Optional[UInt64]()
    if job.started_at:
        started = Optional[UInt64](millis(job.started_at.value().ns))
    var key = key_of(job)
    name_in_use(engine.sizes, job)
    var at = engine.book.live.index_of(job.id)
    if at < 0:
        return
    ref held = engine.book.live.value_mut(at)
    held.cpu_keys = Optional[MeanKeys](mean_keys_of(job)) if leaves_cpu(job) else Optional[MeanKeys]()
    held.memory_key = Optional[Key](key.copy()) if leaves_memory(job) else Optional[Key]()
    held.mean_keys = Optional[MeanKeys](mean_keys_of(job)) if leaves_memory(job) else Optional[MeanKeys]()
    held.started_ms = started
    held.ended = Ended.of(job)


def room_for(engine: Engine, term: JobCurve) -> OldestRoom:
    """Whether `term`, a new job's CPU from its start, fits the table of some curve host of the walk, and which hosts the walk judges by their tables (`Engine::room_for`)."""
    var fits = False
    for i in range(len(engine.book.tables)):
        if engine.book.tables.value_ref(i).fits(term):
            fits = True
            break
    return OldestRoom(fits, engine.book.tables.keys())


def limit_of(engine: Engine, worker: WorkerId) -> Tuple[UInt64, UInt64]:
    """The cores of `worker` and the most a host judged by the scheduler's own CPU test may be booked, its cores times the CPU slack (0 and 0 for a worker the scheduler does not know). A curve host is held to its cores alone (`Engine::limit_of`)."""
    var slack = UInt64(engine.cpu_slack_permille)
    var found = sched_capacity(engine.sched, worker)
    var cores = UInt64(0)
    if found:
        cores = found.value().cpu_millis
    return Tuple[UInt64, UInt64](cores, scale(cores, 1000 + slack, 1000))


def table_of(mut engine: Engine, host: HostId, now: FarmTime) -> HostTable:
    """The table of `host` as the walk at `now` finds it: a term for each of its live jobs but those its host reported ended, held to the host's cores, `L` and the host term of its reading, with what the terms add up to by the history each is read from. The scheduler holds an ended job's booking until its allocation is freed, so `L` leaves it out as it does a running job's (`Engine::table_of`)."""
    var worker = worker_of(host)
    var cores = limit_of(engine, worker)[0]
    # The jobs its host reported ended: the mean CPU, the start and the end.
    var ended_mean = List[UInt64]()
    var ended_started = List[UInt64]()
    var ended_at = List[UInt64]()
    # The running jobs: the flat figure, the keys and the start.
    var run_flat = List[UInt64]()
    var run_keys = List[Optional[MeanKeys]]()
    var run_started = List[Optional[UInt64]]()
    var flat_sum = UInt64(0)
    for i in range(len(engine.book.live)):
        ref held = engine.book.live.value_ref(i)
        if held.host != host:
            continue
        flat_sum = sat_add(flat_sum, held.flat_millis)
        if Bool(held.ended) and held.ended.value().is_by_host():
            var end = held.ended.value()
            ended_mean.append(end.mean_millis)
            ended_started.append(held.started_ms.value() if held.started_ms else end.at_ms)
            ended_at.append(end.at_ms)
        else:
            run_flat.append(held.flat_millis)
            run_keys.append(held.cpu_keys.copy())
            run_started.append(held.started_ms)
    var terms = List[JobTerm]()
    var at_zero = List[UInt64]()
    var by_source = TermTotals()
    var offsets = term_offsets_ms()
    for i in range(len(run_flat)):
        var got = live_curve(engine, run_flat[i], run_keys[i], run_started[i], now)
        var term = JobTerm(got[0].capped(cores))
        var slot = by_source.index_of(got[1])
        if slot < 0:
            var zeros = List[UInt64]()
            for _ in range(len(offsets)):
                zeros.append(0)
            by_source.insert(got[1], zeros^)
            slot = by_source.index_of(got[1])
        for k in range(len(offsets)):
            var total = sat_add(by_source.value_ref(slot)[k], term.at(offsets[k]))
            by_source.value_mut(slot)[k] = total
        at_zero.append(term.curve().value_at(0))
        terms.append(term^)
    var view = load_view(engine.sched, worker)
    var leases = UInt64(0)
    var read = Optional[UInt64]()
    if view:
        leases = leases_of(view.value(), flat_sum)
        read = reading_of(view.value())
    var window = engine.reading_window(host)
    var host_term = Int64(0)
    if read and window:
        var opened = window.value()[0]
        var closed = window.value()[1]
        var ran = False
        var held_in = UInt64(0)
        for i in range(len(run_started)):
            if ran_in(run_started[i], opened, closed):
                ran = True
            held_in = sat_add(held_in, in_reading(at_zero[i], run_started[i], opened, closed))
        var ended_in = False
        for i in range(len(ended_mean)):
            held_in = sat_add(held_in, ended_in_reading(ended_mean[i], ended_started[i], ended_at[i], opened, closed))
            if ran_ms(ended_started[i], ended_at[i], opened, closed) > 0:
                ended_in = True
        var signed = reading_host_term(read.value(), held_in, leases, ran or ended_in)
        if signed > Int128(Int64.MAX):
            host_term = Int64.MAX
        elif signed < Int128(Int64.MIN):
            host_term = Int64.MIN
        else:
            host_term = Int64(signed)
    return HostTable.new(HostSum(terms^, leases, host_term), cores).with_terms(by_source^)


def live_curve(
    mut engine: Engine, flat: UInt64, keys: Optional[MeanKeys], started: Optional[UInt64], now: FarmTime
) -> Tuple[JobCurve, TermSource]:
    """What a live job is predicted to use from now, in millicores, not yet held to the host's cores, and the history it is read from: its class's curve read from its age (age 0 for a job placed and not started), its target class's or its kind's while its class has none, its flat figure for the first 62 s when none of them has a run or it has outlived every kept run of the one it is read by, and its booked flat number for its life when it named its CPU or its record is not read (`keys` is none) (`Engine::live_curve`)."""
    if not keys:
        return Tuple[JobCurve, TermSource](JobCurve.held(flat, FOR_LIFE_MS), TermSource.Named)
    var age = UInt64(0)
    if started:
        age = sat_sub(now.as_millis(), started.value())
    var ahead = ahead_of(engine.sizes, keys.value(), Resource.Cpu, age, now, engine.book.curves)
    if ahead:
        return Tuple[JobCurve, TermSource](ahead.value().term(), ahead.value().source)
    return Tuple[JobCurve, TermSource](JobCurve.held(flat, FLAT_TERM_MS), TermSource.Flat)


def shaped(mut engine: Engine, walker: Walker, job: JobRecord, now: FarmTime) -> Walker:
    """`walker` with the CPU curve it is judged by, when it has one: its job left its CPU at 0 (`job` is its sized form), the mode is on (or shadow, which only judges by it) and its class has a curve, or its class has none and its target class has one, or (under `--placement-kind-curves on`) neither has one and its kind has one, however long the job has waited; with the flat figure it is charged for the first 62 s when it has none; with its kind's curve when that is the one it has, judged by it or not; and with its class's name unless the mode is off (`Engine::shaped`)."""
    var leaves = leaves_cpu(job)
    var reads = leaves and engine.curves != Curves.Off
    var keys = mean_keys_of(job)
    var ahead = Optional[Ahead]()
    var kind = Optional[JobCurve]()
    if reads:
        ahead = ahead_of(engine.sizes, keys, Resource.Cpu, 0, now, engine.book.curves)
        kind = kind_curve_of(engine.sizes, keys, now, engine.book.curves)
    var curve = Optional[JobCurve]()
    var cpu_flat = walker.cpu_flat
    if ahead:
        curve = ahead.value().curve.copy()
        cpu_flat = ahead.value().flat
    var basis = CpuBasis.NoProfile()
    if engine.curves != Curves.Off:
        if not leaves:
            basis = CpuBasis.Named()
        else:
            basis = cpu_basis(engine.sizes, keys.own, curve)
    var name = job.spec.labels.get(String(SIZE_FALLBACK_LABEL))
    var slots = Optional[Slots]()
    if kind:
        slots = prediction_slots(kind.value())
    var kind_curve = Optional[KindCurve]()
    if name and slots:
        kind_curve = Optional[KindCurve](KindCurve(name.value(), slots.take()))
    var class_ = Optional[String]()
    if engine.curves != Curves.Off:
        class_ = Optional[String](class_name(job))
    var memory = queued_memory(engine, job, walker.charge.memory_bytes, now)
    var out = walker.copy()
    out.curve = Optional[Shaped](Shaped(curve.take())) if curve else Optional[Shaped]()
    out.memory = memory^
    out.cpu_flat = cpu_flat
    out.cpu_named = not leaves
    out.class_ = class_^
    out.cpu_basis = basis^
    out.kind_curve = kind_curve^
    return out^


def _fit(table: HostTable, term: JobCurve) -> Tuple[Optional[Refusal], UInt64]:
    # Why `term` does not fit `table`, or, when it fits, the fullest the table's sum gets with it added.
    var over = table.first_over(term)
    var fullest = UInt64(0)
    if not over:
        fullest = table.fullest(term)
    return Tuple[Optional[Refusal], UInt64](over^, fullest)


def _fit_on(engine: Engine, host: HostId, term: JobCurve) -> Tuple[Optional[Refusal], UInt64]:
    # `_fit` of the table a curve host is judged by in this walk (`Engine.cpu_table`), read where it is held: the held one, else the host's own.
    var held = engine.book.held.index_of(host)
    if held >= 0:
        return _fit(engine.book.held.value_ref(held), term)
    return _fit(engine.book.tables.value_ref(engine.book.tables.index_of(host)), term)


def by_curve(mut engine: Engine, walker: Walker, free: List[HostId]) -> Curved:
    """The hosts of `free` the curve rule leaves `walker`; under `Curves.On`: those that are no curve host of the walk, and the curve hosts it fits at every point of its curve above 0, its curve held to each host's cores. A curve host it does not fit is refused as `cpu-curve`, with the first point over the cores. A walker with a curve that fits none of the curve hosts is placed on none of them, however long it has waited. Of the curve hosts it fits, it is offered first the one whose sum is lowest at its fullest with it added (the first of them in the walk's order on a tie): the best fit. The other curve hosts it fits are held back with `Curved.rest` (`Engine::by_curve`)."""
    var on = engine.curves == Curves.On
    var curved = List[HostId]()
    var hosts = List[HostId]()
    for host in free:
        if on and engine.book.tables.contains(host):
            curved.append(host.copy())
        else:
            hosts.append(host.copy())
    if len(curved) == 0:
        return Curved(hosts^, List[HostId](), OrderedMap[WorkerId, UInt64]())
    var term = walker.cpu_term()
    # The curve hosts the job fits, each with the fullest the sum gets with the job added, and
    # the refusal of each it does not fit.
    var fit_hosts = List[HostId]()
    var fit_fullest = List[UInt64]()
    var refused_hosts = List[HostId]()
    var refused = List[Refusal]()
    for host in curved:
        var judged = _fit_on(engine, host, term)
        var over = judged[0].copy()
        if over:
            refused_hosts.append(host.copy())
            refused.append(over.take())
        else:
            fit_hosts.append(host.copy())
            fit_fullest.append(judged[1])
    var by_own_curve = Bool(walker.curve) and len(fit_hosts) > 0
    for i in range(len(refused)):
        book_refusal(engine, walker.job, worker_of(refused_hosts[i]), refused[i])
    # A job its curve fits a curve host is offered its best fit among those first: a plain host
    # books it its flat number, which looks emptier than the curve's burst to the pack limit, and
    # would take it from the hosts named to pack it by curve.
    var rest = List[HostId]()
    if by_own_curve:
        rest = hosts^
        hosts = List[HostId]()
    # The fitted hosts by their fullest, the first of equals first (a stable insertion sort).
    var order = List[Int]()
    for i in range(len(fit_hosts)):
        var at = len(order)
        while at > 0 and fit_fullest[order[at - 1]] > fit_fullest[i]:
            at -= 1
        order.insert(at, i)
    for k in range(len(order)):
        if k == 0:
            hosts.append(fit_hosts[order[k]].copy())
        else:
            rest.append(fit_hosts[order[k]].copy())
    var judged = OrderedMap[WorkerId, UInt64]()
    for i in range(len(fit_hosts)):
        judged.insert(worker_of(fit_hosts[i]), fit_fullest[i])
    return Curved(hosts^, rest^, judged^)


def cpu_start(engine: Engine, walker: Walker, host: HostId, from_ms: UInt64) -> CpuStart:
    """Where, at or after `from_ms` from now, `walker`'s CPU fits `host` (`HostTable.earliest`), held to the host's cores, when `host` books by curve in this walk under `Curves.On`; `CpuStart.NotCurved` on any other host, whose CPU the walk cannot tell ahead (`Engine::cpu_start`)."""
    if engine.curves != Curves.On:
        return CpuStart.NotCurved()
    var start = Optional[UInt64]()
    var held = engine.book.held.index_of(host)
    if held >= 0:
        start = engine.book.held.value_ref(held).earliest(walker.cpu_term(), from_ms)
    else:
        var at = engine.book.tables.index_of(host)
        if at < 0:
            return CpuStart.NotCurved()
        start = engine.book.tables.value_ref(at).earliest(walker.cpu_term(), from_ms)
    if start:
        return CpuStart.At(start.value())
    return CpuStart.Never()


def judge_cpu(mut engine: Engine, operation: OperationId, judged: OrderedMap[WorkerId, UInt64]):
    """Tells `judged`, the fullest sum of each curve host the job may be placed on, to the scheduler for `operation`: its pack limit reads that figure as the host's booked CPU (`Engine::judge_cpu`)."""
    if len(judged) > 0:
        set_cpu_judged(engine.sched, operation, judged.copy())


def start_on(engine: Engine, walker: Walker, host: HostId) -> Tuple[Bool, Optional[UInt64]]:
    """Whether `host` books by curve in this walk, and the first start, in milliseconds from now, from which `walker` fits it by both curves at once: the CPU curve in the host's CPU sum and, on a host whose memory the walk judges, the memory curve in its memory sum. The start is where the fit test would first accept the job were it offered the host then, which is neither resource's own earliest start alone. None when the job fits from no start by either, and on a host that books no CPU by curve (`Engine::start_on`)."""
    var from_ms = UInt64(0)
    while True:
        var cpu = cpu_start(engine, walker, host, from_ms)
        if cpu.is_never():
            return Tuple[Bool, Optional[UInt64]](True, Optional[UInt64]())
        if cpu.is_not_curved():
            return Tuple[Bool, Optional[UInt64]](False, Optional[UInt64]())
        var memory = memory_start(engine, host, walker, cpu.start_ms)
        if not memory:
            return Tuple[Bool, Optional[UInt64]](True, Optional[UInt64]())
        if memory.value() == cpu.start_ms:
            return Tuple[Bool, Optional[UInt64]](True, Optional[UInt64](cpu.start_ms))
        from_ms = memory.value()


def fill_of(engine: Engine, walker: Walker, host: HostId) -> Fill:
    """How full `host` would be with `walker` added: the larger of its CPU fill, on a host with a CPU table in this walk, and its memory fill, on a host whose memory the walk judges; empty on a host with neither (`Engine::fill_of`)."""
    var best = Fill(0, 1)
    var has_table = engine.has_cpu_table(host)
    if has_table:
        var held = engine.book.held.index_of(host)
        if held >= 0:
            best = fill_of_table(engine.book.held.value_ref(held), walker.cpu_term())
        else:
            best = fill_of_table(engine.book.tables.value_ref(engine.book.tables.index_of(host)), walker.cpu_term())
    if judges_memory(engine, host):
        var memory = memory_fill(engine, host, walker.memory)
        if not has_table or memory >= best:
            best = memory
    return best


def judge_in_shadow(mut engine: Engine, walker: Walker, round: ShadowRound):
    """Judges `round`, the flat placement of `walker`, by the curve packing rule under `Curves.Shadow`, and logs the line `a job's curve booking would place it differently` when the two differ; nothing under the other modes. Called before the placement, if any, is held, so the tables and the ledger are as the round found them (`Engine::judge_in_shadow`)."""
    if engine.curves != Curves.Shadow:
        return
    var term = walker.cpu_term()
    var over = Optional[Refusal]()
    if round.placed:
        var at = engine.book.tables.index_of(round.placed.value())
        if at >= 0:
            over = engine.book.tables.value_ref(at).first_over(term)
    var differs = False
    if round.placed:
        differs = Bool(over)
    else:
        differs = not set_contains(engine.book.shadowed, walker.job)
    if not differs:
        return
    var curve_host = _curve_host(engine, walker, round, term)
    if not round.placed:
        if not curve_host:
            return
        _ = set_insert(engine.book.shadowed, walker.job.copy())
    var fields = List[LogField]()
    fields.append(LogField(name="job", value=String(walker.job)))
    var class_ = String("")
    if walker.class_:
        class_ = walker.class_.value()
    fields.append(LogField(name="class", value=class_^))
    if round.placed:
        fields.append(LogField(name="flat_host", value=String(round.placed.value().as_str())))
    if curve_host:
        fields.append(LogField(name="curve_host", value=String(curve_host.value().as_str())))
    if over and over.value().terms:
        fields.append(LogField(name="offset_ms", value=String(over.value().terms.value().offset_ms)))
    engine.sizes.log.say(
        LogLevel.Info,
        "js_sched_placer::sizes::profile",
        "a job's curve booking would place it differently",
        fields,
    )


def _curve_host(engine: Engine, walker: Walker, round: ShadowRound, term: JobCurve) -> Optional[HostId]:
    # The host the curve rule would place `walker` on in `round`, its CPU curve being `term`: the
    # open host other than the flat host that is the least full at its fullest with the job added,
    # the host id breaking a tie. A curve host counts when the ledger has room on it but for its
    # CPU, the scheduler refused it for no kind but `cpu` and the curve fits its table; a host that
    # is no curve host counts when the flat placement placed the job, the round offered it and
    # the scheduler did not refuse it.
    var flat = walker.request.resources.cpu_millis
    var best = Optional[HostId]()
    var best_key = UInt64(0)
    for host in round.open:
        if round.placed and host == round.placed.value():
            continue
        var booked = UInt64(0)
        var limit = UInt64(0)
        var at = engine.book.tables.index_of(host)
        if at >= 0:
            var not_cpu = False
            for kind in round.kinds(host):
                if kind != RefusalKind.Cpu:
                    not_cpu = True
            ref table = engine.book.tables.value_ref(at)
            if not_cpu or not engine.room.fits_without_cpu(host, walker.booked) or not table.fits(term):
                continue
            booked = table.fullest(term)
            limit = table.limit()
        else:
            var worker = worker_of(host)
            var taken = Bool(round.placed) and set_contains(round.offered, worker) and len(round.kinds(host)) == 0
            if not taken:
                continue
            var view = load_view(engine.sched, worker)
            if not view:
                continue
            booked = sat_add(view.value().left_cpu_millis, flat)
            limit = limit_of(engine, worker)[1]
        var key = scale(booked, 1_000_000, limit if limit > 1 else UInt64(1))
        if not best or key < best_key or (key == best_key and host < best.value()):
            best = Optional[HostId](host.copy())
            best_key = key
    return best^


def watch_oldest(mut engine: Engine, job: Optional[JobId]):
    """Has the next walk test `job`, the oldest queued job of the pass (none: none is queued), against the curve hosts' tables, and forgets what an earlier walk found (`Engine::watch_oldest`)."""
    engine.book.oldest = OldestWatch(job.copy(), Optional[OldestRoom]())


def note_oldest(mut engine: Engine, queued: List[JobRecord], open: OrderedMap[HostId, OpenHost], now: FarmTime):
    """Tests the watched job, when it is one of `queued`, a job of shares, against the table of each curve host of the walk beginning at `now` over `open`, before the walk places anything. Nothing unless the mode is `Curves.On` (`Engine::note_oldest`)."""
    if not engine.book.oldest.job or engine.curves != Curves.On:
        return
    var watched = engine.book.oldest.job.value().copy()
    var found = -1
    for i in range(len(queued)):
        if queued[i].id == watched:
            found = i
            break
    if found < 0:
        return
    var sized = sized_job(engine, queued[found], day_of(now), open_bounds(open))
    var walked = walker_of(sized, now, engine.sizes.log)
    if not walked:
        return
    var term = shaped(engine, walked.value(), queued[found], now).cpu_term()
    engine.book.oldest.room = Optional[OldestRoom](room_for(engine, term))


def take_oldest_room(mut engine: Engine) -> Optional[OldestRoom]:
    """What the walk found of the watched job, once (`Engine::take_oldest_room`)."""
    if not engine.book.oldest.room:
        return Optional[OldestRoom]()
    return Optional[OldestRoom](engine.book.oldest.room.take())
