# =============================================================================
# per_job_result.mojo: what the per-job half of a heartbeat commits of a listed
# job's result and of its listed state (design sections 5.3, 5.7 and 6.2).
#
# The port of the commit half of crates/js-lease-server/src/per_job.rs:
# `NO_EXIT_CODE`, `end_of`, `commit_result`, `report`, `advance`,
# `moved_to_running`, `tell_started` and the private `stopped_by_host`,
# `refused` and `HOST_STOPS` (here `_stopped_by_host`, `_refused`, `_HOST_STOPS`).
#
# `end_of` reads the end a listed result records for a job: a stop the client
# asked for is a cancel; a `killed` result whose detail is `silence-stop` or
# `host-stop` (read as the part before its first `:`) is the host lost; any
# other stop and a failure with no exit status is a failure with
# `NO_EXIT_CODE`; a failed result flagged for the host's memory ends the attempt
# for host memory; a job that ran and names an input that failed ends as an
# input failure; a start the agent refused keeps its detail whole (`input-
# unavailable` is the host's input failing, any other code the agent's
# refusal). The output keeps the log tail, the stream lengths of a consistent
# report, the usage with every counter that was reported, and the CPU and
# memory series when they are well formed.
#
# `commit_result` records the result of a job the host holds: the one place a
# listed result is committed. `report` moves the job a state names forward and
# commits a result; `advance` moves a job through the steps it skipped, one
# commit each, and never backwards.
#
# Differences from the Rust code:
# - Public here: Mojo has no crate privacy.
# - The `tracing` warning of a listed end the job's state cannot take is not
#   written; the result is answered stale as in Rust. The Rust tests assert no
#   log line.
# - `commit_result` answers a tuple of an optional verdict and an optional
#   start sign, as Rust does; `report` pushes its start signs onto the list
#   `starts` it is given.
# - A `Duration` is a `UInt64` of nanoseconds: the CPU time and the CPU
#   pressure of a usage, which the wire gives in microseconds, saturate at the
#   largest value instead of overflowing.
# - The metrics are the `PassMetrics` of the `BeatContext`.
# =============================================================================

from js_jobs import (
    CpuPeak,
    CpuThrottle,
    IdSource,
    JobEnd,
    JobRecord,
    JobState,
    JobStore,
    JobStoreError,
    LogLengths,
    Output,
    ResourceUsage,
    StartFailure,
)
from js_state import Store
from js_types import CpuSeries, MemorySeries
from js_wire import Ack, HeldJob, HeldState, JobResult, LogTail, Outcome, refusal

from .alloc import attempt_over
from .held_refusal import held_or_end
from .host_starts import StartSign
from .retry import end_or_retry, host_refused
from .start import BeatContext

comptime NO_EXIT_CODE: Int32 = -1
"""The exit code a failure is recorded with when the agent reports it with none
(a job stopped without a cancel, a failure the agent could not read a status
for)."""


def _host_stops() -> List[String]:
    """The codes of a `killed` result's detail that say the agent stopped the
    job for its host's sake and not because the server asked: it lost the
    server for its silence bound, or it was ending (a drain past its wait, a
    wind-down)."""
    var codes = List[String]()
    codes.append(String(refusal.SILENCE_STOP))
    codes.append(String(refusal.HOST_STOP))
    return codes^


def _before_colon(text: String) -> String:
    """The part of `text` before its first `:`, all of it when it has none."""
    var at = text.find(":").or_else(-1)
    if at < 0:
        return text.copy()
    return String(text[byte=:at])


def _stopped_by_host(detail: Optional[String]) -> Bool:
    """Whether a `killed` result with `detail` is a stop the agent made for its
    host's sake (the code before the detail's first `:`, as a refusal's code
    is read)."""
    if not detail:
        return False
    var code = _before_colon(detail.value())
    var codes = _host_stops()
    for i in range(len(codes)):
        if codes[i] == code:
            return True
    return False


