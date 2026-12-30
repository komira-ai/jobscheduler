# =============================================================================
# test_client_answers.mojo: what the scenarios note when the service answers
# otherwise than a service should: a call that fails, an answer that holds
# nothing, and a job that shows less than the scenarios read.
#
# Each client function notes what it saw in the text a verdict carries; the
# harnesses here answer wrongly on purpose and the tests hold the notes to
# exact texts. The helpers that read a job (`attempt_of`, `wait_ms`,
# `waits_within_policy`, `same_rows`, `times_of`) are held to their answers on
# jobs built field by field.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_job_service.status import CallStatus
from js_job_service.testing import blank
from js_proto.job import Attempt, Job, JobTimes

from js_job_conformance.client import (
    Notes,
    cancelled,
    listed,
    listed_jobs,
    read,
    result_of,
    same_job,
    state_is,
    submitted,
    times_of,
)
from js_job_conformance.harness import JobHarness, Step, spec
from js_job_conformance.scenarios_retry import (
    Row,
    attempt_of,
    same_rows,
    wait_ms,
    waits_within_policy,
)


struct _Refusing(JobHarness):
    """A service that refuses every call as not found."""

    def __init__(out self):
        pass

    @staticmethod
    def fresh() raises -> Self:
        return Self()

    def call(
        mut self, path: String, body: List[UInt8]
    ) raises CallStatus -> List[UInt8]:
        raise CallStatus.not_found("nothing here")

    def client_name(self) -> String:
        return String("nobody")

    def retention_ns(self) -> UInt64:
        return 0

    def step(mut self, job: String, step: Step) raises -> Bool:
        return False

    def advance(mut self, by_ns: UInt64) raises:
        pass

    def sweep(mut self) raises:
        pass


struct _Mute(JobHarness):
    """A service that answers every call with a message holding nothing."""

    def __init__(out self):
        pass

    @staticmethod
    def fresh() raises -> Self:
        return Self()

    def call(
        mut self, path: String, body: List[UInt8]
    ) raises CallStatus -> List[UInt8]:
        return List[UInt8]()

    def client_name(self) -> String:
        return String("nobody")

    def retention_ns(self) -> UInt64:
        return 0

    def step(mut self, job: String, step: Step) raises -> Bool:
        return False

    def advance(mut self, by_ns: UInt64) raises:
        pass

    def sweep(mut self) raises:
        pass


def test_a_call_that_fails_is_noted_with_its_code_and_message() raises:
    """Every client function that reads an answer notes a refused call as
    `<call>: failed with <Code> "<message>"` and answers nothing."""
    var h = _Refusing()
    var notes = Notes()
    assert_true(submitted(h, notes, "SubmitJob", spec("a")) is None)
    assert_true(read(h, notes, "a") is None)
    assert_true(cancelled(h, notes, "a") is None)
    assert_true(result_of(h, notes, "a") is None)
    assert_true(listed(h, notes) is None)
    assert_true(listed_jobs(h, notes) is None)
    var want = List[String]()
    want.append('SubmitJob: failed with NotFound "nothing here"')
    want.append('GetJob a: failed with NotFound "nothing here"')
    want.append('CancelJob a: failed with NotFound "nothing here"')
    want.append('GetResult a: failed with NotFound "nothing here"')
    want.append('ListJobs: failed with NotFound "nothing here"')
    want.append('ListJobs: failed with NotFound "nothing here"')
    assert_equal(len(notes.items), len(want))
    for i in range(len(want)):
        assert_equal(notes.items[i], want[i])


def test_an_answer_that_holds_nothing_is_noted() raises:
    """A job or result call answered with an empty message notes that the
    answer holds nothing; a listing answered so lists no job."""
    var h = _Mute()
    var notes = Notes()
    assert_true(submitted(h, notes, "SubmitJob", spec("a")) is None)
    assert_true(read(h, notes, "a") is None)
    assert_true(cancelled(h, notes, "a") is None)
    assert_true(result_of(h, notes, "a") is None)
    var want = List[String]()
    want.append("SubmitJob: the answer holds nothing")
    want.append("GetJob a: the answer holds nothing")
    want.append("CancelJob a: the answer holds nothing")
    want.append("GetResult a: the answer holds nothing")
    assert_equal(len(notes.items), len(want))
    for i in range(len(want)):
        assert_equal(notes.items[i], want[i])
    var ids = listed(h, notes)
    assert_equal(len(ids.value()), 0)
    assert_equal(len(listed_jobs(h, notes).value()), 0)
    assert_equal(len(notes.items), len(want))


