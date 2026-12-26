# =============================================================================
# attempt_fields.mojo: the fields of a job's retry policy and its attempts, and
# the row of one attempt.
#
# The port of crates/js-jobs/src/codec/attempt_fields.rs
# (docs/design/job-retry-and-completion-callback.md, sections 3.1 and 3.7), with
# the same additive rules (B8) as every other field.
#
# A job row gains its retry policy (`JOB_ATTEMPT_RETRY`, in the spec), the
# number of its current attempt (`JOB_ATTEMPT_ATTEMPT`, a `u32`, written when it
# is not the first), its ended attempts (`JOB_ATTEMPT_HISTORY`, a list, written
# when it holds any), when its next attempt may be placed
# (`JOB_ATTEMPT_RETRY_NOT_BEFORE`, a time), how many ended attempts the history
# dropped (`JOB_ATTEMPT_DROPPED`, a `u32`, written when above zero) and every
# host that held an ended attempt (`JOB_ATTEMPT_HOSTS`, a list of text in order,
# written when it holds any). A row with none of them reads as the first
# attempt with nothing ended and no policy, and has the bytes it had before.
# Tag 68, between the policy and the attempts, is the callback's
# (`callback_fields`).
#
# The policy is a list of three items: the most attempts (a `u32`), then the
# initial and the longest wait, each a time's bytes or empty when the policy
# leaves it to its default. Any other shape is `BadValue`.
#
# Each ended attempt is an item of the history's list whose bytes are a row of
# their own: a format byte and tag-length-value fields (the `ATTEMPT_*` tags). A
# tag of an attempt this build does not know is kept with the attempt and
# written back. Tags 13 to 16 keep what the host reported the attempt used.
#
# The row of one attempt, `attempt/<job id>/<n>`, is a format byte and the
# fields of the `ATTEMPT_ROW_*` tags.
#
# Differences from the Rust code:
# - Rust's tag modules (`job_attempt_tag`, `attempt_tag`, `attempt_row_tag`)
#   are constants named `JOB_ATTEMPT_*`, `ATTEMPT_*` and `ATTEMPT_ROW_*`.
# - Rust's `Fields::opt` and `need` closures are `take_raw` and `need_raw`
#   followed by the reader; the order the reads run in, which decides which
#   error a row with two bad fields shows, is Rust's.
# - A wait is a `UInt64` of nanoseconds (`RetryPolicy.initial_backoff_ns`).
# - The attempt's usage is read as Rust does: absent when none of its three
#   parts is present.
# - `decode_attempt_row` returns a `DecodedAttemptRow` for Rust's tuple.
# - The reason and memory series helpers are those of `result_fields`.
# =============================================================================

from js_state import StoreTime
from js_types import HostId, JobId, MemorySeries, RetryPolicy

from .._ordered import OrderedSet
from ..attempt import (
    Attempt,
    AttemptRecord,
    AttemptRow,
    AttemptTrail,
    AttemptUsage,
)
from ..error import JobStoreError
from ..states import AttemptOutcome, JobState, ResultReason, StartFailure
from .core import (
    Carried,
    Fields,
    Writer,
    be_u32,
    byte_of,
    list_value,
    items_of,
    time_bytes,
    time_of,
    u32_of,
)
from .error import DecodeError
from .result_fields import (
    counting_swap,
    memory_series_of,
    memory_series_swap_value,
    memory_series_value,
    reason_code,
    reason_of,
)
from .value_of import host_of, job_id_of, state_code, state_of


# The tags a job's retry policy and attempts add to a job row, after the ones
# of the job tags and the other `*_fields` modules.

# The number of the job's current attempt (u32), when it is not the first.
comptime JOB_ATTEMPT_ATTEMPT: UInt16 = 69
# The attempts that ended, oldest first (a list of attempt rows).
comptime JOB_ATTEMPT_HISTORY: UInt16 = 70
# When the job's next attempt may be placed (time).
comptime JOB_ATTEMPT_RETRY_NOT_BEFORE: UInt16 = 71
# How many ended attempts the history dropped (u32).
comptime JOB_ATTEMPT_DROPPED: UInt16 = 72
# Every host that held an ended attempt, in order (list of text).
comptime JOB_ATTEMPT_HOSTS: UInt16 = 73
# The retry policy (a list of three items), part of the spec.
comptime JOB_ATTEMPT_RETRY: UInt16 = 67

