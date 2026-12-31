# =============================================================================
# engine_curve_walk.mojo: the start and the end of a walk's curve rule.
#
# The port of crates/js-sched-placer/src/engine/curve_room.rs (`begin_curve_walk`, `end_curve_walk`, `placed_by_curve`).
#
# Differences from Rust:
#
#   - Free functions that take the engine first (`mut engine: Engine`).
# =============================================================================

from js_jobs import JobRecord
from js_sched.ordered import OrderedMap, set_contains, set_insert, set_of, set_remove
from js_types import HostId, JobId, Prediction
from js_types.sched import FarmTime

from .curve_table import HostTable
from .curves import SumView, TermTotals
from .engine import Engine
from .engine_curve import table_of
from .engine_memory import begin_memory_walk, end_memory_walk
from .engine_predict import predict, record_placed_by_walk
from .engine_record import record_walk
from .memory_charge import HostCharge
from .sizes_budget_on import name_all_in_use
from .sizes_profile_ahead import CurveCache
from .walker import Walker


def begin_curve_walk(mut engine: Engine, hosts: List[HostId], queued: List[JobRecord], now: FarmTime):
    """Builds the tables of `hosts` and reads the curves of `queued` for a walk (`Engine::begin_curve_walk`)."""
    var offered = set_of(hosts)
    # The classes of the jobs walked are in use: the profiles let none of them go.
    name_all_in_use(engine.sizes, queued)
    engine.book.curves = CurveCache()
    engine.book.held = OrderedMap[HostId, HostTable]()
    engine.remaining.held = OrderedMap[HostId, HostCharge]()
    begin_memory_walk(engine, hosts, queued, now)
    var ids = List[JobId]()
    for job in queued:
        _ = set_insert(ids, job.id.copy())
    var kept = List[JobId]()
    for job in engine.book.shadowed:
        if set_contains(ids, job):
            kept.append(job.copy())
    engine.book.shadowed = kept^
    engine.book.predictions = OrderedMap[JobId, Prediction]()
    var curved = List[HostId]()
    for host in hosts:
        if engine.judges_by_curve(host):
            curved.append(host.copy())
    var tables = OrderedMap[HostId, HostTable]()
    for host in curved:
        var table = table_of(engine, host, now)
        tables.insert(host.copy(), table^)
    engine.book.tables = tables^
    record_walk(engine, offered, now)
    engine.book.walked_hosts = offered^
    engine.book.walked_at = now


def end_curve_walk(mut engine: Engine):
    """Drops the walk's tables (`Engine::end_curve_walk`)."""
    var offered = engine.book.walked_hosts.copy()
    var now = engine.book.walked_at
    end_memory_walk(engine, offered, now)
    var sums = OrderedMap[HostId, SumView]()
    var terms = OrderedMap[HostId, TermTotals]()
    for i in range(len(engine.book.tables)):
        ref table = engine.book.tables.value_ref(i)
        sums.insert(engine.book.tables.key_at(i), table.view())
        terms.insert(engine.book.tables.key_at(i), table.terms.copy())
    var unoffered = List[HostId]()
    for i in range(len(engine.hosts)):
        var host = engine.hosts.key_at(i)
        if not set_contains(offered, host) and engine.books_by_curve(host):
            unoffered.append(host^)
    for host in unoffered:
        var table = table_of(engine, host, now)
        sums.insert(host.copy(), table.view())
        terms.insert(host.copy(), table.terms.copy())
    engine.book.sums = sums^
    engine.book.terms = terms^


def placed_by_curve(mut engine: Engine, walker: Walker, host: HostId, now: FarmTime):
    """Adds the job `walker` stands for to `host`'s table and records its prediction (`Engine::placed_by_curve`)."""
    predict(engine, walker, host, now)
    record_placed_by_walk(engine, walker, host, now)
    _ = set_remove(engine.book.shadowed, walker.job)
    var term = walker.cpu_term()
    var at = engine.book.tables.index_of(host)
    if at >= 0:
        engine.book.tables.value_mut(at).add(term)
    var held = engine.book.held.index_of(host)
    if held >= 0:
        engine.book.held.value_mut(held).add(term)
