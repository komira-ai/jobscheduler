# =============================================================================
# held_refusal.mojo: a start a host refused for a reason that is the host's and not
# the job's (design section 6.2): the host is held for maintenance
# (`host-held`: it made nothing for the job and cordons itself), it has no room
# for the job (`no-capacity`), it is still fetching the bundle the job names
# (`bundle-pending`), or its input provider did not mount a source of the job
# within the agent's wait (`input-unavailable: provider-wait`). The job goes
# back to the queue rather than failing (`held_or_end`). An `input-unavailable`
# with any other detail ends the job at once.
#
# The port of crates/js-lease-server/src/job_held.rs.
#
# A placed or starting job with no cancel asked for is requeued in one commit
# (`JobStore.requeue_held`): its allocation is freed, the host is appended to
# the job's held refusals (for `host-held`), capacity refusals (for
# `no-capacity`) or input refusals (for the provider's wait), or to none (for
# `bundle-pending`), the job is kept off the host for `HELD_BAR_NS`, the
# pool's `capacity_refusal_bar_ns`, `BUNDLE_PENDING_BAR_NS` or `INPUT_BAR_NS`,
# and its queue status says why it waits again. Nothing counts a requeue as a
# failure: no start failure is told, no failed prepare is counted and the host
# is not tainted.
#
# A job a host refuses when `MAX_HELD_REQUEUES` held refusals, the pool's
# `capacity_requeues` capacity refusals, or `MAX_INPUT_REQUEUES` input
# refusals already sent it back ends as any refused start ends, with a detail
# that names every host that refused it for that reason (`named`). The three
# counts are kept apart. Bundle-pending refusals are not counted. A cancelled
# job's refusal, and every other code, end the job as before.
#
# Differences from the Rust code:
# - A `Duration` is a number of nanoseconds; `HELD_BAR_NS` is the 3600 s of
#   the agent's `MAX_CORDON_SECS` (that constant lives in js_agent_admin,
#   which this package does not depend on).
# - `held_or_end` answers an `Optional[JobEnd]`, empty for a requeue.
# - `requeues_by_design` lives here and `retry.mojo` imports it.
# =============================================================================

from js_jobs import (
    Exclusion,
    HeldRequeue,
    IdSource,
    JobEnd,
    JobRecord,
    JobState,
    JobStore,
    JobStoreError,
    RequeuedFor,
    StartFailure,
)
from js_jobs._ordered import OrderedMap
from js_sched.queue_status import Outcome, note
from js_state import Store, StoreTime
from js_types import HostId
from js_wire import refusal

from .alloc_history import HistoryBeside
from .limits import JobLimits

# How many times a start a held host refused sends a job back to the queue; the
# refusal after that ends it.
comptime MAX_HELD_REQUEUES: Int = 3

# How long a job is kept off a host that refused its start as held: as long as
# the cordon a held host places on itself and renews (3600 s).
comptime HELD_BAR_NS: UInt64 = 3600 * 1_000_000_000

# How many times a start whose host's input provider did not mount a source in
# time sends a job back to the queue; the refusal after that ends it.
comptime MAX_INPUT_REQUEUES: Int = 3

# How long a job is kept off a host whose input provider did not mount a
# source of it within the agent's wait: 300 s, longer than the agent's default
# wait of 120 s.
comptime INPUT_BAR_NS: UInt64 = 300 * 1_000_000_000

# How long a job is kept off a host that refused its start because it is still
# fetching the job's bundle: 30 s.
comptime BUNDLE_PENDING_BAR_NS: UInt64 = 30 * 1_000_000_000

# The code and the word that name a provider's wait in the detail of the
# refusal that ends a job such refusals sent back too often.
comptime _PROVIDER_WAIT_CODE: StaticString = "input-unavailable: provider-wait"


def provider_wait(detail: String) -> Bool:
    """Whether a refusal's `detail` is a start whose input provider did not
    mount a source within the agent's wait: `input-unavailable`, `: ` and
    `provider-wait`, alone or followed by `:` and the provider's reason. The
    bare code, and `input-unavailable` with any other text after it, is an
    input that is not there, which is the job's own and is not sent back."""
    var first = detail.find(":").or_else(-1)
    if first < 0 or String(detail[byte=:first]) != String(
        refusal.INPUT_UNAVAILABLE
    ):
        return False
    var rest = String(detail[byte = first + 1 :])
    var second = rest.find(":").or_else(-1)
    var word = rest.copy()
    if second >= 0:
        word = String(rest[byte=:second])
    return word == " " + String(refusal.PROVIDER_WAIT)


def requeues_by_design(detail: String) -> Bool:
    """Whether a refusal's `detail` is one of the codes `held_or_end` sends a
    job back to the queue for (`host-held`, `no-capacity`, `bundle-pending`,
    `input-unavailable: provider-wait`), as the agent lists it or as the end of
    a job such refusals sent back too often names it (`named`): the host's word
    that it cannot take the job now, never a sign that it cannot start one."""
    var at = detail.find(":").or_else(-1)
    var code = detail.copy()
    if at >= 0:
        code = String(detail[byte=:at])
    return (
        code == String(refusal.HOST_HELD)
        or code == String(refusal.NO_CAPACITY)
        or code == String(refusal.BUNDLE_PENDING)
        or provider_wait(detail)
    )


