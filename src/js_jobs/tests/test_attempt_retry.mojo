# =============================================================================
# test_attempt_retry.mojo: the bar a retry puts on a host, the three retry
# notes, the host-memory end and the number a retry policy counts.
#
# The ported tests of crates/js-jobs/src/attempt_tests.rs not in
# test_attempt.mojo: a_retry_bar_never_shortens_a_longer_one,
# a_retry_note_says_how_the_attempt_ended_and_how_long_it_waits,
# a_host_memory_end_is_a_failed_attempt_told_by_its_host,
# host_memory_attempts_are_counted_and_left_out_of_the_policys_number,
# the_policy_number_leaves_out_the_attempts_run_again_for_memory and
# a_memory_retry_note_says_both_bookings_and_that_the_next_attempt_may_be_placed_now.
# The host-memory retry note, which Rust leaves to the store's tests, has its
# own test here: a_host_memory_retry_note_says_both_bookings_and_that_the_next_attempt_may_be_placed_now.
#
# Differences from the Rust code:
# - A `Duration` is nanoseconds.
# - A table of cases is a helper called once per case.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreTime
from js_types import (
    RetryPolicy,
    CpuSeries,
    HostId,
    JobEventKind,
    MemorySeries,
    QueueCode,
    QueueNote,
)

from js_jobs._ordered import OrderedMap, OrderedSet
from js_jobs.attempt import (
    Attempt,
    AttemptRecord,
    AttemptTrail,
    AttemptUsage,
    host_memory_retry_note,
    memory_retry_note,
    requeue_policy,
    retry_barred,
    retry_note,
)
from js_jobs.codec.core import Carried
from js_jobs.codec.fixtures import full_spec
from js_jobs.result import (
    CpuPeak,
    CpuThrottle,
    JobEnd,
    LogLengths,
    Output,
    ResourceUsage,
)
from js_jobs.states import (
    AttemptOutcome,
    Exclusion,
    ResultReason,
    StartFailure,
)

comptime _SEC: UInt64 = 1_000_000_000
comptime _MIB: UInt64 = 1 << 20


def t(secs: UInt64) -> StoreTime:
    return StoreTime(secs * _SEC)


def _host(name: String) -> HostId:
    return HostId(_checked=name)


def _record(
    outcome: AttemptOutcome,
    exit_code: Optional[Int32],
    reason: Optional[ResultReason],
) -> AttemptRecord:
    return AttemptRecord(
        outcome=outcome,
        exit_code=exit_code,
        reason=reason,
        start_failure=Optional[StartFailure](),
        start_failure_detail=Optional[String](),
        usage=Optional[AttemptUsage](),
    )


def _entry(number: UInt32) -> Attempt:
    return Attempt(
        number=number,
        host=_host("h-old"),
        queued_at=t(1),
        placed_at=t(2),
        started_at=Optional[StoreTime](),
        ended_at=t(3),
        end=_record(
            AttemptOutcome.HostLost, Optional[Int32](), Optional[ResultReason]()
        ),
        retried=True,
        carried=Carried(),
    )


def _ended_for(number: UInt32, reason: Optional[ResultReason]) -> Attempt:
    """An attempt numbered `number` that ended for `reason`."""
    var attempt = _entry(number)
    attempt.end = _record(
        AttemptOutcome.Failed, Optional[Int32](Int32(137)), reason
    )
    return attempt^


def _ended_as(number: UInt32, reason: ResultReason, retried: Bool) -> Attempt:
    """An ended attempt numbered `number`, its end `reason` (a failure),
    followed by a retry when `retried`."""
    var attempt = _ended_for(number, Optional[ResultReason](reason))
    attempt.retried = retried
    return attempt^


def _trail(number: UInt32, var history: List[Attempt]) -> AttemptTrail:
    return AttemptTrail.from_parts(
        number, history^, 0, Optional[StoreTime](), OrderedSet[HostId]()
    )


def _bar_case(
    had: Optional[Exclusion], want: Exclusion, until: StoreTime
) raises:
    var host = _host("host-a")
    var other = _host("host-b")
    var bars = OrderedMap[HostId, Exclusion]()
    _ = bars.insert(other.copy(), Exclusion.for_life())
    if had:
        _ = bars.insert(host.copy(), had.value())
    var barred = retry_barred(bars^, host, until)
    assert_equal(len(barred), 2)
    assert_true(barred.get(other).value() == Exclusion.for_life(), "other host's bar kept")
    assert_true(barred.get(host).value() == want, "the bar of the host")


