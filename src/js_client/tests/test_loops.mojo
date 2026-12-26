# =============================================================================
# test_loops.mojo: the loops of the job client (`wait_for_terminal`,
# `follow_logs`, `submit_retrying`) against a fake of the calls they make,
# scripted with the answers of each call in order, and a waiter that records
# each pause asked of it and returns at once: nothing here waits for a clock.
#
# The port of crates/js-client/tests/js_client/loops.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_proto.job import (
    Job,
    JobResult,
    JobSpec,
    JobState,
    ResultReason,
)
from js_proto.service import (
    CancelJobRequest,
    CancelJobResponse,
    GetJobRequest,
    GetJobResponse,
    GetLogsRequest,
    GetLogsResponse,
    GetResultRequest,
    GetResultResponse,
    LogGap,
    LogStream,
    SubmitJobRequest,
    SubmitJobResponse,
)
from proto_codec import decode_proto, encode_proto

from js_client import (
    CODE_FAILED_PRECONDITION,
    CODE_NOT_FOUND,
    CODE_RESOURCE_EXHAUSTED,
    CODE_UNAUTHENTICATED,
    CancelWatch,
    FollowError,
    JobCalls,
    JobError,
    LogSink,
    Outcome,
    Piece,
    WaitError,
    Waiter,
    follow_logs,
    submit_retrying,
    wait_for_terminal,
)


# The fake: the answers of each call, in order. A call with none left fails
# the test by raising a flag error that names it.
struct _Queue[T: Copyable & Movable & Deinitable](Movable):
    var values: List[Optional[Self.T]]
    var fails: List[Optional[JobError]]
    var at: Int

    def __init__(out self):
        self.values = List[Optional[Self.T]]()
        self.fails = List[Optional[JobError]]()
        self.at = 0

    def ok(mut self, var value: Self.T):
        self.values.append(Optional[Self.T](value^))
        self.fails.append(Optional[JobError]())

    def fail(mut self, error: JobError):
        self.values.append(Optional[Self.T]())
        self.fails.append(Optional[JobError](error.copy()))

    def take(mut self, call: String) raises JobError -> Self.T:
        if self.at >= len(self.values):
            raise JobError.flag_error(String("fake"), call + " was called with no answer left")
        var at = self.at
        self.at += 1
        if self.fails[at]:
            raise self.fails[at].value().copy()
        return self.values[at].value().copy()


struct _Script(JobCalls, Movable):
    var submits: _Queue[SubmitJobResponse]
    var jobs: _Queue[GetJobResponse]
    var cancels: _Queue[CancelJobResponse]
    var results: _Queue[GetResultResponse]
    var logs: _Queue[GetLogsResponse]
    var calls: List[String]
    var log_requests: List[GetLogsRequest]
    var submitted: List[SubmitJobRequest]

    def __init__(out self):
        self.submits = _Queue[SubmitJobResponse]()
        self.jobs = _Queue[GetJobResponse]()
        self.cancels = _Queue[CancelJobResponse]()
        self.results = _Queue[GetResultResponse]()
        self.logs = _Queue[GetLogsResponse]()
        self.calls = List[String]()
        self.log_requests = List[GetLogsRequest]()
        self.submitted = List[SubmitJobRequest]()

    def submit_job(mut self, request: SubmitJobRequest) raises JobError -> SubmitJobResponse:
        self.calls.append(String("SubmitJob"))
        self.submitted.append(request.copy())
        return self.submits.take("SubmitJob")

    def get_job(mut self, request: GetJobRequest) raises JobError -> GetJobResponse:
        self.calls.append("GetJob " + request.job_id)
        return self.jobs.take("GetJob")

    def cancel_job(mut self, request: CancelJobRequest) raises JobError -> CancelJobResponse:
        self.calls.append("CancelJob " + request.job_id)
        return self.cancels.take("CancelJob")

    def get_result(mut self, request: GetResultRequest) raises JobError -> GetResultResponse:
        self.calls.append("GetResult " + request.job_id)
        return self.results.take("GetResult")

    def get_logs(mut self, request: GetLogsRequest) raises JobError -> GetLogsResponse:
        self.calls.append("GetLogs " + request.job_id + " " + String(request.from_offset.value()))
        self.log_requests.append(request.copy())
        return self.logs.take("GetLogs")


struct _Paces(Waiter, Movable):
    """A waiter that records every pause asked of it and returns at once."""

    var asked: List[Int]

    def __init__(out self):
        self.asked = List[Int]()

    def wait(mut self, seconds: Int):
        self.asked.append(seconds)