# The tags of one ended attempt, an item of `JOB_ATTEMPT_HISTORY`.

# Its number (u32).
comptime ATTEMPT_NUMBER: UInt16 = 1
# Its host (text).
comptime ATTEMPT_HOST: UInt16 = 2
# How it ended (u8: 0 succeeded, 1 failed, 2 host lost, 3 start failed, 4
# cancelled).
comptime ATTEMPT_OUTCOME: UInt16 = 3
# When it became placeable (time).
comptime ATTEMPT_QUEUED_AT: UInt16 = 4
# When it was placed (time).
comptime ATTEMPT_PLACED_AT: UInt16 = 5
# When it began running (time).
comptime ATTEMPT_STARTED_AT: UInt16 = 6
# When it ended (time).
comptime ATTEMPT_ENDED_AT: UInt16 = 7
# Its exit code (i32).
comptime ATTEMPT_EXIT_CODE: UInt16 = 8
# Why it ended, as a result says (u8, the result's reason codes).
comptime ATTEMPT_REASON: UInt16 = 9
# Why it failed to start (u8, the job state code of that start failure).
comptime ATTEMPT_START_FAILURE: UInt16 = 10
# The agent's code for a start it refused (text).
comptime ATTEMPT_START_FAILURE_DETAIL: UInt16 = 11
# Whether another attempt was queued after it (u8, 0 or 1).
comptime ATTEMPT_RETRIED: UInt16 = 12
# The most memory its group held, in bytes (u64), when its host reported a usage.
comptime ATTEMPT_PEAK_MEMORY: UInt16 = 13
# The most swap its group held at once, in bytes (u64).
comptime ATTEMPT_SWAP_PEAK: UInt16 = 14
# Its non-file memory series up to its end (a memory series value).
comptime ATTEMPT_MEMORY_SERIES: UInt16 = 15
# Whether its memory series counts its pages in swap (a byte 1), written beside
# `ATTEMPT_MEMORY_SERIES` when it does. Read only beside it.
comptime ATTEMPT_MEMORY_SERIES_SWAP: UInt16 = 16

# The tags of the row of one attempt, `attempt/<job id>/<n>`.

# The job (text).
comptime ATTEMPT_ROW_JOB: UInt16 = 1
# The attempt's number (u32).
comptime ATTEMPT_ROW_NUMBER: UInt16 = 2
# Its host (text).
comptime ATTEMPT_ROW_HOST: UInt16 = 3
# When it was placed (time).
comptime ATTEMPT_ROW_PLACED_AT: UInt16 = 4
# When it ended (time).
comptime ATTEMPT_ROW_ENDED_AT: UInt16 = 5


@fieldwise_init
struct DecodedAttemptRow(Copyable, Movable):
    """What the row of one attempt holds: the job and the attempt's number,
    which its key repeats and a read checks, and the attempt's row."""

    # The job the row names.
    var job: JobId
    # The attempt's number.
    var number: UInt32
    # Where and when it ran.
    var attempt: AttemptRow


def _duration(wait_ns: UInt64) -> List[UInt8]:
    """The bytes of a wait, as a time's."""
    return time_bytes(StoreTime(wait_ns))


def put_retry(mut row: Writer, retry: Optional[RetryPolicy]):
    """Writes `retry`, when the job has a policy."""
    if not retry:
        return
    var policy = retry.value()
    var initial = List[UInt8]()
    if policy.initial_backoff_ns:
        initial = _duration(policy.initial_backoff_ns.value())
    var longest = List[UInt8]()
    if policy.max_backoff_ns:
        longest = _duration(policy.max_backoff_ns.value())
    var items = List[List[UInt8]]()
    items.append(be_u32(policy.max_attempts))
    items.append(initial^)
    items.append(longest^)
    row.put(JOB_ATTEMPT_RETRY, list_value(items))