def _refused(detail: Optional[String]) -> JobEnd:
    """The end of a start the agent refused with `detail`, its code or its
    code, `: ` and text after it, the code read as the part before the first
    `:`: `input-unavailable` (alone, or followed by `: provider-wait` and the
    provider's reason) is the host's input failing, every other detail the
    agent's refusal, each keeping the detail whole; a refusal without a code
    keeps none."""
    if not detail:
        return JobEnd.failed_to_start(StartFailure.AgentRefused)
    var failure = StartFailure.AgentRefused
    if _before_colon(detail.value()) == String(refusal.INPUT_UNAVAILABLE):
        failure = StartFailure.InputUnavailable
    return JobEnd.refused(failure, detail.value().copy())


def _micros_as_ns(micros: UInt64) -> UInt64:
    """`micros` microseconds in nanoseconds, the largest value when they do
    not fit."""
    if micros > UInt64.MAX // 1000:
        return UInt64.MAX
    return micros * 1000


def _usage_of(result: JobResult) -> Optional[ResourceUsage]:
    """What the job's control group counted, kept as the output's resource
    usage: a result with none records none, never a zero, and a counter it
    does not report is none."""
    if not result.usage:
        return None
    ref used = result.usage.value()
    var throttle = Optional[CpuThrottle]()
    if used.cpu_throttle:
        throttle = Optional[CpuThrottle](
            CpuThrottle(
                used.cpu_throttle.value().periods,
                used.cpu_throttle.value().throttled_periods,
            )
        )
    var pressure = Optional[UInt64]()
    if used.cpu_pressure_some_usec:
        pressure = Optional[UInt64](
            _micros_as_ns(used.cpu_pressure_some_usec.value())
        )
    var peak = Optional[CpuPeak]()
    if used.cpu_peak:
        peak = Optional[CpuPeak](
            CpuPeak(
                used.cpu_peak.value().millicores,
                used.cpu_peak.value().window_usec,
            )
        )
    return Optional[ResourceUsage](
        ResourceUsage(
            cpu_time_ns=_micros_as_ns(used.cpu_usage_usec),
            peak_memory_bytes=used.peak_memory_bytes,
            cpu_throttle=throttle^,
            cpu_pressure_some_ns=pressure,
            cpu_peak=peak^,
            peak_swap_bytes=used.peak_swap_bytes,
            peak_open_files=used.peak_open_files,
        )
    )


def _output_of(result: JobResult) -> Output:
    """The output a listed result records: the log tail, the stream lengths
    when the report is consistent (an inconsistent one is dropped), the usage,
    and the CPU and memory series as reported when they are well formed (a
    series that is not is dropped; the memory series keeps whether it counts
    swap)."""
    var tail = LogTail(String(), String(), False)
    if result.log_tail:
        tail = result.log_tail.value().copy()
    var logs = Optional[LogLengths]()
    var report = result.logs_report()
    if report:
        logs = Optional[LogLengths](
            LogLengths(
                report.value().stdout_bytes,
                report.value().stderr_bytes,
                report.value().stdout_dropped,
                report.value().stderr_dropped,
            )
        )
    var cpu_series = Optional[CpuSeries]()
    if result.cpu_series:
        ref series = result.cpu_series.value()
        cpu_series = CpuSeries.new(
            series.granularity_secs,
            series.points.copy(),
            series.run_usec,
            series.partial,
        )
    var memory_series = Optional[MemorySeries]()
    if result.memory_series:
        ref series = result.memory_series.value()
        var kept = MemorySeries.new(
            series.granularity_secs,
            series.points.copy(),
            series.run_usec,
            series.partial,
        )
        if kept:
            var one = kept.take()
            one.counts_swap = series.counts_swap
            memory_series = Optional[MemorySeries](one^)
    return Output(
        stdout=tail.stdout.copy(),
        stderr=tail.stderr.copy(),
        truncated=tail.truncated,
        usage=_usage_of(result),
        logs=logs^,
        cpu_series=cpu_series^,
        memory_series=memory_series^,
    )