def test_a_retry_bar_never_shortens_a_longer_one() raises:
    """The bar a retry puts on its host, against each bar the host may already
    have: none, a back-off and an earlier end give way to the retry's end; a
    bar for life, an end as late and a later end stay; other hosts' bars are
    kept. Catches a retry that shortens a bar the job already had on its host
    to the retry's 15 minutes."""
    var until = t(1000)
    var earlier = t(999)
    var later = t(1001)
    _bar_case(Optional[Exclusion](), Exclusion.until(until), until)
    _bar_case(
        Optional[Exclusion](Exclusion.backoff(later)), Exclusion.until(until), until
    )
    _bar_case(
        Optional[Exclusion](Exclusion.until(earlier)), Exclusion.until(until), until
    )
    _bar_case(
        Optional[Exclusion](Exclusion.until(until)), Exclusion.until(until), until
    )
    _bar_case(
        Optional[Exclusion](Exclusion.until(later)), Exclusion.until(later), until
    )
    _bar_case(
        Optional[Exclusion](Exclusion.for_life()), Exclusion.for_life(), until
    )


def _note(detail: String, host: HostId) -> QueueNote:
    return QueueNote(
        code=QueueCode.WaitingForRetry,
        detail=detail,
        event=Optional[JobEventKind](JobEventKind.RetryScheduled),
        host=Optional[HostId](host.copy()),
        attempt=False,
    )


def _retry_case(
    outcome: AttemptOutcome, number: UInt32, wait_ns: UInt64, detail: String
) raises:
    var host = _host("host-a")
    var end = _record(outcome, Optional[Int32](), Optional[ResultReason]())
    assert_true(
        retry_note(host, end, number, wait_ns) == _note(detail, host),
        outcome.name(),
    )


def test_a_retry_note_says_how_the_attempt_ended_and_how_long_it_waits() raises:
    """The note a retry records, by exact equality: the job waits for its
    retry, with a retry event naming the attempt's host, and a detail that says
    how the attempt ended (a lost host, a failed start, or any other end in
    plain words) and the wait in whole seconds, rounded up so a wait of part of
    a second is never shown as none; a retry is no placement attempt. Catches a
    retry that leaves the job showing the status of its ended attempt, a detail
    that names the wrong attempt or rounds a short wait down to 0 s, and a
    retry counted among the placement attempts."""
    _retry_case(
        AttemptOutcome.HostLost,
        1,
        10 * _SEC,
        "attempt 1 on host host-a ended: its host was lost; attempt 2 may be placed in 10 s",
    )
    _retry_case(
        AttemptOutcome.StartFailed,
        7,
        1500 * 1_000_000,
        "attempt 7 on host host-a ended: it failed to start; attempt 8 may be placed in 2 s",
    )
    _retry_case(
        AttemptOutcome.Succeeded,
        2,
        0,
        "attempt 2 on host host-a ended: it ended; attempt 3 may be placed in 0 s",
    )
    _retry_case(
        AttemptOutcome.Failed,
        3,
        1,
        "attempt 3 on host host-a ended: it ended; attempt 4 may be placed in 1 s",
    )
    _retry_case(
        AttemptOutcome.Cancelled,
        UInt32.MAX,
        3600 * _SEC,
        "attempt 4294967295 on host host-a ended: it ended; attempt 4294967295 may be placed in 3600 s",
    )


