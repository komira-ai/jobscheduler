# =============================================================================
# jobs_retry.mojo: the queued jobs a pass may place now, and the hosts each may
# go to, for a job retried after an attempt that ended in a way that retries.
#
# The port of crates/js-sched-placer/src/jobs_retry.rs.
#
# A pass offers a queued job (`placeable`) only when its backoff has ended (the
# time its retry made its next attempt placeable, on the store's clock, is at or
# before the pass's time; a job never retried has none) and the allocation of
# its previous attempt is freed (the job holds no live allocation). A host that
# held one of the job's earlier attempts takes a later one only if its agent
# reports `start-fence`: the job is offered with each such host that does not
# report it (or is not open now) barred for life, beside the bars its row holds;
# the bar is the pass's own and the row is not written. The jobs are offered in
# the queue's order at the pass's time (`queue_order_at`); a queue holding a job
# older than `MAX_AGE_NS` is ordered again at the pass.
#
# Differences from Rust:
#
#   - `Cow<[JobRecord]>` is `Placeable`: `jobs` is always a list of its own
#     and `changed` is False where Rust returned `Cow::Borrowed` (the queue
#     unchanged, in the order it came) and True for `Cow::Owned`.
#   - The sort is a stable merge sort over the indices of the ready jobs
#     (`Vec::sort_by` is stable); the hosts that report `start-fence` and the
#     jobs of the live allocations are sorted `List`s read once.
# =============================================================================

from js_jobs import AllocationRecord, Exclusion, JobId, JobRecord, MAX_AGE_NS, queue_order_at
from js_sched.ordered import OrderedMap, set_contains, set_insert
from js_state import StoreTime
from js_types import HostId
from js_types.sched import FarmTime

from .room import OpenHost
from .whole_jobs import farm_of, store_of


@fieldwise_init
struct Placeable(Copyable, Movable):
    """The jobs a pass may place: in the queue's order at the pass's time, with
    the bars of the pass. `changed` is False when the queue came back as it was
    (no job held back, barred or aged); `jobs` is then a copy of it."""

    # The jobs a pass may place.
    var jobs: List[JobRecord]
    # False: the queue came back unchanged (Rust `Cow::Borrowed`).
    var changed: Bool


def _waiting(job: JobRecord, held: List[JobId], now: FarmTime) -> Bool:
    """Whether `job` waits for its backoff to end, or holds a live
    allocation."""
    var backoff = job.attempt.retry_not_before()
    var late = Bool(backoff) and farm_of(backoff.value()) > now
    return late or set_contains(held, job.id)


def _unfenced(job: JobRecord, fenced: List[HostId]) -> List[HostId]:
    """The hosts that held an earlier attempt of `job` and do not report
    `start-fence`, in host order."""
    var out = List[HostId]()
    var hosts = job.attempt.hosts()
    for i in range(len(hosts)):
        var host = hosts.key_at(i)
        if not set_contains(fenced, host):
            out.append(host^)
    return out^


def _stable_order(ready: List[JobRecord], at: StoreTime) -> List[Int]:
    """The indices of `ready` in `queue_order_at` order; jobs that compare
    equal keep their place."""
    var order = List[Int]()
    for i in range(len(ready)):
        order.append(i)
    var width = 1
    while width < len(order):
        var merged = List[Int]()
        var start = 0
        while start < len(order):
            var mid = min(start + width, len(order))
            var end = min(start + 2 * width, len(order))
            var left = start
            var right = mid
            while left < mid and right < end:
                if queue_order_at(ready[order[right]], ready[order[left]], at) < 0:
                    merged.append(order[right])
                    right += 1
                else:
                    merged.append(order[left])
                    left += 1
            while left < mid:
                merged.append(order[left])
                left += 1
            while right < end:
                merged.append(order[right])
                right += 1
            start = end
        order = merged^
        width *= 2
    return order^


def placeable(
    queued: List[JobRecord],
    live: List[AllocationRecord],
    open: OrderedMap[HostId, OpenHost],
    now: FarmTime,
) -> Placeable:
    """The jobs of `queued`, in the queue's order at `now` (`queue_order_at`),
    that a pass at `now` may place, over `live` (every live allocation) and
    `open` (the hosts that may take a job now): each whose backoff has ended
    and whose previous allocation is freed, with each host that held an earlier
    attempt and does not report `start-fence` barred for life. `queued` itself
    (`changed` False) when it holds no job that is held back or barred so, nor
    one older than `MAX_AGE_NS`: a job never retried is neither of the first
    two."""
    var held = List[JobId]()
    for allocation in live:
        _ = set_insert(held, allocation.job.copy())
    var fenced = List[HostId]()
    for i in range(len(open)):
        if open.value_at(i).start_fence:
            fenced.append(open.key_at(i))
    var at = store_of(now)
    var any_changed = False
    for job in queued:
        if (
            _waiting(job, held, now)
            or len(_unfenced(job, fenced)) > 0
            or at.since(job.submitted_at) > MAX_AGE_NS
        ):
            any_changed = True
            break
    if not any_changed:
        return Placeable(queued.copy(), False)
    var ready = List[JobRecord]()
    for job in queued:
        if _waiting(job, held, now):
            continue
        var offered = job.copy()
        var barred = _unfenced(job, fenced)
        for host in barred:
            _ = offered.prepare_bars.insert(host.copy(), Exclusion.for_life())
        ready.append(offered^)
    var out = List[JobRecord]()
    var order = _stable_order(ready, at)
    for k in range(len(order)):
        out.append(ready[order[k]].copy())
    return Placeable(out^, True)
