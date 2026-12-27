# =============================================================================
# attempt.mojo: the attempts of a job: how one ended (`AttemptRecord`), the
# attempts that ended as a job's record keeps them (`Attempt`, in its
# `AttemptTrail`), where and when one that ran was held (`AttemptRow`), the
# retry bar and the three retry notes.
#
# The port of crates/js-jobs/src/attempt.rs.
#
# Differences from the Rust code:
# - `JobSpec::requeue_policy` is the free function `requeue_policy(spec)`.
# - `AttemptTrail::closed` takes the parts of the job record it reads (its
#   host, placement and start times, submit time and current trail) as
#   `AttemptTrail.closed(trail, host, placed_at, ...)`, because the record
#   imports this module; `closed_for(job, ...)` in result_ops.mojo takes the
#   record.
# - A `Duration` is a `UInt64` of nanoseconds: `RETRY_HOST_BAR_NS`, the `wait_ns`
#   of `retry_note`.
# - An `AttemptTrail` has no private fields in Mojo: its parts are
#   `_number`, `_history`, `_dropped`, `_retry_not_before` and `_hosts`, read
#   through `number()`, `history()` (a copy), `dropped()`, `retry_not_before()`
#   and `hosts()` (a copy). `placed` and `waiting` take `var self`.
# - `AttemptUsage.is_empty` is the test of Rust's `usage != default`.
# - Rust's `pub(crate)` items (`retry_barred`, the notes, `told_by_host`,
#   `from_parts`, `ended`, `placed`, `closed`, `waiting`) are public, for the
#   store and the suite.
# =============================================================================

from js_state import StoreTime
from js_types import (
    HostId,
    JobEventKind,
    MemorySeries,
    QueueCode,
    QueueNote,
    RetryPolicy,
)

from ._eq import _list_eq, _opt_eq
from ._ordered import OrderedMap, OrderedSet
from .codec.core import Carried
from .record import JobSpec
from .result import JobEnd, Output
from .states import (
    AttemptOutcome,
    Exclusion,
    JobState,
    ResultReason,
    StartFailure,
)


# The most ended attempts a job's record keeps: appending past it drops the
# oldest, which `AttemptTrail.dropped` counts. Each attempt keeps its row
# (`AttemptRow`) whatever the bound drops.
comptime MAX_ATTEMPT_HISTORY: Int = 256

# How long `JobStore.retry_txn` keeps the job off the host of the attempt it
# retries, from the retry, in nanoseconds: 15 minutes.
comptime RETRY_HOST_BAR_NS: UInt64 = 900_000_000_000

# How many times the server requeues a job the farm lost, for a job whose
# submitter set no retry policy: a lost host and a start failure of the host's
# cause requeue the same job, at once, until it has run `1 + FARM_REQUEUES`
# attempts.
comptime FARM_REQUEUES: UInt32 = 3

comptime _NS_PER_SEC: UInt64 = 1_000_000_000
comptime _MIB: UInt64 = 1 << 20


def requeue_policy(spec: JobSpec) -> RetryPolicy:
    """The policy a farm fault of the job is requeued under: its own retry
    policy when its submitter set one, else `FARM_REQUEUES` requeues with no
    wait. A start failure of the host's cause and a lost host retry under
    either; a job's own failure under neither."""
    if spec.retry:
        return spec.retry.value()
    return RetryPolicy(
        max_attempts=1 + FARM_REQUEUES,
        initial_backoff_ns=Optional[UInt64](UInt64(0)),
        max_backoff_ns=Optional[UInt64](UInt64(0)),
    )


def retry_barred(
    var bars: OrderedMap[HostId, Exclusion], host: HostId, until: StoreTime
) -> OrderedMap[HostId, Exclusion]:
    """`bars` with `host` kept off the job until `until`, the bar of a retry: a
    bar the host already has that keeps it off at least as long (for life, or
    until `until` or later) stays, and any other (a back-off, or an earlier
    end) gives way to it."""
    var longer = False
    var had = bars.get(host)
    if had:
        var bar = had.value()
        if bar.is_for_life():
            longer = True
        elif bar.is_until():
            longer = bar.ends().value() >= until
    if not longer:
        _ = bars.insert(host.copy(), Exclusion.until(until))
    return bars^


