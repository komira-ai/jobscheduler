# =============================================================================
# engine_record.mojo: the predictions the recorder keeps as a walk begins.
#
# The port of `record_walk`, `record_cpu`, `record_memory` and `waiting_of` of crates/js-sched-placer/src/recorder.rs
# (`impl Engine`).
#
# As a walk begins, each host with a sum and a reading keeps, for each of `record_offsets_ms()` (now, 60 s, 300 s and 900 s
# ahead), what the sum says the host holds then, by two definitions side by side: the survivors of each class
# (`RecordDefinition.Survivor`) and the sum built again with a run that has ended counting 0 (`RecordDefinition.Ended0`).
# The CPU of a host is its table's, kept for a host whose newest window is read; its memory is its charge's. A host the
# walks find a job on that its predictions did not know drops them first; what a host the engine no longer holds kept is
# dropped, and so is what a host kept that the walk does not offer. Nothing is kept under `Curves.Off`. Nothing here
# places, refuses or charges a job.
#
# Differences from Rust:
#
#   - Free functions that take the engine first (`mut engine: Engine`); this module is above engine_curve and
#     engine_memory, whose `table_of` and `charge_of` it reads, so it is not part of engine_predict.
#   - The hosts' jobs (`on`) and the hosts offered are sorted lists; the host's last memory reading is read from
#     `engine.memory.readings`, as `engine_memory_shadow.memory_reading` does, which reads the same.
#   - A figure at each offset is a `List[UInt64]` of four.
# =============================================================================

from js_sched.ordered import OrderedMap, set_contains, set_insert, set_of
from js_sched.scheduler.view import load_view
from js_types import HostId, JobId
from js_types.sched import FarmTime

from .curve_reading import reading_of
from .curves import HostErrors, RecordResource, record_offsets_ms
from .engine import Engine
from .engine_curve import table_of
from .engine_memory import charge_of
from .map import worker
from .record_book import Known, Waiting
from .sizes_class import Curves


def _is_subset(jobs: List[JobId], knew: List[JobId]) -> Bool:
    """Whether every job of `jobs` is in `knew` (both sorted sets)."""
    for job in jobs:
        if not set_contains(knew, job):
            return False
    return True


def _waiting_of(mut engine: Engine, host: HostId, on: OrderedMap[HostId, List[JobId]]) -> Known:
    """What `host` kept waiting, taken out of the book, and the jobs it knew; a host that kept none knows the jobs of `on` and waits for nothing."""
    var kept = engine.records.hosts.remove(host)
    if kept:
        return kept.take()
    var jobs = List[JobId]()
    var found = on.get(host)
    if found:
        jobs = found.take()
    return Known(jobs^, Waiting())


def record_walk(mut engine: Engine, offered: List[HostId], now: FarmTime):
    """Keeps the predictions of the walk beginning at `now`, after the hosts' sums are built: each host that has a sum and a reading keeps what it is predicted to hold at the offsets due; `offered` are the hosts the walk offers. Nothing under `Curves.Off` (`Engine::record_walk`)."""
    if engine.curves == Curves.Off:
        return
    var offered_set = set_of(offered)
    var on = OrderedMap[HostId, List[JobId]]()
    for i in range(len(engine.book.live)):
        var host = engine.book.live.value_ref(i).host.copy()
        var at = on.index_of(host)
        if at < 0:
            on.insert(host.copy(), List[JobId]())
            at = on.index_of(host)
        _ = set_insert(on.value_mut(at), engine.book.live.key_at(i))
    var kept_hosts = OrderedMap[HostId, Known]()
    for i in range(len(engine.records.hosts)):
        var host = engine.records.hosts.key_at(i)
        if engine.hosts.contains(host):
            kept_hosts.insert(host^, engine.records.hosts.value_at(i))
    engine.records.hosts = kept_hosts^
    var kept_view = OrderedMap[HostId, HostErrors]()
    for i in range(len(engine.records.view)):
        var host = engine.records.view.key_at(i)
        if engine.hosts.contains(host):
            kept_view.insert(host^, engine.records.view.value_at(i))
    engine.records.view = kept_view^
    for i in range(len(engine.records.hosts)):
        var host = engine.records.hosts.key_at(i)
        var jobs = List[JobId]()
        var found = on.get(host)
        if found:
            jobs = found.take()
        ref known = engine.records.hosts.value_mut(i)
        # A host the walk does not offer (cordoned, draining, held, or booked whole) is not predicted: what it kept
        # waiting would meet readings of what the walks no longer see.
        if not _is_subset(jobs, known.knew) or not set_contains(offered_set, host):
            known.waiting = Waiting()
        known.knew = jobs^
    record_cpu(engine, on, now)
    record_memory(engine, on, now)


