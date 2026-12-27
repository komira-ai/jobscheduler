# =============================================================================
# test_result.mojo: a job's result, the log tails, the retention window and the
# retention sweep.
#
# The ported tests of crates/js-jobs/src/result_tests.rs (all eight; none needs
# the job store). The names are the Rust names.
#
# Differences from the Rust code:
# - A `Duration` is nanoseconds; `at(secs)` is `StoreTime` of `secs` seconds.
# - The helper `job` builds a `JobRecord` with keyword arguments; `full_spec`
#   is the one of js_jobs.codec.fixtures.
# - The cases of the table tests are checked by helper functions instead of a
#   loop over tuples; assertion messages carry the case.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreTime
from js_types import CpuSeries, HostId, JobId, MemorySeries
from js_wire.limits import MAX_LOG_STREAM_LEN

from js_jobs._ordered import OrderedMap
from js_jobs.attempt import AttemptTrail
from js_jobs.class_ import JobClass
from js_jobs.codec.core import Carried
from js_jobs.codec.fixtures import full_spec
from js_jobs.ids import ClientName
from js_jobs.queue import QueueTrail
from js_jobs.record_rows import JobRecord
from js_jobs.result import (
    CpuPeak,
    CpuThrottle,
    JobEnd,
    JobResult,
    JobTiming,
    LogLengths,
    Output,
    Retention,
    RetentionError,
    ResourceUsage,
    tail_of,
)
from js_jobs.result_ops import (
    digested_at_boot,
    ended,
    floored_at_boot,
    raised_at_boot,
    sweep,
)
from js_jobs.states import (
    Exclusion,
    JobState,
    LostCause,
    ResultReason,
    StartFailure,
)

comptime _SEC: UInt64 = 1_000_000_000
comptime _MS: UInt64 = 1_000_000


def at(secs: UInt64) -> StoreTime:
    return StoreTime(secs * _SEC)


def _lengths() -> LogLengths:
    """The stream lengths every output of these tests reports."""
    return LogLengths(
        stdout_bytes=2_621_440,
        stderr_bytes=100,
        stdout_dropped=0,
        stderr_dropped=7,
    )


def _usage(peak_memory_bytes: UInt64, cpu_time_ns: UInt64) -> ResourceUsage:
    return ResourceUsage(
        cpu_time_ns=cpu_time_ns,
        peak_memory_bytes=peak_memory_bytes,
        cpu_throttle=Optional[CpuThrottle](),
        cpu_pressure_some_ns=Optional[UInt64](),
        cpu_peak=Optional[CpuPeak](),
        peak_swap_bytes=Optional[UInt64](),
        peak_open_files=Optional[UInt64](),
    )


def _series() -> CpuSeries:
    return CpuSeries.new(4, [8, 16], 6_000_000, False).value().copy()


def _memory_series() -> MemorySeries:
    return MemorySeries.new(2, [300, 400], 6_000_000, False).value().copy()


def _output(stdout: String) -> Output:
    return Output(
        stdout=stdout.copy(),
        stderr=String("err"),
        truncated=False,
        usage=Optional[ResourceUsage](_usage(4096, 1500 * _MS)),
        logs=Optional[LogLengths](_lengths()),
        cpu_series=Optional[CpuSeries](_series()),
        memory_series=Optional[MemorySeries](_memory_series()),
    )


def _job(
    text: String, state: JobState, retention_ends: Optional[StoreTime]
) -> JobRecord:
    return JobRecord(
        id=JobId(_checked=text),
        spec=full_spec(),
        priority=0,
        state=state,
        submitted_at=at(1),
        placed_at=Optional[StoreTime](at(2)),
        started_at=Optional[StoreTime](at(3)),
        ended_at=Optional[StoreTime](),
        host=Optional[HostId](),
        cancel_requested=False,
        cancel_requested_at=Optional[StoreTime](),
        result=Optional[JobResult](),
        start_failure_detail=Optional[String](),
        lost_cause=Optional[LostCause](),
        retention_ends=retention_ends,
        deadline_floor=Optional[StoreTime](),
        client=Optional[ClientName](),
        failed_prepares=0,
        prepare_bars=OrderedMap[HostId, Exclusion](),
        held_refusals=List[HostId](),
        capacity_refusals=List[HostId](),
        input_refusals=List[HostId](),
        queue=QueueTrail(),
        attempt=AttemptTrail(),
        retry_memory_bytes=Optional[UInt64](),
        class_=JobClass.Default,
        carried=Carried(),
    )


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _retention() -> Retention:
    """The one-minute window, the shortest."""
    try:
        return Retention.new(60 * _SEC)
    except e:
        return Retention.DEFAULT


