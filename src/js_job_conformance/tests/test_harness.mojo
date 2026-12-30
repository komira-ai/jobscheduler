# =============================================================================
# test_harness.mojo: the pieces the scenarios are made of.
#
# `Step` writes as Rust's `Debug` does (the scenarios' notes name steps that
# way), `Notes` joins what did not hold into the verdict, a refusal is checked
# by code and message, a job read twice is the same job only when every field
# is, and a run reports a failing scenario by name.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_raises, assert_true

from connect import GRPC_STATUS_NOT_FOUND, GRPC_STATUS_UNKNOWN

from js_job_service.status import CallStatus
from js_job_service.testing import blank
from js_proto.job import Job

from js_job_conformance.client import Notes, same_job, state_is
from js_job_conformance.harness import (
    Step,
    other_spec,
    retry_policy,
    spec,
)
from js_job_conformance.scenarios_retry import (
    Row,
    calling,
    history,
    retrying,
    wait_ms,
    waits_within_policy,
)
from js_job_conformance.service_harness import ServiceHarness
from js_job_conformance.suite import Report, run_scenario


def test_a_step_is_written_as_rusts_debug_writes_it() raises:
    """Each step's text is the name of its Rust variant, and `Exit` carries its
    code."""
    assert_equal(String(Step.Place()), "Place")
    assert_equal(String(Step.Start()), "Start")
    assert_equal(String(Step.Run()), "Run")
    assert_equal(String(Step.Exit(3)), "Exit(3)")
    assert_equal(String(Step.Exit(-1)), "Exit(-1)")
    assert_equal(String(Step.HostLost()), "HostLost")
    assert_equal(String(Step.StartFailed()), "StartFailed")
    assert_equal(String(Step.DeliverCallback()), "DeliverCallback")
    assert_true(Step.Exit(0) == Step.Exit(0))
    assert_true(Step.Exit(0) != Step.Exit(1))
    assert_true(Step.Place() != Step.Start())


def test_notes_pass_when_nothing_was_noted_and_name_everything_when_not() raises:
    """A held observation notes nothing; two that did not hold are both in the
    verdict, in order, after the scenario's name."""
    var none = Notes()
    none.expect(True, "held")
    none.verdict("Scenario")
    var some = Notes()
    some.expect(False, "first")
    some.expect(True, "held")
    some.push("second")
    with assert_raises(contains="Scenario: first; second"):
        some.verdict("Scenario")


def test_a_refusal_is_held_to_its_code_and_message() raises:
    """`refused` notes a call that was answered, one refused with another code,
    and one refused with another message, and notes nothing for the right
    one."""
    var notes = Notes()
    var right = Optional[CallStatus](CallStatus.unknown_job())
    var seen = notes.refused(
        "right", right, GRPC_STATUS_NOT_FOUND, "unknown-job"
    )
    assert_true(Bool(seen))
    assert_equal(len(notes.items), 0)
    assert_false(
        Bool(notes.refused("none", None, GRPC_STATUS_NOT_FOUND, "unknown-job"))
    )
    _ = notes.refused("code", right, GRPC_STATUS_UNKNOWN, "unknown-job")
    _ = notes.refused("text", right, GRPC_STATUS_NOT_FOUND, "other")
    assert_equal(len(notes.items), 3)
    assert_equal(notes.items[0], "none: was answered, expected NotFound")
    assert_equal(
        notes.items[1],
        'code: expected (Unknown, "unknown-job"), got (NotFound,'
        ' "unknown-job")',
    )
    assert_equal(
        notes.items[2],
        'text: expected (NotFound, "other"), got (NotFound, "unknown-job")',
    )
    var failed = Notes()
    failed.failed_call("GetJob x", CallStatus.unknown_job())
    assert_equal(failed.items[0], 'GetJob x: failed with NotFound "unknown-job"')


