# =============================================================================
# test_attempt.mojo: how one attempt ended (`AttemptRecord.of_end`,
# `AttemptUsage.of`, `told_by_host`) and the trail of a job's attempts
# (`AttemptTrail`: defaults, `placed`, `closed`, `waiting`, `from_parts`, the
# history bound).
#
# The ported tests of crates/js-jobs/src/attempt_tests.rs that read an attempt
# or its trail: of_end_exited_and_stopped_variants,
# an_attempts_usage_is_the_memory_its_output_reports,
# of_end_lost_start_failures_and_refusals, told_by_host_table,
# default_trail_and_accessors, placed_counts_next_attempt_only_after_end,
# closed_first_attempt_entry, closed_later_attempt_entry,
# closed_without_host_or_placement_changes_nothing, closed_applies_the_bound,
# waiting_sets_only_not_before, from_parts_bounds_the_history and
# dropped_saturates. The retry bar, the notes and the policy number are in
# test_attempt_retry.mojo.
#
# Differences from the Rust code:
# - `closed` is called with the parts of the job record
#   (`AttemptTrail.closed(trail, host, placed_at, started_at, submitted_at,
#   end, ended_at, retried)`), and through `closed_for` with a record in the
#   tests that build one; the Rust job record helper builds only the parts.
# - `output()` of the Rust suite (js_jobs_suite) is written here as `_output`:
#   a 64 MiB peak, a CPU series, no memory series.
# - A table of cases is a helper called once per case.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreTime
from js_types import CpuSeries, HostId, MemorySeries

from js_jobs._ordered import OrderedSet
from js_jobs.attempt import (
    Attempt,
    AttemptRecord,
    AttemptTrail,
    AttemptUsage,
    MAX_ATTEMPT_HISTORY,
)
from js_jobs.codec.core import Carried
from js_jobs.result import (
    CpuPeak,
    CpuThrottle,
    JobEnd,
    LogLengths,
    Output,
    ResourceUsage,
)
from js_jobs.states import AttemptOutcome, ResultReason, StartFailure

comptime _SEC: UInt64 = 1_000_000_000
comptime _MIB: UInt64 = 1 << 20


def t(secs: UInt64) -> StoreTime:
    return StoreTime(secs * _SEC)


def _host(name: String) -> HostId:
    return HostId(_checked=name)


def _hosts(names: List[String]) -> OrderedSet[HostId]:
    var out = OrderedSet[HostId]()
    for i in range(len(names)):
        _ = out.insert(_host(names[i]))
    return out^


def _usage(peak_memory_bytes: UInt64, swap: Optional[UInt64]) -> ResourceUsage:
    return ResourceUsage(
        cpu_time_ns=2500 * 1_000_000,
        peak_memory_bytes=peak_memory_bytes,
        cpu_throttle=Optional[CpuThrottle](),
        cpu_pressure_some_ns=Optional[UInt64](),
        cpu_peak=Optional[CpuPeak](),
        peak_swap_bytes=swap,
        peak_open_files=Optional[UInt64](),
    )


def _output() -> Output:
    """What a host reports of a job that stopped: short tails, 64 MiB used and
    a CPU series."""
    return Output(
        stdout=String("done\n"),
        stderr=String("warning: slow disk\n"),
        truncated=False,
        usage=Optional[ResourceUsage](_usage(64 * _MIB, Optional[UInt64]())),
        logs=Optional[LogLengths](),
        cpu_series=Optional[CpuSeries](
            CpuSeries.new(2, [16, 40], 3_000_000, False).value().copy()
        ),
        memory_series=Optional[MemorySeries](),
    )


def _record(
    outcome: AttemptOutcome,
    exit_code: Optional[Int32],
    reason: Optional[ResultReason],
    start_failure: Optional[StartFailure],
    detail: Optional[String],
) -> AttemptRecord:
    return AttemptRecord(
        outcome=outcome,
        exit_code=exit_code,
        reason=reason,
        start_failure=start_failure,
        start_failure_detail=detail.copy(),
        usage=Optional[AttemptUsage](),
    )