def _refusal(window_ns: UInt64) -> Optional[RetentionError]:
    """The error `Retention.new` refuses `window_ns` with, or nothing."""
    try:
        _ = Retention.new(window_ns)
    except e:
        return Optional[RetentionError](e)
    return Optional[RetentionError]()


def _check_end(
    end: JobEnd,
    state: JobState,
    reason: Optional[ResultReason],
    exit_code: Optional[Int32],
    silent: Bool,
) raises:
    var name = end.name()
    assert_true(end.state() == state, name + ": state of the end")
    var record = ended(_job("e", JobState.Running, Optional[StoreTime]()), end, at(9), _retention())
    assert_true(record.state == state, name + ": state of the record")
    assert_true(record.ended_at.value() == at(9), name + ": ended_at")
    assert_true(record.retention_ends.value() == at(69), name + ": retention_ends")
    if silent:
        assert_true(record.lost_cause.value() == LostCause.HostSilent, name + ": cause")
    else:
        assert_false(Bool(record.lost_cause), name + ": no cause")
    if not reason:
        assert_false(Bool(record.result), name + ": no result")
        return
    assert_true(Bool(record.result), name + ": a result")
    var result = record.result.value().copy()
    assert_true(result.reason == reason.value(), name + ": reason")
    var want_code = result.exit_code
    assert_true(Bool(want_code) == Bool(exit_code), name + ": exit code presence")
    if exit_code:
        assert_true(want_code.value() == exit_code.value(), name + ": exit code")
    var want = JobResult(
        exit_code=result.exit_code,
        reason=result.reason,
        stdout_tail=String("ok"),
        stderr_tail=String("err"),
        truncated=False,
        timing=JobTiming(
            queued_at=at(1),
            placed_at=Optional[StoreTime](at(2)),
            started_at=Optional[StoreTime](at(3)),
            ended_at=at(9),
        ),
        usage=Optional[ResourceUsage](_usage(4096, 1500 * _MS)),
        logs=Optional[LogLengths](_lengths()),
        cpu_series=Optional[CpuSeries](_series()),
        memory_series=Optional[MemorySeries](_memory_series()),
        input_failure=Optional[String](),
    )
    assert_true(result == want, name + ": the whole result")