struct _Never(CancelWatch, Movable):
    var polls: Int

    def __init__(out self):
        self.polls = 0

    def requested(mut self) -> Bool:
        self.polls += 1
        return False


struct _Always(CancelWatch, Movable):
    var polls: Int

    def __init__(out self):
        self.polls = 0

    def requested(mut self) -> Bool:
        self.polls += 1
        return True


struct _Collect(LogSink, Movable):
    """A sink that keeps what it is given and refuses what it is told to:
    `refuse` is `Piece.DATA`, `Piece.GAP` or 0 for neither."""

    var data: List[UInt8]
    var seen: List[String]
    var refuse: Int

    def __init__(out self, refuse: Int = 0):
        self.data = List[UInt8]()
        self.seen = List[String]()
        self.refuse = refuse

    def piece(mut self, piece: Piece) raises:
        if piece.kind == Piece.GAP:
            self.seen.append("gap " + String(piece.offset) + "+" + String(piece.length))
        else:
            self.seen.append("data " + String(len(piece.data)))
            self.data.extend(piece.data.copy())
        if piece.kind == self.refuse:
            raise Error("closed")


def _job(state: Int) raises -> GetJobResponse:
    """A read of job `j-1` in `state`."""
    var job = decode_proto[Job](List[UInt8]())
    job.id = String("j-1")
    job.state = JobState(state)
    return GetJobResponse(Optional[Job](job^))


def _result(reason: Int) raises -> GetResultResponse:
    """A result whose reason is `reason`."""
    var result = decode_proto[JobResult](List[UInt8]())
    result.state = JobState(JobState.JOB_STATE_FAILED)
    result.reason = ResultReason(reason)
    return GetResultResponse(Optional[JobResult](result^))


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _page(offset: UInt64, data: String, eof: Bool) raises -> GetLogsResponse:
    """A page of a stream: `data` from `offset`, ending the stream when `eof`."""
    var page = decode_proto[GetLogsResponse](List[UInt8]())
    page.state = JobState(JobState.JOB_STATE_RUNNING)
    page.data = _bytes(data)
    page.offset = offset
    page.next_offset = offset + UInt64(data.byte_length())
    page.eof = eof
    return page^


def _lost() -> JobError:
    """An answer that was lost after the request was sent."""
    return JobError.may_have_acted_error(String("no answer"))


def _unreached() -> JobError:
    return JobError.unreached(String("refused"))


def _submit(id: String) raises -> SubmitJobRequest:
    """A submit of a job with id `id`."""
    var spec = decode_proto[JobSpec](List[UInt8]())
    spec.job_id = id.copy()
    spec.image = String("registry.example/app:1")
    return SubmitJobRequest(Optional[JobSpec](spec^))


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _ints(*items: Int) -> List[Int]:
    var out = List[Int]()
    for item in items:
        out.append(item)
    return out^


def _wait(mut script: _Script, mut paces: _Paces) raises WaitError -> Outcome:
    var never = _Never()
    return wait_for_terminal(script, paces, "j-1", never)


def test_a_wait_pauses_after_each_live_read_until_the_job_ends() raises:
    """A job read as running, running, then succeeded is `SUCCEEDED` after two
    pauses of two seconds, one after each live read, and every read names the
    job."""
    var fake = _Script()
    fake.jobs.ok(_job(JobState.JOB_STATE_RUNNING))
    fake.jobs.ok(_job(JobState.JOB_STATE_RUNNING))
    fake.jobs.ok(_job(JobState.JOB_STATE_SUCCEEDED))
    var paces = _Paces()
    var never = _Never()
    var got = wait_for_terminal(fake, paces, "j-1", never)
    assert_equal(got.code, Outcome.SUCCEEDED.code)
    assert_equal(paces.asked, _ints(2, 2))
    assert_equal(fake.calls, _strings("GetJob j-1", "GetJob j-1", "GetJob j-1"))
    assert_equal(never.polls, 2)


