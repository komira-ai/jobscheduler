# =============================================================================
# orphans.mojo: the jobs a host lists that the store holds no record of (its
# orphans), and the guard against a store that lost its tables (design section
# 8, rows 8 and 37).
#
# The port of crates/js-lease-server/src/orphans.rs: `Judged`, `Listing`,
# `held`, `judge` and the private `expired`.
#
# A listed job the store holds no live allocation of on the host is judged by
# what the store records of it (`per_job`): its end, its cancel, or the end of
# the host's attempt and a later one is a reason to stop it. Nothing recorded
# is no reason: a server that came up on an empty, restored or older table
# would otherwise tell every host to stop every job it runs within one
# heartbeat. So such a job is an orphan of the host, not a stop:
#
# - Named and kept. The reply names it in `unknown_jobs` and the host keeps
#   running it. The host's row keeps it with the time a beat first listed it
#   (`Orphan`, `held`), so its age is the same on every server over the store.
#   A job that has ended on the host (its result is listed) is no orphan.
# - Ended only after a bound, one at a time. The orphan listed longest, once
#   listed for longer than `JobLimits.orphan_after_ns`, is told to stop with
#   `StopReason.OrphanExpired`, one orphan of a host at a time.
# - An operator's verb. An orphan the operator ended (`end_asked`) is told to
#   stop with `StopReason.Operator` on every beat until it is no longer listed.
# - The guard. When more than half of what a host lists is orphans, the host
#   is told to stop nothing but the orphans an operator ended; the beat is
#   counted (`unknown_listing_guarded`), and no orphan is ended at the bound
#   either. A host with one job, an orphan, is guarded too.
#
# Differences from the Rust code:
# - Public here: Mojo has no crate privacy.
# - `held` answers a `HeldOrphans` where Rust answers a tuple; `held` and
#   `judge` take a `JobStore[S, I]` where Rust takes the server's job store.
# - A `Duration` is `UInt64` nanoseconds (`JobLimits.orphan_after_ns`).
# - `judge` counts through a `PassMetrics` (metrics.mojo), passed after the
#   host; the `tracing` warning (the orphans found) and error (the guard
#   holding a beat that found orphans) lines of Rust are not written. The Rust
#   tests assert none of them.
# - The maps are `js_jobs._ordered.OrderedMap`, the type of `NodeState.orphans`.
# =============================================================================

from js_jobs import IdSource, JobStore, JobStoreError, Orphan
from js_jobs._ordered import OrderedMap
from js_state import Store, StoreTime
from js_types import HostId
from js_wire import StopReason

from .limits import JobLimits
from .metrics import PassMetrics


struct Judged(Copyable, Movable):
    """What a heartbeat's listing decided beside the store's live allocations:
    the stops of listed jobs the host holds no live allocation for, each with
    its reason, and whether the guard holds every other stop of the host. The
    default decides nothing: a reply built again from the rows alone sends only
    what the live allocations say."""

    # The listed jobs the host is told to stop that it holds no live
    # allocation for, by job id: each one the store records a reason for, and
    # the orphan ended now, if any.
    var stops: OrderedMap[String, StopReason]
    # Whether more than half of the host's listing is orphans: then the host is
    # told to stop nothing but the orphans an operator ended.
    var guarded: Bool

    def __init__(out self):
        """Decides nothing: no stop and no guard (Rust's `Default`)."""
        self.stops = OrderedMap[String, StopReason]()
        self.guarded = False

    def __init__(
        out self, var stops: OrderedMap[String, StopReason], guarded: Bool
    ):
        """A decision of `stops`, guarded or not."""
        self.stops = stops^
        self.guarded = guarded

    def same_as(self, other: Judged) -> Bool:
        """Whether `other` holds the same stops and the same guard."""
        if self.guarded != other.guarded or len(self.stops) != len(other.stops):
            return False
        for i in range(len(self.stops)):
            var found = other.stops.get(self.stops.key_at(i))
            if not found or found.value() != self.stops.value_at(i):
                return False
        return True


struct Listing(Copyable, Movable):
    """What `judge` reads of a listing besides the host's orphans."""

    # How many jobs the host listed.
    var listed: Int
    # The listed jobs the store holds no live allocation of on the host and
    # records a reason to stop, each with it.
    var stopped: OrderedMap[String, StopReason]

    def __init__(
        out self, listed: Int, var stopped: OrderedMap[String, StopReason]
    ):
        """A listing of `listed` jobs of which `stopped` are stopped for a
        record."""
        self.listed = listed
        self.stopped = stopped^