def _kept(var record: AttemptRecord) -> AttemptRecord:
    """`record` with the 64 MiB peak of `_output` as its usage."""
    record.usage = Optional[AttemptUsage](
        AttemptUsage(
            peak_memory_bytes=Optional[UInt64](64 * _MIB),
            peak_swap_bytes=Optional[UInt64](),
            memory_series=Optional[MemorySeries](),
        )
    )
    return record^


def _entry(number: UInt32) -> Attempt:
    return Attempt(
        number=number,
        host=_host("h-old"),
        queued_at=t(1),
        placed_at=t(2),
        started_at=Optional[StoreTime](),
        ended_at=t(3),
        end=_record(
            AttemptOutcome.HostLost,
            Optional[Int32](),
            Optional[ResultReason](),
            Optional[StartFailure](),
            Optional[String](),
        ),
        retried=True,
        carried=Carried(),
    )


def _simple_end() -> AttemptRecord:
    return _record(
        AttemptOutcome.Failed,
        Optional[Int32](Int32(1)),
        Optional[ResultReason](ResultReason.Exit),
        Optional[StartFailure](),
        Optional[String](),
    )


def _entries(first: UInt32, last: UInt32) -> List[Attempt]:
    var out = List[Attempt]()
    for n in range(Int(first), Int(last) + 1):
        out.append(_entry(UInt32(n)))
    return out^


def _closed(
    trail: AttemptTrail,
    host: Optional[HostId],
    placed_at: Optional[StoreTime],
    started_at: Optional[StoreTime],
    ended_at: StoreTime,
    retried: Bool,
) -> AttemptTrail:
    """The trail of the job `job-a` (submitted at 10 s) closed with a simple
    end."""
    return AttemptTrail.closed(
        trail, host, placed_at, started_at, t(10), _simple_end(), ended_at, retried
    )


def _expect(name: String, end: JobEnd, want: AttemptRecord) raises:
    assert_true(AttemptRecord.of_end(end) == want, name)


def test_of_end_exited_and_stopped_variants() raises:
    """`of_end` of an exit, a wall limit, a memory stop, a cancel and an input
    failure, each with an exit code or none, gives the outcome, the exit code
    and the reason of its variant and keeps the memory its output reports.
    Catches an exit code or reason taken from the wrong variant, an exit code
    dropped, and an end whose output's memory is not kept."""
    var name = String("of_end_exited_and_stopped_variants")
    var no_code = Optional[Int32]()
    var no_failure = Optional[StartFailure]()
    var no_detail = Optional[String]()
    _expect(
        name + ": exit 0",
        JobEnd.exited(0, _output()),
        _kept(
            _record(
                AttemptOutcome.Succeeded,
                Optional[Int32](Int32(0)),
                Optional[ResultReason](ResultReason.Exit),
                no_failure,
                no_detail,
            )
        ),
    )
    _expect(
        name + ": exit 1",
        JobEnd.exited(1, _output()),
        _kept(
            _record(
                AttemptOutcome.Failed,
                Optional[Int32](Int32(1)),
                Optional[ResultReason](ResultReason.Exit),
                no_failure,
                no_detail,
            )
        ),
    )
    _expect(
        name + ": wall limit with exit",
        JobEnd.wall_limit(Optional[Int32](Int32(137)), _output()),
        _kept(
            _record(
                AttemptOutcome.Failed,
                Optional[Int32](Int32(137)),
                Optional[ResultReason](ResultReason.WallLimit),
                no_failure,
                no_detail,
            )
        ),
    )
    _expect(
        name + ": wall limit without exit",
        JobEnd.wall_limit(no_code, _output()),
        _kept(
            _record(
                AttemptOutcome.Failed,
                no_code,
                Optional[ResultReason](ResultReason.WallLimit),
                no_failure,
                no_detail,
            )
        ),
    )
    _expect(
        name + ": memory with exit",
        JobEnd.memory(Optional[Int32](Int32(9)), _output()),
        _kept(
            _record(
                AttemptOutcome.Failed,
                Optional[Int32](Int32(9)),
                Optional[ResultReason](ResultReason.Memory),
                no_failure,
                no_detail,
            )
        ),
    )
    _expect(
        name + ": memory without exit",
        JobEnd.memory(no_code, _output()),
        _kept(
            _record(
                AttemptOutcome.Failed,
                no_code,
                Optional[ResultReason](ResultReason.Memory),
                no_failure,
                no_detail,
            )
        ),
    )
    _expect(
        name + ": cancelled with exit",
        JobEnd.cancelled(Optional[Int32](Int32(143)), _output()),
        _kept(
            _record(
                AttemptOutcome.Cancelled,
                Optional[Int32](Int32(143)),
                Optional[ResultReason](ResultReason.Cancelled),
                no_failure,
                no_detail,
            )
        ),
    )
    _expect(
        name + ": cancelled without exit",
        JobEnd.cancelled(no_code, _output()),
        _kept(
            _record(
                AttemptOutcome.Cancelled,
                no_code,
                Optional[ResultReason](ResultReason.Cancelled),
                no_failure,
                no_detail,
            )
        ),
    )
    _expect(
        name + ": input failed with exit",
        JobEnd.input_failed(
            Optional[Int32](Int32(2)), String("input-unavailable"), _output()
        ),
        _kept(
            _record(
                AttemptOutcome.Failed,
                Optional[Int32](Int32(2)),
                Optional[ResultReason](ResultReason.InputFailed),
                no_failure,
                no_detail,
            )
        ),
    )
    _expect(
        name + ": input failed without exit",
        JobEnd.input_failed(no_code, String("x"), _output()),
        _kept(
            _record(
                AttemptOutcome.Failed,
                no_code,
                Optional[ResultReason](ResultReason.InputFailed),
                no_failure,
                no_detail,
            )
        ),
    )