def test_every_ended_state_has_its_own_outcome() raises:
    """Each ended state has its outcome, each of the live states read as live
    first, and only a failed job's result is read: wall limit is `TIMED_OUT`,
    memory and an exit are `FAILED`, and a failed job with no result in the
    answer is `FAILED`."""
    var live: List[Int] = [
        JobState.JOB_STATE_QUEUED,
        JobState.JOB_STATE_PLACED,
        JobState.JOB_STATE_STARTING,
        JobState.JOB_STATE_RUNNING,
    ]
    var states: List[Int] = [
        JobState.JOB_STATE_SUCCEEDED,
        JobState.JOB_STATE_CANCELLED,
        JobState.JOB_STATE_LOST,
        JobState.JOB_STATE_FAILED_TO_START,
        JobState.JOB_STATE_FAILED,
        JobState.JOB_STATE_FAILED,
        JobState.JOB_STATE_FAILED,
        JobState.JOB_STATE_FAILED,
    ]
    # The result's reason to answer, or -1 for a result that is absent, or -2
    # for no result read at all.
    var reasons: List[Int] = [
        -2,
        -2,
        -2,
        -2,
        ResultReason.RESULT_REASON_WALL_LIMIT,
        ResultReason.RESULT_REASON_MEMORY,
        ResultReason.RESULT_REASON_EXIT,
        -1,
    ]
    var wants = List[Outcome]()
    wants.append(Outcome.SUCCEEDED)
    wants.append(Outcome.CANCELLED)
    wants.append(Outcome.LOST)
    wants.append(Outcome.FAILED_TO_START)
    wants.append(Outcome.TIMED_OUT)
    wants.append(Outcome.FAILED)
    wants.append(Outcome.FAILED)
    wants.append(Outcome.FAILED)
    for i in range(len(states)):
        var fake = _Script()
        for j in range(len(live)):
            fake.jobs.ok(_job(live[j]))
        fake.jobs.ok(_job(states[i]))
        if reasons[i] >= 0:
            fake.results.ok(_result(reasons[i]))
        if reasons[i] == -1:
            fake.results.ok(decode_proto[GetResultResponse](List[UInt8]()))
        var paces = _Paces()
        var got = _wait(fake, paces)
        assert_equal(got.code, wants[i].code, String(i))
        assert_equal(len(paces.asked), len(live), String(i))
        var read_result = fake.calls[len(fake.calls) - 1] == "GetResult j-1"
        assert_equal(read_result, states[i] == JobState.JOB_STATE_FAILED, String(i))


def test_the_outcomes_have_their_names_and_meanings() raises:
    """Each outcome prints under its own name and says what its exit status
    means; the status is its code."""
    var all = List[Outcome]()
    all.append(Outcome.SUCCEEDED)
    all.append(Outcome.FAILED)
    all.append(Outcome.CANCELLED)
    all.append(Outcome.TIMED_OUT)
    all.append(Outcome.LOST)
    all.append(Outcome.FAILED_TO_START)
    var names = _strings("succeeded", "failed", "cancelled", "timed-out", "lost", "failed-to-start")
    var codes = _ints(0, 10, 11, 12, 13, 14)
    var meanings = _strings(
        "the job succeeded: it exited with code 0",
        "the job failed: it exited with another code, or was stopped for its memory",
        "the job was cancelled",
        "the job timed out: it was stopped at its wall limit",
        "the job was lost: its container is gone and no result exists",
        "the job failed to start",
    )
    for i in range(len(all)):
        assert_equal(all[i].name(), names[i])
        assert_equal(String(all[i]), names[i])
        assert_equal(all[i].code, codes[i])
        assert_equal(all[i].meaning(), meanings[i])
        assert_true(all[i] == all[i])
    assert_false(Outcome.LOST == Outcome.FAILED)


def test_a_failed_read_or_an_unknown_state_is_no_outcome() raises:
    """A failed read, mid-wait or of a failed job's result, ends the wait with
    the call's error and no outcome, and a state this client does not know (a
    newer server's, or none at all) is `UNKNOWN_STATE` with the whole message."""
    var paces = _Paces()
    var fake = _Script()
    fake.jobs.ok(_job(JobState.JOB_STATE_RUNNING))
    fake.jobs.fail(_lost())
    var failed = False
    try:
        _ = _wait(fake, paces)
    except e:
        failed = True
        assert_equal(e.kind, WaitError.CALL)
        assert_true(e.call.value().may_have_acted())
    assert_true(failed)

    var again = _Script()
    again.jobs.ok(_job(JobState.JOB_STATE_FAILED))
    again.results.fail(JobError.rejected(CODE_NOT_FOUND, "expired"))
    var returned0 = False
    try:
        _ = _wait(again, paces)
        returned0 = True
    except e:
        assert_equal(e.message(), "expired (not-found)")
        assert_equal(String(e), "expired (not-found)")
    assert_false(returned0, "the wait must fail")

    var states = _ints(99, 0, 10)
    for i in range(len(states)):
        var odd = _Script()
        odd.jobs.ok(_job(states[i]))
        var returned1 = False
        try:
            _ = _wait(odd, paces)
            returned1 = True
        except e:
            assert_equal(e.kind, WaitError.UNKNOWN_STATE)
            assert_equal(
                e.message(),
                "job j-1 is in a state this client does not know (" + String(states[i]) + ")",
            )
        assert_false(returned1, "the wait must fail")
    var bare = _Script()
    bare.jobs.ok(decode_proto[GetJobResponse](List[UInt8]()))
    var returned2 = False
    try:
        _ = _wait(bare, paces)
        returned2 = True
    except e:
        assert_equal(
            e.message(), "job j-1 is in a state this client does not know (0)"
        )
    assert_false(returned2, "the wait must fail")


