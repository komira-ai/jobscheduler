# =============================================================================
# engine_predict.mojo: what each placement of a walk predicts, the readings the recorder meets, and the refusals the engine books.
#
# The port of crates/js-sched-placer/src/engine/predict.rs, the part of recorder.rs (`impl Engine`) that records a reading
# and a placement (`record_placed`, `record_placed_by_walk`, `room_add`, `cpu_heard`, `record_heard`), refusals.rs (`impl Engine`) and last_walk.rs (`impl Engine`).
#
# Under `--placement-curves shadow` and `on`, when the walk places a job on a host, `predict` keeps what the placement
# predicts of the job's own CPU and memory (its class's curve, or its flat number and why), its kind's curve when its class
# and target class have no curve and its kind has one, and the host's CPU sum and memory sum as the walk held them before the
# job was added, in the slots a stored prediction keeps (65: the first 64 of 2 s and one of the rest). `decided` hands the
# placement to its commit with the prediction. Nothing is predicted under `off`. The prediction places, books and refuses
# nothing. A placement with a kind curve also logs one line, under the target `js_placer::sizes_profile`.
#
# Differences from Rust:
#
#   - Free functions that take the engine first (`mut engine: Engine`).
#   - `record_walk`, `record_cpu` and `record_memory` are in engine_record.mojo: they read the host tables
#     (`engine_curve.table_of`) and the memory charges (`engine_memory.charge_of`), whose modules book refusals through
#     this one.
#   - The lines are said to the log of the engine's history (`engine.sizes.log`); a `tracing` field written `%x` is the
#     text of `x`, a bool is `true` or `false`.
#   - The class key of a queued job is read from `engine.memory.queued`, as `engine_memory_shadow.memory_key_of` does,
#     which this module cannot import.
#   - `Engine::decided` answers a `Decided`; `Engine::note_backfilled` takes the host and the job it is held for as one
#     optional pair.
# =============================================================================

from js_jobs import Booked, Placement
from js_sched import Refusal, RefusalKind
from js_sched.ordered import OrderedMap, set_insert
from js_sched.scheduler.view import load_view, take_refusals
from js_sizing import Key
from js_types import (
    CpuPrediction,
    CurveMode,
    HostId,
    HostProjection,
    JobId,
    MemoryBasis,
    MemoryPrediction,
    Slots,
)
from js_types import Prediction as Predicted
from js_types.sched import FarmTime, WorkerId

from .curve_reading import reading_of
from .curves import HostErrors, RecordResource
from .engine import Engine
from .log import LogField, LogLevel
from .map import worker
from .record_book import Waiting
from .refusal_book import Refused
from .sizes_class import Curves
from .sizes_kind_on import kind_curves_of
from .sizes_profile_on import memory_basis
from .walk_notes import LastWalk
from .walker import Decided, Walker

# One mebibyte.
comptime MIB: UInt64 = 1 << 20

# The target of the line a placement with a kind curve says.
comptime _PROFILE_TARGET: String = "js_placer::sizes_profile"


def _div_ceil_mib(bytes: UInt64) -> UInt64:
    """`bytes` in MiB, rounded up."""
    var whole = bytes // MIB
    if bytes % MIB != 0:
        return whole + 1
    return whole


def _bool_text(value: Bool) -> String:
    """`true` or `false`."""
    if value:
        return String("true")
    return String("false")


def projection(charges: List[UInt64], residual: UInt64, limit: UInt64) -> Optional[HostProjection]:
    """A table of `charges` with its `residual` and `limit` as a projection; none unless it has the prediction's slots."""
    var slots = Slots.new(charges.copy())
    if not slots:
        return Optional[HostProjection]()
    return Optional[HostProjection](HostProjection(slots.take(), residual, limit))