def end_of(job: JobRecord, result: JobResult) -> Optional[JobEnd]:
    """The end a listed result records for `job`, or none for an outcome this
    version does not know. A stop the client asked for is a cancel; a stop the
    agent made for its host's sake (a `killed` result whose detail is
    `silence-stop` or `host-stop`) is the host lost (`JobEnd.lost`, which
    retries under the job's policy, its output not kept); any other stop, and
    a failure with no exit status, is a failure with `NO_EXIT_CODE`.

    A start the agent refused keeps the agent's detail whole as the job's
    start failure detail: `StartFailure.InputUnavailable` for
    `input-unavailable` (read before the first `:`), `StartFailure.AgentRefused`
    for any other code and for a refusal without one. A job that ran and whose
    result names an input that failed is failed for its input
    (`JobEnd.input_failed`), whatever its outcome, with the exit status it
    reported.

    A `failed` result whose agent says the kernel ended the job for its host's
    memory ends the attempt for its host's memory (`JobEnd.host_memory`), with
    the exit status it reported, before an input that failed, since the kill is
    what ended the job. The flag beside any other outcome is not read."""
    var output = _output_of(result)
    var code = result.exit_code
    var failed = NO_EXIT_CODE
    if code and code.value() != 0:
        failed = code.value()
    var ran = (
        result.outcome != Outcome.FailedToStart
        and result.outcome != Outcome.Unknown
    )
    if result.host_memory and result.outcome == Outcome.Failed:
        return Optional[JobEnd](JobEnd.host_memory(code, output^))
    if result.input_failure and ran:
        return Optional[JobEnd](
            JobEnd.input_failed(code, result.input_failure.value().copy(), output^)
        )
    if result.outcome == Outcome.Succeeded:
        var exit = Int32(0)
        if code:
            exit = code.value()
        return Optional[JobEnd](JobEnd.exited(exit, output^))
    if result.outcome == Outcome.Killed and job.cancel_requested:
        return Optional[JobEnd](JobEnd.cancelled(code, output^))
    if result.outcome == Outcome.Killed and _stopped_by_host(result.detail):
        return Optional[JobEnd](JobEnd.lost())
    if result.outcome == Outcome.Failed or result.outcome == Outcome.Killed:
        return Optional[JobEnd](JobEnd.exited(failed, output^))
    if result.outcome == Outcome.TimedOut:
        return Optional[JobEnd](JobEnd.wall_limit(code, output^))
    if result.outcome == Outcome.OutOfMemory:
        return Optional[JobEnd](JobEnd.memory(code, output^))
    if result.outcome == Outcome.FailedToStart:
        return Optional[JobEnd](_refused(result.detail))
    return None


def moved_to_running(before: JobState, job: JobRecord) -> Bool:
    """Whether a listing moved `job` to running from `before`, placed or
    starting: its host started it."""
    return (
        before == JobState.Placed or before == JobState.Starting
    ) and job.state == JobState.Running


def tell_started(context: BeatContext, before: JobState, job: JobRecord):
    """Tells the metrics of `job`'s start when the listing just moved it to
    running from `before` (placed or starting), once its commit landed: from
    its placement to that commit, both the store's stamps (`placed_at` and
    `started_at`) and so the server's clock, never a host's. A job that was
    running already, one the listing could not move (ended, or queued again)
    and one without both stamps is not told."""
    if not moved_to_running(before, job):
        return
    if not job.started_at or not job.placed_at:
        return
    var took = job.started_at.value().since(job.placed_at.value())
    context.metrics.job_started(context.os, took)


def advance[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], var job: JobRecord, target: JobState
) raises JobStoreError -> JobRecord:
    """Moves `job` forward to `target` (starting or running) through each step
    it has not taken, one commit per step, and returns it as it is then. A job
    at or past `target`, or ended, is returned as it is: a report never moves
    a job backwards."""
    if job.state == JobState.Placed:
        job = jobs.transition(job.id, JobState.Placed, JobState.Starting)
    if job.state == JobState.Starting and target == JobState.Running:
        return jobs.transition(job.id, JobState.Starting, JobState.Running)
    return job^


