# =============================================================================
# loss_more.mojo: the other ways a job becomes lost (design section 6.3): the
# host comes back and does not list the job, the host is silent past the limit
# its welcome carried, and an operator's settlement of one absent host.
#
# The port of the rest of crates/js-lease-server/src/job_loss.rs:
# `lose_unlisted` (the second way), `lose_silent` (the third), `live`,
# `Settlement` and `settle_absent`.
#
# The second way: on the first job listing of a host after its hello, each of
# its jobs that is starting or running and that the listing neither lists nor
# retires is lost, or retried when its retry policy leaves another attempt,
# in one commit with its allocation's move to releasing. A placed job the
# listing omits is not lost: its start is due again.
#
# The third way: a host whose `node/` row was last heard (a hello or an applied
# beat) its row's silence limit or more before the pass's `now` has each of its
# placed, starting and running jobs ended as lost with the cause
# `LostCause.HostSilent`, its allocation moved to releasing in the same commit.
# The silence counts from the later of the row's last hearing and `floor`. Such
# a job is never retried, and its allocation is not freed. Each end is
# conditional on the host's row at the version read: a beat that lands in
# between makes it a conflict that ends nothing more on the host.
#
# Differences from the Rust code:
# - `held`, the ids a host's listing named, is a `List[String]`, not a
#   `BTreeSet<&str>`.
# - The `MetricsSink` is a `PassMetrics`, the last argument.
# - `Settlement` is a tagged struct (`present`, `nothing_held`, `lost`) read
#   through `is_present`, `is_nothing_held`, `is_lost` and `lost_ids`.
# - A `Duration` is a number of nanoseconds; the limit of a row, in
#   milliseconds, is converted saturating.
# =============================================================================

from js_jobs import (
    AllocationRecord,
    IdSource,
    JobEnd,
    JobId,
    JobRecord,
    JobState,
    JobStore,
    JobStoreError,
    LostCause,
)
from js_jobs._ordered import OrderedSet
from js_state import Store, StoreTime, Version
from js_types import HostId

from .loss import lose_each
from .metrics import PassMetrics
from .retry import end_or_retry


def _held_names(held: List[String], id: JobId) -> Bool:
    """Whether the host's listing named the job `id`."""
    var name = id.as_str()
    for i in range(len(held)):
        if held[i] == name:
            return True
    return False


def lose_unlisted[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    host: HostId,
    held: List[String],
    metrics: PassMetrics,
) raises JobStoreError -> List[JobId]:
    """The jobs of `host` that are starting or running and that its listing
    `held` (the ids the host listed or retired) does not name, each lost, or
    retried when its retry policy leaves another attempt, in one commit with
    its allocation's move to releasing (the second way); the lost ones are
    returned in id order. Called on the first listing of the host after its
    hello. Each job it loses or retries is told to `metrics` as its commit
    lands.

    Raises the first error of a read or a commit; what was committed before it
    stays, and the host's next listing is the first again."""
    var lost = List[JobId]()
    var live_jobs = jobs.live_on(host)
    for i in range(len(live_jobs)):
        ref entry = live_jobs[i]
        if not entry.job:
            continue
        ref job = entry.job.value()
        var ran = job.state == JobState.Starting or job.state == JobState.Running
        if not ran or _held_names(held, entry.allocation.job):
            continue
        var settled = end_or_retry(jobs, job, JobEnd.lost(), metrics)
        if settled.is_ended():
            metrics.job_lost()
            lost.append(entry.allocation.job.copy())
    return lost^


def live(job: JobRecord) -> Bool:
    """Whether `job` is placed, starting or running: one the third way ends."""
    return (
        job.state == JobState.Placed
        or job.state == JobState.Starting
        or job.state == JobState.Running
    )


def _limit_ns(limit_ms: UInt64) -> UInt64:
    """`limit_ms` milliseconds in nanoseconds, saturating."""
    if limit_ms > UInt64.MAX // 1_000_000:
        return UInt64.MAX
    return limit_ms * 1_000_000


@fieldwise_init
struct _Silent(Copyable, Movable):
    """A host read silent, with the version of its row."""

    var host: HostId
    var version: Version


