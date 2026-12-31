# =============================================================================
# whole_host.mojo: the prepare of a whole-host job on its host (design sections
# 5.3 and 5.4, and section 8, rows 15, 26 and 39): what a heartbeat of the host
# and the tick do to a job that is placed with an allocation that books the
# whole host, while the agent prepares the host for it.
#
# The port of crates/js-lease-server/src/job_whole.rs.
#
# The agent goes `preparing` when a reply names the allocation (`exclusive`),
# starts nothing for another job, and reports `exclusive_ready` when the host
# is quiet or `exclusive_refused` with a code. No container exists until the job
# is starting, so everything here is a change of the job and allocation rows.
#
# `serve` runs once per heartbeat of a host that speaks the per-job messages,
# before the listing is committed. For each placed whole-host job on the host,
# the first rule that fits:
#
# 1. A cancel intent: the job is cancelled and the allocation freed, in one
#    commit, as soon as the agent has left `preparing` (its phase is not
#    `preparing`, or it reports the allocation ready or refused). Until then
#    nothing is written.
# 2. The first listing after a hello restarts the prepare: the allocation's
#    prepare deadline becomes the store's now plus `prepare_timeout`.
# 3. A ready report naming the allocation, from an untainted host, moves the
#    job to starting. Untainted is judged twice: the registry of this server
#    holds no taint for the host (`Beat.tainted`), and no row does
#    (`JobStore.start_untainted`).
# 4. A refusal naming the allocation fails the prepare (`fail_prepare`) with
#    the agent's code.
# 5. Otherwise nothing changes.
#
# `expire_prepares` runs in the tick, before the start timeouts: a placed
# whole-host job whose allocation's prepare deadline has passed fails its
# prepare, or, with a cancel intent, is cancelled and freed.
#
# A failed prepare is the one free that needs no confirmation from the host,
# because no container was made (`JobStore.fail_prepare_with`). The job goes
# back to queued with its place in the queue, one more failed prepare counted
# and the host barred for it as the cause says (`js_placer.whole_jobs.
# failed_prepare`); after `max_replace` of them it fails to start with
# `exclusive-not-ready`. A cause that taints the host (`host-unsafe`) also
# taints it in the registry.
#
# Differences from the Rust code:
# - `Beat` owns its fields (`host`, `ready`, `refused` are copies).
# - Rust's `&dyn Fn(&HostId) -> bool` that taints a host in the registry is a
#   `HostTaints` value, whose `taint` answers whether that changed anything.
# - The `MetricsSink` is a `PassMetrics`, the last argument of `serve` and
#   `expire_prepares` (`serve` takes the taint before it).
# - A `Duration` is a number of nanoseconds; `Step` is a tagged struct.
# - `expire_prepares` answers the job ids it ended.
# =============================================================================

from js_jobs import (
    AllocationRecord,
    AllocationStep,
    IdSource,
    JobId,
    JobRecord,
    JobState,
    JobStore,
    JobStoreError,
    StartFailure,
)
from js_placer.whole_jobs import PrepareCause, failed_prepare
from js_state import Store, StoreTime
from js_types import HostId
from js_whole import WholeNodeConfig
from js_wire import ExclusiveRefusal, Phase, RefusalReason

from .alloc import cancel_and_free
from .alloc_history import HistoryBeside
from .metrics import PassMetrics

comptime _NS_PER_MS: UInt64 = 1_000_000


@fieldwise_init
struct Beat(Copyable, Movable):
    """What one heartbeat says to the whole-host job placed on its host."""

    var host: HostId
    """The host whose heartbeat this is."""
    var phase: Phase
    """The phase the agent reports."""
    var ready: Optional[String]
    """The allocation id the agent reports ready, if it does."""
    var refused: Optional[ExclusiveRefusal]
    """The refusal the agent reports, if it does."""
    var first: Bool
    """Whether this is the first job listing since the host's hello."""
    var tainted: Bool
    """Whether the registry holds the host tainted."""


trait HostTaints:
    """What taints a host in the registry for a refused prepare."""

    def taint(mut self, host: HostId) -> Bool:
        """Taints `host` and answers whether that changed anything."""
        ...


struct _Step(Copyable, Movable):
    """What a heartbeat does to one placed whole-host job."""

    # The agent has left `preparing` and the job has a cancel intent: cancel it
    # and free the allocation.
    comptime RELEASE: UInt8 = 0
    # A hello: the prepare starts again.
    comptime RESTART: UInt8 = 1
    # The agent reported the host ready: the job is starting.
    comptime START: UInt8 = 2
    # The agent refused the host with `code`: the prepare failed.
    comptime FAIL: UInt8 = 3
    # Nothing changes.
    comptime WAIT: UInt8 = 4

    var tag: UInt8
    var code: Optional[RefusalReason]

    def __init__(out self, tag: UInt8, code: Optional[RefusalReason] = None):
        self.tag = tag
        self.code = code


def _placed_whole(
    allocation: AllocationRecord, job: Optional[JobRecord]
) -> Optional[JobRecord]:
    """The job of `allocation`, when `allocation` books the whole host, is
    booked and `job` is placed: the one a prepare is for. Nothing for anything
    else."""
    if not job:
        return Optional[JobRecord]()
    var booked = (
        allocation.booked.is_whole_host()
        and allocation.step == AllocationStep.Booked
    )
    if booked and job.value().state == JobState.Placed:
        return job.copy()
    return Optional[JobRecord]()


