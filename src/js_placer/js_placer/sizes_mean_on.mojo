# =============================================================================
# sizes_mean_on.mojo: what a `JobSizes` reads of its history for one job: the
# history a job is sized from, the bounds the sizes are taken against, the mean
# memory a host's memory sum charges a job flat, and the size of a job that
# books nothing (`size_of`), with the cold figures and the learned CPU it is
# made of.
#
# The port of the `impl JobSizes` of crates/js-sched-placer/src/sizes_mean.rs
# (`mean_memory_under`, `measured_memory`, `class_mean_memory_of`,
# `class_max_memory_of`, `cold_memory_on`) and, from
# sizes.rs, `set_bounds`, `size_of`, `cold_memory`, `cpu_of` and
# `cold_cpu`.
#
# Differences from Rust:
#
#   - These are free functions taking the `JobSizes`: `sizes: JobSizes` for
#     `&self` and `mut sizes: JobSizes` for `&mut self`.
#   - `set_bounds`, `size_of`, `cold_memory`, `cpu_of` and `cold_cpu` are here,
#     not in sizes_on.mojo (which re-exports them): `teach_kills`, `observe`
#     and `floored` call them, and they are below those modules in the import
#     order.
#   - Rust's `sizing` (the interim history of the teaching held, else the
#     history) is not a function: Mojo cannot return one reference that is
#     either of two fields, so each reader here has a core taking the
#     `Summaries` and a wrapper choosing `sizes.held`'s interim history, else
#     `sizes.summaries`, and calling it.
#   - The triple `(cpu, memory, SizedFrom)` of `size_of` is `SizedTriple`.
# =============================================================================

from js_jobs import JobRecord, SizedFrom
from js_sizing import Bounds, Day, Key, Summaries

from .sizes import JobSizes
from .sizes_base import PendingRun, client_key_of, fallback_key_of, held_cpu, key_of
from .sizes_mean import MeanKeys


@fieldwise_init
struct SizedTriple(Copyable, Movable):
    """What the history of a job's class books it, and which history that
    was."""

    var cpu: UInt64
    """The CPU, in millicores."""
    var memory: UInt64
    """The memory, in bytes."""
    var from_: SizedFrom
    """Which history sized it."""


def set_bounds(mut sizes: JobSizes, bounds: Optional[Bounds]):
    """The bounds the next sizes and runs are taken against, when `bounds` knows
    a host (else the last ones stay), with the cold memory as their default
    booking; the runs observed before any bounds were known are taught now, to
    the history and, while a teaching is held, to the interim history."""
    if not bounds:
        return
    var applied = sizes.cold.applied(bounds.value())
    sizes.bounds = Optional[Bounds](applied)
    var pending = List[PendingRun]()
    swap(pending, sizes.pending)
    for i in range(len(pending)):
        _ = sizes.summaries.observe(pending[i].key, pending[i].run, pending[i].day, applied)
        sizes.stored.summary_changed(pending[i].key)
    if sizes.held:
        var held_pending = List[PendingRun]()
        swap(held_pending, sizes.held.value().pending)
        for i in range(len(held_pending)):
            _ = sizes.held.value().interim.observe(
                held_pending[i].key, held_pending[i].run, held_pending[i].day, applied
            )
            sizes.stored.summary_changed(held_pending[i].key)


def cold_memory_on(sizes: JobSizes, os: String, bounds: Bounds) -> UInt64:
    """The cold memory a job of `os` books under `bounds`: the one the server
    set for that operating system, held at the host's memory, else the default
    booking."""
    var named = sizes.cold_on.of(os)
    if not named:
        return bounds.default_memory
    if named.value() < bounds.host_memory:
        return named.value()
    return bounds.host_memory


def cold_memory(sizes: JobSizes, job: JobRecord, bounds: Bounds) -> UInt64:
    """The cold memory `job` books under `bounds`, by the `os` it names
    (`cold_memory_on`)."""
    var os = String("")
    if job.spec.constraints.os:
        os = job.spec.constraints.os.value()
    return cold_memory_on(sizes, os, bounds)


