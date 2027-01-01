# =============================================================================
# testing_whole_jobs.mojo: what the whole-host job tests of the engine share
# beside `testing_engine`: the hosts of a test as a short list, a pass with the
# pool's settings given, and the reading of the steps a pass answers.
#
# The port of the helpers of crates/js-sched-placer/src/whole_jobs_tests.rs and
# whole_jobs_taint_tests.rs (`pass`, `written`, `unmark`, `commit`, `only_mark`,
# `granted_on`, `platform_host`, `whole_on`).
#
# Differences from Rust:
#
#   - A host of the fleet is `busy(name, seq)`: `seq` 0 is a quiet host.
#   - A set of hosts or of steps is a list: `strs` makes the list of names.
#   - `same_steps` compares two lists of steps, which Rust does by `assert_eq!`.
# =============================================================================

from js_jobs import JobRecord, MarkRecord
from js_placer.engine import Engine
from js_placer.engine_whole import pending_on
from js_placer.engine_whole_jobs import whole_jobs
from js_placer.map import worker
from js_placer.testing import Tables, at, host, store
from js_placer.testing_engine import beat, hosts, run_tainted, whole
from js_placer.whole_jobs import WholeJobStep, WholeJobs
from js_state import StoreTime
from js_types import Candidate, HostId, Held, Resources, Shape, TextMap
from js_whole import WholeNodeConfig


def strs(*names: String) -> List[String]:
    """The names given, as a list."""
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def busy(name: String, seq: UInt64 = 0) -> Tuple[String, List[UInt64]]:
    """The host `name`, busy with the allocation of the job `held-<seq>`; quiet
    when `seq` is 0."""
    var seqs = List[UInt64]()
    if seq != 0:
        seqs.append(seq)
    return (name, seqs^)


def one(job: JobRecord) -> List[JobRecord]:
    """The list of the one job `job`."""
    var out = List[JobRecord]()
    out.append(job.copy())
    return out^


def two(first: JobRecord, second: JobRecord) -> List[JobRecord]:
    """The list of the jobs `first` and `second`."""
    var out = List[JobRecord]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


def fleet_of(first: Candidate, second: Candidate) -> List[Candidate]:
    """The list of the hosts `first` and `second`."""
    var out = List[Candidate]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


def marks_of(mark: MarkRecord) -> List[MarkRecord]:
    """The list of the one mark `mark`."""
    var out = List[MarkRecord]()
    out.append(mark.copy())
    return out^


def no_marks() -> List[MarkRecord]:
    """No stored mark."""
    return List[MarkRecord]()


def pass_with(
    mut engine: Engine,
    queued: List[JobRecord],
    marks: List[MarkRecord],
    settings: Optional[WholeNodeConfig],
    now_ms: UInt64,
) raises -> List[WholeJobStep]:
    """A pass at `now_ms` with the pool's `settings` (none: the pool has none):
    `a` and `b` are heard from, said hello and may take a job."""
    beat(engine, strs("a", "b"), now_ms)
    var both = hosts(strs("a", "b"))
    var input = WholeJobs(
        queued.copy(),
        marks.copy(),
        both.copy(),
        both.copy(),
        List[HostId](),
        settings.copy(),
        Optional[StoreTime](store(now_ms)),
    )
    return whole_jobs(engine, input, at(now_ms))


def written(step: WholeJobStep) raises -> MarkRecord:
    """The mark `step` writes; raises when it is not a mark."""
    if not step.is_mark():
        raise Error("not a mark")
    return step.mark.value().copy()


def unmark_of(job: JobRecord) -> WholeJobStep:
    """The deletion of the mark of `job`."""
    return WholeJobStep.Unmark(job.id.copy())


def commit_of(job: JobRecord, name: String) raises -> WholeJobStep:
    """The commit of `job` on the host `name`."""
    return WholeJobStep.Commit(job.id.copy(), host(name))


def same_steps(a: List[WholeJobStep], b: List[WholeJobStep]) -> Bool:
    """Whether two lists of steps hold equal steps in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def granted_on(engine: Engine, name: String) raises -> Int:
    """The pending grants of the whole-host jobs on the host `name`."""
    return len(pending_on(engine, worker(host(name))))


def only_mark(steps: List[WholeJobStep]) raises -> MarkRecord:
    """The one mark the steps write: the pass wrote nothing else."""
    if len(steps) != 1 or not steps[0].is_mark():
        raise Error("not one mark")
    return steps[0].mark.value().copy()


def pass_tainted(
    mut engine: Engine,
    job: JobRecord,
    marks: List[MarkRecord],
    hello: List[String],
    open: List[String],
    tainted: List[String],
    now_ms: UInt64,
) raises -> List[WholeJobStep]:
    """A pass at `now_ms` over the one queued job `job` and the stored `marks`:
    every host of `hello` said hello and is heard from, those of `open` may take
    a job, and those of `tainted` are closed by a taint."""
    return run_tainted(
        engine, one(job), marks, hosts(hello), hosts(open), hosts(tainted), now_ms
    )


def platform_host(name: String, os: String, arch: String) raises -> Candidate:
    """A quiet host `name` of 8 cores and 16 GiB that reports `os` and `arch`."""
    var caps = TextMap()
    _ = caps.insert("os", os)
    _ = caps.insert("arch", arch)
    var resources = Resources.new(8000, UInt64(16) << 30, 0, Optional[String]())
    return Candidate(host=host(name), shape=Shape.new(resources^, caps^), leases=List[Held]())


def whole_on(tables: Tables, id: String, os: String, arch: String) raises -> JobRecord:
    """The whole-host job `id`, queued, that names `os` and `arch`."""
    var job = whole(tables, id)
    job.spec.constraints.os = Optional[String](os)
    job.spec.constraints.arch = Optional[String](arch)
    return job^