def test_a_due_cancel_is_sent_once_and_the_wait_reads_the_real_end() raises:
    """A cancel wanted at the first live read sends one `CancelJob` for the
    job, with no pause on that round; the wait then goes on reading until the
    job has ended, and the outcome is the job's real end: cancelled, or
    succeeded when it got there first. A cancel that fails ends the wait with
    the call's error."""
    var fake = _Script()
    fake.jobs.ok(_job(JobState.JOB_STATE_RUNNING))
    fake.jobs.ok(_job(JobState.JOB_STATE_RUNNING))
    fake.jobs.ok(_job(JobState.JOB_STATE_RUNNING))
    fake.jobs.ok(_job(JobState.JOB_STATE_CANCELLED))
    fake.cancels.ok(decode_proto[CancelJobResponse](List[UInt8]()))
    var paces = _Paces()
    var always = _Always()
    var got = wait_for_terminal(fake, paces, "j-1", always)
    assert_equal(got.code, Outcome.CANCELLED.code)
    assert_equal(
        fake.calls,
        _strings("GetJob j-1", "CancelJob j-1", "GetJob j-1", "GetJob j-1", "GetJob j-1"),
    )
    assert_equal(paces.asked, _ints(2, 2))
    assert_equal(always.polls, 1)

    var quick = _Script()
    quick.jobs.ok(_job(JobState.JOB_STATE_RUNNING))
    quick.jobs.ok(_job(JobState.JOB_STATE_SUCCEEDED))
    quick.cancels.ok(decode_proto[CancelJobResponse](List[UInt8]()))
    var quick_paces = _Paces()
    var quick_always = _Always()
    var quick_got = wait_for_terminal(quick, quick_paces, "j-1", quick_always)
    assert_equal(quick_got.code, Outcome.SUCCEEDED.code)
    assert_equal(len(quick_paces.asked), 0)

    var broken = _Script()
    broken.jobs.ok(_job(JobState.JOB_STATE_RUNNING))
    broken.cancels.fail(_lost())
    var broken_always = _Always()
    var returned3 = False
    try:
        _ = wait_for_terminal(broken, quick_paces, "j-1", broken_always)
        returned3 = True
    except e:
        assert_equal(e.kind, WaitError.CALL)
        assert_true(e.call.value().may_have_acted())
    assert_false(returned3, "the wait must fail")


def test_a_follow_hands_on_each_byte_once_and_ends_only_at_eof() raises:
    """The stream's pages, across calls whose offsets advance by each answer's
    `next_offset`, reach the sink as their concatenation exactly once; a page
    that says the job ended but is not `eof` is read past (the drain); an empty
    page is followed by a one-second pause and the same offset; and every read
    asks to follow the named stream."""
    var ended = _page(5, " ", False)
    ended.state = JobState(JobState.JOB_STATE_SUCCEEDED)
    var fake = _Script()
    fake.logs.ok(_page(0, "hel", False))
    fake.logs.ok(_page(3, "lo", False))
    fake.logs.ok(_page(5, "", False))
    fake.logs.ok(ended^)
    fake.logs.ok(_page(6, "world", True))
    var paces = _Paces()
    var sink = _Collect()
    follow_logs(fake, paces, "j-1", LogStream(LogStream.LOG_STREAM_STDOUT), sink)
    assert_equal(String(unsafe_from_utf8=Span(sink.data)), "hello world")
    var offsets = List[UInt64]()
    for i in range(len(fake.log_requests)):
        offsets.append(fake.log_requests[i].from_offset.value())
    assert_equal(len(offsets), 5)
    var want: List[UInt64] = [0, 3, 5, 5, 6]
    assert_equal(offsets, want)
    for i in range(len(fake.log_requests)):
        ref request = fake.log_requests[i]
        assert_true(request.follow.value())
        assert_equal(request.stream.number(), LogStream.LOG_STREAM_STDOUT)
        assert_equal(request.job_id, "j-1")
        assert_false(Bool(request.max_bytes))
        assert_false(Bool(request.attempt))
    assert_equal(paces.asked, _ints(1))