def take_retry(mut fields: Fields) raises DecodeError -> Optional[RetryPolicy]:
    """The retry policy of a row: none when the row lacks the tag."""
    var raw = fields.take_raw(JOB_ATTEMPT_RETRY)
    if not raw:
        return Optional[RetryPolicy]()
    return Optional[RetryPolicy](_retry_of(JOB_ATTEMPT_RETRY, raw.value()))


def _wait_of(tag: UInt16, item: List[UInt8]) raises DecodeError -> Optional[UInt64]:
    """A wait: none for an empty item, else a time's bytes."""
    if len(item) == 0:
        return Optional[UInt64]()
    return Optional[UInt64](time_of(tag, item).ns)


def _retry_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> RetryPolicy:
    """A retry policy's value: exactly three items, as the banner says. The
    count is read first, then the initial wait, then the longest."""
    var items = items_of(tag, value)
    if len(items) != 3:
        raise DecodeError.bad_value(tag)
    var most = u32_of(tag, items[0])
    var initial = _wait_of(tag, items[1])
    var longest = _wait_of(tag, items[2])
    return RetryPolicy(
        max_attempts=most,
        initial_backoff_ns=initial,
        max_backoff_ns=longest,
    )


def put_job(mut row: Writer, trail: AttemptTrail) raises JobStoreError:
    """Writes the fields of `trail` that are not at their default."""
    if trail.number() != 1:
        row.put_u32(JOB_ATTEMPT_ATTEMPT, trail.number())
    var history = trail.history()
    if len(history) > 0:
        var items = List[List[UInt8]]()
        for i in range(len(history)):
            items.append(_attempt_value(history[i]))
        row.put_list(JOB_ATTEMPT_HISTORY, items)
    row.put_opt_time(JOB_ATTEMPT_RETRY_NOT_BEFORE, trail.retry_not_before())
    if trail.dropped() > 0:
        row.put_u32(JOB_ATTEMPT_DROPPED, trail.dropped())
    var hosts = trail.hosts()
    if len(hosts) > 0:
        var names = List[String]()
        var ids = hosts.keys()
        for i in range(len(ids)):
            names.append(ids[i].as_str())
        row.put_texts(JOB_ATTEMPT_HOSTS, names)


def take_job(mut fields: Fields) raises DecodeError -> AttemptTrail:
    """The attempts of a job row: the first attempt with nothing ended when it
    has none of them."""
    var number = UInt32(1)
    var raw_number = fields.take_raw(JOB_ATTEMPT_ATTEMPT)
    if raw_number:
        number = _number_of(JOB_ATTEMPT_ATTEMPT, raw_number.value())
    var history = List[Attempt]()
    var raw_history = fields.take_raw(JOB_ATTEMPT_HISTORY)
    if raw_history:
        history = _history_of(JOB_ATTEMPT_HISTORY, raw_history.value())
    var retry_not_before = fields.opt_time(JOB_ATTEMPT_RETRY_NOT_BEFORE)
    var dropped = UInt32(0)
    var raw_dropped = fields.opt_u32(JOB_ATTEMPT_DROPPED)
    if raw_dropped:
        dropped = raw_dropped.value()
    var hosts = OrderedSet[HostId]()
    var raw_hosts = fields.take_raw(JOB_ATTEMPT_HOSTS)
    if raw_hosts:
        hosts = _hosts_of(JOB_ATTEMPT_HOSTS, raw_hosts.value())
    return AttemptTrail.from_parts(
        number, history^, dropped, retry_not_before, hosts^
    )


def _number_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> UInt32:
    """An attempt's number: a `u32` from 1."""
    var number = u32_of(tag, value)
    if number == 0:
        raise DecodeError.bad_value(tag)
    return number


def _hosts_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> OrderedSet[HostId]:
    """The hosts of `JOB_ATTEMPT_HOSTS`: each a host id, none twice."""
    var items = items_of(tag, value)
    var hosts = OrderedSet[HostId]()
    for i in range(len(items)):
        _ = hosts.insert(host_of(tag, items[i]))
    if len(hosts) != len(items):
        raise DecodeError.bad_value(tag)
    return hosts^