def lose_silent[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    floor: StoreTime,
    now: StoreTime,
    metrics: PassMetrics,
) raises JobStoreError -> List[JobId]:
    """Ends as lost, with the cause `LostCause.HostSilent` and no retry, each
    placed, starting or running job with a live allocation on a host silent
    for its row's own limit or longer at `now` (the third way), each in one
    commit with its allocation's move to releasing, conditional on the host's
    row at the version read; returns the jobs it ended, host by host in host
    order and each host's in id order. The limit is the one the row holds
    (`NodeRecord.silence_limit_ms`), the one the host's welcome carried; a host
    whose row holds none is never judged silent. A host is silent when the
    later of its row's `heard_at` and `floor` is its limit or more before
    `now`; a host with no readable row is not judged. A beat that lands on a
    host's row before one of its ends commits leaves that job and the host's
    later ones as they are; a job another writer moved or ended in between
    keeps what it has. Each job it ends is told to `metrics` as its commit
    lands.

    Raises the first error of a read, or of a commit that failed for another
    reason than a change to the job or the host's row; what was committed
    before it stays."""
    var holding = OrderedSet[HostId]()
    var allocations = jobs.live_allocations()
    for i in range(len(allocations)):
        _ = holding.insert(allocations[i].host.copy())
    var read = jobs.nodes()
    var silent = List[_Silent]()
    for i in range(len(read.rows)):
        ref row = read.rows[i]
        if not holding.contains(row.record.host):
            continue
        if not row.record.silence_limit_ms:
            continue
        var limit = _limit_ns(row.record.silence_limit_ms.value())
        var heard = row.record.heard_at
        if floor > heard:
            heard = floor
        if heard.saturating_add(limit) <= now:
            silent.append(_Silent(row.record.host.copy(), row.version))
    var lost = List[JobId]()
    for i in range(len(silent)):
        var guarded = jobs.guarded(silent[i].host.copy(), silent[i].version)
        var entries = jobs.live_on(silent[i].host)
        var moved = False
        for j in range(len(entries)):
            if moved:
                break
            ref entry = entries[j]
            if not entry.job:
                continue
            ref job = entry.job.value()
            if not live(job):
                continue
            try:
                var ended = guarded.end_job(job.id, JobEnd.host_silent())
                if (
                    ended.lost_cause
                    and ended.lost_cause.value() == LostCause.HostSilent
                ):
                    metrics.job_lost()
                    lost.append(job.id.copy())
            except e:
                if e.is_node_moved():
                    # The host was heard since its row was read: it is not
                    # silent.
                    moved = True
                elif not (e.is_illegal_transition() or e.is_stale()):
                    raise e^
    return lost^


struct Settlement(Copyable, Equatable, Movable, Writable):
    """What an operator's settlement of one host found (`settle_absent`)."""

    comptime _PRESENT: UInt8 = 0
    comptime _NOTHING_HELD: UInt8 = 1
    comptime _LOST: UInt8 = 2

    var _tag: UInt8
    var _lost: List[JobId]

    def __init__(out self, tag: UInt8, var lost: List[JobId]):
        """A settlement of the kind `tag` that lost `lost`."""
        self._tag = tag
        self._lost = lost^

    @staticmethod
    def present() -> Self:
        """The host has a `node/` row: it is not absent, and nothing was
        settled."""
        return Self(Self._PRESENT, List[JobId]())

    @staticmethod
    def nothing_held() -> Self:
        """The host has no row and holds no live allocation: nothing to
        settle."""
        return Self(Self._NOTHING_HELD, List[JobId]())

    @staticmethod
    def lost(var ids: List[JobId]) -> Self:
        """The host had no row; these of its jobs were lost (a job retried is
        not among them)."""
        return Self(Self._LOST, ids^)

    def is_present(self) -> Bool:
        """Whether the host has a row."""
        return self._tag == Self._PRESENT

    def is_nothing_held(self) -> Bool:
        """Whether the host has no row and holds nothing."""
        return self._tag == Self._NOTHING_HELD

    def is_lost(self) -> Bool:
        """Whether the host had no row and its jobs were settled."""
        return self._tag == Self._LOST

    def lost_ids(self) -> List[JobId]:
        """The jobs lost (empty for the other two kinds)."""
        return self._lost.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self._lost == other._lost

    def write_to(self, mut writer: Some[Writer]):
        """Writes the kind and how many jobs were lost."""
        if self._tag == Self._PRESENT:
            writer.write("Present")
        elif self._tag == Self._NOTHING_HELD:
            writer.write("NothingHeld")
        else:
            writer.write("Lost(", len(self._lost), ")")


def settle_absent[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], host: HostId, metrics: PassMetrics
) raises JobStoreError -> Settlement:
    """An operator's settlement of `host` alone, whatever the brake reads: when
    the host has no `node/` row, each of its live allocations is settled as the
    pass settles an absent host's, through the view guarded on the row being
    absent, and each job lost or retried is told to `metrics`. A host with a
    row is `Settlement.present()` and nothing is written.

    Raises the first error of a read or a commit, `node_moved` when the host's
    row came back during the settlement (what was committed before it stays,
    and the host's first listing judges the rest)."""
    if jobs.read_node(host):
        return Settlement.present()
    var entries = jobs.live_on(host)
    var live_allocations = List[AllocationRecord]()
    for i in range(len(entries)):
        live_allocations.append(entries[i].allocation.copy())
    if len(live_allocations) == 0:
        return Settlement.nothing_held()
    var lost = List[JobId]()
    lose_each(jobs.guarded_absent(host.copy()), live_allocations, metrics, lost)
    return Settlement.lost(lost^)
