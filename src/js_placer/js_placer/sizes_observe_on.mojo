# =============================================================================
# sizes_observe_on.mojo: teaching a `JobSizes` the runs of the jobs whose
# allocations are freed: which jobs the pass freed, what a run is taught to, and
# the runs held while a teaching of the ended jobs is begun.
#
# The port of the `impl JobSizes` of crates/js-sched-placer/src/sizes.rs
# (`freed`, `placed`, `observe`, `observe_logged`, `freed_run`, `teaches`) and
# of `SchedPlacer::learn_freed` of the same file.
#
# Differences from Rust:
#
#   - These are free functions taking the `JobSizes`.
#   - `learn_freed` does what the sizes need of Rust's `SchedPlacer::learn_freed`
#     and no more: for each freed job the store still holds it teaches the run
#     (`freed_run`). The CPU time handed to the scheduler's plausibility check
#     (`engine.job_cpu_used`) and the learning of open files
#     (`engine.learn_open_files`) are the engine's, which this package does not
#     have; the later port of the engine adds them around this function.
#   - A job whose read fails is let go with a WARN line, as in Rust; no error
#     escapes.
#   - `freed` answers `FreedJob`s, not tuples.
# =============================================================================

from js_jobs import AllocationRecord, Booked, IdSource, JobRecord, JobStore
from js_jobs._ordered import OrderedMap as JobsMap
from js_sched.ordered import set_insert
from js_sizing import Bounds, Run, Summary, Day
from js_state import Store
from js_types import JobId

from .log import LogField, LogLevel
from .sizes import JobSizes
from .sizes_base import DEFAULT_COLD_MEMORY_BYTES, PendingRun, key_of
from .sizes_kill import Kills
from .sizes_kill_on import teach_kills
from .sizes_mean_on import set_bounds
from .sizes_profile_on import profile_run
from .sizes_retried import run_or_kill_of
from .sizes_target import keys_of_run


@fieldwise_init
struct FreedJob(Copyable, Movable):
    """A job whose allocation is gone since the last pass, and what it booked."""

    var job: JobId
    """The job."""
    var booked: Booked
    """What its allocation booked."""


def freed(mut sizes: JobSizes, live: List[AllocationRecord]) -> List[FreedJob]:
    """The jobs whose allocations were live at the last call and are not in
    `live` now, each with what it booked, in job order; `live` is kept for the
    next call."""
    var now = JobsMap[JobId, Booked]()
    for i in range(len(live)):
        _ = now.insert(live[i].job.copy(), live[i].booked)
    var before = JobsMap[JobId, Booked]()
    swap(before, sizes.live)
    sizes.live = now^
    var out = List[FreedJob]()
    for i in range(len(before)):
        var job = before.key_at(i)
        if not sizes.live.contains(job):
            out.append(FreedJob(job^, before.value_at(i)))
    if sizes.held:
        for i in range(len(out)):
            _ = set_insert(sizes.held.value().named, out[i].job.copy())
    return out^


def placed(mut sizes: JobSizes, job: JobId, booked: Booked):
    """Counts the allocation of `job`, booking `booked`, live from the pass that
    placed it, so that a job placed and freed between two passes is still named
    freed by the next one."""
    _ = sizes.live.insert(job.copy(), booked)


def teaches(sizes: JobSizes, job: JobRecord, run: Run, day: Day) -> Bool:
    """Whether the estimator would take `run` of `job` as a memory sample, judged
    on a summary of its own that is then dropped, against the known bounds (a
    host of unlimited memory before any are known)."""
    var bounds = Bounds(DEFAULT_COLD_MEMORY_BYTES, UInt64.MAX, UInt32.MAX)
    if sizes.bounds:
        bounds = sizes.bounds.value()
    var trial = Summary(key_of(job).basis(), day)
    var observed = trial.observe(run, day, bounds)
    return not Bool(observed.memory)


def observe_logged(mut sizes: JobSizes, job: JobRecord, booked: Booked, log: Bool) -> Bool:
    """`observe`, which also logs the check of the run against its class's
    profile when `log` is set (a run freed while serving, not one read from the
    history)."""
    teach_kills(sizes, job, booked, Kills.of(log), log)
    var found = run_or_kill_of(job, booked)
    if not found:
        return False
    var one = found.take()
    if log and job.result:
        sizes.fit.record(one.run, job.result.value(), one.cpu_millis)
    profile_run(sizes, job, one.run, log)
    var taught = teaches(sizes, job, one.run, one.day)
    var keys = keys_of_run(job, one.run)
    for i in range(len(keys)):
        sizes.pending.append(PendingRun(keys[i].copy(), one.run.copy(), one.day))
    var bounds = sizes.bounds.copy()
    set_bounds(sizes, bounds^)
    return taught


def observe(mut sizes: JobSizes, job: JobRecord, booked: Booked) -> Bool:
    """Teaches the history of `job`'s class, and of its fallback class when it
    names one, the run of `job`, which ended booked as `booked`, on the day
    `job` ended (held until bounds are known). A job that has not ended, ended
    with no result (lost, failed to start), booked the whole host or never
    started teaches nothing. Answers whether the run taught the class a memory
    sample: a run the estimator discards (a success with no measured peak, a
    failure, a cancel, a success at or above the largest host's memory) is still
    recorded as seen, but answers false. Before any bounds are known the run is
    judged against a host of unlimited memory."""
    return observe_logged(sizes, job, booked, False)


def freed_run(mut sizes: JobSizes, var job: JobRecord, booked: Booked):
    """Teaches the run of `job`, freed booked as `booked` (`observe`), or holds
    it while a teaching of the ended jobs is begun and not taught."""
    if sizes.held:
        var taught = sizes.held.value().hold(job^, booked, sizes.bounds.copy())
        for i in range(len(taught)):
            sizes.stored.summary_changed(taught[i])
    else:
        _ = observe_logged(sizes, job, booked, True)


def learn_freed[
    S: Store, I: IdSource
](jobs: JobStore[S, I], mut sizes: JobSizes, rows: List[AllocationRecord]):
    """Teaches the history the jobs whose allocations `rows` (the live
    allocations a pass read) no longer holds since the last pass: each is read
    from `jobs` once, and taught what it ran (`freed_run`), or held until the
    teaching of the ended jobs begun is taught. A job the store no longer holds
    teaches nothing; a read that fails is logged and the job's run is let go
    (the history is a guide, not a record)."""
    var gone = freed(sizes, rows)
    for i in range(len(gone)):
        try:
            var found = jobs.get_job(gone[i].job)
            if found:
                freed_run(sizes, found.take(), gone[i].booked)
        except e:
            var fields = List[LogField]()
            fields.append(LogField("job", String(gone[i].job.as_str())))
            fields.append(LogField("error", String(e)))
            sizes.log.say(
                LogLevel.Warn,
                "js_placer::sizes",
                "a freed job was not read; its run teaches no size",
                fields,
            )