def _usage_case(name: String, output: Output, want: Optional[AttemptUsage]) raises:
    var got = AttemptUsage.of(output)
    assert_true(Bool(got) == Bool(want), name + ": presence")
    if want:
        assert_true(got.value() == want.value(), name)


def test_an_attempts_usage_is_the_memory_its_output_reports() raises:
    """`AttemptUsage.of` keeps an output's usage peak and swap peak and its
    memory series, each when the output has it, and nothing for an output that
    reports none of them (a CPU series alone says nothing of memory). Catches a
    peak, a swap peak or a series dropped or taken from another field, and an
    empty usage kept for an output that reported no memory."""
    var name = String("an_attempts_usage_is_the_memory_its_output_reports")
    var series = MemorySeries.new(2, [10, 30], 3_000_000, False).value().copy()
    var swapped = _output()
    swapped.usage = Optional[ResourceUsage](
        _usage(64 * _MIB, Optional[UInt64](2 * _MIB))
    )
    swapped.memory_series = Optional[MemorySeries](series.copy())
    var cpu_alone = _output()
    cpu_alone.usage = Optional[ResourceUsage]()
    var series_alone = Output()
    series_alone.memory_series = Optional[MemorySeries](series.copy())
    _usage_case(name + ": nothing", Output(), Optional[AttemptUsage]())
    _usage_case(name + ": a CPU series alone", cpu_alone, Optional[AttemptUsage]())
    _usage_case(
        name + ": a usage without swap",
        _output(),
        Optional[AttemptUsage](
            AttemptUsage(
                peak_memory_bytes=Optional[UInt64](64 * _MIB),
                peak_swap_bytes=Optional[UInt64](),
                memory_series=Optional[MemorySeries](),
            )
        ),
    )
    _usage_case(
        name + ": a usage with swap and a series",
        swapped,
        Optional[AttemptUsage](
            AttemptUsage(
                peak_memory_bytes=Optional[UInt64](64 * _MIB),
                peak_swap_bytes=Optional[UInt64](2 * _MIB),
                memory_series=Optional[MemorySeries](series.copy()),
            )
        ),
    )
    _usage_case(
        name + ": a series alone",
        series_alone,
        Optional[AttemptUsage](
            AttemptUsage(
                peak_memory_bytes=Optional[UInt64](),
                peak_swap_bytes=Optional[UInt64](),
                memory_series=Optional[MemorySeries](series.copy()),
            )
        ),
    )


