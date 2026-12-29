# =============================================================================
# sizes_retried.mojo: the memory of a job the job service ran again after the
# kernel killed an attempt at its own memory limit (`js_jobs.memory_retry()`,
# `docs/design/job-retry-and-completion-callback.md`, section 3.3).
#
# - The job: while the history sizes its memory, every later attempt books at
#   least what the kill asked for (`JobRecord.retry_memory_bytes`: twice the
#   larger of the killed attempt's booking and the most it held), and at most
#   the most bookable memory a host has (`floored`, in sizes_retried_on). A job
#   that names its memory is booked as named.
# - Its class: the retry clears the job's result, so the kill teaches its class
#   from the job's attempt history when the killed attempt's allocation is freed
#   (`retried_kill_of`): a kill at its booking, raised to what the kill asked
#   for, as an end for memory teaches it (`raised`). A server that starts after
#   the retry does not teach the kill again: the history it reads at its start
#   is the ended jobs' results, and the job's own run teaches its class when it
#   ends.
#
# The port of crates/js-sched-placer/src/sizes_retried.rs: `raised`,
# `run_or_kill_of` and `retried_kill_of`.
#
# Differences from Rust:
#
#   - `raised` is defined in sizes_base.mojo (`run_of` calls it) and imported
#     here, which re-exports it.
#   - `floored`, the one `impl JobSizes` item of the file, is in
#     sizes_retried_on.mojo.
#   - The tuple `(Run, Day, u64)` is `RunOf`.
# =============================================================================

from js_jobs import Booked, JobRecord, ResultReason
from js_sizing import MIN_WALL_US, Outcome, Run

from .sizes_base import RunOf, day_of_millis, micros, millis, raised, run_of


def retried_kill_of(job: JobRecord, booked: Booked) -> Optional[RunOf]:
    """The kill of the attempt of `job` that the job service ran again for
    memory, as the estimator takes it: a kill at its booking, raised to what the
    kill asked for, when the job's last ended attempt is its current one, was
    retried and ended for its own memory, and the job has no result. None for
    any other job."""
    if not booked.is_shape():
        return Optional[RunOf]()
    var cpu_millis = booked.cpu_millis
    var memory_bytes = booked.memory_bytes
    var history = job.attempt.history()
    if len(history) == 0:
        return Optional[RunOf]()
    ref attempt = history[len(history) - 1]
    var killed = attempt.retried and Bool(attempt.end.reason) and attempt.end.reason.value() == ResultReason.Memory
    var current = attempt.number == job.attempt.number()
    if Bool(job.result) or not killed or not current:
        return Optional[RunOf]()
    if not attempt.started_at:
        return Optional[RunOf]()
    if not job.retry_memory_bytes:
        return Optional[RunOf]()
    var started = attempt.started_at.value()
    var wall = micros(attempt.ended_at.since(started))
    if wall < MIN_WALL_US:
        wall = MIN_WALL_US
    var run = Run(
        outcome=Outcome.OwnLimitKill,
        wall_us=wall,
        peak_memory_bytes=Optional[UInt64](),
        booked_memory_bytes=memory_bytes,
        raised_memory_bytes=job.retry_memory_bytes.copy(),
        limit_hits=0,
        swap_peak_bytes=0,
        cpu_usage_us=0,
        cpu_peak_millis=Optional[UInt32](),
        node_cpu_pressure_permille=Optional[UInt16](),
        cpu_held=False,
    )
    var day = day_of_millis(millis(attempt.ended_at.ns))
    return Optional[RunOf](RunOf(run^, day, cpu_millis))


def run_or_kill_of(job: JobRecord, booked: Booked) -> Optional[RunOf]:
    """The run of `job` (`run_of`), else the kill of its retried attempt
    (`retried_kill_of`)."""
    var run = run_of(job, booked)
    if run:
        return run^
    return retried_kill_of(job, booked)