def _saturate_u32(value: UInt64) -> UInt32:
    if value > UInt64(UInt32.MAX):
        return UInt32.MAX
    return UInt32(value)


def _next_number(number: UInt32) -> UInt32:
    if number == UInt32.MAX:
        return number
    return number + 1


def _mib(bytes: UInt64) -> UInt64:
    var whole = bytes // _MIB
    if bytes % _MIB > 0:
        return whole + 1
    return whole


@fieldwise_init
struct AttemptUsage(Copyable, Equatable, Movable):
    """What one attempt used up to its end, as its host reported it: the memory
    a class is taught from, as a job's result keeps it."""

    # The most memory its group held (`memory.peak`), in bytes, when the host
    # reported a usage.
    var peak_memory_bytes: Optional[UInt64]
    # The most swap its group held at once (`memory.swap.peak`), in bytes, when
    # the host reported it.
    var peak_swap_bytes: Optional[UInt64]
    # Its non-file memory second by second up to its end, when the host
    # reported a well-formed series.
    var memory_series: Optional[MemorySeries]

    @staticmethod
    def empty() -> Self:
        """The usage that reports nothing (Rust's `Default`)."""
        return Self(
            peak_memory_bytes=Optional[UInt64](),
            peak_swap_bytes=Optional[UInt64](),
            memory_series=Optional[MemorySeries](),
        )

    def is_empty(self) -> Bool:
        """Whether it reports nothing: it equals `AttemptUsage.empty()`."""
        return (
            not self.peak_memory_bytes
            and not self.peak_swap_bytes
            and not self.memory_series
        )

    @staticmethod
    def of(output: Output) -> Optional[Self]:
        """What `output` reports of the memory its job used; nothing when it
        reports none of it."""
        var usage = Self.empty()
        if output.usage:
            var used = output.usage.value().copy()
            usage.peak_memory_bytes = Optional[UInt64](used.peak_memory_bytes)
            usage.peak_swap_bytes = used.peak_swap_bytes
        usage.memory_series = output.memory_series.copy()
        if usage.is_empty():
            return Optional[Self]()
        return Optional[Self](usage^)

    def __eq__(self, other: Self) -> Bool:
        return (
            _opt_eq(self.peak_memory_bytes, other.peak_memory_bytes)
            and _opt_eq(self.peak_swap_bytes, other.peak_swap_bytes)
            and _opt_eq(self.memory_series, other.memory_series)
        )


@fieldwise_init
struct AttemptRecord(Copyable, Equatable, Movable):
    """How one attempt of a job ended: what the end adds to the attempt the
    job's record holds."""

    # How the attempt ended.
    var outcome: AttemptOutcome
    # The attempt's exit code, when its process exited by itself.
    var exit_code: Optional[Int32]
    # How the attempt ended, as its result says; nothing for an attempt
    # without a result.
    var reason: Optional[ResultReason]
    # Why the attempt failed to start, when it did.
    var start_failure: Optional[StartFailure]
    # The agent's own code or text for a start failure, when it gave one.
    var start_failure_detail: Optional[String]
    # What the attempt used up to its end, when its host reported it: kept on
    # an attempt that was retried. Nothing on the attempt that ended the job,
    # whose result keeps what it used, and on one that ended without a report.
    var usage: Optional[AttemptUsage]

    @staticmethod
    def of_end(end: JobEnd) -> Self:
        """How the attempt that `end` ends the job with ended: its outcome by
        the state `end` gives the job, its exit code and reason as its result
        has them, its start failure, the agent's code of a refused start and
        what the host reported it used (`AttemptUsage.of`). What
        `JobStore.retry_txn` is told of an attempt that retries; an end of the
        job records it without the usage, which its result keeps."""
        var outcome = AttemptOutcome.Failed
        var start_failure = Optional[StartFailure]()
        var state = end.state()
        if state == JobState.Succeeded:
            outcome = AttemptOutcome.Succeeded
        elif state == JobState.Cancelled:
            outcome = AttemptOutcome.Cancelled
        elif state == JobState.Lost:
            outcome = AttemptOutcome.HostLost
        elif state.is_failed_to_start():
            outcome = AttemptOutcome.StartFailed
            start_failure = state.failure()
        var usage = Optional[AttemptUsage]()
        var output = end.output()
        if output:
            usage = AttemptUsage.of(output.value())
        return Self(
            outcome=outcome,
            exit_code=end.exit_code(),
            reason=end.result_reason(),
            start_failure=start_failure,
            start_failure_detail=end.detail(),
            usage=usage^,
        )

    def told_by_host(self) -> Bool:
        """Whether the end was the host's own report (an exit, a stop, a
        refusal, an input it could not read), so its host needs no stop: the
        attempt's other ends (a start that timed out, a host lost) are the
        server's, and a stop is queued where the start may have reached the
        host, as for a job's end the server decided."""
        var refused = False
        if self.start_failure:
            var failure = self.start_failure.value()
            refused = (
                failure == StartFailure.AgentRefused
                or failure == StartFailure.InputUnavailable
            )
        return (
            self.outcome == AttemptOutcome.Succeeded
            or self.outcome == AttemptOutcome.Failed
            or refused
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.outcome == other.outcome
            and _opt_eq(self.exit_code, other.exit_code)
            and _opt_eq(self.reason, other.reason)
            and _opt_eq(self.start_failure, other.start_failure)
            and _opt_eq(self.start_failure_detail, other.start_failure_detail)
            and _opt_eq(self.usage, other.usage)
        )