struct HeldOrphans(Copyable, Movable):
    """The orphans a host's row keeps after a listing (`held`)."""

    # The orphans, by job id, each with the time a beat first listed it.
    var orphans: OrderedMap[String, Orphan]
    # The store's time the listing was read at; none when it had no orphan.
    var at: Optional[StoreTime]

    def __init__(
        out self,
        var orphans: OrderedMap[String, Orphan],
        at: Optional[StoreTime],
    ):
        """The orphans of a listing read at `at`."""
        self.orphans = orphans^
        self.at = at.copy()


def held[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    before: OrderedMap[String, Orphan],
    unknown: OrderedMap[String, Bool],
) raises JobStoreError -> HeldOrphans:
    """The orphans of the host the listing came from, with `before` the ones
    its row held: every listed job of `unknown` that has not ended on the host,
    with the time a beat first listed it (`before`'s, or the store's time now
    for one first listed by this beat) and whether an operator asked to end
    it. An orphan no longer listed is dropped. The store's clock is read only
    when the listing has an orphan; none when it had none. Raises the
    `JobStoreError` of the read of the store's clock."""
    var running = List[String]()
    for i in range(len(unknown)):
        if not unknown.value_at(i):
            running.append(unknown.key_at(i))
    if len(running) == 0:
        return HeldOrphans(
            OrderedMap[String, Orphan](), Optional[StoreTime]()
        )
    var now = jobs.now()
    var orphans = OrderedMap[String, Orphan]()
    for i in range(len(running)):
        var known = before.get(running[i])
        if known:
            _ = orphans.insert(running[i].copy(), known.take())
        else:
            _ = orphans.insert(
                running[i].copy(), Orphan(first_seen=now, end_asked=False)
            )
    return HeldOrphans(orphans^, Optional[StoreTime](now))


def _expired(
    orphans: OrderedMap[String, Orphan], now: StoreTime, after_ns: UInt64
) -> Optional[String]:
    """The orphan of `orphans` listed longest (the lowest id among those first
    listed together) when it has been listed for `after_ns` or longer at `now`
    and no operator ended it; none otherwise."""
    var oldest = Optional[String]()
    var seen = StoreTime.ZERO
    for i in range(len(orphans)):
        var orphan = orphans.value_at(i)
        if orphan.end_asked:
            continue
        # Keys come in order, so a later orphan wins only by an earlier time.
        if not oldest or orphan.first_seen < seen:
            oldest = Optional[String](orphans.key_at(i))
            seen = orphan.first_seen
    if oldest and now.since(seen) >= after_ns:
        return oldest
    return Optional[String]()


def judge(
    host: HostId,
    metrics: PassMetrics,
    limits: JobLimits,
    listing: Listing,
    orphans: OrderedMap[String, Orphan],
    before: OrderedMap[String, Orphan],
    now: Optional[StoreTime],
) -> Judged:
    """What the listing of `host` decided (`Judged`), with `orphans` its
    orphans as `held` gave them, read at `now`, and `before` the ones its row
    held: the guard is up when more than half of the listing is orphans; the
    stops are then the orphans an operator ended alone, and otherwise those,
    every job of `listing.stopped`, and the orphan listed longest once it is
    past `limits.orphan_after_ns` (one at a time). The orphans this beat found
    first are counted, and a beat the guard holds is counted."""
    var guarded = len(orphans) * 2 > listing.listed
    var found = 0
    for i in range(len(orphans)):
        if not before.contains(orphans.key_at(i)):
            found += 1
    if found > 0:
        metrics.unknown_jobs_found(host, found)
    if guarded:
        metrics.unknown_listing_guarded(host)
    var stops = OrderedMap[String, StopReason]()
    for i in range(len(orphans)):
        if orphans.value_at(i).end_asked:
            _ = stops.insert(orphans.key_at(i), StopReason.Operator)
    if guarded:
        return Judged(stops^, guarded)
    for i in range(len(listing.stopped)):
        _ = stops.insert(listing.stopped.key_at(i), listing.stopped.value_at(i))
    if now:
        var job = _expired(orphans, now.value(), limits.orphan_after_ns)
        if job:
            _ = stops.insert(job.take(), StopReason.OrphanExpired)
    return Judged(stops^, guarded)
