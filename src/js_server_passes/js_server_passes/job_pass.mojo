# =============================================================================
# pass.mojo: the job pass of the tick: the half of a job's life that only time
# and host presence drive (design section 6.1, "the one place time acts").
#
# The port of crates/js-lease-server/src/job_pass.rs. `run` is one pass over
# the job and allocation tables, in the order of section 6.1:
#
# 1. End what ran out of time. First the prepares (`expire_prepares`): a placed
#    whole-host job whose host did not report ready by the allocation's prepare
#    deadline fails its prepare, going back to queued or, after `max_replace`
#    of them, failing to start with `exclusive-not-ready`, its allocation freed
#    in the same commit. Then (`expire`): a queued job past its pool's
#    `max_queue_wait` fails to start with `no-capacity`; a placed or starting
#    job past its pool's `start_timeout` fails to start with `start-timeout`,
#    or is queued for its next attempt when its retry policy leaves one, its
#    allocation moving to releasing in the same commit. Then the retention
#    sweep deletes each ended job past its retention end with its result
#    (`JobStore.tick`); a job that has not ended is never deleted.
# 2. Settle allocations (`lose_absent`): each host that holds a live allocation
#    is read once, from its `node/` row; a host that has none has its
#    allocations freed and its jobs lost, or queued for their next attempt when
#    their retry policy leaves one, each in a commit that checks the row is
#    still absent. Every host is read before any is settled: when more than one
#    host, and more than half of the hosts that hold a live allocation, read
#    absent, the pass settles none of them (the brake).
# 3. End the jobs of a host silent past the limit (`lose_silent`): a host whose
#    `node/` row was last heard the limit the row holds or more before `now`
#    has its placed, starting and running jobs ended as lost, with the cause
#    `host-silent` and no retry. It comes after the second step, so a host both
#    absent and silent is settled as absent.
#
# After a pass that succeeded, the server deletes the usage history rows the
# frees wrote that ended more than `--history-retention-days` ago, a few pages
# a pass (`HistoryTrim`). After the passes, whether they succeeded or not, the
# tick trims the job store's change feed to its newest `--job-feed-retention`
# changes (`FeedTrim`). A failed prune or trim is logged and never fails the
# pass.
#
# Every deadline the pass judges was stamped by the store's clock, so the pass
# judges them by the same clock: `now` is the store's reading (`JobStore.now`),
# taken once per pass, and the duty claims read it too. A pass whose store
# cannot read its clock decides nothing. The server's own clock only measures
# how long the pass took.
#
# The third step counts a host's silence from the later of its row's last
# hearing and the server's `SilenceFloor`: the store's time when this server's
# pass first read the store's clock after the server booted or after a pass that
# failed.
#
# Differences from the Rust code:
# - Rust's `impl Agents` methods are methods of `PassServer`, the parts of the
#   `Agents` aggregate the pass reads: the job store, the registry, the server's
#   clock, the job limits, the duty period, the floor, the history and feed
#   handles, the metrics and the log sink. There is no `Agents` in Mojo.
# - `run` takes the limits, the rules, the observer, the metrics and the two
#   times as separate arguments; the `Passed.expired` list holds `Expired`.
# - The tracing lines go to the `LogSink` of the server; the pass's metrics
#   meter is the `PassMetrics`, and the time the pass took is read off the
#   server's clock like the time it ran (Rust measures the first with a
#   monotonic clock a test holds still; a manual clock does not move within a
#   pass).
# - A `Duration` is a `UInt64` of nanoseconds; the length a pass ran is
#   truncated to milliseconds as Rust truncates it.
# - The `Rows` observer's warning names the host only: `RowRead` does not
#   carry the error text of a failed read.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_jobs import (
    IdSource,
    JobId,
    JobStore,
    JobStoreError,
)
from js_jobs._log import LogField, LogLevel, LogSink
from js_registry import Placer, Registry, SessionSource
from js_state import Store, StoreTime
from js_store.feed_trim import FeedTrim
from js_types import HostId
from js_whole import WholeNodeConfig
from sync import SpinMutex

from .expiry import Expired, expire
from .history_trim import HistoryTrim
from .limits import JobLimits
from .loss import HostObserver, RowRead, Seen, lose_absent
from .loss_more import lose_silent
from .metrics import PassMetrics
from .store_health import FailureKind, Pass
from .whole_host import expire_prepares

comptime JOB_PASS = "job-pass"
"""The periodic duty of the job pass (`run`), as the servers claim it."""

comptime FEED_TRIM = "feed-trim"
"""The periodic duty of the feed's trim, as the servers claim it."""

comptime _NS_PER_MS: UInt64 = 1_000_000


