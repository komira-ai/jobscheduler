# =============================================================================
# test_store_failures.mojo: the reads of the job tables that fail
# (js_job_service.tables), through the service.
#
# The port of the read-failure cases of crates/js-lease-server/src/job_api
# tests (a store that fails a read answers INTERNAL `internal`, and one that is
# unavailable answers UNAVAILABLE `store-unavailable`; neither shows the cause).
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal

from clock import ManualClock
from connect import GRPC_STATUS_INTERNAL, GRPC_STATUS_UNAVAILABLE

from js_jobs_suite.interfere import Interfere
from js_proto.job import Callback
from js_proto.job import JobState as WireState
from js_proto.service import CancelJobRequest, GetResultRequest, ListJobsRequest
from js_state import Fake, Flaw, StoreError

from js_job_service.caller import Caller
from js_job_service.status import CallStatus
from js_job_service.testing import (
    Fixed,
    Rig,
    START_NS,
    blank,
    ci,
    expect,
    ops,
    submit_request,
    wire,
)

comptime Store_ = Interfere[Fake]


def _rig() raises -> Rig[Store_]:
    var clock = ManualClock(START_NS)
    var store = ArcPointer[Store_](Store_(Fake.with_flaw(clock.copy(), Flaw.NONE)))
    var rig = Rig[Store_](store^, clock^, Fixed(True))
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    return rig^


def _list(rig: Rig[Store_], states: List[WireState]) raises -> Optional[CallStatus]:
    var request = blank[ListJobsRequest]()
    for i in range(len(states)):
        request.states.append(states[i])
    try:
        _ = rig.service.list_jobs(ops(), request)
        return None
    except e:
        return Optional[CallStatus](e^)


def test_a_failed_read_of_the_table_answers_internal() raises:
    """A listing whose table read fails is INTERNAL `internal`, and one whose
    index read fails (live states) the same."""
    var rig = _rig()
    rig.store[].fail_read_after(0)
    expect(_list(rig, List[WireState]()), GRPC_STATUS_INTERNAL, "internal")
    rig.store[].fail_read_after(0)
    var live: List[WireState] = [WireState(WireState.JOB_STATE_QUEUED)]
    expect(_list(rig, live), GRPC_STATUS_INTERNAL, "internal")


def test_an_unavailable_store_answers_unavailable() raises:
    """A read that fails because the store is unavailable is UNAVAILABLE
    `store-unavailable`."""
    var rig = _rig()
    rig.store[].fail_with(StoreError.unavailable("down"))
    rig.store[].fail_read_after(0)
    expect(_list(rig, List[WireState]()), GRPC_STATUS_UNAVAILABLE, "store-unavailable")


def test_a_failed_read_of_the_store_clock_answers_internal() raises:
    """The clock is read for an ended job's retention end; when that read
    fails the answer is INTERNAL, never the job and never `expired`."""
    var rig = _rig()
    _ = rig.service.cancel_job(ci(), CancelJobRequest(job_id="job-1"))
    rig.store[].fail_clock(True)
    var failed = Optional[CallStatus]()
    try:
        _ = rig.service.get_result(ci(), GetResultRequest(job_id="job-1"))
    except e:
        failed = Optional[CallStatus](e^)
    expect(failed, GRPC_STATUS_INTERNAL, "internal")
    rig.store[].fail_clock(False)
    var answered = rig.service.get_result(ci(), GetResultRequest(job_id="job-1"))
    assert_equal(answered.result.value().state.value, WireState.JOB_STATE_CANCELLED)


def test_a_failed_read_of_the_callback_statuses_answers_internal() raises:
    """A listing whose read of the callback rows fails is INTERNAL. The job
    rows are read first, so the second read is the one that fails."""
    var rig = _rig()
    var spec = wire("job-2")
    var callback = blank[Callback]()
    callback.url = String("https://callback.example/done")
    callback.signing_key = List[UInt8](length=64, fill=UInt8(2))
    spec.callback = Optional[Callback](callback^)
    _ = rig.service.submit_job(ci(), submit_request(spec))
    rig.store[].fail_read_after(1)
    var failed = Optional[CallStatus]()
    var request = blank[ListJobsRequest]()
    try:
        _ = rig.service.list_jobs(ops(), request)
    except e:
        failed = Optional[CallStatus](e^)
    expect(failed, GRPC_STATUS_INTERNAL, "internal")


def main() raises:
    test_a_failed_read_of_the_table_answers_internal()
    test_an_unavailable_store_answers_unavailable()
    test_a_failed_read_of_the_store_clock_answers_internal()
    test_a_failed_read_of_the_callback_statuses_answers_internal()
