# =============================================================================
# test_per_job_end.mojo: the end a listed result records for a job: a refused
# start keeps the agent's code, an input failure, a kill the agent made for its
# host, a kill for the host's memory, and what each costs the job's record and
# the start failures told to the metrics.
#
# The port of the tests a_refused_start_keeps_the_agents_code_and_names_the_
# input_that_was_unavailable, an_input_failure_on_a_job_that_ran_ends_it_as_an_
# input_failure_whatever_the_outcome, a_kill_the_agent_made_for_its_host_ends_
# the_job_lost, a_failed_result_flagged_for_host_memory_ends_the_attempt_for_
# host_memory, an_input_failure_on_a_job_that_never_ran_is_ignored, an_input_
# failed_result_fails_the_job_with_the_reason_and_the_code and a_refused_start_
# is_stored_with_its_code_and_counted of crates/js-lease-server/src/per_job_
# tests.rs.
#
# Differences from the Rust tests: the sink of start failures is a
# `PassMetrics`, read through `failures()` (and `refused()` for the codes of the
# refusals); an end is compared with `JobEnd.__eq__`.
#
# Catches: a code that is dropped, a refusal of the host's input blamed on the
# agent, a new code read as the host's input, an input failure hidden behind the
# outcome's own end, an exit status made up or dropped, a silence stop or a
# drain's stop ended as the job's own failure, a cancel read as a lost host, a
# host-memory kill read as the job's own failure, a flag an outcome cannot carry
# turning a success or a cancel into a retry, an input failure stored as a plain
# exit, and one counted as a start that failed.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobEnd, JobRecord, JobState, ResultReason, StartFailure
from js_wire import Ack, JobResult, Outcome

from js_server_passes.metrics import PassMetrics
from js_server_passes.per_job_result import NO_EXIT_CODE, end_of
from js_server_passes.testing import booked_share, placed, run, spec, tables
from js_server_passes.testing_per_job import (
    done,
    ended,
    listed_end,
    result,
    spec_once,
    status,
)


def _same(found: Optional[JobEnd], want: JobEnd) -> Bool:
    return Bool(found) and found.value() == want


def _kept(failure: StartFailure, detail: String) -> JobEnd:
    return JobEnd.refused(failure, detail)


def test_a_refused_start_keeps_the_agents_code_and_names_the_input_that_was_unavailable() raises:
    """A start the agent refused with the code `detail` ends as the agent's
    refusal keeping the code: `input-unavailable` is the host's input failing,
    `input-not-allowed` and a code this version does not know are the agent's
    refusal, and a refusal with no code keeps none."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()

    var found = ended(Outcome.FailedToStart, None)
    found.detail = Optional[String](String("input-unavailable"))
    assert_true(_same(end_of(job, found), _kept(StartFailure.InputUnavailable, "input-unavailable")))
    found.detail = Optional[String](String("input-not-allowed"))
    assert_true(_same(end_of(job, found), _kept(StartFailure.AgentRefused, "input-not-allowed")))
    found.detail = Optional[String](String("some-later-code"))
    assert_true(_same(end_of(job, found), _kept(StartFailure.AgentRefused, "some-later-code")))
    found.detail = None
    assert_true(_same(end_of(job, found), JobEnd.failed_to_start(StartFailure.AgentRefused)))


struct _Case(Copyable, Movable):
    var cancelled: Bool
    var outcome: Outcome
    var code: Optional[Int32]

    def __init__(out self, cancelled: Bool, outcome: Outcome, code: Optional[Int32]):
        self.cancelled = cancelled
        self.outcome = outcome
        self.code = code


def test_an_input_failure_on_a_job_that_ran_ends_it_as_an_input_failure_whatever_the_outcome() raises:
    """A job that ran and whose result names an input that failed ends as an
    input failure, with exactly the exit status the agent reported (none stays
    none, a stop nobody asked for and a cancel keep theirs), the failure's code
    and the output, whatever the outcome: succeeded, failed, killed with and
    without a cancel intent, timed out, out of memory."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var cancelled = job.copy()
    cancelled.cancel_requested = True
    var cases = List[_Case]()
    cases.append(_Case(False, Outcome.Succeeded, status(0)))
    cases.append(_Case(False, Outcome.Failed, status(2)))
    cases.append(_Case(False, Outcome.Killed, status(137)))
    cases.append(_Case(False, Outcome.Killed, None))
    cases.append(_Case(True, Outcome.Killed, status(143)))
    cases.append(_Case(True, Outcome.Killed, None))
    cases.append(_Case(False, Outcome.TimedOut, status(124)))
    cases.append(_Case(False, Outcome.TimedOut, None))
    cases.append(_Case(False, Outcome.OutOfMemory, status(137)))
    cases.append(_Case(False, Outcome.OutOfMemory, None))
    var codes = List[String]()
    codes.append("input-unreadable")
    codes.append("host-port-lost")
    for c in range(len(codes)):
        for i in range(len(cases)):
            ref one = cases[i]
            var reported = ended(one.outcome, one.code)
            reported.input_failure = Optional[String](codes[c].copy())
            var record = cancelled.copy() if one.cancelled else job.copy()
            var want = JobEnd.input_failed(one.code, codes[c].copy(), done())
            assert_true(
                _same(end_of(record, reported), want),
                codes[c] + " " + String(one.outcome) + " case " + String(i),
            )