def cold_cpu(sizes: JobSizes, job: JobRecord, bounds: Bounds) -> UInt64:
    """The cold CPU `job` books under `bounds`: the one set for its `os`, else
    the server's, held at a quarter of the most cores a host has and at least a
    quarter core."""
    var os = String("")
    if job.spec.constraints.os:
        os = job.spec.constraints.os.value()
    var cpu = sizes.cold.cpu_millis
    var named = sizes.cold_cpu_on.of(os)
    if named:
        cpu = named.value()
    return held_cpu(cpu, bounds)


def _learned_cpu(ref summaries: Summaries, job: JobRecord, day: Day, bounds: Bounds) -> Optional[UInt64]:
    """The learned CPU of `job` in `summaries`, held at a quarter of the most
    cores a host has, none when no class has a CPU sample."""
    var learned = summaries.cpu(key_of(job), day, bounds)
    if not learned:
        var fallback = fallback_key_of(job)
        if fallback:
            learned = summaries.cpu(fallback.value(), day, bounds)
    if not learned:
        learned = summaries.cpu(client_key_of(job), day, bounds)
    if learned:
        return Optional[UInt64](held_cpu(UInt64(learned.value()), bounds))
    return Optional[UInt64]()


def cpu_of(sizes: JobSizes, job: JobRecord, day: Day, bounds: Bounds) -> UInt64:
    """The CPU `job` books on `day` under `bounds`: the learned CPU of its own
    class, else of its fallback class, else of its client's whole history (the
    first that has a CPU sample), at most a quarter of the most cores a host has
    and at least a quarter core; the cold CPU, held at the same share, when none
    has a sample. The history is the interim one while a teaching is held."""
    var learned = Optional[UInt64]()
    if sizes.held:
        learned = _learned_cpu(sizes.held.value().interim, job, day, bounds)
    else:
        learned = _learned_cpu(sizes.summaries, job, day, bounds)
    if learned:
        return learned.value()
    return cold_cpu(sizes, job, bounds)


def _typical(ref summaries: Summaries, key: Key, day: Day, bounds: Bounds) -> Optional[UInt64]:
    """What a stand-in books: the median run of `key`, none when it reaches the
    most bookable memory a host has."""
    var typical = summaries.median_memory(key, day, bounds)
    if typical and typical.value() >= bounds.host_memory:
        return Optional[UInt64]()
    return typical^


def size_of(sizes: JobSizes, job: JobRecord, day: Day, bounds: Bounds) -> SizedTriple:
    """The CPU and memory the history of `job`'s class books on `day`, under
    `bounds`, and which history that was (`_size_in`, over the interim history
    while a teaching is held)."""
    var cpu = cpu_of(sizes, job, day, bounds)
    if sizes.held:
        return _size_in(sizes, sizes.held.value().interim, job, day, bounds, cpu)
    return _size_in(sizes, sizes.summaries, job, day, bounds, cpu)


def _size_in(
    sizes: JobSizes,
    ref summaries: Summaries,
    job: JobRecord,
    day: Day,
    bounds: Bounds,
    cpu: UInt64,
) -> SizedTriple:
    """The CPU and memory the history of `job`'s class books on `day`, under
    `bounds`, and which history that was.

    The memory: a class with a fresh memory sample of its own books what its
    own runs ask for (`Summaries.peak_memory`) and its kill floor; a booking of
    its own runs that reaches the most bookable memory a host has books all of
    it. Any other class books what its fallback's typical run asks for
    (`Summaries.median_memory`, of the fallback class, else of the client's
    whole history), and its own kill floor; the cold memory when neither has a
    run."""
    var key = key_of(job)
    var floor = summaries.key_floor(key, bounds)
    var own = summaries.peak_memory(key, day, bounds)
    if own:
        if own.value() >= bounds.host_memory:
            return SizedTriple(cpu, bounds.host_memory, SizedFrom.OverCap)
        var memory = own.value()
        if floor > memory:
            memory = floor
        return SizedTriple(cpu, memory, SizedFrom.Class)
    # A stand-in books its typical run, not its heaviest: one large target of a
    # kind must not size every new target of it.
    var stand_in = Optional[UInt64]()
    var fallback = fallback_key_of(job)
    if fallback:
        stand_in = _typical(summaries, fallback.value(), day, bounds)
    if not stand_in:
        stand_in = _typical(summaries, client_key_of(job), day, bounds)
    if stand_in:
        var memory = stand_in.value()
        if floor > memory:
            memory = floor
        return SizedTriple(cpu, memory, SizedFrom.Fallback)
    var cold = cold_memory(sizes, job, bounds)
    if floor > cold:
        cold = floor
    return SizedTriple(cpu, cold, SizedFrom.Cold)