def test_every_end_has_its_state_and_its_result() raises:
    """Every end maps to its state, its result reason and exit code (an exit of
    0 succeeded, another failed; a wall limit, a memory stop and a host-memory
    kill failed; a cancel is cancelled), its result keeps the tails, the timing,
    the usage, the stream lengths and the series, a lost or never-started end
    has no result, and only a silent host leaves a lost cause. Catches an end
    mapped to the wrong state or reason (a clean exit read as failed, a wall
    limit read as an exit, a cancel without its reason, a host-memory kill read
    as the job's own memory stop or a plain exit), an exit code dropped or
    invented, the reported stream lengths or CPU or memory series dropped, a
    result made for a job lost or failed to start, and a lost cause kept on an
    end other than a silent host's, or not kept on that one."""
    var none_code = Optional[Int32]()
    _check_end(
        JobEnd.exited(0, _output("ok")),
        JobState.Succeeded,
        Optional[ResultReason](ResultReason.Exit),
        Optional[Int32](Int32(0)),
        False,
    )
    _check_end(
        JobEnd.exited(3, _output("ok")),
        JobState.Failed,
        Optional[ResultReason](ResultReason.Exit),
        Optional[Int32](Int32(3)),
        False,
    )
    _check_end(
        JobEnd.wall_limit(Optional[Int32](Int32(137)), _output("ok")),
        JobState.Failed,
        Optional[ResultReason](ResultReason.WallLimit),
        Optional[Int32](Int32(137)),
        False,
    )
    _check_end(
        JobEnd.memory(none_code, _output("ok")),
        JobState.Failed,
        Optional[ResultReason](ResultReason.Memory),
        none_code,
        False,
    )
    _check_end(
        JobEnd.host_memory(Optional[Int32](Int32(137)), _output("ok")),
        JobState.Failed,
        Optional[ResultReason](ResultReason.HostMemory),
        Optional[Int32](Int32(137)),
        False,
    )
    _check_end(
        JobEnd.cancelled(Optional[Int32](Int32(143)), _output("ok")),
        JobState.Cancelled,
        Optional[ResultReason](ResultReason.Cancelled),
        Optional[Int32](Int32(143)),
        False,
    )
    _check_end(
        JobEnd.lost(),
        JobState.Lost,
        Optional[ResultReason](),
        none_code,
        False,
    )
    _check_end(
        JobEnd.host_silent(),
        JobState.Lost,
        Optional[ResultReason](),
        none_code,
        True,
    )
    _check_end(
        JobEnd.failed_to_start(StartFailure.StartTimeout),
        JobState.failed_to_start(StartFailure.StartTimeout),
        Optional[ResultReason](),
        none_code,
        False,
    )


def test_a_refusal_keeps_its_code_and_an_input_failure_its_reason() raises:
    """A refused start keeps the agent's code whole as the start failure detail
    and has no result, for both failures; an input failure ends the job failed
    with the input-failed reason, its exit code and its input's code, and no
    detail; a start timeout keeps no detail. Catches an agent's refusal kept
    without its code (or with it as a result), its failure read as another, an
    input failure read as the job's own end (its reason, its code or its exit
    code lost), and a code kept on an end that has none."""
    var retention = _retention()
    var failures = [StartFailure.InputUnavailable, StartFailure.AgentRefused]
    for i in range(len(failures)):
        var failure = failures[i]
        var refused = ended(
            _job("e", JobState.Starting, Optional[StoreTime]()),
            JobEnd.refused(failure, String("input-not-allowed")),
            at(9),
            retention,
        )
        assert_true(refused.state == JobState.failed_to_start(failure), "refused state")
        assert_true(
            refused.start_failure_detail.value() == "input-not-allowed",
            "refused detail",
        )
        assert_false(Bool(refused.result), "refused has no result")
    var failed = ended(
        _job("e", JobState.Starting, Optional[StoreTime]()),
        JobEnd.input_failed(
            Optional[Int32](Int32(0)), String("input-unreadable"), _output("ok")
        ),
        at(9),
        retention,
    )
    assert_true(failed.state == JobState.Failed, "input failed state")
    assert_false(Bool(failed.start_failure_detail), "input failed detail")
    var result = failed.result.value().copy()
    assert_true(result.reason == ResultReason.InputFailed, "input failed reason")
    assert_true(result.exit_code.value() == 0, "input failed exit code")
    assert_true(result.input_failure.value() == "input-unreadable", "input failure")
    var timed_out = ended(
        _job("e", JobState.Starting, Optional[StoreTime]()),
        JobEnd.failed_to_start(StartFailure.StartTimeout),
        at(9),
        retention,
    )
    assert_false(Bool(timed_out.start_failure_detail), "timeout has no detail")


