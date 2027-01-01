# =============================================================================
# loss.mojo: how a job becomes lost when the provider reads its host absent
# (design section 6.3, the first of its three ways), and the brake on mass
# absence.
#
# The port of the first way of crates/js-lease-server/src/job_loss.rs:
# `Seen`, `RowRead`, the observer trait (`Observe`), `AbsentPass`, `brakes`,
# `lose_absent` and `lose_each`, which `settle_absent` (loss_more.mojo) calls
# too.
#
# The provider's word is read from the store's rows, so every server that
# claims the pass reads it alike: a host that holds a live allocation and has
# no `node/<host>` row is absent. Every live (booked or releasing) allocation
# on a host the observer reads absent is freed for `Freed.ProviderAbsent`, and
# its job, when it has not ended, becomes lost in the same commit; a job whose
# policy retries a lost host is queued again instead (`next`, `retry`). Each of
# those commits also checks that the host's row is as the pass read it (still
# absent), so a hello of the host that lands meanwhile makes the settlement a
# conflict: what the conflicting commit would have changed is kept, and so is
# every allocation of the host after it. A job with a cancel intent is lost
# too, not cancelled. An unknown read and a read that failed change nothing.
# When `brakes` holds for the hosts read absent, nothing is settled.
#
# Differences from the Rust code:
# - `lose_unlisted` (the second way), `lose_silent` (the third) and
#   `settle_absent` (an operator's settlement of one host) are in
#   loss_more.mojo.
# - The `MetricsSink` is a `PassMetrics` (metrics.mojo), the last argument of
#   `lose_absent`: it is told how many hosts the brake held (0 when it did not)
#   and each job lost or retried. The `tracing` error line of the brake is not
#   written: the hosts it held are returned in `AbsentPass.braked`.
# - `Observe` is the trait `HostObserver`; its `observe` raises where Rust's
#   returns `Err(String)`: an error counts as `Seen.Unknown`. `RowRead` is a
#   struct (`row`, `failed`) where Rust's is a `Result<Option<NodeRow>, ..>`.
# - The settlement of a host is made through a view the pass builds when it
#   settles (`guarded` at the row's version, or `guarded_absent`), as the view
#   holds only the host and the version it was read at.
# =============================================================================

from js_jobs import (
    AllocationRecord,
    IdSource,
    JobEnd,
    JobId,
    JobStore,
    JobStoreError,
    NodeRow,
)
from js_jobs._log import LogField, LogLevel, LogSink
from js_jobs._ordered import OrderedSet
from js_state import Store, Version
from js_types import HostId

from .alloc import Freed, free_allocation, lose_on_absent
from .metrics import PassMetrics
from .retry import next, retry