def _step_of(
    job: JobRecord, allocation: AllocationRecord, beat: Beat
) -> _Step:
    """What `beat` does to `job`, placed on `allocation` (the rules of the
    module header)."""
    var id = String(allocation.allocation_id)
    var ready = beat.ready is not None and beat.ready.value() == id
    var refused = Optional[RefusalReason]()
    if beat.refused and beat.refused.value().lease_id == id:
        refused = Optional[RefusalReason](beat.refused.value().code)
    var left = beat.phase != Phase.Preparing or ready or Bool(refused)
    if job.cancel_requested:
        if left:
            return _Step(_Step.RELEASE)
        return _Step(_Step.WAIT)
    if beat.first:
        return _Step(_Step.RESTART)
    if ready and not beat.tainted:
        return _Step(_Step.START)
    if refused:
        return _Step(_Step.FAIL, refused)
    return _Step(_Step.WAIT)


def _deadline(rules: WholeNodeConfig, now: StoreTime) -> StoreTime:
    """When a prepare that begins at `now` must have ended: `prepare_timeout`
    later."""
    var ms = rules.prepare_timeout_ms
    var ns = UInt64.MAX
    if ms <= UInt64.MAX // _NS_PER_MS:
        ns = ms * _NS_PER_MS
    return now.saturating_add(ns)


def _fail_prepare[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    job: JobRecord,
    allocation: AllocationRecord,
    cause: PrepareCause,
    rules: WholeNodeConfig,
    now: StoreTime,
    metrics: PassMetrics,
) raises JobStoreError -> Bool:
    """Fails the prepare of `job`, placed on `allocation`, for `cause` at
    `now`: one commit that puts the job back in the queue (or ends it, after
    `max_replace` failed prepares), frees its allocation and deletes its mark.
    A terminal one is told to `metrics`. Answers whether the cause taints the
    host."""
    var decided = failed_prepare(
        job, allocation.host.copy(), cause, rules, now
    )
    var terminal = decided[0].terminal
    var beside = HistoryBeside(Optional[JobRecord](job.copy()))
    _ = jobs.fail_prepare_with(job.id, decided[0], beside)
    if terminal:
        metrics.start_failed(StartFailure.ExclusiveNotReady)
    return decided[1]


def serve[
    S: Store, I: IdSource, T: HostTaints
](
    jobs: JobStore[S, I],
    beat: Beat,
    rules: WholeNodeConfig,
    mut taint: T,
    metrics: PassMetrics,
) raises JobStoreError -> Bool:
    """Applies what the heartbeat `beat` of a host says to the placed
    whole-host jobs the host holds (the rules of the module header), under
    `rules`, at the store's clock read for each step that stamps a time. A
    terminal failed prepare is told to `metrics`. `taint` taints a host in the
    registry and answers whether that changed anything; it is called for the
    host of a prepare the agent refused with a code that taints it. Answers
    whether the registry's taint changed, so the caller persists it.

    Raises the first error of a read (the store's clock included) or a commit;
    what was committed before it stays, and the agent reports again. A job
    that moved between the read and the commit (`Stale`) is such an error."""
    var tainted = False
    var live = jobs.live_on(beat.host)
    for i in range(len(live)):
        var found = _placed_whole(live[i].allocation, live[i].job)
        if not found:
            continue
        ref job = found.value()
        ref allocation = live[i].allocation
        var step = _step_of(job, allocation, beat)
        if step.tag == _Step.RELEASE:
            cancel_and_free(jobs, job)
        elif step.tag == _Step.RESTART:
            _ = jobs.restart_prepare(job.id, _deadline(rules, jobs.now()))
        elif step.tag == _Step.START:
            try:
                _ = jobs.start_untainted(job.id, beat.host)
            except e:
                if not e.is_host_tainted():
                    raise e^
        elif step.tag == _Step.FAIL:
            var cause = PrepareCause.Refused(step.code.value())
            var now = jobs.now()
            if _fail_prepare(jobs, job, allocation, cause, rules, now, metrics):
                if taint.taint(beat.host):
                    tainted = True
    return tainted


def expire_prepares[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    rules: WholeNodeConfig,
    now: StoreTime,
    metrics: PassMetrics,
) raises JobStoreError -> List[JobId]:
    """Ends the prepare of each placed whole-host job whose allocation's
    prepare deadline is at or before `now` (the module header), and answers the
    jobs it ended, in the order of their allocations: a job with a cancel
    intent is cancelled and freed, any other fails its prepare with
    `PrepareCause.Timeout`. A job that moved on between the read and its commit
    (a ready report, a cancel) is left for the next pass, which reads it again.

    Raises the first error of a read, or of a commit that failed for another
    reason than a change to the job; what was committed before it stays."""
    var ended = List[JobId]()
    var allocations = jobs.live_allocations()
    for i in range(len(allocations)):
        ref allocation = allocations[i]
        if not allocation.prepare_deadline:
            continue
        if allocation.prepare_deadline.value() > now:
            continue
        var found = _placed_whole(allocation, jobs.get_job(allocation.job))
        if not found:
            continue
        ref job = found.value()
        try:
            if job.cancel_requested:
                cancel_and_free(jobs, job)
            else:
                _ = _fail_prepare(
                    jobs,
                    job,
                    allocation,
                    PrepareCause.Timeout(),
                    rules,
                    now,
                    metrics,
                )
            ended.append(job.id.copy())
        except e:
            if not (
                e.is_stale()
                or e.is_unexpected_state()
                or e.is_illegal_transition()
            ):
                raise e^
    return ended^