def test_a_tail_is_cut_to_its_last_bytes_on_a_character_boundary() raises:
    """A tail at the cap and an empty one are kept uncut; one byte over with a
    two-byte first character cuts after that character and keeps the three-byte
    last one whole; one byte over of one-byte characters keeps exactly the cap;
    the host's own truncated flag survives an end that cuts nothing. Catches a
    cap that is not enforced, one that keeps the head instead of the tail, a
    cut that splits a character, a tail at the cap read as cut, and a flag the
    host set that the store drops."""
    var at_cap = _rep("a", MAX_LOG_STREAM_LEN)
    var same = tail_of(at_cap.copy())
    assert_true(same.text == at_cap, "at the cap: kept")
    assert_false(same.cut, "at the cap: not cut")
    var empty = tail_of(String(""))
    assert_true(empty.text == "", "empty: kept")
    assert_false(empty.cut, "empty: not cut")

    # One byte over, with the first character two bytes long: the cut would
    # fall inside it, so it moves to the character after, and the last
    # character (three bytes) is kept whole.
    var body = _rep("a", MAX_LOG_STREAM_LEN - 4)
    var over = String("é") + body + String("€")
    assert_equal(over.byte_length(), MAX_LOG_STREAM_LEN + 1)
    var cut = tail_of(over^)
    assert_true(cut.text == body + String("€"), "multi-byte: kept")
    assert_true(cut.cut, "multi-byte: cut")
    assert_true(cut.text.byte_length() <= MAX_LOG_STREAM_LEN, "multi-byte: bounded")

    # One byte over, all one byte long: exactly the cap is kept.
    var ascii = tail_of(String("x") + at_cap)
    assert_true(ascii.text == at_cap, "ascii: kept")
    assert_true(ascii.cut, "ascii: cut")

    # The host's own flag is kept when nothing is cut here.
    var flagged = _output("short")
    flagged.truncated = True
    var record = ended(
        _job("t", JobState.Running, Optional[StoreTime]()),
        JobEnd.exited(0, flagged^),
        at(9),
        Retention.DEFAULT,
    )
    assert_true(record.result.value().truncated, "the host's flag is kept")


def test_a_window_is_at_least_a_minute_and_seven_days_by_default() raises:
    """A zero window and one a nanosecond under a minute are refused with the
    window they asked for, a minute is accepted, the default is seven days, and
    the error's text names the window. Catches a window below the minimum (zero
    included) accepted, the minimum itself refused, and a default other than
    seven days."""
    var zero = _refusal(0)
    assert_true(Bool(zero), "zero is refused")
    assert_true(zero.value() == RetentionError(0), "zero: the window")
    var just_under = 60 * _SEC - 1
    var under = _refusal(just_under)
    assert_true(Bool(under), "just under a minute is refused")
    assert_true(under.value() == RetentionError(just_under), "under: the window")
    assert_false(Bool(_refusal(60 * _SEC)), "a minute is accepted")
    assert_equal(_retention().window_ns(), 60 * _SEC)
    assert_equal(Retention.default().window_ns(), 604_800 * _SEC)
    assert_equal(Retention.ALLOCATION_DEFAULT.window_ns(), 1_209_600 * _SEC)
    assert_equal(
        String(RetentionError(0)),
        "a retention window of 0ns is shorter than the minimum of one minute",
    )


def test_the_sweep_lists_exactly_the_jobs_at_or_past_their_end() raises:
    """The sweep lists a job from the instant of its retention end, not before,
    never a job with no end, and in the order given. Catches a sweep that lists
    a job one instant early, misses one at its end, lists one with no retention
    end, or reorders what it is given."""
    var jobs = List[JobRecord]()
    jobs.append(_job("late", JobState.Succeeded, Optional[StoreTime](at(10))))
    jobs.append(_job("live", JobState.Running, Optional[StoreTime]()))
    jobs.append(_job("early", JobState.Failed, Optional[StoreTime](at(5))))
    jobs.append(_job("later", JobState.Cancelled, Optional[StoreTime](at(11))))
    assert_equal(len(sweep(jobs, at(4))), 0)
    var at5 = sweep(jobs, at(5))
    assert_equal(len(at5), 1)
    assert_true(at5[0] == JobId(_checked="early"), "at 5: early")
    var at10 = sweep(jobs, at(10))
    assert_equal(len(at10), 2)
    assert_true(at10[0] == JobId(_checked="late"), "at 10: late first")
    assert_true(at10[1] == JobId(_checked="early"), "at 10: early second")
    var last = sweep(jobs, StoreTime(UInt64.MAX))
    assert_equal(len(last), 3)
    assert_true(last[0] == JobId(_checked="late"), "at max: late")
    assert_true(last[1] == JobId(_checked="early"), "at max: early")
    assert_true(last[2] == JobId(_checked="later"), "at max: later")


