# =============================================================================
# testing_held.mojo: the helpers the tests of a refused start served through a
# whole heartbeat share.
#
# The port of the helpers of crates/js-lease-server/src/job_held_tests.rs
# (`refusal`, `beat`, `beat_under`, `refused`, `job`, `allocation`,
# `whole_spec`, `refused_then_placed`), over the job tables of `testing`.
#
# Differences from the Rust code:
# - Rust's `Failures` metrics sink is the `PassMetrics` the tests read
#   `failures()` and `refused()` of.
# - A `Duration` is a `UInt64` of nanoseconds.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import (
    AllocationRecord,
    AllocationStep,
    EndReason,
    JobId,
    JobRecord,
    JobSpec,
    JobState,
    Booked,
    JobStore,
    IdSource,
    Needs,
)
from js_state import Store, StoreTime
from js_types import HostId, JobEventKind, QueueCode
from js_wire import Ack, HeldJob, HeldState, JobResult, Outcome

from .limits import JobLimits
from .metrics import PassMetrics
from .per_job import JobReply
from .testing import booked_share, placed, spec, tables
from .testing_per_job import beat_context, listed, result, serve_beat


def host_of(name: String) raises -> HostId:
    """The host named `name`."""
    return HostId.new(name)


def refusal(allocation: AllocationRecord, code: String) -> JobResult:
    """The result an agent lists for a start of `allocation` it refused with
    `code`."""
    var refused = result(
        allocation.job.as_str(),
        String(allocation.allocation_id),
        Outcome.FailedToStart,
        None,
    )
    refused.detail = Optional[String](code.copy())
    refused.log_tail = None
    return refused^


def beat_under[
    S: Store, I: IdSource
](
    limits: JobLimits,
    jobs: JobStore[S, I],
    allocation: AllocationRecord,
    var listed_result: JobResult,
    metrics: PassMetrics,
) raises -> JobReply:
    """Serves one heartbeat of the host of `allocation` under `limits`, listing
    `listed_result` as its result for the allocation's job, reporting to
    `metrics`; its reply."""
    var context = beat_context(metrics, limits, None)
    context.host = allocation.host.copy()
    var listing = List[HeldJob]()
    listing.append(
        listed(
            allocation.job.as_str(),
            HeldState.ExitedUnacked,
            Optional[JobResult](listed_result^),
        )
    )
    return serve_beat(jobs, context, listing, List[String](), 8)


def beat[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    allocation: AllocationRecord,
    var listed_result: JobResult,
    metrics: PassMetrics,
) raises -> JobReply:
    """`beat_under` for the default limits."""
    return beat_under(
        JobLimits.default(), jobs, allocation, listed_result^, metrics
    )


def refused[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    allocation: AllocationRecord,
    code: String,
    metrics: PassMetrics,
) raises -> Ack:
    """The verdict on the one result a heartbeat of the host of `allocation`
    lists, refused with `code`."""
    var reply = beat(jobs, allocation, refusal(allocation, code), metrics)
    if len(reply.job_acks) != 1:
        raise Error("one verdict: " + String(len(reply.job_acks)))
    return reply.job_acks[0].ack


def job_of[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises -> JobRecord:
    """The record of the job `id`, which the store must hold."""
    return jobs.get_job(id).value().copy()


def allocation_of[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises -> AllocationRecord:
    """The allocation of the job `id`, which the store must hold."""
    return jobs.get_allocation(id).value().copy()


def whole_spec() raises -> JobSpec:
    """A job that books the whole host, as `spec` otherwise."""
    var out = spec(None)
    out.needs = Needs.whole_host()
    return out^


def refused_then_placed[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    allocation: AllocationRecord,
    code: String,
    next: String,
    metrics: PassMetrics,
) raises -> AllocationRecord:
    """Sends the job of `allocation` back to the queue with a refusal `code` of
    its start on the allocation's host and places it again on `next`, as the
    placement pass does; the new allocation."""
    if refused(jobs, allocation, code, metrics) != Ack.Accepted:
        raise Error(code + ": the refusal was not accepted")
    if job_of(jobs, allocation.job).state != JobState.Queued:
        raise Error(code + ": the job did not go back to the queue")
    return jobs.place(allocation.job, host_of(next), booked_share())[1].copy()


def names_of(hosts: List[HostId]) -> String:
    """The hosts, each followed by a comma, in order: `host-a,host-b,`."""
    var out = String()
    for i in range(len(hosts)):
        out += hosts[i].as_str() + ","
    return out^


@fieldwise_init
struct Requeued(Copyable, Movable):
    """What a refused start that sent its job back to the queue left."""

    var job: JobRecord
    """The job's record after the beat."""
    var now: StoreTime
    """The store's time before the beat."""


def requeue_once(
    name: String,
    var job_spec: JobSpec,
    booking: Booked,
    starting: Bool,
    waits: QueueCode,
    code: String,
    metrics: PassMetrics,
) raises -> Requeued:
    """Places the job `name` on `host-a` (starting when `starting`), serves a
    heartbeat of `host-a` listing its start refused with `code`, and asserts
    what every requeue of a refused start does: one commit, `Accepted`, no stop
    or start for the host, the job queued again with no host and no placement
    time, no failed prepare and no stored detail, a requeued event naming the
    host and the job waiting as `waits`, and its allocation freed as refused.
    The record after the beat is returned."""
    var r = tables()
    var made = placed(r.jobs, name, "host-a", job_spec^, booking)
    var id = made[0].id.copy()
    if starting:
        _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    var now = r.jobs.now()
    var commits = r.store[].commit_stats().txns
    var reply = beat(r.jobs, made[1], refusal(made[1], code), metrics)
    assert_equal(
        r.store[].commit_stats().txns,
        commits + 1,
        name + ": the requeue took other than one commit",
    )
    assert_true(reply.job_acks[0].ack == Ack.Accepted, name)
    assert_equal(len(reply.commands), 0, name + ": a stop or a start")
    var requeued = job_of(r.jobs, id)
    assert_true(
        requeued.state == JobState.Queued
        and requeued.host is None
        and requeued.placed_at is None,
        name + ": the job did not go back to the queue",
    )
    assert_equal(requeued.failed_prepares, UInt32(0), name)
    assert_true(
        requeued.start_failure_detail is None,
        name + ": a failure was counted or a detail stored",
    )
    var events = requeued.queue.events()
    var event = events[len(events) - 1].copy()
    assert_true(event.kind == JobEventKind.Requeued, name)
    assert_true(event.host.value() == host_of("host-a"), name)
    assert_true(
        requeued.queue.code() == waits,
        name + ": the queue status does not say why the job waits again",
    )
    var freed = allocation_of(r.jobs, id)
    assert_true(freed.step == AllocationStep.Freed, name)
    assert_true(freed.end_reason.value() == EndReason.Refused, name)
    return Requeued(requeued^, now)
