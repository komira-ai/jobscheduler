# =============================================================================
# testing_engine.mojo: what the engine and whole-host job tests share: hosts
# and an engine over them, the settings of the passes, and the job tables with
# the jobs that occupy hosts. Every clock is the test's: milliseconds passed by
# hand.
#
# The port of crates/js-sched-placer/src/whole_jobs_rig.rs (everything but
# `Tables`, whose methods are in `testing`; the rest of `Tables` is here as
# free functions over it).
#
# Differences from Rust:
#
#   - `Tables.submit_with(id, needs, wall)`, `whole`, `share` and `occupy` are
#     the free functions `submit_needs`, `whole`, `share` and `occupy` taking the
#     tables first: `testing.Tables` takes a whole spec in `submit_with`.
#   - A set of hosts is a sorted `List[HostId]` (`hosts`).
#   - `run`, `run_with`, `run_tainted` and `pass_of` take the queued jobs and the
#     marks as lists.
#   - Helpers that cannot fail in Rust raise here, as `HostId.parse` does.
# =============================================================================

from js_caps import FLAG_SET, MEMORY_CAP_BYTES, SWAP_BYTES, ZSWAP
from js_jobs import AllocationRecord, Booked, JobId, JobRecord, MarkRecord, Needs
from js_sched.ordered import set_of
from js_state import StoreTime
from js_types import Candidate, HostId, Held, LeaseId, Resources, Shape, TextMap
from js_types.sched.usage import NodeLoad
from js_whole import WholeNodeConfig

from .engine import Engine, Settings
from .engine_hosts import heard, host_up
from .engine_jobs import take_job
from .engine_whole_jobs import whole_jobs
from .testing import Tables, at, host, spec_of, store
from .whole_jobs import WholeJobStep, WholeJobs

comptime RIG_SWAP_BYTES: UInt64 = UInt64(64) << 30
"""The swap an engine test host reports when it is capped: 64 GiB."""


def unswapped_shape(cpu_millis: UInt64, memory_bytes: UInt64) raises -> Shape:
    """A host of `cpu_millis` and `memory_bytes` that reports its memory cap and
    no swap: a host the memory rule refuses every job."""
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    _ = caps.insert(String(MEMORY_CAP_BYTES), String(memory_bytes))
    return Shape.new(Resources.new(cpu_millis, memory_bytes, 0, Optional[String]()), caps^)


def capped_shape(cpu_millis: UInt64, memory_bytes: UInt64) raises -> Shape:
    """A host of `cpu_millis` and `memory_bytes` that reports its memory cap,
    `RIG_SWAP_BYTES` of swap and zswap."""
    var shape = unswapped_shape(cpu_millis, memory_bytes)
    var caps = shape.capabilities()
    _ = caps.insert(String(SWAP_BYTES), String(RIG_SWAP_BYTES))
    _ = caps.insert(String(ZSWAP), String(FLAG_SET))
    return Shape.new(shape.resources(), caps^)


def hosts(names: List[String]) raises -> List[HostId]:
    """The hosts named `names`, as a sorted set."""
    var out = List[HostId]()
    for name in names:
        out.append(host(name))
    return set_of(out)


def candidate(name: String, seqs: List[UInt64]) raises -> Candidate:
    """The host `name`, 8 cores and 16 GiB with an `arch`, holding a lease of 1
    core and 1 MiB of term 1 for each of `seqs`."""
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    var shape = Shape.new(Resources.new(8000, UInt64(16) << 30, 0, Optional[String]()), caps^)
    var leases = List[Held]()
    for seq in seqs:
        leases.append(
            Held(
                lease=LeaseId.new(1, seq),
                resources=Resources.new(1000, UInt64(1) << 20, 0, Optional[String]()),
                whole=False,
            )
        )
    return Candidate(host=host(name), shape=shape^, leases=leases^)


def every(spec: List[Tuple[String, List[UInt64]]]) raises -> List[Candidate]:
    """A `candidate` for each `(name, seqs)` of `spec`."""
    var out = List[Candidate]()
    for entry in spec:
        out.append(candidate(entry[0], entry[1]))
    return out^


def held_job(held: Held) raises -> JobId:
    """The job a held lease stands for: `held-<sequence>`."""
    return JobId.parse("held-" + String(held.lease.sequence()))


def booked_by(held: Held) -> Booked:
    """What a held lease books, as a share of its host."""
    var r = held.resources.copy()
    return Booked.shape(r.cpu_millis(), r.memory_bytes(), r.disk_bytes(), r.gpus(), r.open_files())


def engine_with(var settings: Settings, hosts: List[Candidate]) raises -> Engine:
    """An engine of `settings` with each of `hosts` up at 0, and each lease the
    hosts hold taken up as a job booking what the lease holds."""
    var engine = Engine.build(settings^, at(0))
    for candidate in hosts:
        host_up(engine, candidate.host, candidate.shape, at(0))
    for candidate in hosts:
        for held in candidate.leases:
            take_job(engine, held_job(held), candidate.host, booked_by(held), List[UInt16](), False)
    return engine^


