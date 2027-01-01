# =============================================================================
# testing_per_job.mojo: the listings, results and reads the tests of the
# per-job half of a heartbeat share.
#
# The port of the helpers of crates/js-lease-server/src/per_job_tests.rs and
# per_job_unknown_tests.rs (`listed`, `host`, `ended`, `done`, `listed_end`,
# `running`, `stops_of`, `beat`) and of `result`, `spec_once`, `starts` and
# `stops` of crates/js-lease-server/src/agent_api_job_rig*.rs, over the job
# tables of `testing`.
#
# Differences from the Rust code:
# - Rust's `Failures` metrics sink is the `PassMetrics` the tests read
#   `failures()` of.
# - A beat's context is built by `beat_context`; the sinks of live logs are
#   `NoLogs`.
# - A `Duration` is a `UInt64` of nanoseconds.
# =============================================================================

from std.testing import assert_true

from js_jobs import IdSource, JobEnd, JobRecord, JobSpec, JobStore, JobStoreError, Output
from js_state import Store
from js_types import HostId, Resources, RetryPolicy, VmImage
from js_wire import (
    Ack,
    Command,
    HeldJob,
    HeldState,
    JobResult,
    JobStartSpec,
    LogTail,
    NetworkCeiling,
    Outcome,
    StopReason,
)

from .limits import JobLimits
from .metrics import PassMetrics
from .per_job import JobReply, RowState, serve
from .per_job_result import end_of
from .start import BeatContext, NoLogs, StartClasses
from .testing import policy, spec


def host_a() raises -> HostId:
    """The host the tests of the per-job half serve: `host-a`."""
    return HostId.new("host-a")


def spec_once() raises -> JobSpec:
    """A job that asks for one attempt, which the farm's requeue does not run
    again when its host is lost or its start fails for the host's cause, so
    the job ends, which is what a test of how a loss or a start failure ends a
    job needs."""
    return spec(Optional[RetryPolicy](policy(1)))


def result(
    id: String, allocation_id: String, outcome: Outcome, exit_code: Optional[Int32]
) -> JobResult:
    """The result of the job `id` under `allocation_id`, with a short log
    tail."""
    return JobResult(
        job_id=id.copy(),
        allocation_id=allocation_id.copy(),
        outcome=outcome,
        exit_code=exit_code,
        detail=None,
        log_tail=Optional[LogTail](LogTail(String("done\n"), String(), False)),
        logs=None,
        input_failure=None,
        usage=None,
        cpu_series=None,
        memory_series=None,
        host_memory=False,
    )


def status(code: Int32) -> Optional[Int32]:
    """The exit status `code` of a result."""
    return Optional[Int32](code)


def ended(outcome: Outcome, exit_code: Optional[Int32]) -> JobResult:
    """A result of the job `job-a` ending with `outcome` and `exit_code`."""
    return result("job-a", "00", outcome, exit_code)


def done() -> Output:
    """The tail every `result` carries, as the stored end keeps it."""
    return Output(
        stdout=String("done\n"),
        stderr=String(),
        truncated=False,
        usage=None,
        logs=None,
        cpu_series=None,
        memory_series=None,
    )


def listed(
    job_id: String, state: HeldState, result: Optional[JobResult]
) -> HeldJob:
    """The job `job_id` as `host-a` lists it, in `state`, with `result`."""
    return HeldJob(job_id.copy(), state, result.copy(), None)


def running(job_id: String) -> HeldJob:
    """The job `job_id` as `host-a` lists it, running, with no result."""
    return listed(job_id, HeldState.Running, None)


def beat_context(
    metrics: PassMetrics, limits: JobLimits, shape: Optional[Resources]
) raises -> BeatContext:
    """The context of a beat of `host-a` whose agent reports the default
    network ceiling and nothing else, the server counting into `metrics` under
    `limits`, the registry booking `shape` for the host (none when it is not
    known)."""
    return BeatContext(
        host=host_a(),
        ceiling=NetworkCeiling(),
        host_jobs=False,
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
        xcodes=List[String](),
        vm_images=List[VmImage](),
        classes=StartClasses.none(),
        shape=shape.copy(),
        os=None,
        polls_dispatch=False,
        metrics=metrics.copy(),
        limits=limits,
    )


def serve_beat[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    context: BeatContext,
    listing: List[HeldJob],
    retired: List[String],
    room: Int,
) raises JobStoreError -> JobReply:
    """One beat served on the job tables alone: the host's row holds nothing,
    and the server has no sinks of live logs."""
    return serve(jobs, context, listing, retired, room, RowState(), NoLogs())


def listed_end[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], metrics: PassMetrics, var found: JobResult
) raises -> Optional[Ack]:
    """Serves one heartbeat of `host-a` listing `found` for the job `job-a`,
    reporting to `metrics`, and returns the verdict on it."""
    var context = beat_context(metrics, JobLimits.default(), None)
    var listing = List[HeldJob]()
    listing.append(
        listed("job-a", HeldState.ExitedUnacked, Optional[JobResult](found^))
    )
    var reply = serve_beat(jobs, context, listing, List[String](), 8)
    if len(reply.job_acks) == 0:
        return None
    return Optional[Ack](reply.job_acks[0].ack)


def starts_of(commands: List[Command]) -> List[JobStartSpec]:
    """The job starts of `commands`."""
    var out = List[JobStartSpec]()
    for i in range(len(commands)):
        if commands[i].is_job_start():
            out.append(commands[i].start.value().copy())
    return out^


def stops_of(commands: List[Command]) -> List[String]:
    """The job ids `commands` say to stop."""
    var out = List[String]()
    for i in range(len(commands)):
        if commands[i].is_job_stop():
            out.append(commands[i].job_id.copy())
    return out^


def stop_reasons(commands: List[Command]) -> List[Tuple[String, Optional[StopReason]]]:
    """The job ids `commands` say to stop, each with the reason it gives."""
    var out = List[Tuple[String, Optional[StopReason]]]()
    for i in range(len(commands)):
        if commands[i].is_job_stop():
            out.append((commands[i].job_id.copy(), commands[i].reason))
    return out^


def output_of(job: JobRecord, reported: JobResult) raises -> Output:
    """The output of the end `reported` records for `job`, which must be an
    exit or an input failure."""
    var found = end_of(job, reported)
    assert_true(Bool(found), "an end, not nothing")
    var end = found.take()
    assert_true(
        end.tag() == JobEnd.EXITED or end.tag() == JobEnd.INPUT_FAILED,
        "an exit or an input failure, not " + end.name(),
    )
    return end.output().value().copy()


def failure_of[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    context: BeatContext,
    listing: List[HeldJob],
    retired: List[String],
    room: Int,
) -> Optional[JobStoreError]:
    """The error a beat served on the job tables answers with; none when it is
    served."""
    try:
        _ = serve_beat(jobs, context, listing, retired, room)
    except e:
        return Optional[JobStoreError](e^)
    return None