def test_a_host_memory_end_is_a_failed_attempt_told_by_its_host() raises:
    """A host-memory end is a failed attempt with its exit code, the
    host-memory reason and what its host reported it used, told by its host (so
    no stop is queued for it), and its retry note says the kernel ended it for
    its host's memory, whatever its outcome. Catches a host-memory kill recorded
    as the job's own memory stop or a plain exit (it would count against the
    policy and could never be told apart), and one that queues a stop for a
    container the kernel already ended."""
    var reported = Output(
        stdout=String("done\n"),
        stderr=String(""),
        truncated=False,
        usage=Optional[ResourceUsage](
            ResourceUsage(
                cpu_time_ns=2500 * 1_000_000,
                peak_memory_bytes=64 * _MIB,
                cpu_throttle=Optional[CpuThrottle](),
                cpu_pressure_some_ns=Optional[UInt64](),
                cpu_peak=Optional[CpuPeak](),
                peak_swap_bytes=Optional[UInt64](),
                peak_open_files=Optional[UInt64](),
            )
        ),
        logs=Optional[LogLengths](),
        cpu_series=Optional[CpuSeries](),
        memory_series=Optional[MemorySeries](),
    )
    var end = AttemptRecord.of_end(
        JobEnd.host_memory(Optional[Int32](Int32(137)), reported.copy())
    )
    var kept = AttemptUsage.of(reported)
    assert_true(Bool(kept), "the host reported a usage")
    var want = _record(
        AttemptOutcome.Failed,
        Optional[Int32](Int32(137)),
        Optional[ResultReason](ResultReason.HostMemory),
    )
    want.usage = kept^
    assert_true(end == want, "the attempt record")
    assert_true(end.told_by_host(), "told by its host")
    assert_equal(
        retry_note(_host("host-a"), end, 2, 0).detail,
        "attempt 2 on host host-a ended: the kernel ended it for its host's memory; attempt 3 may be placed in 0 s",
    )


def _counts(trail: AttemptTrail, host_memory: UInt32, policy: UInt32) raises:
    assert_equal(trail.host_memory(), host_memory)
    assert_equal(trail.policy_number(), policy)


def test_host_memory_attempts_are_counted_and_left_out_of_the_policys_number() raises:
    """The trail counts the attempts of its history the kernel ended for their
    host's memory and no other, and the number the retry policy counts is the
    attempt's number less them, never below 1: 1 for a first attempt, 5 for
    attempt 5 with none, 3 for attempt 5 after two, 1 for attempt 3 after two,
    and 1 for a trail whose host-memory count reaches its number; and a retried
    kill at the job's own memory limit is left out of the policy's number beside
    them (attempt 4 after one of each is 2), though it is no host-memory
    attempt. Catches a host-memory attempt that counts against `max_attempts`
    (a later real retry would lose its budget), an end of another reason left
    out of the policy's count, and a count that wraps below 1."""
    _counts(AttemptTrail(), 0, 1)
    var others = List[Attempt]()
    others.append(_ended_for(1, Optional[ResultReason](ResultReason.Exit)))
    others.append(_ended_for(2, Optional[ResultReason](ResultReason.WallLimit)))
    others.append(_entry(3))
    others.append(_ended_for(4, Optional[ResultReason]()))
    _counts(_trail(5, others^), 0, 5)
    var both = List[Attempt]()
    both.append(_ended_for(1, Optional[ResultReason](ResultReason.HostMemory)))
    both.append(_ended_for(2, Optional[ResultReason](ResultReason.Memory)))
    both.append(_entry(3))
    _counts(_trail(4, both^), 1, 2)
    var mixed = List[Attempt]()
    mixed.append(_ended_for(1, Optional[ResultReason](ResultReason.HostMemory)))
    mixed.append(_entry(2))
    mixed.append(_ended_for(3, Optional[ResultReason](ResultReason.HostMemory)))
    mixed.append(_ended_for(4, Optional[ResultReason](ResultReason.Exit)))
    _counts(_trail(5, mixed^), 2, 3)
    var two = List[Attempt]()
    two.append(_ended_for(1, Optional[ResultReason](ResultReason.HostMemory)))
    two.append(_ended_for(2, Optional[ResultReason](ResultReason.HostMemory)))
    _counts(_trail(3, two.copy()), 2, 1)
    _counts(_trail(2, two^), 2, 1)


def _policy_case(number: UInt32, var history: List[Attempt], policy: UInt32) raises:
    var trail = _trail(number, history^)
    assert_equal(trail.policy_number(), policy)