def test_a_busy_follow_is_tried_again_and_gaps_are_handed_on() raises:
    """A follow refused because too many wait is tried again from the same
    offset after a five-second pause, the gaps of a page reach the sink in
    order before its data, and the stream named is the one read."""
    var gapped = _page(10, "tail", True)
    gapped.gaps = List[LogGap]()
    gapped.gaps.append(LogGap(UInt64(0), UInt64(4)))
    gapped.gaps.append(LogGap(UInt64(6), UInt64(4)))
    var fake = _Script()
    fake.logs.fail(JobError.rejected(CODE_RESOURCE_EXHAUSTED, "too-many-follows"))
    fake.logs.ok(gapped^)
    var paces = _Paces()
    var sink = _Collect()
    follow_logs(fake, paces, "j-1", LogStream(LogStream.LOG_STREAM_STDERR), sink)
    assert_equal(sink.seen, _strings("gap 0+4", "gap 6+4", "data 4"))
    assert_equal(fake.calls, _strings("GetLogs j-1 0", "GetLogs j-1 0"))
    assert_equal(fake.log_requests[0].stream.number(), LogStream.LOG_STREAM_STDERR)
    assert_equal(paces.asked, _ints(5))


def test_a_refused_follow_or_a_failing_sink_ends_the_follow() raises:
    """A refusal other than a busy one ends the follow with the call's error,
    and a sink that fails on data, or only on a gap (taking the data), ends it
    with `WRITE` and the sink's reason."""
    var paces = _Paces()
    var fake = _Script()
    fake.logs.fail(JobError.rejected(CODE_FAILED_PRECONDITION, "no-live-logs"))
    var sink = _Collect()
    var returned4 = False
    try:
        follow_logs(fake, paces, "j-1", LogStream(LogStream.LOG_STREAM_STDOUT), sink)
        returned4 = True
    except e:
        assert_equal(e.kind, FollowError.CALL)
        assert_equal(e.message(), "no-live-logs (failed-precondition)")
    assert_false(returned4, "the follow must fail")

    var refusals = _ints(Piece.DATA, Piece.GAP)
    for i in range(len(refusals)):
        var page = _page(4, "abc", True)
        if refusals[i] == Piece.GAP:
            page = _page(4, "", True)
        page.gaps = List[LogGap]()
        page.gaps.append(LogGap(UInt64(0), UInt64(4)))
        var two = _Script()
        two.logs.ok(page^)
        var closed = _Collect(refusals[i])
        var returned5 = False
        try:
            follow_logs(two, paces, "j-1", LogStream(LogStream.LOG_STREAM_STDOUT), closed)
            returned5 = True
        except e:
            assert_equal(e.kind, FollowError.WRITE)
            assert_equal(e.message(), "cannot write the log: closed")
            assert_equal(String(e), "cannot write the log: closed")
        assert_false(returned5, "the follow must fail")
        if refusals[i] == Piece.GAP:
            assert_equal(closed.seen, _strings("gap 0+4"))
        else:
            assert_equal(closed.seen, _strings("gap 0+4", "data 3"))


def test_a_lost_follow_is_sent_again_three_times_in_a_row_at_most() raises:
    """A follow whose answer is lost, or whose connection failed, is sent again
    from the same offset after a two-second pause; the count of such tries
    starts again after an answer; and the third loss in a row ends the follow
    with the call's error."""
    var fake = _Script()
    fake.logs.fail(_lost())
    fake.logs.fail(_unreached())
    fake.logs.ok(_page(0, "ab", False))
    fake.logs.fail(_lost())
    fake.logs.fail(_lost())
    fake.logs.ok(_page(2, "c", True))
    var paces = _Paces()
    var sink = _Collect()
    follow_logs(fake, paces, "j-1", LogStream(LogStream.LOG_STREAM_STDOUT), sink)
    assert_equal(String(unsafe_from_utf8=Span(sink.data)), "abc")
    var offsets = List[UInt64]()
    for i in range(len(fake.log_requests)):
        offsets.append(fake.log_requests[i].from_offset.value())
    var want: List[UInt64] = [0, 0, 0, 2, 2, 2]
    assert_equal(offsets, want)
    assert_equal(paces.asked, _ints(2, 2, 2, 2))

    var gone = _Script()
    gone.logs.fail(_lost())
    gone.logs.fail(_lost())
    gone.logs.fail(_lost())
    var gone_paces = _Paces()
    var gone_sink = _Collect()
    var returned6 = False
    try:
        follow_logs(gone, gone_paces, "j-1", LogStream(LogStream.LOG_STREAM_STDOUT), gone_sink)
        returned6 = True
    except e:
        assert_equal(e.kind, FollowError.CALL)
        assert_true(e.call.value().may_have_acted())
    assert_false(returned6, "the follow must fail")
    assert_equal(len(gone.log_requests), 3)
    assert_equal(gone_paces.asked, _ints(2, 2))