def _end(job: JobRecord, outcome: Outcome, detail: Optional[String]) -> Optional[JobEnd]:
    var reported = ended(outcome, None)
    reported.detail = detail.copy()
    return end_of(job, reported)


def test_a_kill_the_agent_made_for_its_host_ends_the_job_lost() raises:
    """A `killed` result the agent made for its host's sake (detail
    `silence-stop` or `host-stop`, alone or before a `:`) ends the job as lost,
    the end that retries on another host, whatever exit status it names; a
    cancel the client asked for still ends it cancelled; a `killed` result with
    no detail or any other one, and a `failed` result with `silence-stop`,
    still end as a failure with `NO_EXIT_CODE`."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var cancelled = job.copy()
    cancelled.cancel_requested = True
    var stops = List[String]()
    stops.append("silence-stop")
    stops.append("host-stop")
    stops.append("silence-stop: 300000 ms")
    for i in range(len(stops)):
        var detail = Optional[String](stops[i].copy())
        assert_true(_same(_end(job, Outcome.Killed, detail), JobEnd.lost()), stops[i])
        assert_true(
            _same(_end(cancelled, Outcome.Killed, detail), JobEnd.cancelled(None, done())),
            stops[i],
        )
    var failed = JobEnd.exited(NO_EXIT_CODE, done())
    var others = List[Optional[String]]()
    others.append(None)
    others.append(Optional[String](String("")))
    others.append(Optional[String](String("stopped")))
    others.append(Optional[String](String("silence-stopped")))
    for i in range(len(others)):
        assert_true(_same(_end(job, Outcome.Killed, others[i]), failed), "detail " + String(i))
    assert_true(_same(_end(job, Outcome.Failed, Optional[String](String("silence-stop"))), failed))


def _flagged(outcome: Outcome, exit_code: Optional[Int32]) -> JobResult:
    var reported = ended(outcome, exit_code)
    reported.host_memory = True
    return reported^


def test_a_failed_result_flagged_for_host_memory_ends_the_attempt_for_host_memory() raises:
    """A `failed` result whose agent says the kernel ended the job for its
    host's memory ends the attempt for host memory with the exit status it
    reported, also when the result names an input that failed (the kill ended
    the job) and when it reports none; the same result without the flag is a
    plain failure; and the flag beside any other outcome is not read: a
    success, a stop the server asked for (a cancel), a stop with no reason of
    the host, a wall-limit stop and the job's own memory stop each end as they
    did."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    assert_true(
        _same(end_of(job, _flagged(Outcome.Failed, status(137))), JobEnd.host_memory(status(137), done()))
    )
    assert_true(_same(end_of(job, _flagged(Outcome.Failed, None)), JobEnd.host_memory(None, done())))
    var with_input = _flagged(Outcome.Failed, status(137))
    with_input.input_failure = Optional[String](String("input-unreadable"))
    assert_true(_same(end_of(job, with_input), JobEnd.host_memory(status(137), done())))
    assert_true(
        _same(end_of(job, ended(Outcome.Failed, status(137))), JobEnd.exited(137, done()))
    )

    var cancelled = job.copy()
    cancelled.cancel_requested = True
    assert_true(
        _same(end_of(job, _flagged(Outcome.Succeeded, status(0))), JobEnd.exited(0, done()))
    )
    assert_true(
        _same(end_of(cancelled, _flagged(Outcome.Killed, None)), JobEnd.cancelled(None, done()))
    )
    assert_true(
        _same(end_of(job, _flagged(Outcome.Killed, None)), JobEnd.exited(NO_EXIT_CODE, done()))
    )
    assert_true(
        _same(end_of(job, _flagged(Outcome.TimedOut, status(137))), JobEnd.wall_limit(status(137), done()))
    )
    assert_true(
        _same(end_of(job, _flagged(Outcome.OutOfMemory, status(137))), JobEnd.memory(status(137), done()))
    )