def _outcome_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> AttemptOutcome:
    """The outcome a byte names; a byte this build does not know is a later
    build's."""
    var outcome = AttemptOutcome.from_code(byte_of(tag, value))
    if not outcome:
        raise DecodeError.newer()
    return outcome.value()


def _start_failure_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> StartFailure:
    """The start failure a byte names: the job state code of failing to start
    so."""
    var state = state_of(tag, value)
    if state.is_failed_to_start():
        return state.failure().value()
    raise DecodeError.bad_value(tag)


def _attempt_value(attempt: Attempt) raises JobStoreError -> List[UInt8]:
    """The bytes of one ended attempt: a row of its own, its unknown fields
    kept."""
    var row = Writer()
    var end = attempt.end.copy()
    row.put_u32(ATTEMPT_NUMBER, attempt.number)
    row.put_text(ATTEMPT_HOST, attempt.host.as_str())
    row.put_u8(ATTEMPT_OUTCOME, end.outcome.code())
    row.put_time(ATTEMPT_QUEUED_AT, attempt.queued_at)
    row.put_time(ATTEMPT_PLACED_AT, attempt.placed_at)
    row.put_opt_time(ATTEMPT_STARTED_AT, attempt.started_at)
    row.put_time(ATTEMPT_ENDED_AT, attempt.ended_at)
    if end.exit_code:
        row.put_i32(ATTEMPT_EXIT_CODE, end.exit_code.value())
    if end.reason:
        row.put_u8(ATTEMPT_REASON, reason_code(end.reason.value()))
    if end.start_failure:
        row.put_u8(
            ATTEMPT_START_FAILURE,
            state_code(JobState.failed_to_start(end.start_failure.value())),
        )
    row.put_opt_text(ATTEMPT_START_FAILURE_DETAIL, end.start_failure_detail)
    row.put_bool(ATTEMPT_RETRIED, attempt.retried)
    var series = Optional[MemorySeries]()
    if end.usage:
        var usage = end.usage.value().copy()
        row.put_opt_u64(ATTEMPT_PEAK_MEMORY, usage.peak_memory_bytes)
        row.put_opt_u64(ATTEMPT_SWAP_PEAK, usage.peak_swap_bytes)
        series = usage.memory_series.copy()
    row.put_opt(ATTEMPT_MEMORY_SERIES, memory_series_value(series))
    row.put_opt(ATTEMPT_MEMORY_SERIES_SWAP, memory_series_swap_value(series))
    return row.finish(attempt.carried)


def _history_of(
    tag: UInt16, value: List[UInt8]
) raises DecodeError -> List[Attempt]:
    """The ended attempts of `JOB_ATTEMPT_HISTORY`."""
    var items = items_of(tag, value)
    var out = List[Attempt]()
    for i in range(len(items)):
        out.append(_attempt_of(items[i]))
    return out^


