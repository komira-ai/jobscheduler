# =============================================================================
# test_cancel.mojo: CancelJob (js_job_service.cancel), through the service.
#
# The port of the cases of crates/js-lease-server/src/job_api/cancel_tests.rs
# that need no scheduler: a queued job is cancelled at once and answered in its
# new state; a second cancel is the same answer; an ended job is answered as
# it is; an id that is not one is refused naming `jobId`; a job with no row and
# another client's job answer `unknown-job`; a reader cannot cancel; a store
# that fails answers INTERNAL `state-write-failed` and changes nothing.
#
# Differences from the Rust tests: a job that is placed or running is cancelled
# by the scheduler's own pass over its request, which this package does not
# hold; the tests here are of the answer and of what the tables record.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from connect import (
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_NOT_FOUND,
    GRPC_STATUS_PERMISSION_DENIED,
)

from js_jobs_suite.interfere import Interfere
from js_proto.job import JobState as WireState
from js_proto.service import CancelJobRequest
from js_state import Fake, Flaw

from js_job_service.caller import Caller
from js_job_service.status import CallStatus
from js_job_service.testing import (
    Fixed,
    Rig,
    START_NS,
    bridge,
    ci,
    expect,
    ops,
    other,
    submit_request,
    wire,
)

comptime Store_ = Interfere[Fake]


def _rig() raises -> Rig[Store_]:
    var clock = ManualClock(START_NS)
    var store = ArcPointer[Store_](Store_(Fake.with_flaw(clock.copy(), Flaw.NONE)))
    return Rig[Store_](store^, clock^, Fixed(True))


def _cancel(rig: Rig[Store_], who: Optional[Caller], id: String) -> Optional[CallStatus]:
    try:
        _ = rig.service.cancel_job(who, CancelJobRequest(job_id=id))
        return None
    except e:
        return Optional[CallStatus](e^)


def test_a_queued_job_is_cancelled_at_once() raises:
    """CancelJob of a queued job answers it cancelled, and the tables record
    it cancelled."""
    var rig = _rig()
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    var answer = rig.service.cancel_job(ci(), CancelJobRequest(job_id="job-1"))
    assert_equal(answer.job.value().id, "job-1")
    assert_equal(answer.job.value().state.value, WireState.JOB_STATE_CANCELLED)
    assert_true(rig.job("job-1").value().state.is_ended())


def test_cancelling_twice_is_cancelling_once() raises:
    """A second cancel answers the same job and writes nothing: the stored job
    is as the first cancel left it."""
    var rig = _rig()
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    var first = rig.service.cancel_job(ci(), CancelJobRequest(job_id="job-1"))
    var stored = rig.job("job-1").value().copy()
    var second = rig.service.cancel_job(ci(), CancelJobRequest(job_id="job-1"))
    assert_equal(second.job.value().state.value, WireState.JOB_STATE_CANCELLED)
    assert_equal(second.job.value().id, first.job.value().id)
    assert_true(rig.job("job-1").value() == stored)


def test_an_id_that_is_not_one_and_a_job_with_no_row_are_refused() raises:
    """A bad id is `field: jobId`; an id with no row is NOT_FOUND
    `unknown-job`."""
    var rig = _rig()
    expect(_cancel(rig, ops(), ""), GRPC_STATUS_INVALID_ARGUMENT, "field: jobId")
    expect(_cancel(rig, ops(), "nothing"), GRPC_STATUS_NOT_FOUND, "unknown-job")


def test_another_clients_job_is_unknown_and_stays_as_it_was() raises:
    """A client's cancel of another client's job is NOT_FOUND `unknown-job`
    and the job is not cancelled; an operator may cancel any client's job."""
    var rig = _rig()
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    expect(_cancel(rig, other(), "job-1"), GRPC_STATUS_NOT_FOUND, "unknown-job")
    assert_false(rig.job("job-1").value().state.is_ended())
    assert_false(Bool(_cancel(rig, ops(), "job-1")))
    assert_true(rig.job("job-1").value().state.is_ended())


def test_a_reader_cannot_cancel() raises:
    """A reader's cancel is PERMISSION_DENIED `read-only` and the job is not
    cancelled."""
    var rig = _rig()
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    expect(_cancel(rig, bridge(), "job-1"), GRPC_STATUS_PERMISSION_DENIED, "read-only")
    assert_false(rig.job("job-1").value().state.is_ended())


def test_a_cancel_the_store_fails_answers_internal_and_changes_nothing() raises:
    """A commit that fails answers INTERNAL `state-write-failed` and the job is
    still queued; the cancel made again once the fault has cleared works."""
    var rig = _rig()
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    rig.store[].fail_next()
    expect(_cancel(rig, ci(), "job-1"), GRPC_STATUS_INTERNAL, "state-write-failed")
    assert_false(rig.job("job-1").value().state.is_ended())
    assert_false(Bool(_cancel(rig, ci(), "job-1")))
    assert_true(rig.job("job-1").value().state.is_ended())


def main() raises:
    test_a_queued_job_is_cancelled_at_once()
    test_cancelling_twice_is_cancelling_once()
    test_an_id_that_is_not_one_and_a_job_with_no_row_are_refused()
    test_another_clients_job_is_unknown_and_stays_as_it_was()
    test_a_reader_cannot_cancel()
    test_a_cancel_the_store_fails_answers_internal_and_changes_nothing()
    print("test_cancel: PASS")