struct Passed(Copyable, Movable, Equatable, Writable):
    """What one pass changed."""

    var unprepared: List[JobId]
    """The whole-host jobs whose prepare ran out of time: each went back to
    queued, failed to start with `exclusive-not-ready`, or, with a cancel
    intent, was cancelled."""
    var expired: List[Expired]
    """The jobs that ran out of time, with how each failed to start."""
    var deleted: List[JobId]
    """The ended jobs deleted at their retention end."""
    var lost: List[JobId]
    """The jobs lost because the provider read their host absent."""
    var silent: List[JobId]
    """The jobs lost because their host was silent past the server's
    `silence_limit`."""
    var braked: List[HostId]
    """The hosts read absent that the brake on mass absence kept from
    settlement, in id order: counted in the pass's log line, not a change."""

    def __init__(out self):
        """A pass that changed nothing."""
        self.unprepared = List[JobId]()
        self.expired = List[Expired]()
        self.deleted = List[JobId]()
        self.lost = List[JobId]()
        self.silent = List[JobId]()
        self.braked = List[HostId]()

    def __init__(
        out self,
        var unprepared: List[JobId],
        var expired: List[Expired],
        var deleted: List[JobId],
        var lost: List[JobId],
        var silent: List[JobId],
        var braked: List[HostId],
    ):
        """A pass of all its parts."""
        self.unprepared = unprepared^
        self.expired = expired^
        self.deleted = deleted^
        self.lost = lost^
        self.silent = silent^
        self.braked = braked^

    def is_empty(self) -> Bool:
        """Whether the pass changed nothing (hosts the brake held are no
        change)."""
        return (
            len(self.unprepared) == 0
            and len(self.expired) == 0
            and len(self.deleted) == 0
            and len(self.lost) == 0
            and len(self.silent) == 0
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            _same(self.unprepared, other.unprepared)
            and _same(self.expired, other.expired)
            and _same(self.deleted, other.deleted)
            and _same(self.lost, other.lost)
            and _same(self.silent, other.silent)
            and _same(self.braked, other.braked)
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the counts of each list."""
        writer.write(
            "Passed { unprepared: ",
            len(self.unprepared),
            ", expired: ",
            len(self.expired),
            ", deleted: ",
            len(self.deleted),
            ", lost: ",
            len(self.lost),
            ", silent: ",
            len(self.silent),
            ", braked: ",
            len(self.braked),
            " }",
        )


def _same[T: Equatable & Copyable & Movable](a: List[T], b: List[T]) -> Bool:
    """Whether `a` and `b` hold equal items in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def run[
    S: Store, I: IdSource, O: HostObserver
](
    jobs: JobStore[S, I],
    limits: JobLimits,
    rules: WholeNodeConfig,
    observer: O,
    metrics: PassMetrics,
    now: StoreTime,
    floor: StoreTime,
    log: LogSink = LogSink(),
) raises JobStoreError -> Passed:
    """One pass over `jobs` at `now`, under `limits` and the whole-node
    `rules`, reading each host's presence through `observer` and counting each
    host's silence from no earlier than `floor` (the steps of the file header),
    and what it changed. Each start failure and loss is told to `metrics` as its
    commit lands; `log` hears the brake.

    Raises the first error of a read or a commit; what was committed before it
    stays, and the next pass reads the tables again."""
    var unprepared = expire_prepares(jobs, rules, now, metrics)
    var expired = expire(jobs, limits, now, metrics)
    var deleted = jobs.tick()
    var absent = lose_absent(jobs, observer, metrics, log)
    var silent = lose_silent(jobs, floor, now, metrics)
    return Passed(unprepared^, expired^, deleted^, absent.lost.copy(), silent^, absent.braked.copy())


struct _FloorCell(Movable):
    """What a `SilenceFloor` and its copies share."""

    var mutex: SpinMutex
    var set: Bool
    var at: StoreTime

    def __init__(out self):
        self.mutex = SpinMutex()
        self.set = False
        self.at = StoreTime(0)


struct SilenceFloor(Copyable, Movable):
    """Where a server counts a host's silence from (the third step of the
    header): the store's time when its job pass first read the store's clock
    after the server booted or after a pass that failed; unset until then. A
    copy is the same floor."""

    var _cell: ArcPointer[_FloorCell]

    def __init__(out self):
        """A floor that is unset."""
        self._cell = ArcPointer[_FloorCell](_FloorCell())

    def at(self, now: StoreTime) -> StoreTime:
        """The floor, set to `now` when it is unset."""
        ref cell = self._cell[]
        cell.mutex.lock()
        if not cell.set:
            cell.set = True
            cell.at = now
        var floor = cell.at
        cell.mutex.unlock()
        return floor

    def reset(self):
        """Unsets the floor, after a pass that failed: the next pass counts
        from its own reading."""
        ref cell = self._cell[]
        cell.mutex.lock()
        cell.set = False
        cell.mutex.unlock()


struct RowsObserver(HostObserver, Copyable, Movable):
    """What the server's provider reads of a host, from the host's `node/` row,
    the same on every server over the store: absent when the host has no row,
    which only a removal leaves of a host that holds work; present while it has
    one, heard lately or not, so silence is never absence; unknown when the row
    could not be read. (Rust's `Rows`.)"""

    var _log: LogSink

    def __init__(out self, log: LogSink):
        """An observer whose warning goes to `log`."""
        self._log = log.copy()

    def observe(self, host: HostId, row: RowRead) raises -> Seen:
        """Reads `host` from `row`."""
        if row.failed:
            var fields = List[LogField]()
            fields.append(LogField(String("host"), host.as_str()))
            self._log.say_fields(
                LogLevel.Warn,
                "a host whose row cannot be read is not read absent",
                fields,
            )
            return Seen.Unknown
        if row.row:
            return Seen.Present
        return Seen.Absent


def _debug_hosts(hosts: List[HostId]) -> String:
    """`["host-a", "host-b"]`: the hosts as Rust's `Debug` spells a list of
    strings."""
    var text = String("[")
    for i in range(len(hosts)):
        if i > 0:
            text += ", "
        text += '"' + hosts[i].as_str() + '"'
    text += "]"
    return text^


struct PassServer[
    S: Store, I: IdSource, P: Placer, Ss: SessionSource, C: Clock
](Movable):
    """The parts of a server the job pass reads: the job tables, the registry
    and the server's clock, the job limits, the duty period, the floor, the
    history and feed handles, the metrics and the sink of its log lines."""

    var jobs: ArcPointer[JobStore[Self.S, Self.I]]
    """The job tables the server holds (a server over the tables of another
    shares them)."""
    var registry: Registry[Self.P, Self.Ss, Self.C]
    """The server's registry."""
    var clock: Self.C
    """The server's clock, which only measures how long the pass took."""
    var limits: JobLimits
    """The pool's limits."""
    var duty_period_ns: UInt64
    """How long a claim of a duty keeps the other servers off it; zero claims
    every tick."""
    var floor: SilenceFloor
    """Where the server counts a host's silence from."""
    var history: Optional[HistoryTrim[Self.S]]
    """The prune of the usage history, when the server has one."""
    var feed: Optional[FeedTrim[Self.S]]
    """The trim of the job store's change feed, when the server has one."""
    var metrics: PassMetrics
    """What the pass counts into."""
    var log: LogSink
    """Where the server's log lines go."""

    def __init__(
        out self,
        var jobs: ArcPointer[JobStore[Self.S, Self.I]],
        var registry: Registry[Self.P, Self.Ss, Self.C],
        var clock: Self.C,
        limits: JobLimits,
        log: LogSink,
    ):
        """A server over `jobs` and `registry`, claiming every tick, holding no
        history or feed handle."""
        self.jobs = jobs^
        self.registry = registry^
        self.clock = clock^
        self.limits = limits
        self.duty_period_ns = 0
        self.floor = SilenceFloor()
        self.history = None
        self.feed = None
        self.metrics = PassMetrics()
        self.log = log.copy()

    def whole_rules(self) -> WholeNodeConfig:
        """The whole-node settings of the registry's pool, or a dedicated pool
        of one host when it has none."""
        var settings = self.registry.whole_node()
        if settings:
            return settings.take()
        return WholeNodeConfig.dedicated(Optional[UInt64](UInt64(1)))

    def _failed(self, error: JobStoreError, message: String) -> Optional[Pass]:
        """What a failed claim, clock reading or pass says to the tick: the
        floor is unset, the failure counted, the line warned."""
        self.floor.reset()
        self.metrics.store_write_failed()
        var fields = List[LogField]()
        fields.append(LogField(String("error"), String(error)))
        self.log.say_fields(LogLevel.Warn, message, fields)
        var kind = FailureKind.of(error)
        if kind:
            return Optional[Pass](Pass.failed(kind.value()))
        return None

    def job_pass(self) -> Optional[Pass]:
        """The job pass of this tick (`run`) when the server claims the period,
        at the store's clock (read once, after the duty is claimed), under the
        pool's limits, with each host read from its row (`RowsObserver`) and
        each host's silence counted from no earlier than the server's floor. A
        claim, a clock reading or a pass that fails unsets the floor. A failed
        pass is logged; the next tick passes again. A store that cannot read its
        clock fails the claim or the pass before any write: no job is ended or
        deleted by a time the store did not give. The start failures and
        losses the pass made, and a failure of it, are counted into the
        metrics.

        What the pass says of the store, for the tick's health: how long it ran
        on the server's clock, or the kind of the store's failure; none when
        the pass failed for a reason that is not the store's, and when another
        server holds the period."""
        var began = self.clock.now_ns()
        # One server runs the pass in each period: the one whose advance of the
        # duty's row commits. The others leave it, having learnt that the store
        # answers.
        try:
            if not self.jobs[].claim_duty(String(JOB_PASS), self.duty_period_ns):
                return None
        except e:
            return self._failed(
                e^, "the job pass could not be claimed; the next tick tries again"
            )
        var now: StoreTime
        try:
            now = self.jobs[].now()
        except e:
            return self._failed(
                e^,
                "the store's clock could not be read; the job pass decides"
                " nothing until the next tick",
            )
        var rules = self.whole_rules()
        var floor = self.floor.at(now)
        var seen: Optional[Pass]
        try:
            var passed = run(
                self.jobs[],
                self.limits,
                rules,
                RowsObserver(self.log),
                self.metrics,
                now,
                floor,
                self.log,
            )
            var ran = self._ran_since(began)
            self.metrics.job_pass_took(ran)
            if not passed.is_empty():
                var fields = List[LogField]()
                fields.append(LogField(String("unprepared"), String(len(passed.unprepared))))
                fields.append(LogField(String("expired"), String(len(passed.expired))))
                fields.append(LogField(String("deleted"), String(len(passed.deleted))))
                fields.append(LogField(String("lost"), String(len(passed.lost))))
                fields.append(LogField(String("silent"), String(len(passed.silent))))
                fields.append(LogField(String("braked"), String(len(passed.braked))))
                self.log.say_fields(LogLevel.Info, "the job pass ended or deleted jobs", fields)
            self.forget_silent_rows()
            self.trim_history(now)
            seen = Optional[Pass](Pass.ran(ran))
        except e:
            self.metrics.job_pass_took(self._ran_since(began))
            seen = self._failed(e^, "the job pass failed; the next tick passes again")
        self.trim_feed()
        return seen^

    def _ran_since(self, began: UInt64) -> UInt64:
        """How long the server's clock has run since `began`, truncated to
        milliseconds."""
        var ended = self.clock.now_ns()
        if ended <= began:
            return 0
        return ((ended - began) // _NS_PER_MS) * _NS_PER_MS

    def forget_silent_rows(self):
        """Forgets the `node/` rows of the hosts silent for longer than the
        registry's `forget_after` that hold nothing
        (`JobStore.forget_silent_nodes`), so a pool's cap counts only rows not
        forgotten. The hosts forgotten are logged; a store that fails is
        logged, and the next period forgets them."""
        try:
            var forgotten = self.jobs[].forget_silent_nodes(self.registry.forget_after())
            if len(forgotten) > 0:
                var fields = List[LogField]()
                fields.append(LogField(String("hosts"), _debug_hosts(forgotten)))
                self.log.say_fields(
                    LogLevel.Info, "the rows of silent hosts were forgotten", fields
                )
        except e:
            var fields = List[LogField]()
            fields.append(LogField(String("error"), String(e)))
            self.log.say_fields(
                LogLevel.Warn,
                "silent hosts' rows could not be forgotten; the next period tries again",
                fields,
            )

    def trim_history(self, now: StoreTime):
        """Deletes the usage history rows of the job store's database that
        ended more than `--history-retention-days` before `now`, the pass's
        reading of the store's clock, a few pages at a time, in the period this
        server's pass claimed, and logs how many went. A store that fails is
        logged; the next pass deletes them."""
        if self.history:
            self.history.value().trim(now)

    def trim_feed(self):
        """Trims the job store's change feed to the newest `--job-feed-retention`
        changes, and logs how many rows went, when this server claims the duty
        for the period that begins now by the store's clock. A store that fails
        is logged; the next tick trims again."""
        if not self.feed:
            return
        try:
            if not self.jobs[].claim_duty(String(FEED_TRIM), self.duty_period_ns):
                return
        except e:
            var fields = List[LogField]()
            fields.append(LogField(String("error"), String(e)))
            self.log.say_fields(
                LogLevel.Warn,
                "the job store's change feed trim could not be claimed",
                fields,
            )
            return
        try:
            var trimmed = self.feed.value().pass_once()
            if trimmed != 0:
                var fields = List[LogField]()
                fields.append(LogField(String("trimmed"), String(trimmed)))
                self.log.say_fields(
                    LogLevel.Info, "the job store's change feed was trimmed", fields
                )
        except e:
            var fields = List[LogField]()
            fields.append(LogField(String("error"), String(e)))
            self.log.say_fields(
                LogLevel.Warn, "trimming the job store's change feed failed", fields
            )