def test_two_jobs_are_the_same_only_when_every_field_is() raises:
    """None is the same as none, a job is not the same as none, and two jobs
    differ by any field."""
    var a = blank[Job]()
    a.id = "a"
    var b = blank[Job]()
    b.id = "a"
    assert_true(same_job(None, None))
    assert_false(same_job(a.copy(), None))
    assert_false(same_job(None, b.copy()))
    assert_true(same_job(a.copy(), b.copy()))
    b.attempt = 2
    assert_false(same_job(a.copy(), b.copy()))
    assert_false(state_is(None, 1))
    assert_true(state_is(a.copy(), 0))


def test_the_specs_are_the_rust_suites() raises:
    """The spec of a job id is a pinned image with one command and a ten
    minute wall limit; `other_spec` adds an argument; `retrying` and `calling`
    add the policy and the callback."""
    var plain = spec("x")
    assert_equal(plain.job_id, "x")
    assert_equal(plain.command, "true")
    assert_equal(plain.wall_limit_seconds.value(), 600)
    assert_true(plain.image.endswith(String("a") * 64))
    assert_equal(len(plain.args), 0)
    assert_equal(other_spec("x").args[0], "other")
    var policy = retry_policy(3, 10, 60)
    assert_equal(policy.max_attempts, 3)
    assert_equal(policy.initial_backoff_seconds.value(), 10)
    assert_equal(policy.max_backoff_seconds.value(), 60)
    assert_equal(retrying("x", 2).retry.value().max_attempts, 2)
    var called = calling("x", 2)
    assert_equal(len(called.callback.value().signing_key), 32)
    assert_false(Bool(called.callback.value().deadline_seconds))


def test_an_attempt_history_and_a_wait_are_read_from_the_job() raises:
    """A job with no history shows no rows and no wait; the rows are written
    as Rust's `Debug` writes them."""
    assert_equal(len(history(None)), 0)
    var job = blank[Job]()
    assert_equal(len(history(job.copy())), 0)
    assert_false(Bool(wait_ms(None)))
    assert_false(Bool(wait_ms(job.copy())))
    assert_false(waits_within_policy(job.copy()))
    assert_equal(String(Row(1, 3, True)), "(1, HostLost, true)")
    assert_equal(String(Row(2, 1, False)), "(2, Succeeded, false)")
    assert_equal(String(Row(2, 2, False)), "(2, Failed, false)")
    assert_equal(String(Row(2, 4, False)), "(2, StartFailed, false)")
    assert_equal(String(Row(2, 5, False)), "(2, Cancelled, false)")
    assert_equal(String(Row(2, 0, False)), "(2, Unspecified, false)")


def test_a_report_names_the_scenarios_that_failed() raises:
    """`failed` lists the scenarios with a verdict, `verdict_of` gives one's
    text, and `text` writes a line each."""
    var report = Report()
    report.names.append("A")
    report.verdicts.append("")
    report.names.append("B")
    report.verdicts.append("B: it broke")
    var failed = report.failed()
    assert_equal(len(failed), 1)
    assert_equal(failed[0], "B")
    assert_equal(report.verdict_of("B"), "B: it broke")
    assert_equal(report.text(), "A: passed\nB: FAILED B: it broke\n")


def test_a_scenario_that_is_not_one_is_an_error() raises:
    """An index past the 15 scenarios is an error, not a pass."""
    var harness = ServiceHarness()
    with assert_raises(contains="no scenario 15"):
        run_scenario(harness, 15)


def main() raises:
    test_a_step_is_written_as_rusts_debug_writes_it()
    test_notes_pass_when_nothing_was_noted_and_name_everything_when_not()
    test_a_refusal_is_held_to_its_code_and_message()
    test_two_jobs_are_the_same_only_when_every_field_is()
    test_the_specs_are_the_rust_suites()
    test_an_attempt_history_and_a_wait_are_read_from_the_job()
    test_a_report_names_the_scenarios_that_failed()
    test_a_scenario_that_is_not_one_is_an_error()
    print("test_harness: PASS")