def named(code: String, earlier: List[HostId], host: HostId) -> String:
    """The detail of the refusal that ends a job hosts sent back too often:
    `code` and then each host that refused the job for it, `earlier` and then
    `host`, once each in the order each first refused it."""
    var hosts = List[String]()
    for i in range(len(earlier) + 1):
        var each = host.as_str()
        if i < len(earlier):
            each = earlier[i].as_str()
        var seen = False
        for k in range(len(hosts)):
            if hosts[k] == each:
                seen = True
                break
        if not seen:
            hosts.append(each^)
    var out = code + ": "
    for i in range(len(hosts)):
        if i > 0:
            out += ", "
        out += hosts[i]
    return out^


def held_or_end[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    host: HostId,
    job: JobRecord,
    var end: JobEnd,
    limits: JobLimits,
) raises JobStoreError -> Optional[JobEnd]:
    """What becomes of `job`, placed on `host`, whose listed result reads as
    `end`: nothing when `end` is a refusal `host-held`, `no-capacity`,
    `bundle-pending` or `input-unavailable: provider-wait` of a placed or
    starting job with no cancel asked for, which this call sent back to the
    queue (see the module header); otherwise the end to commit, which is `end`
    itself but for the refusal after `MAX_HELD_REQUEUES`,
    `limits.capacity_requeues` or `MAX_INPUT_REQUEUES` requeues for its code,
    which keeps the refusal's start failure and names every host that refused
    the job for that code.

    Raises the error of the clock's read or of the requeue: a row that changed
    since it was read makes it `Stale` (a cancel asked for in between, read by
    the requeue, makes it `IllegalTransition`); nothing is written."""
    if end.tag() != JobEnd.REFUSED:
        return Optional[JobEnd](end^)
    var detail = end.detail().value()
    var failure = end.state().failure().or_else(StartFailure.AgentRefused)
    # Each code that requeues: the list its hosts are counted in with its
    # bound (none for bundle-pending), and how long the refusing host is barred.
    var code = detail.copy()
    var refused: RequeuedFor
    var counted = True
    var earlier = List[HostId]()
    var bound = 0
    var bar: UInt64
    if detail == String(refusal.HOST_HELD):
        refused = RequeuedFor.Held
        earlier = job.held_refusals.copy()
        bound = MAX_HELD_REQUEUES
        bar = HELD_BAR_NS
    elif detail == String(refusal.NO_CAPACITY):
        refused = RequeuedFor.Capacity
        earlier = job.capacity_refusals.copy()
        bound = limits.capacity_requeues
        bar = limits.capacity_refusal_bar_ns
    elif detail == String(refusal.BUNDLE_PENDING):
        refused = RequeuedFor.BundlePending
        counted = False
        bar = BUNDLE_PENDING_BAR_NS
    elif provider_wait(detail):
        code = String(_PROVIDER_WAIT_CODE)
        refused = RequeuedFor.Input
        earlier = job.input_refusals.copy()
        bound = MAX_INPUT_REQUEUES
        bar = INPUT_BAR_NS
    else:
        return Optional[JobEnd](end^)
    var requeued = job.state == JobState.Placed or job.state == JobState.Starting
    if not requeued or job.cancel_requested:
        return Optional[JobEnd](end^)
    if counted and len(earlier) >= bound:
        return Optional[JobEnd](JobEnd.refused(failure, named(code, earlier, host)))
    var until = jobs.now().saturating_add(bar)
    var prepare_bars = OrderedMap[HostId, Exclusion]()
    for i in range(len(job.prepare_bars)):
        _ = prepare_bars.insert(
            job.prepare_bars.key_at(i), job.prepare_bars.value_at(i)
        )
    # A bar on the host the job is placed on no longer holds, or holds only as
    # a back-off: the refusal's bar replaces it, unless it is a bar that still
    # ends later.
    var later = Exclusion.until(until)
    var barred = prepare_bars.get(host)
    if barred and barred.value().is_until():
        var ends = barred.value().ends().value()
        if ends > until:
            later = Exclusion.until(ends)
    _ = prepare_bars.insert(host.copy(), later)
    var whole_host = job.spec.needs.is_whole_host()
    var outcome: Outcome
    if refused == RequeuedFor.Held:
        outcome = Outcome.HeldRequeued(host.copy(), whole_host)
    elif refused == RequeuedFor.Capacity:
        outcome = Outcome.CapacityRequeued(host.copy())
    elif refused == RequeuedFor.BundlePending:
        outcome = Outcome.BundlePendingRequeued(host.copy(), whole_host)
    else:
        outcome = Outcome.InputRequeued(host.copy(), whole_host)
    var requeue = HeldRequeue(
        refused, prepare_bars^, note(outcome, job.queue.code())
    )
    var beside = HistoryBeside(Optional[JobRecord](job.copy()))
    _ = jobs.requeue_held(job.id, requeue^, beside)
    return Optional[JobEnd]()