def predict(mut engine: Engine, walker: Walker, host: HostId, now: FarmTime):
    """Keeps the prediction of `walker`'s placement on `host` at `now`, to be committed with it (`decided`); called before the job is added to the host's tables. Nothing under `Curves.Off` (`Engine::predict`)."""
    var mode = CurveMode.On
    if engine.curves == Curves.Off:
        return
    if engine.curves == Curves.Shadow:
        mode = CurveMode.Shadow
    var booked_by_curve = engine.books_by_curve(host) and Bool(walker.curve)
    if walker.kind_curve:
        var kind_name = walker.kind_curve.value().name
        var class_name = String()
        if walker.class_:
            class_name = walker.class_.value()
        var fields = List[LogField]()
        fields.append(LogField("job", String(walker.job)))
        fields.append(LogField("class", class_name))
        fields.append(LogField("kind", kind_name))
        fields.append(LogField("host", String(host)))
        fields.append(LogField("kind_mode", String(kind_curves_of(engine.sizes).as_str())))
        fields.append(LogField("booked_by_curve", _bool_text(booked_by_curve)))
        # The words predate curves booked from a class's first run, when the class had no passing curve; they stay the
        # same so a search of the logs finds both releases'.
        engine.sizes.log.say(
            LogLevel.Info,
            _PROFILE_TARGET,
            "placement curves: a job whose class has no passing curve has its kind's curve",
            fields,
        )
    var kind_slots = Optional[Slots]()
    if walker.kind_curve:
        kind_slots = Optional[Slots](walker.kind_curve.value().slots.copy())
    var cpu = CpuPrediction(walker.request.resources.cpu_millis, walker.cpu_basis.copy(), booked_by_curve, kind_slots^)
    var flat_bytes = walker.charge.memory_bytes
    var key = Optional[Key]()
    var queued = engine.memory.queued.get(walker.job)
    if queued:
        key = queued.value().key.copy()
    var basis = MemoryBasis.Named()
    if key:
        basis = memory_basis(engine.sizes, key.value(), flat_bytes, now)
    var memory = MemoryPrediction(_div_ceil_mib(flat_bytes), basis^)
    var host_cpu = Optional[HostProjection]()
    var table = engine.book.tables.get(host)
    if table:
        host_cpu = projection(table.value().projected(), table.value().leases(), table.value().limit())
    var host_memory = Optional[HostProjection]()
    var charge = engine.remaining.charges.get(host)
    if charge:
        var held = List[UInt64]()
        for bytes in charge.value().projected():
            held.append(_div_ceil_mib(bytes))
        host_memory = projection(held, _div_ceil_mib(charge.value().leases()), _div_ceil_mib(charge.value().limit()))
    var prediction = Predicted(now.as_millis(), mode, cpu^, memory^, host_cpu^, host_memory^)
    engine.book.predictions.insert(walker.job.copy(), prediction^)


def room_add(mut engine: Engine, host: HostId, booked: Booked):
    """Adds `booked`, an allocation the pass committed on `host` outside the walk (a whole-host job), to the ledger the walk that follows is held to; the predictions `host` keeps are dropped first (`Engine::room_add`)."""
    record_placed(engine, host)
    engine.room.add(host, booked)


def decided(mut engine: Engine, var walker: Walker, var host: HostId) -> Decided:
    """The placement of the walk's `walker` on `host` as the commit takes it: the job, its host, what it books and the prediction made of it, when one was (`Engine::decided`)."""
    var placement = Placement()
    var prediction = engine.book.predictions.remove(walker.job)
    if prediction:
        placement.prediction = Optional[Predicted](prediction.take())
    return Decided(walker.job.copy(), host^, walker.booked.copy(), placement^)


def record_placed(mut engine: Engine, host: HostId):
    """Drops every prediction `host` keeps: a job was committed on it outside the walk (a whole-host job), which the readings after it hold and those did not charge (`Engine::record_placed`)."""
    var at = engine.records.hosts.index_of(host)
    if at >= 0:
        engine.records.hosts.value_mut(at).waiting = Waiting()