def engine_over(hosts: List[Candidate]) raises -> Engine:
    """An engine of the default settings over `hosts`."""
    return engine_with(Settings(), hosts)


def engine(spec: List[Tuple[String, List[UInt64]]]) raises -> Engine:
    """An engine over `every(spec)`."""
    return engine_over(every(spec))


def settings() -> WholeNodeConfig:
    """The whole-node settings of the passes: drain after 10 s, with a drain
    deadline of 60 s, of a dedicated pool of 4 machines."""
    var config = WholeNodeConfig.dedicated(Optional[UInt64](4))
    config.drain_after_ms = 10_000
    config.drain_deadline_ms = Optional[UInt64](60_000)
    return config^


def mark(job: JobRecord, host_name: String, made_ms: UInt64, deadline_ms: UInt64, tail_ms: Optional[UInt64]) raises -> MarkRecord:
    """The mark of `job` on `host_name`, made at `made_ms`, due at `deadline_ms`,
    with its tail end."""
    var out = MarkRecord.new(job.id.copy(), host(host_name), store(made_ms), store(deadline_ms))
    if tail_ms:
        out.tail_end = Optional[StoreTime](store(tail_ms.value()))
    return out^


def waiting(var mark: MarkRecord, by_ms: UInt64) -> MarkRecord:
    """`mark`, waiting for its host's hello until `by_ms`."""
    mark.hello_by = Optional[StoreTime](store(by_ms))
    return mark^


def submit_needs(tables: Tables, id: String, var needs: Needs, wall_limit_secs: UInt64) raises -> JobRecord:
    """Records the queued job `id` asking for `needs`, of `wall_limit_secs`."""
    return tables.submit_with(id, spec_of(needs^, wall_limit_secs))


def whole(tables: Tables, id: String) raises -> JobRecord:
    """Records the queued job `id` asking for a whole host."""
    return submit_needs(tables, id, Needs.whole_host(), 600)


def share(tables: Tables, id: String) raises -> JobRecord:
    """Records the queued job `id` asking for 1 core and 1 GiB."""
    var resources = Resources.new(1000, UInt64(1) << 30, 0, Optional[String]())
    return submit_needs(tables, id, Needs.shape(resources^), 600)


def occupy(tables: Tables, hosts: List[Candidate]) raises -> List[AllocationRecord]:
    """Records, for each lease the `hosts` hold, the job `held_job` names placed
    on its host booking what the lease holds: the allocation rows."""
    var rows = List[AllocationRecord]()
    for candidate in hosts:
        for held in candidate.leases:
            var job = held_job(held)
            rows.append(tables.hold(String(job.as_str()), candidate.host, booked_by(held)))
    return rows^


def beat(mut engine: Engine, names: List[String], now_ms: UInt64) raises:
    """Tells the engine a heartbeat of each of `names` with no reading, at
    `now_ms`."""
    for name in names:
        heard(engine, host(name), Optional[NodeLoad](), at(now_ms))


def run(
    mut engine: Engine, queued: List[JobRecord], marks: List[MarkRecord], now_ms: UInt64
) raises -> List[WholeJobStep]:
    """`run_with` over hosts `a` and `b`, which both said hello and are both open."""
    var both = List[String]()
    both.append("a")
    both.append("b")
    return run_with(engine, queued, marks, hosts(both), hosts(both), now_ms)


def run_with(
    mut engine: Engine,
    queued: List[JobRecord],
    marks: List[MarkRecord],
    hello: List[HostId],
    open: List[HostId],
    now_ms: UInt64,
) raises -> List[WholeJobStep]:
    """A beat of `a` and `b`, then a pass of the whole-host jobs at `now_ms`."""
    var both = List[String]()
    both.append("a")
    both.append("b")
    beat(engine, both^, now_ms)
    return pass_of(engine, queued, marks, hello, open, List[HostId](), now_ms)


def run_tainted(
    mut engine: Engine,
    queued: List[JobRecord],
    marks: List[MarkRecord],
    hello: List[HostId],
    open: List[HostId],
    tainted: List[HostId],
    now_ms: UInt64,
) raises -> List[WholeJobStep]:
    """A beat of every host that said hello, then a pass at `now_ms` with the
    hosts `tainted` closed."""
    var heard_names = List[String]()
    for h in hello:
        heard_names.append(String(h.as_str()))
    beat(engine, heard_names^, now_ms)
    return pass_of(engine, queued, marks, hello, open, tainted, now_ms)


def pass_of(
    mut engine: Engine,
    queued: List[JobRecord],
    marks: List[MarkRecord],
    hello: List[HostId],
    open: List[HostId],
    tainted: List[HostId],
    now_ms: UInt64,
) raises -> List[WholeJobStep]:
    """One pass of the whole-host jobs at `now_ms` with the settings of the
    rig."""
    var input = WholeJobs(
        queued.copy(),
        marks.copy(),
        hello.copy(),
        open.copy(),
        tainted.copy(),
        Optional[WholeNodeConfig](settings()),
        Optional[StoreTime](store(now_ms)),
    )
    return whole_jobs(engine, input, at(now_ms))