def mean_memory_under(sizes: JobSizes, keys: MeanKeys, day: Day, bounds: Bounds) -> UInt64:
    """The mean memory a host's memory sum charges `keys`' job flat on `day`
    under `bounds` (`_mean_in`, over the interim history while a teaching is
    held)."""
    if sizes.held:
        return _mean_in(sizes, sizes.held.value().interim, keys, day, bounds)
    return _mean_in(sizes, sizes.summaries, keys, day, bounds)


def _chain(keys: MeanKeys) -> List[Key]:
    """The classes a job's flat memory is read from, in order: its own, its
    target class, its target kind class, its fallback and its client's."""
    var chain = List[Key]()
    chain.append(keys.own.copy())
    if keys.target:
        chain.append(keys.target.value().copy())
    if keys.target_kind:
        chain.append(keys.target_kind.value().copy())
    if keys.fallback:
        chain.append(keys.fallback.value().copy())
    chain.append(keys.client.copy())
    return chain^


def _mean_in(
    sizes: JobSizes, ref summaries: Summaries, keys: MeanKeys, day: Day, bounds: Bounds
) -> UInt64:
    """The mean memory a host's memory sum charges `keys`' job flat on `day`
    under `bounds`: the figure of the first class of its chain (its own class,
    its target class, its target kind class, its fallback and its client's) that
    measured one (`_measured_in`), else the cold memory of its operating
    system."""
    var chain = _chain(keys)
    for i in range(len(chain)):
        var found = _measured_in(summaries, keys, chain[i], day, bounds)
        if found:
            return found.value()
    return cold_memory_on(sizes, keys.os, bounds)


def _measured_in(
    ref summaries: Summaries, keys: MeanKeys, key: Key, day: Day, bounds: Bounds
) -> Optional[UInt64]:
    """The flat figure the class `key`, one of the classes `keys` name, gives on
    `day` under `bounds`: the plain mean of its last 32 memory samples, held at
    the most memory a host has for the job's own class and only below that
    memory for any other. None when its fresh summary holds no such figure."""
    var mean = summaries.mean_memory(key, day)
    if not mean:
        return Optional[UInt64]()
    if key == keys.own:
        if mean.value() > bounds.host_memory:
            return Optional[UInt64](bounds.host_memory)
        return mean^
    if mean.value() >= bounds.host_memory:
        return Optional[UInt64]()
    return mean^


def measured_memory(
    sizes: JobSizes, keys: MeanKeys, key: Key, day: Day, bounds: Bounds
) -> Optional[UInt64]:
    """The flat figure the class `key`, one of the classes `keys` name, gives on
    `day` under `bounds` (`_measured_in`), from the history a job is sized from:
    None when no run of the class measured a memory the job may be charged."""
    if sizes.held:
        return _measured_in(sizes.held.value().interim, keys, key, day, bounds)
    return _measured_in(sizes.summaries, keys, key, day, bounds)


def class_mean_memory_of(sizes: JobSizes, key: Key, day: Day) -> Optional[UInt64]:
    """The mean memory of the class `key` on `day`, from the history a job is
    sized from."""
    if sizes.held:
        return sizes.held.value().interim.mean_memory(key, day)
    return sizes.summaries.mean_memory(key, day)


def class_max_memory_of(sizes: JobSizes, key: Key, day: Day) -> Optional[UInt64]:
    """The largest of the last 32 memory samples of the class `key` on `day`, in
    bytes (`Summaries.max_memory`), from the level the mean reads and the history
    a job is sized from: the figure a job whose memory chain ends at the class is
    charged."""
    if sizes.held:
        return sizes.held.value().interim.max_memory(key, day)
    return sizes.summaries.max_memory(key, day)