def test_of_end_lost_start_failures_and_refusals() raises:
    """`of_end` of a lost job, every start failure and both refusals gives a
    host-lost or start-failed outcome with the failure and, for a refusal, its
    detail. Catches a start failure or detail lost, a detail invented for a
    non-refusal, or a lost host counted as a failure."""
    var name = String("of_end_lost_start_failures_and_refusals")
    var no_code = Optional[Int32]()
    var no_reason = Optional[ResultReason]()
    var no_detail = Optional[String]()
    _expect(
        name + ": lost",
        JobEnd.lost(),
        _record(AttemptOutcome.HostLost, no_code, no_reason, Optional[StartFailure](), no_detail),
    )
    var failures = [
        StartFailure.NoCapacity,
        StartFailure.StartTimeout,
        StartFailure.ExclusiveNotReady,
        StartFailure.AgentRefused,
        StartFailure.InputUnavailable,
    ]
    for i in range(len(failures)):
        var failure = failures[i]
        _expect(
            name + ": failed to start " + failure.name(),
            JobEnd.failed_to_start(failure),
            _record(
                AttemptOutcome.StartFailed,
                no_code,
                no_reason,
                Optional[StartFailure](failure),
                no_detail,
            ),
        )
    _expect(
        name + ": agent refused",
        JobEnd.refused(StartFailure.AgentRefused, String("host-tainted")),
        _record(
            AttemptOutcome.StartFailed,
            no_code,
            no_reason,
            Optional[StartFailure](StartFailure.AgentRefused),
            Optional[String](String("host-tainted")),
        ),
    )
    _expect(
        name + ": input unavailable",
        JobEnd.refused(StartFailure.InputUnavailable, String("input-unavailable")),
        _record(
            AttemptOutcome.StartFailed,
            no_code,
            no_reason,
            Optional[StartFailure](StartFailure.InputUnavailable),
            Optional[String](String("input-unavailable")),
        ),
    )


def test_told_by_host_table() raises:
    """Only a succeeded or failed attempt, or a start the agent refused or could
    not read an input for, was the host's own report. Catches a server-decided
    end (start timeout, no capacity, lost host, cancel) treated as told by the
    host, so its host is never stopped, or a host refusal treated as the
    server's."""
    var name = String("told_by_host_table")
    var outcomes = [
        AttemptOutcome.Succeeded,
        AttemptOutcome.Failed,
        AttemptOutcome.HostLost,
        AttemptOutcome.Cancelled,
    ]
    var told = [True, True, False, False]
    for i in range(len(outcomes)):
        var attempt = _record(
            outcomes[i],
            Optional[Int32](),
            Optional[ResultReason](),
            Optional[StartFailure](),
            Optional[String](),
        )
        assert_true(attempt.told_by_host() == told[i], name + ": " + outcomes[i].name())
    var failures = [
        Optional[StartFailure](),
        Optional[StartFailure](StartFailure.NoCapacity),
        Optional[StartFailure](StartFailure.StartTimeout),
        Optional[StartFailure](StartFailure.ExclusiveNotReady),
        Optional[StartFailure](StartFailure.AgentRefused),
        Optional[StartFailure](StartFailure.InputUnavailable),
    ]
    var expected = [False, False, False, False, True, True]
    for i in range(len(failures)):
        var attempt = _record(
            AttemptOutcome.StartFailed,
            Optional[Int32](),
            Optional[ResultReason](),
            failures[i],
            Optional[String](),
        )
        assert_true(attempt.told_by_host() == expected[i], name + ": start failed " + String(i))


def test_default_trail_and_accessors() raises:
    """The default trail is the first attempt with nothing ended, and the
    accessors read the parts `from_parts` was given. Catches a default starting
    at attempt 0, or an accessor returning the wrong field."""
    var d = AttemptTrail()
    assert_equal(d.number(), 1)
    assert_equal(len(d.history()), 0)
    assert_equal(d.dropped(), 0)
    assert_false(Bool(d.retry_not_before()), "retry_not_before")
    assert_equal(len(d.hosts()), 0)
    assert_equal(d.ended(), 0)

    var hosts = _hosts(["h1", "h2"])
    var p = AttemptTrail.from_parts(
        4, [_entry(3)], 2, Optional[StoreTime](t(77)), hosts.copy()
    )
    assert_equal(p.number(), 4)
    var history = p.history()
    assert_equal(len(history), 1)
    assert_true(history[0] == _entry(3), "parts history")
    assert_equal(p.dropped(), 2)
    assert_true(p.retry_not_before().value() == t(77), "parts retry_not_before")
    assert_true(p.hosts() == hosts, "parts hosts")
    assert_equal(p.ended(), 3)