def test_a_job_not_read_has_no_state_attempt_or_times() raises:
    """A job that was not read is in no state, shows attempt 0 and all-zero
    times; two answers are the same only when both are none or both equal."""
    var none = Optional[Job]()
    assert_false(state_is(none, 1))
    assert_equal(attempt_of(none), 0)
    assert_equal(times_of(none).queued_at_ms, 0)
    var bare = Optional[Job](blank[Job]())
    assert_equal(times_of(bare).queued_at_ms, 0)
    assert_true(same_job(none, none))
    assert_false(same_job(none, bare))
    assert_false(same_job(bare, none))
    assert_true(same_job(bare, bare))
    var shown = blank[Job]()
    shown.attempt = 3
    assert_equal(attempt_of(Optional[Job](shown^)), 3)


def _attempt(ended: Optional[UInt64]) raises -> Attempt:
    """An attempt that ended at `ended` (it shows no times for none)."""
    var one = blank[Attempt]()
    if ended:
        var times = blank[JobTimes]()
        times.ended_at_ms = ended
        one.times = Optional[JobTimes](times^)
    return one^


def _waiting(
    ended: Optional[UInt64], until: Optional[UInt64]
) raises -> Optional[Job]:
    """A job whose one attempt ended at `ended` and that waits until `until`."""
    var shown = blank[Job]()
    shown.attempt_history.append(_attempt(ended))
    shown.retry_not_before_ms = until
    return Optional[Job](shown^)


def test_the_wait_of_a_job_is_read_from_its_last_attempt_and_its_bound() raises:
    """The wait is the time from the end of the last attempt to the job's
    `retry_not_before_ms`, and none when the job was not read, has no attempt,
    its last attempt shows no end, it has no bound or its bound is before that
    end; it is within the policy when it is at least a millisecond and at most
    the policy's largest wait."""
    assert_true(wait_ms(Optional[Job]()) is None)
    assert_true(wait_ms(Optional[Job](blank[Job]())) is None)
    assert_true(wait_ms(_waiting(None, Optional[UInt64](5))) is None)
    assert_true(wait_ms(_waiting(Optional[UInt64](5), None)) is None)
    assert_true(
        wait_ms(_waiting(Optional[UInt64](9), Optional[UInt64](5))) is None
    )
    var wait = wait_ms(_waiting(Optional[UInt64](5), Optional[UInt64](1005)))
    assert_equal(wait.value(), 1000)
    assert_true(
        waits_within_policy(
            _waiting(Optional[UInt64](5), Optional[UInt64](1005))
        )
    )
    assert_false(
        waits_within_policy(_waiting(Optional[UInt64](5), Optional[UInt64](5)))
    )
    assert_false(
        waits_within_policy(
            _waiting(Optional[UInt64](5), Optional[UInt64](99_999_999))
        )
    )
    assert_false(waits_within_policy(Optional[Job]()))


def test_attempt_rows_are_the_same_only_when_each_row_is() raises:
    """Two lists of attempts are the same when they have the same length and
    the same rows in order; a shorter list, and a list that differs in one
    row, are not."""
    var a = List[Row]()
    a.append(Row(1, 2, True))
    a.append(Row(2, 3, False))
    var b = a.copy()
    assert_true(same_rows(a, b))
    var shorter = List[Row]()
    shorter.append(Row(1, 2, True))
    assert_false(same_rows(a, shorter))
    var other = List[Row]()
    other.append(Row(1, 2, True))
    other.append(Row(2, 3, True))
    assert_false(same_rows(a, other))


def main() raises:
    test_a_call_that_fails_is_noted_with_its_code_and_message()
    test_an_answer_that_holds_nothing_is_noted()
    test_a_job_not_read_has_no_state_attempt_or_times()
    test_the_wait_of_a_job_is_read_from_its_last_attempt_and_its_bound()
    test_attempt_rows_are_the_same_only_when_each_row_is()
    print("test_client_answers: PASS")