def record_cpu(mut engine: Engine, on: OrderedMap[HostId, List[JobId]], now: FarmTime):
    """Keeps the CPU predictions of each curve host whose newest window is read, by its table (the survivors of each class) and by the table built again with ended runs counting 0 (`Engine::record_cpu`)."""
    var offsets = record_offsets_ms()
    var tables = List[Tuple[HostId, List[UInt64]]]()
    for i in range(len(engine.book.tables)):
        var survivor = List[UInt64]()
        for offset in offsets:
            survivor.append(engine.book.tables.value_ref(i).total_at(offset))
        tables.append((engine.book.tables.key_at(i), survivor^))
    for entry in tables:
        var host = entry[0].copy()
        var view = load_view(engine.sched, worker(host))
        if not view or not reading_of(view.value()):
            continue
        var known = _waiting_of(engine, host, on)
        known.waiting.expire(now.as_millis())
        var due = known.waiting.due(RecordResource.Cpu, now.as_millis())
        var any_due = False
        for flag in due:
            if flag:
                any_due = True
        if any_due:
            engine.book.curves.ended0(True)
            var table = table_of(engine, host, now)
            engine.book.curves.ended0(False)
            var ended0 = List[UInt64]()
            for offset in offsets:
                ended0.append(table.total_at(offset))
            known.waiting.keep(RecordResource.Cpu, now.as_millis(), due, ended0, entry[1])
        engine.records.hosts.insert(host^, known^)


def record_memory(mut engine: Engine, on: OrderedMap[HostId, List[JobId]], now: FarmTime):
    """Keeps the memory predictions of each host with a memory sum, by its sum (the survivors of each class) and by the sum built again with ended runs counting 0 (`Engine::record_memory`)."""
    var offsets = record_offsets_ms()
    var charges = List[Tuple[HostId, List[UInt64], UInt64]]()
    for i in range(len(engine.remaining.charges)):
        var survivor = List[UInt64]()
        for offset in offsets:
            survivor.append(engine.remaining.charges.value_ref(i).held_at(offset))
        charges.append((engine.remaining.charges.key_at(i), survivor^, engine.remaining.charges.value_ref(i).limit()))
    for entry in charges:
        var host = entry[0].copy()
        var known = _waiting_of(engine, host, on)
        known.waiting.expire(now.as_millis())
        var due = known.waiting.due(RecordResource.Memory, now.as_millis())
        var any_due = False
        for flag in due:
            if flag:
                any_due = True
        if any_due:
            var used = Optional[UInt64]()
            var reading = engine.memory.readings.get(host)
            if reading:
                used = Optional[UInt64](reading.value().bytes)
            engine.book.curves.ended0(True)
            var charge = charge_of(engine, host, entry[2], used, now)
            engine.book.curves.ended0(False)
            var ended0 = List[UInt64]()
            for offset in offsets:
                ended0.append(charge.held_at(offset))
            known.waiting.keep(RecordResource.Memory, now.as_millis(), due, ended0, entry[1])
        engine.records.hosts.insert(host^, known^)