@fieldwise_init
struct Seen(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What the machine provider reads of a host (design section 6.3)."""

    var _v: UInt8

    # The host is there.
    comptime Present = Seen(_v=0)
    # The provider says the host is gone: an explicit not-found, or the host
    # removed.
    comptime Absent = Seen(_v=1)
    # The provider cannot say.
    comptime Unknown = Seen(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the reading."""
        if self._v == 0:
            writer.write("Present")
        elif self._v == 1:
            writer.write("Absent")
        else:
            writer.write("Unknown")


struct RowRead(Copyable, Movable):
    """The row of a host as the job pass read it: the row with its version, or
    none, or `failed` for a read that failed (a row this build cannot read
    included)."""

    # The row; nothing for a host with none, and for a failed read.
    var row: Optional[NodeRow]
    # Whether the read failed.
    var failed: Bool

    def __init__(out self, var row: Optional[NodeRow], failed: Bool):
        """A read of a host's row."""
        self.row = row^
        self.failed = failed


trait HostObserver:
    """Where the job pass reads what the provider says of a host."""

    def observe(self, host: HostId, row: RowRead) raises -> Seen:
        """What the provider reads of `host` now, given `row`, the host's
        `node/` row as the pass read it; an error is a read that failed, which
        counts as `Seen.Unknown`."""
        ...


struct AbsentPass(Copyable, Equatable, Movable, Writable):
    """What the first way did in one pass."""

    # The jobs it made lost.
    var lost: List[JobId]
    # The hosts read absent whose allocations the brake kept (`brakes`), in id
    # order: empty unless it held.
    var braked: List[HostId]

    def __init__(out self):
        """A pass that did nothing."""
        self.lost = List[JobId]()
        self.braked = List[HostId]()

    def __init__(out self, var lost: List[JobId], var braked: List[HostId]):
        """A pass of what it lost and what it held."""
        self.lost = lost^
        self.braked = braked^

    def __eq__(self, other: Self) -> Bool:
        return self.lost == other.lost and self.braked == other.braked

    def write_to(self, mut writer: Some[Writer]):
        """Writes how many jobs were lost and hosts held."""
        writer.write(
            "AbsentPass { lost: ",
            len(self.lost),
            ", braked: ",
            len(self.braked),
            " }",
        )


def brakes(absent: Int, holding: Int) -> Bool:
    """Whether a pass that read `absent` hosts absent, of the `holding` hosts
    that hold a live allocation, holds its settlement (the brake): more than
    one host, and more than half of `holding`. One absent host is the case the
    settlement exists for, and on a farm of one host it is the only one;
    exactly half of an even farm is not held, so of two hosts one may be
    settled and both are held."""
    return absent > 1 and absent * 2 > holding


@fieldwise_init
struct _Absent(Copyable, Movable):
    """A host read absent, with the version of its row (none: no row)."""

    var host: HostId
    var version: Optional[Version]


def _absent_of[
    S: Store, I: IdSource, O: HostObserver
](jobs: JobStore[S, I], observer: O, host: HostId) -> Optional[_Absent]:
    """The host `host` with the guard its settlement is made under when
    `observer` reads it absent; nothing when it is not read absent, or its row
    could not be read."""
    var row = RowRead(Optional[NodeRow](), True)
    try:
        row = RowRead(jobs.read_node(host), False)
    except:
        pass
    var seen = Seen.Unknown
    try:
        seen = observer.observe(host, row)
    except:
        pass
    if seen != Seen.Absent or row.failed:
        return Optional[_Absent]()
    var version = Optional[Version]()
    if row.row:
        version = Optional[Version](row.row.value().version)
    return Optional[_Absent](_Absent(host.copy(), version^))


def _view_of[
    S: Store, I: IdSource
](jobs: JobStore[S, I], absent: _Absent) -> JobStore[S, I]:
    """The view of `jobs` the allocations of `absent` are settled through:
    every write checks the host's row is as read (at its version, or absent)."""
    if absent.version:
        return jobs.guarded(absent.host.copy(), absent.version.value())
    return jobs.guarded_absent(absent.host.copy())


def lose_each[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    allocations: List[AllocationRecord],
    metrics: PassMetrics,
    mut lost: List[JobId],
) raises JobStoreError:
    """Loses or retries the job of each of `allocations`, all on one host,
    through `jobs` (the host's guarded view), adding each job it made lost to
    `lost` and telling `metrics` each job lost or retried (a loss whose retry
    policy had no attempt left too). Raises the first error of a read or a commit, `node_moved`
    included."""
    for i in range(len(allocations)):
        ref allocation = allocations[i]
        var job = jobs.get_job(allocation.job)
        var exhausted = False
        if job:
            var following = next(job.value(), JobEnd.lost())
            if following.is_retry:
                _ = retry(
                    jobs,
                    job.value(),
                    JobEnd.lost(),
                    following.wait_ns,
                    metrics,
                )
                _ = free_allocation(jobs, allocation.job, Freed.ProviderAbsent)
                continue
            exhausted = following.exhausted
        var ended = lose_on_absent(jobs, allocation.job)
        if ended:
            metrics.job_lost()
            if exhausted:
                metrics.attempts_exhausted()
            lost.append(ended.value().id.copy())


def lose_absent[
    S: Store, I: IdSource, O: HostObserver
](
    jobs: JobStore[S, I],
    observer: O,
    metrics: PassMetrics,
    log: LogSink = LogSink(),
) raises JobStoreError -> AbsentPass:
    """Settles the live allocations of each host `observer` reads absent, one
    commit per allocation (two for a job it retries: the retry, then the free),
    unless the brake holds, and returns what it did. Each host that holds a
    live allocation is read once, its row first, and every host is read before
    any is settled; only `Seen.Absent` of a row that could be read changes
    anything, and every commit for the host checks its row is still as read (at
    its version, or absent). A commit that finds the row moved ends the host's
    settlement for this pass and loses nothing more of it; the other hosts are
    settled as usual. When `brakes` holds for the hosts read absent, nothing is
    settled: the hosts are returned in `AbsentPass.braked`. `metrics` is told
    how many hosts the brake held (0 when it did not), and each job lost or
    retried as its commit lands, with a loss whose retry policy had no attempt
    left. A pass the brake holds says so to `log` at error level, naming the
    hosts.

    Raises the first error of a read or a commit, other than the moved row;
    what was committed before it stays, and the next pass reads the host
    again."""
    var live = jobs.live_allocations()
    var hosts = OrderedSet[HostId]()
    for i in range(len(live)):
        _ = hosts.insert(live[i].host.copy())
    var holding = len(hosts)
    var absent = List[_Absent]()
    var names = hosts.keys()
    for i in range(len(names)):
        var found = _absent_of(jobs, observer, names[i])
        if found:
            absent.append(found.take())
    if brakes(len(absent), holding):
        var braked = List[HostId]()
        for i in range(len(absent)):
            braked.append(absent[i].host.copy())
        var named = String("[")
        for i in range(len(braked)):
            if i > 0:
                named += ", "
            named += '"' + braked[i].as_str() + '"'
        named += "]"
        var fields = List[LogField]()
        fields.append(LogField(String("absent"), String(len(braked))))
        fields.append(LogField(String("holding"), String(holding)))
        fields.append(LogField(String("hosts"), named^))
        log.say_fields(
            LogLevel.Error,
            "most hosts that hold allocations have no node row: the store's rows are wrong, not the hosts, so no job is ended for absence; settle a host that is gone with POST /v1/hosts/{host}/absent/settle",
            fields,
        )
        metrics.absent_brake(len(braked))
        return AbsentPass(List[JobId](), braked^)
    metrics.absent_brake(0)
    var lost = List[JobId]()
    for i in range(len(absent)):
        ref settling = absent[i]
        var view = _view_of(jobs, settling)
        var on_host = List[AllocationRecord]()
        for j in range(len(live)):
            if live[j].host == settling.host:
                on_host.append(live[j].copy())
        try:
            lose_each(view, on_host, metrics, lost)
        except e:
            # The host's row came back while its jobs were settled; the rest
            # are kept.
            if not e.is_node_moved():
                raise e^
    return AbsentPass(lost^, List[HostId]())