def _retry_note(host: HostId, detail: String) -> QueueNote:
    return QueueNote(
        code=QueueCode.WaitingForRetry,
        detail=detail,
        event=Optional[JobEventKind](JobEventKind.RetryScheduled),
        host=Optional[HostId](host.copy()),
        attempt=False,
    )


def retry_note(
    host: HostId, end: AttemptRecord, number: UInt32, wait_ns: UInt64
) -> QueueNote:
    """The note a retry records on the job whose attempt `number`, held by
    `host`, ended as `end` and whose next attempt may be placed `wait_ns` from
    the retry: the job waits for its retry (`QueueCode.WaitingForRetry`), with
    a `JobEventKind.RetryScheduled` event naming the host, and a detail that
    says how the attempt ended and the wait in whole seconds, rounded up. A
    retry is no placement attempt."""
    var how = String("it ended")
    if end.reason is not None and end.reason.value() == ResultReason.HostMemory:
        how = String("the kernel ended it for its host's memory")
    elif end.outcome == AttemptOutcome.HostLost:
        how = String("its host was lost")
    elif end.outcome == AttemptOutcome.StartFailed:
        how = String("it failed to start")
    var seconds = wait_ns // _NS_PER_SEC
    if wait_ns % _NS_PER_SEC > 0:
        seconds += 1
    var next = _next_number(number)
    return _retry_note(
        host,
        String(
            "attempt ",
            number,
            " on host ",
            host.as_str(),
            " ended: ",
            how,
            "; attempt ",
            next,
            " may be placed in ",
            seconds,
            " s",
        ),
    )


def memory_retry_note(
    host: HostId, number: UInt32, booked: UInt64, at_least: UInt64
) -> QueueNote:
    """The note a retry for memory records on the job whose attempt `number`,
    held by `host` and booked `booked` bytes, the kernel killed at its own
    memory limit, and whose next attempt books at least `at_least` bytes: the
    job waits for its retry, with a `JobEventKind.RetryScheduled` event naming
    the host, and a detail that says how the attempt ended, what it booked and
    what the next books, each in MiB, rounded up. The next attempt may be
    placed at once."""
    return _retry_note(
        host,
        String(
            "attempt ",
            number,
            " on host ",
            host.as_str(),
            " ended: the kernel killed it at its own memory limit, booked ",
            _mib(booked),
            " MiB; attempt ",
            _next_number(number),
            " books at least ",
            _mib(at_least),
            " MiB and may be placed now",
        ),
    )


def host_memory_retry_note(
    host: HostId, number: UInt32, booked: UInt64, at_least: UInt64
) -> QueueNote:
    """The note a retry for its host's memory with more memory records on the
    job whose attempt `number`, held by `host` and booked `booked` bytes, the
    kernel ended for its host's memory, and whose next attempt books at least
    `at_least` bytes: the same shape as `memory_retry_note`, the next attempt
    placed at once, on another host."""
    return _retry_note(
        host,
        String(
            "attempt ",
            number,
            " on host ",
            host.as_str(),
            " ended: the kernel ended it for its host's memory, booked ",
            _mib(booked),
            " MiB; attempt ",
            _next_number(number),
            " books at least ",
            _mib(at_least),
            " MiB and may be placed now",
        ),
    )


