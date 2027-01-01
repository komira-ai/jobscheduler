# =============================================================================
# engine_memory_shadow.mojo: what the engine reads of memory: the shadow of the memory curves and the readings of the hosts' non-job memory.
#
# The port of crates/js-sched-placer/src/engine/memory_shadow.rs (the `impl Engine` parts that do not walk) and `forget_no_swap` of memory_no_swap.rs.
#
# The leaf reads of the memory shadow are filled; none abort.
#
# Differences from Rust:
#
#   - Free functions that take the engine first (`mut engine: Engine`).
# =============================================================================

from std.os import abort

from js_sizing import Key
from js_types import HostId, JobId
from js_types.sched import FarmTime
from js_types.sched.usage import NodeLoad

from .curves import HostMemoryShadow, MemoryShadowView, RecordResource
from .engine_predict import record_heard
from .sizes_class import Curves
from .engine import Engine
from .memory_shadow_book import PlacedMemory, Reading
from .sizes_mean import MeanKeys

def _saturating_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, at most the largest `UInt64`."""
    if b > UInt64.MAX - a:
        return UInt64.MAX
    return a + b


def shadows_memory(engine: Engine) -> Bool:
    """Whether the engine shadows memory: the curve mode is shadow or on (`Engine::shadows_memory`)."""
    return engine.curves != Curves.Off


def memory_key_of(engine: Engine, job: JobId) -> Optional[Key]:
    """The class key the memory shadow keeps for the queued or placed `job`, if it keeps one (`Engine::memory_key_of`)."""
    var queued = engine.memory.queued.get(job)
    if queued:
        return queued.value().key.copy()
    return Optional[Key]()


def mean_keys_of(engine: Engine, job: JobId) -> Optional[MeanKeys]:
    """The mean keys of `job`'s class for the memory it is charged by (`Engine::mean_keys_of`)."""
    var queued = engine.memory.queued.get(job)
    if queued:
        return queued.value().mean_keys.copy()
    return Optional[MeanKeys]()


def memory_reading(engine: Engine, host: HostId) -> Optional[Tuple[FarmTime, UInt64]]:
    """The last memory reading of `host`: when it was taken and the non-job bytes it gave (`Engine::memory_reading`)."""
    var found = engine.memory.readings.get(host)
    if found:
        return Optional[Tuple[FarmTime, UInt64]]((found.value().at, found.value().bytes))
    return Optional[Tuple[FarmTime, UInt64]]()


def memory_heard(mut engine: Engine, host: HostId, load: Optional[NodeLoad], now: FarmTime):
    """Keeps the memory reading a heartbeat of `host` brought, or forgets the host's when it brought none (`Engine::memory_heard`)."""
    if not load or not shadows_memory(engine):
        return
    var reading = load.value().copy()
    var used = reading.memory_working_set_bytes
    var held = UInt64(0)
    if reading.jobs_memory_bytes:
        held = reading.jobs_memory_bytes.value()
    else:
        held = _saturating_add(used, reading.host_swap_used_bytes)
    engine.memory.readings.insert(host.copy(), Reading(now, held))
    if reading.jobs_memory_bytes and reading.nonjob_memory_bytes:
        engine.memory.nonjob.insert(host.copy(), reading.nonjob_memory_bytes.value())
    else:
        _ = engine.memory.nonjob.remove(host)
    record_heard(engine, host, RecordResource.Memory, held, now)
    var at = engine.memory.view.hosts.index_of(host)
    if at < 0:
        engine.memory.view.hosts.insert(host.copy(), HostMemoryShadow())
        at = engine.memory.view.hosts.index_of(host)
    engine.memory.view.hosts.value_mut(at).measured_bytes = Optional[UInt64](used)


def placed_memory(mut engine: Engine, job: JobId) -> Optional[PlacedMemory]:
    """What the memory shadow decided for `job` when it was placed, taken once (`Engine::placed_memory`)."""
    return engine.memory.placed.remove(job)


def forget_memory_reading(mut engine: Engine, host: HostId):
    """Lets go of what the engine keeps of `host`'s memory readings (`Engine::forget_memory_reading`)."""
    _ = engine.memory.readings.remove(host)
    _ = engine.memory.nonjob.remove(host)


def nonjob_reading(engine: Engine, host: HostId) -> Optional[UInt64]:
    """The non-job memory `host` last reported, in bytes (`Engine::nonjob_reading`)."""
    return engine.memory.nonjob.get(host)


def memory_shadow_view_of(engine: Engine) -> Optional[MemoryShadowView]:
    """What `/metrics` reads of the memory shadow; nothing under `Curves.Off` (`Engine::memory_shadow_view_of`)."""
    if shadows_memory(engine):
        return Optional[MemoryShadowView](engine.memory.view.copy())
    return Optional[MemoryShadowView]()


def forget_no_swap(mut engine: Engine, host: HostId):
    """Lets go of the no-swap refusal state kept for `host` (`Engine::forget_no_swap`)."""
    _ = engine.remaining.standing.remove(host)