def _attempt_of(item: List[UInt8]) raises DecodeError -> Attempt:
    """One ended attempt, from its bytes: the record of how it ended first,
    then its other fields, as Rust reads them."""
    var fields = Fields.of(item)
    var outcome = _outcome_of(ATTEMPT_OUTCOME, fields.need_raw(ATTEMPT_OUTCOME))
    var exit_code = fields.opt_i32(ATTEMPT_EXIT_CODE)
    var reason = Optional[ResultReason]()
    var raw_reason = fields.take_raw(ATTEMPT_REASON)
    if raw_reason:
        reason = Optional[ResultReason](
            reason_of(ATTEMPT_REASON, raw_reason.value())
        )
    var start_failure = Optional[StartFailure]()
    var raw_failure = fields.take_raw(ATTEMPT_START_FAILURE)
    if raw_failure:
        start_failure = Optional[StartFailure](
            _start_failure_of(ATTEMPT_START_FAILURE, raw_failure.value())
        )
    var detail = fields.opt_text(ATTEMPT_START_FAILURE_DETAIL)
    var usage = _usage_of(fields)
    var end = AttemptRecord(
        outcome=outcome,
        exit_code=exit_code,
        reason=reason,
        start_failure=start_failure,
        start_failure_detail=detail^,
        usage=usage^,
    )
    var number = _number_of(ATTEMPT_NUMBER, fields.need_raw(ATTEMPT_NUMBER))
    var host = host_of(ATTEMPT_HOST, fields.need_raw(ATTEMPT_HOST))
    var queued_at = fields.need_time(ATTEMPT_QUEUED_AT)
    var placed_at = fields.need_time(ATTEMPT_PLACED_AT)
    var started_at = fields.opt_time(ATTEMPT_STARTED_AT)
    var ended_at = fields.need_time(ATTEMPT_ENDED_AT)
    var retried = False
    var raw_retried = fields.opt_bool(ATTEMPT_RETRIED)
    if raw_retried:
        retried = raw_retried.value()
    return Attempt(
        number=number,
        host=host^,
        queued_at=queued_at,
        placed_at=placed_at,
        started_at=started_at,
        ended_at=ended_at,
        end=end^,
        retried=retried,
        carried=fields.carried(),
    )


def _usage_of(mut fields: Fields) raises DecodeError -> Optional[AttemptUsage]:
    """What an attempt's item holds of what it used: none when it holds none
    of tags 13 to 15 (tag 16 beside no tag 15 is nothing)."""
    var peak = fields.opt_u64(ATTEMPT_PEAK_MEMORY)
    var swap = fields.opt_u64(ATTEMPT_SWAP_PEAK)
    var series = Optional[MemorySeries]()
    var raw_series = fields.take_raw(ATTEMPT_MEMORY_SERIES)
    if raw_series:
        series = Optional[MemorySeries](
            memory_series_of(ATTEMPT_MEMORY_SERIES, raw_series.value())
        )
    var counts_swap = fields.opt_bool(ATTEMPT_MEMORY_SERIES_SWAP)
    series = counting_swap(series^, counts_swap)
    if not peak and not swap and not series:
        return Optional[AttemptUsage]()
    return Optional[AttemptUsage](
        AttemptUsage(
            peak_memory_bytes=peak,
            peak_swap_bytes=swap,
            memory_series=series^,
        )
    )


def encode_attempt_row(
    job: JobId, attempt: Attempt
) raises JobStoreError -> List[UInt8]:
    """The row of the ended attempt `attempt` of the job `job`. Raises
    `JobStoreError.too_large` when a field is over 4 GiB."""
    var row = Writer()
    row.put_text(ATTEMPT_ROW_JOB, job.as_str())
    row.put_u32(ATTEMPT_ROW_NUMBER, attempt.number)
    row.put_text(ATTEMPT_ROW_HOST, attempt.host.as_str())
    row.put_time(ATTEMPT_ROW_PLACED_AT, attempt.placed_at)
    row.put_time(ATTEMPT_ROW_ENDED_AT, attempt.ended_at)
    return row.finish(Carried())


def decode_attempt_row(row: List[UInt8]) raises DecodeError -> DecodedAttemptRow:
    """The job, the attempt's number and the attempt a row of one attempt
    holds. `Newer` for a row a later build wrote; another `DecodeError` for a
    bad one."""
    var fields = Fields.of(row)
    var job = job_id_of(ATTEMPT_ROW_JOB, fields.need_raw(ATTEMPT_ROW_JOB))
    var number = _number_of(
        ATTEMPT_ROW_NUMBER, fields.need_raw(ATTEMPT_ROW_NUMBER)
    )
    var host = host_of(ATTEMPT_ROW_HOST, fields.need_raw(ATTEMPT_ROW_HOST))
    var placed_at = fields.need_time(ATTEMPT_ROW_PLACED_AT)
    var ended_at = fields.need_time(ATTEMPT_ROW_ENDED_AT)
    return DecodedAttemptRow(
        job=job^,
        number=number,
        attempt=AttemptRow(host=host^, placed_at=placed_at, ended_at=ended_at),
    )