def test_a_raise_at_boot_lifts_an_earlier_end_to_the_boot_plus_the_grace() raises:
    """An earlier retention end is lifted to the boot plus 120 seconds with
    nothing else changed; an end at that instant, a later one and none are left
    alone. Catches a raise from the stored end (stored plus grace) instead of
    from the boot, a raise that lowers a later end, and one that gives a live
    job a retention end."""
    var boot = at(1000)
    var early = _job("early", JobState.Succeeded, Optional[StoreTime](at(10)))
    var raised = raised_at_boot(early, boot)
    var want = early.copy()
    want.retention_ends = Optional[StoreTime](at(1120))
    assert_true(Bool(raised), "an earlier end is raised")
    assert_true(raised.value() == want, "only the retention end changes")
    var at_floor = _job("floor", JobState.Succeeded, Optional[StoreTime](at(1120)))
    assert_false(Bool(raised_at_boot(at_floor, boot)), "an end at the floor stays")
    var later = _job("later", JobState.Succeeded, Optional[StoreTime](at(5000)))
    assert_false(Bool(raised_at_boot(later, boot)), "a later end stays")
    var live = _job("live", JobState.Queued, Optional[StoreTime]())
    assert_false(Bool(raised_at_boot(live, boot)), "a live job gets none")


def _floored(state: JobState, floor: Optional[StoreTime]) -> JobRecord:
    var record = _job("j", state, Optional[StoreTime]())
    record.deadline_floor = floor
    return record^


def test_a_floor_at_boot_is_the_boot_plus_the_grace_for_a_waiting_job_only() raises:
    """A queued, placed or starting job gets a floor of the boot plus 120
    seconds when it has none or an earlier one, and keeps one at or past that;
    a running, succeeded, lost or failed-to-start job gets none. Catches a floor
    added to the stored one (stretching a wait on every boot), a floor that
    lowers a later one, and a floor on a job that waits for nothing: running,
    ended."""
    var boot = at(1000)
    var waiting = [JobState.Queued, JobState.Placed, JobState.Starting]
    for i in range(len(waiting)):
        var state = waiting[i]
        var name = state.name()
        var none_floor = floored_at_boot(_floored(state, Optional[StoreTime]()), boot)
        assert_true(Bool(none_floor), name + ": no floor is set")
        assert_true(
            none_floor.value() == _floored(state, Optional[StoreTime](at(1120))),
            name + ": floor set",
        )
        var earlier = floored_at_boot(_floored(state, Optional[StoreTime](at(1119))), boot)
        assert_true(Bool(earlier), name + ": an earlier floor is raised")
        assert_true(
            earlier.value() == _floored(state, Optional[StoreTime](at(1120))),
            name + ": raised to the boot plus the grace, not past it",
        )
        assert_false(
            Bool(floored_at_boot(_floored(state, Optional[StoreTime](at(1120))), boot)),
            name + ": a floor at the line stays",
        )
        assert_false(
            Bool(floored_at_boot(_floored(state, Optional[StoreTime](at(9000))), boot)),
            name + ": a later floor stays",
        )
    var others = [
        JobState.Running,
        JobState.Succeeded,
        JobState.Lost,
        JobState.failed_to_start(StartFailure.NoCapacity),
    ]
    for i in range(len(others)):
        var state = others[i]
        assert_false(
            Bool(floored_at_boot(_floored(state, Optional[StoreTime]()), boot)),
            state.name() + ": waits for nothing",
        )