def commit_result[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    context: BeatContext,
    var job: JobRecord,
    result: JobResult,
) raises JobStoreError -> Tuple[Optional[Ack], Optional[StartSign]]:
    """Commits the result the host of `context` lists for `job`, which it
    holds, and returns the verdict on it: the one place a listed result is
    recorded. A start the host refused as held, for capacity, while it fetches
    the job's bundle or because its input provider did not mount a source
    within the agent's wait sends the job back to the queue instead, freeing
    its allocation, and is answered `Ack.Accepted` (`held_or_end`). Otherwise
    the job ends as `end_of` reads the result (or, for the refusal of a job
    such refusals sent back too often, with a detail naming the hosts), in one
    transaction with its allocation's move to releasing, after the steps it
    skipped when it ran and ended between two heartbeats (`Ack.Accepted`); a
    job that has already ended is left as it is (`Ack.Duplicate`); an end its
    state cannot take changes nothing (`Ack.Stale`); an outcome this version
    does not know is left unanswered. An end that retries (`end_or_retry`)
    queues the job's next attempt instead of ending it and is answered
    `Ack.Accepted` too. A start failure is told to the metrics when it ends
    the job. A start the host refused is told to the metrics with its code
    (`none` when it lists none) once, when the requeue or the end it brings is
    committed; a duplicate, a stale listing and a commit that fails are not
    told.

    Beside the verdict, what the committed result shows of the host's starts:
    a result of a job that ran, of one placed or starting, is a start
    (`StartSign.Started`); a start refused for a cause of the host
    (`host_refused`) whose end or retry was committed is a refusal
    (`StartSign.Refused`); nothing for any other result.

    Raises the error of a read or a commit."""
    var found = end_of(job, result)
    if not found:
        return (Optional[Ack](), Optional[StartSign]())
    var end = found.take()
    if job.state.is_ended():
        return (Optional[Ack](Ack.Duplicate), Optional[StartSign]())
    # A refused start is told once its outcome is committed: a requeue or an
    # end that fails is the beat's error, and the agent lists the result again.
    var refused = result.outcome == Outcome.FailedToStart
    var code = String("none")
    if result.detail:
        code = result.detail.value().copy()
    var held = held_or_end(jobs, context.host, job, end.copy(), context.limits)
    if not held:
        context.metrics.start_refused(context.host.copy(), code)
        return (Optional[Ack](Ack.Accepted), Optional[StartSign]())
    end = held.take()
    var tag = end.tag()
    var ran = (
        tag == JobEnd.EXITED
        or tag == JobEnd.WALL_LIMIT
        or tag == JobEnd.MEMORY
        or tag == JobEnd.HOST_MEMORY
        or tag == JobEnd.INPUT_FAILED
    )
    var before = job.state
    if ran:
        job = advance(jobs, job^, JobState.Running)
    var sign = Optional[StartSign]()
    if moved_to_running(before, job):
        sign = Optional[StartSign](StartSign.Started)
    elif host_refused(end, job.id):
        sign = Optional[StartSign](StartSign.Refused)
    var failure = Optional[StartFailure]()
    if tag == JobEnd.FAILED_TO_START or tag == JobEnd.REFUSED:
        failure = end.state().failure()
    try:
        var settled = end_or_retry(jobs, job, end^, context.metrics)
        if refused:
            context.metrics.start_refused(context.host.copy(), code)
        if settled.is_ended() and failure:
            context.metrics.start_failed(failure.value())
        return (Optional[Ack](Ack.Accepted), sign)
    except e:
        if e.is_illegal_transition():
            return (Optional[Ack](Ack.Stale), Optional[StartSign]())
        raise e^


def report[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    context: BeatContext,
    var job: JobRecord,
    held: HeldJob,
    mut starts: List[StartSign],
) raises JobStoreError -> Optional[Ack]:
    """Commits what the host reports of `job`, which it holds: a state moves
    the job forward, a result ends it (`commit_result`). Returns the verdict
    on the result, if one was listed and read; what the commit showed of the
    host's starts is pushed onto `starts`: a move to running from placed or
    starting is a start (`StartSign.Started`)."""
    if not held.result:
        if held.state == HeldState.Starting:
            _ = advance(jobs, job^, JobState.Starting)
        elif held.state == HeldState.Running:
            var before = job.state
            var moved = advance(jobs, job^, JobState.Running)
            if moved_to_running(before, moved):
                starts.append(StartSign.Started)
            tell_started(context, before, moved)
        return None
    var committed = commit_result(jobs, context, job^, held.result.value())
    if committed[1]:
        starts.append(committed[1].value())
    return committed[0].copy()