def test_placed_counts_next_attempt_only_after_end() raises:
    """`placed` leaves a fresh trail alone, bumps the number once the current
    attempt ended, leaves it when only an earlier attempt ended, counts dropped
    attempts as ended, and saturates at the top. Catches a first placement
    counted as attempt 2, a retry placement that keeps the old number, a
    requeue within an attempt that bumps it, and an overflow at the top."""
    assert_true(AttemptTrail().placed() == AttemptTrail(), "fresh")

    var ended_once = AttemptTrail.from_parts(
        1, [_entry(1)], 0, Optional[StoreTime](t(5)), OrderedSet[HostId]()
    )
    var expected = AttemptTrail.from_parts(
        2, [_entry(1)], 0, Optional[StoreTime](t(5)), OrderedSet[HostId]()
    )
    assert_true(ended_once.copy().placed() == expected, "after retry")

    var inside = AttemptTrail.from_parts(
        2, [_entry(1)], 0, Optional[StoreTime](t(5)), OrderedSet[HostId]()
    )
    assert_true(inside.copy().placed() == inside, "inside attempt 2")

    var dropped = AttemptTrail.from_parts(
        5, [_entry(3), _entry(4)], 3, Optional[StoreTime](), OrderedSet[HostId]()
    )
    assert_equal(dropped.copy().placed().number(), 6)

    var top = AttemptTrail.from_parts(
        UInt32.MAX, List[Attempt](), UInt32.MAX, Optional[StoreTime](), OrderedSet[HostId]()
    )
    assert_equal(top.ended(), UInt64(UInt32.MAX))
    assert_equal(top.copy().placed().number(), UInt32.MAX)


def test_closed_first_attempt_entry() raises:
    """`closed` on a first attempt appends the entry with the job's submit as
    queued_at, every field exact, and adds the host. Catches a wrong queued_at
    for attempt 1, a lost started_at, a host not added to the hosts, or the
    retried flag dropped."""
    var closed = _closed(
        AttemptTrail(),
        Optional[HostId](_host("h-1")),
        Optional[StoreTime](t(20)),
        Optional[StoreTime](t(25)),
        t(40),
        False,
    )
    var want = Attempt(
        number=1,
        host=_host("h-1"),
        queued_at=t(10),
        placed_at=t(20),
        started_at=Optional[StoreTime](t(25)),
        ended_at=t(40),
        end=_simple_end(),
        retried=False,
        carried=Carried(),
    )
    assert_true(
        closed
        == AttemptTrail.from_parts(
            1, [want^], 0, Optional[StoreTime](), _hosts(["h-1"])
        ),
        "closed_first_attempt_entry",
    )


def test_closed_later_attempt_entry() raises:
    """`closed` of a retried second attempt uses `retry_not_before` as
    queued_at, never ran (no started_at), keeps earlier hosts, and flags the
    entry retried. Catches queued_at taken from the submit after a retry, hosts
    replaced rather than added to, or the number taken from the wrong place."""
    var first = _entry(1)
    var before = AttemptTrail.from_parts(
        2, [first.copy()], 0, Optional[StoreTime](t(30)), _hosts(["h-old"])
    )
    var closed = _closed(
        before,
        Optional[HostId](_host("h-2")),
        Optional[StoreTime](t(35)),
        Optional[StoreTime](),
        t(50),
        True,
    )
    var second = Attempt(
        number=2,
        host=_host("h-2"),
        queued_at=t(30),
        placed_at=t(35),
        started_at=Optional[StoreTime](),
        ended_at=t(50),
        end=_simple_end(),
        retried=True,
        carried=Carried(),
    )
    assert_true(
        closed
        == AttemptTrail.from_parts(
            2,
            [first^, second^],
            0,
            Optional[StoreTime](t(30)),
            _hosts(["h-old", "h-2"]),
        ),
        "closed_later_attempt_entry",
    )