@fieldwise_init
struct Attempt(Copyable, Equatable, Movable):
    """One attempt of a job that ended, as the job's record keeps it in its
    history: what the job API's `Attempt` shows."""

    # The attempt's number, from 1.
    var number: UInt32
    # The host the attempt was placed on.
    var host: HostId
    # When the attempt became placeable: the job's submit for the first, the
    # end of the backoff before it for a later one.
    var queued_at: StoreTime
    # When the attempt was last placed (a requeue before its run places it
    # again).
    var placed_at: StoreTime
    # When the attempt began running; nothing for one that never ran.
    var started_at: Optional[StoreTime]
    # When the attempt ended.
    var ended_at: StoreTime
    # How it ended.
    var end: AttemptRecord
    # Whether another attempt was queued after it: true for an attempt
    # `JobStore.retry_txn` ended, even when the job then ended before that
    # attempt was placed.
    var retried: Bool
    # Fields a later build wrote, kept for the next write of the job's row.
    var carried: Carried

    def __eq__(self, other: Self) -> Bool:
        return (
            self.number == other.number
            and self.host == other.host
            and self.queued_at == other.queued_at
            and self.placed_at == other.placed_at
            and _opt_eq(self.started_at, other.started_at)
            and self.ended_at == other.ended_at
            and self.end == other.end
            and self.retried == other.retried
            and self.carried == other.carried
        )