def test_an_input_failure_on_a_job_that_never_ran_is_ignored() raises:
    """A result that never ran the job ignores an input failure it names: a
    start the agent refused ends by its refusal (the code kept, none when it
    gave none), and an outcome this version does not know ends nothing."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var refused = ended(Outcome.FailedToStart, None)
    refused.input_failure = Optional[String](String("input-unreadable"))
    assert_true(_same(end_of(job, refused), JobEnd.failed_to_start(StartFailure.AgentRefused)))
    refused.detail = Optional[String](String("input-unavailable"))
    assert_true(
        _same(end_of(job, refused), _kept(StartFailure.InputUnavailable, "input-unavailable"))
    )
    var unknown = ended(Outcome.Unknown, None)
    unknown.input_failure = Optional[String](String("host-port-lost"))
    assert_true(not end_of(job, unknown))


def test_an_input_failed_result_fails_the_job_with_the_reason_and_the_code() raises:
    """A result with an input failure moves a job the host listed as starting,
    or running, to failed with the reason input failed, the agent's code of the
    input and the exit status it reported kept in the stored result, and no
    start failure is counted for it."""
    for running in range(2):
        var r = tables()
        var made = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())
        var id = made[0].id.copy()
        _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
        if running == 1:
            _ = r.jobs.transition(id, JobState.Starting, JobState.Running)
        var reported = result("job-a", String(made[1].allocation_id), Outcome.Failed, status(2))
        reported.input_failure = Optional[String](String("host-port-lost"))
        var failures = PassMetrics()
        var ack = listed_end(r.jobs, failures, reported^)
        assert_true(Bool(ack) and ack.value() == Ack.Accepted, String(running))
        var stored = r.jobs.get_job(id).value().copy()
        assert_true(stored.state == JobState.Failed, String(running))
        ref kept = stored.result.value()
        assert_true(kept.reason == ResultReason.InputFailed, String(running))
        assert_equal(kept.input_failure.value(), "host-port-lost")
        assert_equal(kept.exit_code.value(), Int32(2))
        assert_equal(kept.stdout_tail, "done\n")
        assert_equal(len(failures.failures()), 0)


def test_a_refused_start_is_stored_with_its_code_and_counted() raises:
    """A start the agent refused with `input-unavailable` ends the job as
    failed to start with the start failure input unavailable, stores the
    agent's code as the start failure detail and counts the start failure once;
    a refusal with another code is counted as the agent's and keeps its code,
    one with a provider's reason after its code keeps the whole detail as the
    agent sent it, and one with no code stores no detail. The job asks for one
    attempt (`spec_once`), so a refusal of the host's cause ends it, where the
    farm would requeue a job with no policy."""
    var details = List[Optional[String]]()
    var failures = List[StartFailure]()
    details.append(Optional[String](String("input-unavailable")))
    failures.append(StartFailure.InputUnavailable)
    details.append(Optional[String](String("input-not-allowed")))
    failures.append(StartFailure.AgentRefused)
    details.append(Optional[String](String("provider-refused: tree list not supported: missing_sidecar")))
    failures.append(StartFailure.AgentRefused)
    details.append(None)
    failures.append(StartFailure.AgentRefused)
    for i in range(len(details)):
        var r = tables()
        var made = placed(r.jobs, "job-a", "host-a", spec_once(), booked_share())
        var id = made[0].id.copy()
        var refusal = result("job-a", String(made[1].allocation_id), Outcome.FailedToStart, None)
        refusal.detail = details[i].copy()
        var metrics = PassMetrics()
        var ack = listed_end(r.jobs, metrics, refusal^)
        assert_true(Bool(ack) and ack.value() == Ack.Accepted, String(i))
        var stored = r.jobs.get_job(id).value().copy()
        assert_true(stored.state == JobState.failed_to_start(failures[i]), String(i))
        assert_equal(Bool(stored.start_failure_detail), Bool(details[i]), String(i))
        if details[i]:
            assert_equal(stored.start_failure_detail.value(), details[i].value())
        var told = metrics.failures()
        assert_equal(len(told), 1, String(i))
        assert_true(told[0] == failures[i], String(i))
        var codes = metrics.refused()
        assert_equal(len(codes), 1, String(i))
        if details[i]:
            assert_equal(codes[0].code, details[i].value())
        else:
            assert_equal(codes[0].code, "none")


def main() raises:
    test_a_refused_start_keeps_the_agents_code_and_names_the_input_that_was_unavailable()
    test_an_input_failure_on_a_job_that_ran_ends_it_as_an_input_failure_whatever_the_outcome()
    test_a_kill_the_agent_made_for_its_host_ends_the_job_lost()
    test_a_failed_result_flagged_for_host_memory_ends_the_attempt_for_host_memory()
    test_an_input_failure_on_a_job_that_never_ran_is_ignored()
    test_an_input_failed_result_fails_the_job_with_the_reason_and_the_code()
    test_a_refused_start_is_stored_with_its_code_and_counted()
    print("test_per_job_end: PASS")
