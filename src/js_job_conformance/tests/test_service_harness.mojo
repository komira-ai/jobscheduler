# =============================================================================
# test_service_harness.mojo: the hooks of the real-service harness.
#
# The hooks make the moves only the server makes; each one refuses a move the
# job is in no state to take, as the Rust `Real.step` does, and leaves the job
# as it was.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_proto.job import JobState as WireState

from js_job_conformance.client import Notes, read, submitted
from js_job_conformance.harness import NS_PER_SECOND, Step, spec
from js_job_conformance.service_harness import ServiceHarness


def test_a_step_on_a_malformed_or_unknown_id_is_refused() raises:
    """A step on an id that is not a job id, and on one no job has, is
    refused."""
    var h = ServiceHarness()
    assert_false(h.step("bad id!", Step.Place()))
    assert_false(h.step("nobody", Step.Place()))


def test_a_job_that_has_ended_takes_no_exit_and_no_loss() raises:
    """The end of an ended job is refused (the store would answer it without an
    error), and so is the loss of its host and the failure of its start."""
    var h = ServiceHarness()
    var notes = Notes()
    _ = submitted(h, notes, "SubmitJob", spec("done"))
    assert_true(h.step("done", Step.Place()))
    assert_true(h.step("done", Step.Start()))
    assert_true(h.step("done", Step.Run()))
    assert_true(h.step("done", Step.Exit(0)))
    assert_false(h.step("done", Step.Exit(1)))
    assert_false(h.step("done", Step.HostLost()))
    assert_false(h.step("done", Step.StartFailed()))
    assert_false(h.step("done", Step.DeliverCallback()))
    assert_equal(len(notes.items), 0)


def test_a_place_waits_for_the_clock_and_a_second_place_is_refused() raises:
    """A placed job is not placed again; time moves the service's clock, and
    the retention the harness reports is the shortest window."""
    var h = ServiceHarness()
    var notes = Notes()
    _ = submitted(h, notes, "SubmitJob", spec("a"))
    assert_true(h.step("a", Step.Place()))
    assert_false(h.step("a", Step.Place()))
    var before = read(h, notes, "a").value().times.value().queued_at_ms
    h.advance(NS_PER_SECOND)
    _ = submitted(h, notes, "SubmitJob", spec("b"))
    var after = read(h, notes, "b").value().times.value().queued_at_ms
    # The fake store charges a little time per write, so the gap is at least the advance.
    assert_true(after - before >= 1000)
    assert_equal(h.retention_ns(), 60 * NS_PER_SECOND)
    assert_equal(h.client_name(), "conformance")
    assert_equal(len(notes.items), 0)


def test_a_call_is_made_as_the_conformance_client() raises:
    """A call by path reaches the service as the client `conformance`: a
    submitted job records the name."""
    var h = ServiceHarness()
    var notes = Notes()
    var job = submitted(h, notes, "SubmitJob", spec("mine"))
    assert_equal(job.value().client.value(), "conformance")
    assert_equal(job.value().state.value, WireState.JOB_STATE_QUEUED)
    assert_equal(len(notes.items), 0)


def main() raises:
    test_a_step_on_a_malformed_or_unknown_id_is_refused()
    test_a_job_that_has_ended_takes_no_exit_and_no_loss()
    test_a_place_waits_for_the_clock_and_a_second_place_is_refused()
    test_a_call_is_made_as_the_conformance_client()
    print("test_service_harness: PASS")