def _most(
    usage: Optional[ResourceUsage], series: Optional[MemorySeries], most: Optional[UInt64]
) raises:
    var output = Output()
    output.usage = usage.copy()
    output.memory_series = series.copy()
    var got = output.most_memory_bytes()
    assert_true(Bool(got) == Bool(most), "output: presence")
    if most:
        assert_equal(got.value(), most.value())
    var result = JobResult(
        exit_code=Optional[Int32](Int32(137)),
        reason=ResultReason.Memory,
        stdout_tail=String(""),
        stderr_tail=String(""),
        truncated=False,
        timing=JobTiming(
            queued_at=at(1),
            placed_at=Optional[StoreTime](),
            started_at=Optional[StoreTime](),
            ended_at=at(2),
        ),
        usage=output.usage.copy(),
        logs=Optional[LogLengths](),
        cpu_series=Optional[CpuSeries](),
        memory_series=output.memory_series.copy(),
        input_failure=Optional[String](),
    )
    var from_result = result.most_memory_bytes()
    assert_true(Bool(from_result) == Bool(most), "result: presence")
    if most:
        assert_equal(from_result.value(), most.value())


def test_the_most_memory_held_is_the_larger_of_the_groups_peak_and_the_series_peak() raises:
    """The most memory a job held is the larger of the group's peak and the
    series peak, either alone when only one is reported, and nothing when
    neither is, for an output and for a result alike. Catches the most a job
    held read from one measure alone (the group's peak, which counts the page
    cache a memory limit counts too, or the non-file series, which a poll may
    miss), and a result with neither read as holding something."""
    var mib = UInt64(1) << 20
    var series7 = MemorySeries.new(1, [1, 7, 2], 3_000_000, False)
    _most(Optional[ResourceUsage](), Optional[MemorySeries](), Optional[UInt64]())
    _most(
        Optional[ResourceUsage](_usage(5 * mib, 0)),
        Optional[MemorySeries](),
        Optional[UInt64](5 * mib),
    )
    _most(Optional[ResourceUsage](), series7, Optional[UInt64](7 * mib))
    _most(
        Optional[ResourceUsage](_usage(5 * mib, 0)),
        series7,
        Optional[UInt64](7 * mib),
    )
    _most(
        Optional[ResourceUsage](_usage(9 * mib, 0)),
        series7,
        Optional[UInt64](9 * mib),
    )


def test_digested_at_boot_replaces_the_contents_of_an_ended_job_only() raises:
    """An ended job that still holds file contents is answered with digests and
    nothing else changed; a job that has not ended, and one already digested,
    are answered nothing. Catches an ended job's contents kept after a boot,
    contents dropped from a job that is still to run, and a record changed
    beyond its files."""
    var ended_job = _job("done", JobState.Succeeded, Optional[StoreTime](at(5)))
    var digested = digested_at_boot(ended_job)
    assert_true(Bool(digested), "an ended job drops its contents")
    var want = ended_job.copy()
    want.spec = ended_job.spec.digested()
    assert_true(digested.value() == want, "only the files change")
    assert_false(
        Bool(digested_at_boot(digested.value())), "digests are not digested again"
    )
    var live = _job("live", JobState.Running, Optional[StoreTime]())
    assert_false(Bool(digested_at_boot(live)), "a live job keeps its contents")


def main() raises:
    test_every_end_has_its_state_and_its_result()
    test_a_refusal_keeps_its_code_and_an_input_failure_its_reason()
    test_a_tail_is_cut_to_its_last_bytes_on_a_character_boundary()
    test_a_window_is_at_least_a_minute_and_seven_days_by_default()
    test_the_sweep_lists_exactly_the_jobs_at_or_past_their_end()
    test_a_raise_at_boot_lifts_an_earlier_end_to_the_boot_plus_the_grace()
    test_a_floor_at_boot_is_the_boot_plus_the_grace_for_a_waiting_job_only()
    test_the_most_memory_held_is_the_larger_of_the_groups_peak_and_the_series_peak()
    test_digested_at_boot_replaces_the_contents_of_an_ended_job_only()
    print("test_result.mojo: PASS")