def test_a_named_submit_is_sent_again_unchanged_while_its_answer_is_lost() raises:
    """A submit with an id whose answer was lost, then whose connection failed,
    is sent again with the same request each time, with a two-second pause
    between, and answers the answer of the try that got one."""
    var fake = _Script()
    fake.submits.fail(_lost())
    fake.submits.fail(_unreached())
    fake.submits.ok(decode_proto[SubmitJobResponse](List[UInt8]()))
    var paces = _Paces()
    _ = submit_retrying(fake, paces, _submit("nightly-1"))
    assert_equal(len(fake.submitted), 3)
    var sent = encode_proto(_submit("nightly-1"))
    for i in range(3):
        assert_equal(encode_proto(fake.submitted[i]), sent)
    assert_equal(paces.asked, _ints(2, 2))


def test_a_submit_is_not_retried_past_three_tries_a_refusal_or_without_an_id() raises:
    """A named submit is sent three times at most and then fails with the last
    failure; a refusal or a refused token fails at once; and a submit without
    an id is sent once, lost answer or not."""
    var paces = _Paces()
    var fake = _Script()
    fake.submits.fail(_lost())
    fake.submits.fail(_lost())
    fake.submits.fail(_lost())
    var named = _submit("nightly-1")
    var returned7 = False
    try:
        _ = submit_retrying(fake, paces, named)
        returned7 = True
    except e:
        assert_true(e.may_have_acted())
    assert_false(returned7, "the submit must fail")
    assert_equal(len(fake.submitted), 3)
    assert_equal(paces.asked, _ints(2, 2))

    var refusals = List[JobError]()
    refusals.append(JobError.rejected(CODE_FAILED_PRECONDITION, "no-capable-host"))
    refusals.append(JobError.token(CODE_UNAUTHENTICATED))
    for i in range(len(refusals)):
        var one = _Script()
        one.submits.fail(refusals[i])
        var returned8 = False
        var named_one = _submit("nightly-1")
        try:
            _ = submit_retrying(one, paces, named_one)
            returned8 = True
        except e:
            assert_equal(e.message(), refusals[i].message())
        assert_false(returned8, "the submit must fail")
        assert_equal(len(one.submitted), 1)

    var requests = List[SubmitJobRequest]()
    requests.append(_submit(""))
    requests.append(decode_proto[SubmitJobRequest](List[UInt8]()))
    for i in range(len(requests)):
        var once = _Script()
        once.submits.fail(_lost())
        var returned9 = False
        try:
            _ = submit_retrying(once, paces, requests[i])
            returned9 = True
        except e:
            assert_true(e.may_have_acted())
        assert_false(returned9, "the submit must fail")
        assert_equal(len(once.submitted), 1)
    assert_equal(len(paces.asked), 2)


def main() raises:
    test_a_wait_pauses_after_each_live_read_until_the_job_ends()
    test_every_ended_state_has_its_own_outcome()
    test_the_outcomes_have_their_names_and_meanings()
    test_a_failed_read_or_an_unknown_state_is_no_outcome()
    test_a_due_cancel_is_sent_once_and_the_wait_reads_the_real_end()
    test_a_follow_hands_on_each_byte_once_and_ends_only_at_eof()
    test_a_busy_follow_is_tried_again_and_gaps_are_handed_on()
    test_a_refused_follow_or_a_failing_sink_ends_the_follow()
    test_a_lost_follow_is_sent_again_three_times_in_a_row_at_most()
    test_a_named_submit_is_sent_again_unchanged_while_its_answer_is_lost()
    test_a_submit_is_not_retried_past_three_tries_a_refusal_or_without_an_id()
    print("test_loops: PASS")