def test_closed_without_host_or_placement_changes_nothing() raises:
    """`closed` returns the trail unchanged when the job holds no host, or holds
    a host but no placement time. Catches a queued job's end appending an
    attempt that ran nowhere, on either missing half."""
    var base = AttemptTrail.from_parts(
        2, [_entry(1)], 1, Optional[StoreTime](t(9)), _hosts(["h-old"])
    )
    assert_true(
        _closed(base, Optional[HostId](), Optional[StoreTime](), Optional[StoreTime](t(25)), t(40), False)
        == base,
        "no host",
    )
    assert_true(
        _closed(base, Optional[HostId](_host("h-1")), Optional[StoreTime](), Optional[StoreTime](t(25)), t(40), False)
        == base,
        "no time",
    )
    assert_true(
        _closed(base, Optional[HostId](), Optional[StoreTime](t(20)), Optional[StoreTime](t(25)), t(40), False)
        == base,
        "no host, time",
    )


def test_closed_applies_the_bound() raises:
    """`closed` applies the history bound: with 256 kept, one more appended
    drops the oldest and counts it. Catches a history growing past the bound,
    or a dropped attempt not counted."""
    var before = AttemptTrail.from_parts(
        257, _entries(1, 256), 4, Optional[StoreTime](t(30)), OrderedSet[HostId]()
    )
    var closed = _closed(
        before,
        Optional[HostId](_host("h-1")),
        Optional[StoreTime](t(35)),
        Optional[StoreTime](t(25)),
        t(50),
        True,
    )
    var history = closed.history()
    assert_equal(len(history), MAX_ATTEMPT_HISTORY)
    assert_equal(history[0].number, 2)
    assert_equal(history[255].number, 257)
    assert_equal(closed.dropped(), 5)
    assert_equal(closed.ended(), 261)


def test_waiting_sets_only_not_before() raises:
    """`waiting` sets only `retry_not_before`. Catches a waiting trail that
    resets the history, number or hosts, or sets no time."""
    var base = AttemptTrail.from_parts(
        1, [_entry(1)], 2, Optional[StoreTime](t(1)), _hosts(["h-old"])
    )
    var waiting = base^.waiting(t(99))
    assert_true(
        waiting
        == AttemptTrail.from_parts(
            1, [_entry(1)], 2, Optional[StoreTime](t(99)), _hosts(["h-old"])
        ),
        "waiting_sets_only_not_before",
    )


def test_from_parts_bounds_the_history() raises:
    """`from_parts` keeps the newest 256 of 300 entries and counts the 44 over,
    adding to a dropped count it was given; an exactly full history drops
    nothing. Catches keeping the oldest rather than the newest, an off-by-one at
    the bound, or a given dropped count overwritten."""
    var bounded = AttemptTrail.from_parts(
        301, _entries(1, 300), 6, Optional[StoreTime](), OrderedSet[HostId]()
    )
    var kept = bounded.history()
    assert_equal(len(kept), 256)
    assert_equal(kept[0].number, 45)
    assert_equal(kept[255].number, 300)
    assert_equal(bounded.dropped(), 50)
    assert_equal(bounded.ended(), 306)

    var exact = AttemptTrail.from_parts(
        257, _entries(1, 256), 0, Optional[StoreTime](), OrderedSet[HostId]()
    )
    var all = exact.history()
    assert_equal(len(all), 256)
    assert_equal(all[0].number, 1)
    assert_equal(all[255].number, 256)
    assert_equal(exact.dropped(), 0)


def test_dropped_saturates() raises:
    """The dropped count saturates at the top rather than wrapping. Catches a
    wrapping add when a trail already at the top drops more."""
    var trail = AttemptTrail.from_parts(
        258, _entries(1, 257), UInt32.MAX, Optional[StoreTime](), OrderedSet[HostId]()
    )
    assert_equal(trail.dropped(), UInt32.MAX)
    assert_equal(len(trail.history()), 256)


def main() raises:
    test_of_end_exited_and_stopped_variants()
    test_an_attempts_usage_is_the_memory_its_output_reports()
    test_of_end_lost_start_failures_and_refusals()
    test_told_by_host_table()
    test_default_trail_and_accessors()
    test_placed_counts_next_attempt_only_after_end()
    test_closed_first_attempt_entry()
    test_closed_later_attempt_entry()
    test_closed_without_host_or_placement_changes_nothing()
    test_closed_applies_the_bound()
    test_waiting_sets_only_not_before()
    test_from_parts_bounds_the_history()
    test_dropped_saturates()
    print("test_attempt.mojo: PASS")