def test_the_policy_number_leaves_out_the_attempts_run_again_for_memory() raises:
    """The policy number is the attempt's number less the kept attempts a kill
    for memory ended and a retry followed, never below 1; a lost host, an exit
    and a kill that ended the job are not counted. Catches a retry for memory
    counted against the policy (the number not lowered), another end left out of
    the count (a lost host, an exit), a kill for memory that ended the job
    counted, and the number taken below 1."""
    _policy_case(1, List[Attempt](), 1)
    _policy_case(
        3,
        [_ended_as(1, ResultReason.Memory, True), _ended_as(2, ResultReason.Memory, True)],
        1,
    )
    _policy_case(
        4,
        [
            _ended_as(1, ResultReason.Memory, True),
            _entry(2),
            _ended_as(3, ResultReason.Memory, True),
        ],
        2,
    )
    _policy_case(
        3, [_entry(1), _ended_as(2, ResultReason.Exit, True)], 3
    )
    _policy_case(
        2,
        [_ended_as(1, ResultReason.Memory, True), _ended_as(2, ResultReason.Memory, False)],
        1,
    )
    _policy_case(
        1,
        [_ended_as(1, ResultReason.Memory, True), _ended_as(2, ResultReason.Memory, True)],
        1,
    )


def test_a_memory_retry_note_says_both_bookings_and_that_the_next_attempt_may_be_placed_now() raises:
    """The note for a retry for memory says the kernel killed the attempt at its
    own memory limit, the booking and the next one's minimum in MiB rounded up,
    and that the next attempt may be placed now, with the retry code, event and
    host. Catches a note for a retry for memory that says another end, a booking
    in bytes or rounded down, a wait, or another queue code, event or host."""
    var host = _host("host-a")
    assert_true(
        memory_retry_note(host, 1, 1 << 30, 2 << 30)
        == _note(
            "attempt 1 on host host-a ended: the kernel killed it at its own memory limit, booked 1024 MiB; attempt 2 books at least 2048 MiB and may be placed now",
            host,
        ),
        "a round booking",
    )
    assert_true(
        memory_retry_note(host, UInt32.MAX, (1 << 20) + 1, 1)
        == _note(
            "attempt 4294967295 on host host-a ended: the kernel killed it at its own memory limit, booked 2 MiB; attempt 4294967295 books at least 1 MiB and may be placed now",
            host,
        ),
        "rounded up, at the top number",
    )


def test_a_host_memory_retry_note_says_both_bookings_and_that_the_next_attempt_may_be_placed_now() raises:
    """The note for a retry for the host's memory says the kernel ended the
    attempt for its host's memory, the booking and the next one's minimum in MiB
    rounded up, and that the next attempt may be placed now, with the retry
    code, event and host. Catches a host-memory note that says the attempt hit
    its own limit, a booking in bytes or rounded down, or another queue code,
    event or host."""
    var host = _host("host-a")
    assert_true(
        host_memory_retry_note(host, 2, 1 << 30, (2 << 30) + 1)
        == _note(
            "attempt 2 on host host-a ended: the kernel ended it for its host's memory, booked 1024 MiB; attempt 3 books at least 2049 MiB and may be placed now",
            host,
        ),
        "host memory note",
    )


def test_requeue_policy_is_the_jobs_own_or_the_farm_default() raises:
    """A job with its own retry policy is requeued under it; one without gets
    four attempts with no wait. Catches a farm fault requeued under the wrong
    policy and a default with a wait."""
    var spec = full_spec()
    spec.retry = Optional[RetryPolicy]()
    var farm = requeue_policy(spec)
    assert_equal(farm.max_attempts, 4)
    assert_equal(farm.initial_backoff_ns.value(), 0)
    assert_equal(farm.max_backoff_ns.value(), 0)


def main() raises:
    test_a_retry_bar_never_shortens_a_longer_one()
    test_a_retry_note_says_how_the_attempt_ended_and_how_long_it_waits()
    test_a_host_memory_end_is_a_failed_attempt_told_by_its_host()
    test_host_memory_attempts_are_counted_and_left_out_of_the_policys_number()
    test_the_policy_number_leaves_out_the_attempts_run_again_for_memory()
    test_a_memory_retry_note_says_both_bookings_and_that_the_next_attempt_may_be_placed_now()
    test_a_host_memory_retry_note_says_both_bookings_and_that_the_next_attempt_may_be_placed_now()
    test_requeue_policy_is_the_jobs_own_or_the_farm_default()
    print("test_attempt_retry.mojo: PASS")