struct AttemptTrail(Copyable, Equatable, Movable):
    """A job's attempts: the number of its current attempt, the attempts that
    ended (the newest `MAX_ATTEMPT_HISTORY`, and how many older ones were
    dropped), when its next attempt may be placed, and every host that held one
    of them. The default is a job's first attempt with nothing ended, which is
    also what a row written before these fields reads as."""

    var _number: UInt32
    var _history: List[Attempt]
    var _dropped: UInt32
    var _retry_not_before: Optional[StoreTime]
    var _hosts: OrderedSet[HostId]

    def __init__(out self):
        """The first attempt, nothing ended."""
        self._number = 1
        self._history = List[Attempt]()
        self._dropped = 0
        self._retry_not_before = Optional[StoreTime]()
        self._hosts = OrderedSet[HostId]()

    @staticmethod
    def from_parts(
        number: UInt32,
        var history: List[Attempt],
        dropped: UInt32,
        retry_not_before: Optional[StoreTime],
        var hosts: OrderedSet[HostId],
    ) -> Self:
        """The trail a row holds, its history bound applied."""
        var trail = Self()
        trail._number = number
        trail._history = history^
        trail._dropped = dropped
        trail._retry_not_before = retry_not_before
        trail._hosts = hosts^
        trail._bound()
        return trail^

    def number(self) -> UInt32:
        """The current attempt, from 1: the one placed, or about to be, or the
        last that ended while the job waits for the next."""
        return self._number

    def history(self) -> List[Attempt]:
        """The attempts that ended, oldest first: at most the newest
        `MAX_ATTEMPT_HISTORY` (a copy)."""
        return self._history.copy()

    def dropped(self) -> UInt32:
        """How many older attempts were dropped from the history to keep its
        bound."""
        return self._dropped

    def retry_not_before(self) -> Optional[StoreTime]:
        """When the job's latest retry made its next attempt placeable, on the
        store's clock: set by `JobStore.retry_txn` and kept until the job's
        next retry; nothing for a job never retried."""
        return self._retry_not_before

    def hosts(self) -> OrderedSet[HostId]:
        """Every host that held one of the job's ended attempts, however many
        the history bound dropped (a copy)."""
        return self._hosts.copy()

    def host_memory(self) -> UInt32:
        """How many of the attempts the history keeps the kernel ended for
        their host's memory (`ResultReason.HostMemory`): those run again outside
        the job's retry policy, which its policy does not count
        (`AttemptTrail.policy_number`)."""
        var counted = 0
        for i in range(len(self._history)):
            var reason = self._history[i].end.reason
            if reason is not None and reason.value() == ResultReason.HostMemory:
                counted += 1
        return _saturate_u32(UInt64(counted))

    def policy_number(self) -> UInt32:
        """The number the job's retry policy counts its current attempt as:
        `AttemptTrail.number` less the attempts the service ran again outside
        the policy (each kept attempt that a kill at its own memory limit or a
        kill for its host's memory ended and a retry followed), and at least
        1. Only the kept history is counted."""
        var retried = 0
        for i in range(len(self._history)):
            var attempt = self._history[i].copy()
            var reason = attempt.end.reason
            if attempt.retried and reason is not None:
                var why = reason.value()
                if why == ResultReason.Memory or why == ResultReason.HostMemory:
                    retried += 1
        var out = _saturate_u32(UInt64(retried))
        var left = UInt32(0)
        if self._number > out:
            left = self._number - out
        if left < 1:
            return 1
        return left

    def ended(self) -> UInt64:
        """How many attempts ended: those kept and those dropped."""
        return UInt64(self._dropped) + UInt64(len(self._history))

    def placed(var self) -> Self:
        """The trail of a placement: the next attempt counted when the current
        one has ended (the job waits after a retry), and nothing changed for a
        placement within the current attempt (the first, or one after a
        requeue before its run)."""
        if self.ended() == UInt64(self._number):
            self._number = _next_number(self._number)
        return self^

    @staticmethod
    def closed(
        trail: Self,
        host: Optional[HostId],
        placed_at: Optional[StoreTime],
        started_at: Optional[StoreTime],
        submitted_at: StoreTime,
        var end: AttemptRecord,
        ended_at: StoreTime,
        retried: Bool,
    ) -> Self:
        """`trail`, the trail of a job that was submitted at `submitted_at`
        and holds `host` since `placed_at`, with its current attempt ended at
        `ended_at` as `end` says and appended to the history, its host added
        to the hosts, with `retried` saying whether another attempt follows;
        `trail` as it is when the job holds no host or no placement time,
        whose attempt ran nowhere."""
        var out = trail.copy()
        if host is not None and placed_at is not None:
            _ = out._hosts.insert(host.value().copy())
            var queued_at = submitted_at
            if out._retry_not_before:
                queued_at = out._retry_not_before.value()
            out._history.append(
                Attempt(
                    number=out._number,
                    host=host.value().copy(),
                    queued_at=queued_at,
                    placed_at=placed_at.value(),
                    started_at=started_at,
                    ended_at=ended_at,
                    end=end^,
                    retried=retried,
                    carried=Carried(),
                )
            )
            out._bound()
        return out^

    def waiting(var self, not_before: StoreTime) -> Self:
        """This trail waiting for its next attempt, placeable from
        `not_before`."""
        self._retry_not_before = Optional[StoreTime](not_before)
        return self^

    def _bound(mut self):
        """Drops the oldest attempts past `MAX_ATTEMPT_HISTORY`, counting them
        (saturating)."""
        var over = 0
        if len(self._history) > MAX_ATTEMPT_HISTORY:
            over = len(self._history) - MAX_ATTEMPT_HISTORY
        if over == 0:
            return
        var kept = List[Attempt]()
        for i in range(over, len(self._history)):
            kept.append(self._history[i].copy())
        self._history = kept^
        var total = UInt64(self._dropped) + UInt64(over)
        self._dropped = _saturate_u32(total)

    def __eq__(self, other: Self) -> Bool:
        return (
            self._number == other._number
            and _list_eq(self._history, other._history)
            and self._dropped == other._dropped
            and _opt_eq(self._retry_not_before, other._retry_not_before)
            and self._hosts == other._hosts
        )


@fieldwise_init
struct AttemptRow(Copyable, Equatable, Movable):
    """Where and when one attempt of a job that ran was held: what a read of an
    earlier attempt's logs needs of it once the job's history no longer lists
    it."""

    # The host the attempt was placed on.
    var host: HostId
    # When the attempt was placed, on the store's clock.
    var placed_at: StoreTime
    # When the attempt ended, on the store's clock.
    var ended_at: StoreTime

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host == other.host
            and self.placed_at == other.placed_at
            and self.ended_at == other.ended_at
        )