def record_placed_by_walk(mut engine: Engine, walker: Walker, host: HostId, now: FarmTime):
    """Takes `walker`, placed on `host` by the walk at `now`, into what `host` keeps waiting: its memory predictions are raised by the job's memory curve from age 0 and its CPU predictions are dropped; the job joins the jobs the predictions know (`Engine::record_placed_by_walk`)."""
    var at = engine.records.hosts.index_of(host)
    if at >= 0:
        engine.records.hosts.value_mut(at).waiting.placed(now.as_millis(), walker.memory)
        _ = set_insert(engine.records.hosts.value_mut(at).knew, walker.job.copy())


def cpu_heard(mut engine: Engine, host: HostId, now: FarmTime):
    """Meets the CPU predictions of `host` with the reading just accepted (`Engine::cpu_heard`)."""
    if engine.curves == Curves.Off:
        return
    var view = load_view(engine.sched, worker(host))
    if view:
        var read = reading_of(view.value())
        if read:
            record_heard(engine, host, RecordResource.Cpu, read.value(), now)


def record_heard(mut engine: Engine, host: HostId, resource: RecordResource, reading: UInt64, now: FarmTime):
    """Meets the predictions of `host` for `resource` with `reading` (`Engine::record_heard`)."""
    var at = engine.records.hosts.index_of(host)
    if at < 0:
        return
    var seen = engine.records.view.index_of(host)
    if seen < 0:
        engine.records.view.insert(host.copy(), HostErrors())
        seen = engine.records.view.index_of(host)
    engine.records.hosts.value_mut(at).waiting.meet(
        resource, reading, now.as_millis(), engine.records.view.value_mut(seen)
    )


def book_refusals(mut engine: Engine, job: JobId) -> List[Tuple[WorkerId, RefusalKind]]:
    """Takes the refusals of the round just run for `job`, logs each, adds it to the book and answers the worker and kind of each (`Engine::book_refusals`)."""
    var taken = take_refusals(engine.sched)
    var kinds = engine.refused.book_refusals(engine.sizes.log, job, taken)
    var out = List[Tuple[WorkerId, RefusalKind]]()
    for kind in kinds:
        out.append((kind.worker.copy(), kind.kind))
    return out^


def book_refusal(mut engine: Engine, job: JobId, worker: WorkerId, refusal: Refusal):
    """Logs that `worker` refused `job` for `refusal` and adds it to the book (`Engine::book_refusal`)."""
    engine.refused.book_refusal(engine.sizes.log, job, worker.copy(), refusal)


def book_provider_down(mut engine: Engine, job: JobId, host: HostId, named: List[String]):
    """Logs that `host` was refused `job` because the providers `named`, which the job names, are down there, and adds it to the book (`Engine::book_provider_down`)."""
    engine.refused.book_provider_down(engine.sizes.log, job, host, named.copy())


def book_no_swap(mut engine: Engine, job: JobId, host: HostId, facts: String):
    """Logs that `host` was refused `job` because its agent last said no swap takes what its jobs hold beyond their memory charge, `facts` being the swap facts it stated, and adds it to the book (`Engine::book_no_swap`)."""
    engine.refused.book_no_swap(engine.sizes.log, job, host, facts.copy())


def forget_terms_said(mut engine: Engine, worker: WorkerId):
    """Forgets when `worker`'s `memory-curve` and `cpu-curve` figures were last said (`Engine::forget_terms_said`)."""
    engine.refused.forget_terms_said(worker)


def take_refused(mut engine: Engine) -> Refused:
    """The refusals the walks since the last call booked, emptying the book, with the hosts whose figures are due at info at the engine's time (`Engine::take_refused`)."""
    return engine.refused.take(engine.now)


def last_walk(engine: Engine) -> LastWalk:
    """What the last walk held and backfilled (`Engine::last_walk`)."""
    return engine.walk_notes.last_walk()


def note_backfilled(mut engine: Engine, job: JobId, held: Optional[Tuple[HostId, JobId]]):
    """Notes that the walk under way placed `job` on a host held for a job ahead of it: `held`, the host and that job, when it did (`Engine::note_backfilled`)."""
    if held:
        engine.walk_notes.note_backfilled(
            job, Optional[HostId](held.value()[0].copy()), Optional[JobId](held.value()[1].copy())
        )
