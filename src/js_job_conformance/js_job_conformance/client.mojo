# =============================================================================
# js_job_conformance/client.mojo -- what a scenario observes, and how it notes it
# =============================================================================
#
# The `Notes` of crates/js-conformance/src/jobs/scenarios.rs (the observations
# that did not hold, in the order they were made: a scenario makes every
# observation, so its verdict names everything that was wrong, not the first)
# and the client calls the scenarios make (`submitted`, `read`, `cancelled`,
# `result_of`, `listed`, `drive`), each noting a call that failed unexpectedly
# or an answer that lacks what the scenario reads.
#
# A call is made by path with the request's bytes (`JobHarness.call`), and the
# answer is decoded here.
# =============================================================================

from proto_codec import decode_proto, encode_proto

from js_job_service.dispatch import SERVICE_PATH
from js_job_service.log import code_name
from js_job_service.status import CallStatus
from js_job_service.testing import blank
from js_proto.job import Job, JobResult, JobSpec, JobTimes
from js_proto.service import (
    CancelJobRequest,
    CancelJobResponse,
    GetJobRequest,
    GetJobResponse,
    GetResultRequest,
    GetResultResponse,
    ListJobsRequest,
    ListJobsResponse,
    SubmitJobRequest,
    SubmitJobResponse,
)

from js_job_conformance.harness import JobHarness, Step


struct Notes(Movable):
    """The observations that did not hold, in the order they were made."""

    var items: List[String]

    def __init__(out self):
        self.items = List[String]()

    def push(mut self, what: String):
        """Notes `what` as an observation that failed."""
        self.items.append(what.copy())

    def expect(mut self, held: Bool, what: String):
        """Notes `what` unless `held`."""
        if not held:
            self.items.append(what.copy())

    def failed_call(mut self, what: String, status: CallStatus):
        """Notes that the call `what` failed, with the status it failed
        with."""
        self.items.append(
            what
            + ": failed with "
            + code_name(status.code)
            + " "
            + _quoted(status.message)
        )

    def refused(
        mut self,
        what: String,
        failed: Optional[CallStatus],
        code: UInt8,
        message: String,
    ) -> Optional[CallStatus]:
        """The status of a call that must be a refusal with `code` and
        `message`; a note when it was answered or refused otherwise."""
        var want = (
            "(" + code_name(code) + ", " + _quoted(message) + ")"
        )
        if not failed:
            self.items.append(
                what + ": was answered, expected " + code_name(code)
            )
            return None
        ref status = failed.value()
        if status.code != code or status.message != message:
            self.items.append(
                what
                + ": expected "
                + want
                + ", got ("
                + code_name(status.code)
                + ", "
                + _quoted(status.message)
                + ")"
            )
        return Optional[CallStatus](status.copy())

    def verdict(self, scenario: String) raises:
        """Passes when nothing was noted; else raises
        `<scenario>: <note>; <note>...`."""
        if len(self.items) == 0:
            return
        var text = scenario + ": "
        for i in range(len(self.items)):
            if i > 0:
                text += "; "
            text += self.items[i]
        raise Error(text)


def _quoted(text: String) -> String:
    """`text` in double quotes, as Rust's `Debug` of a string writes it for
    the texts of these scenarios."""
    return '"' + text + '"'


struct Raw(Movable):
    """The answer to a call: the response's bytes, or the status it failed
    with."""

    var body: List[UInt8]
    var failed: Optional[CallStatus]

    def __init__(out self, var body: List[UInt8], var failed: Optional[CallStatus]):
        self.body = body^
        self.failed = failed^


def _raw[H: JobHarness](mut h: H, rpc: String, body: List[UInt8]) -> Raw:
    """The call `rpc` made with `body`."""
    try:
        var answer = h.call(String(SERVICE_PATH) + rpc, body)
        return Raw(answer^, Optional[CallStatus]())
    except e:
        return Raw(List[UInt8](), Optional[CallStatus](e^))


def submit_raw[H: JobHarness](mut h: H, var made: JobSpec) raises -> Raw:
    """`SubmitJob` of `made`."""
    var request = SubmitJobRequest(spec=Optional[JobSpec](made^))
    return _raw(h, "SubmitJob", encode_proto(request))


def submit_nothing_raw[H: JobHarness](mut h: H) raises -> Raw:
    """`SubmitJob` with no spec."""
    return _raw(h, "SubmitJob", encode_proto(blank[SubmitJobRequest]()))


def get_raw[H: JobHarness](mut h: H, id: String) raises -> Raw:
    """`GetJob` of `id`."""
    return _raw(h, "GetJob", encode_proto(GetJobRequest(job_id=id.copy())))


def result_raw[H: JobHarness](mut h: H, id: String) raises -> Raw:
    """`GetResult` of `id`."""
    return _raw(
        h, "GetResult", encode_proto(GetResultRequest(job_id=id.copy()))
    )


def cancel_raw[H: JobHarness](mut h: H, id: String) raises -> Raw:
    """`CancelJob` of `id`."""
    return _raw(
        h, "CancelJob", encode_proto(CancelJobRequest(job_id=id.copy()))
    )


def list_raw[H: JobHarness](mut h: H) raises -> Raw:
    """`ListJobs` with the default request."""
    return _raw(h, "ListJobs", encode_proto(blank[ListJobsRequest]()))


def _failed(mut notes: Notes, what: String, raw: Raw) -> Bool:
    """Whether `raw` is a failure; notes it when it is."""
    if raw.failed:
        notes.failed_call(what, raw.failed.value())
        return True
    return False


def _empty(mut notes: Notes, what: String):
    notes.push(what + ": the answer holds nothing")


def _job_of(mut notes: Notes, what: String, job: Optional[Job]) -> Optional[Job]:
    """`job`, or a note that the answer holds none."""
    if not job:
        _empty(notes, what)
    return job.copy()


def submitted[
    H: JobHarness
](mut h: H, mut notes: Notes, what: String, var made: JobSpec) raises -> Optional[Job]:
    """The job `SubmitJob` of `made` answers."""
    var raw = submit_raw(h, made^)
    if _failed(notes, what, raw):
        return None
    var response = decode_proto[SubmitJobResponse](raw.body.copy())
    return _job_of(notes, what, response.job)


def read[
    H: JobHarness
](mut h: H, mut notes: Notes, id: String) raises -> Optional[Job]:
    """The job `GetJob` of `id` answers."""
    var what = "GetJob " + id
    var raw = get_raw(h, id)
    if _failed(notes, what, raw):
        return None
    var response = decode_proto[GetJobResponse](raw.body.copy())
    return _job_of(notes, what, response.job)


def cancelled[
    H: JobHarness
](mut h: H, mut notes: Notes, id: String) raises -> Optional[Job]:
    """The job `CancelJob` of `id` answers."""
    var what = "CancelJob " + id
    var raw = cancel_raw(h, id)
    if _failed(notes, what, raw):
        return None
    var response = decode_proto[CancelJobResponse](raw.body.copy())
    return _job_of(notes, what, response.job)


def result_of[
    H: JobHarness
](mut h: H, mut notes: Notes, id: String) raises -> Optional[JobResult]:
    """The result `GetResult` of `id` answers."""
    var what = "GetResult " + id
    var raw = result_raw(h, id)
    if _failed(notes, what, raw):
        return None
    var response = decode_proto[GetResultResponse](raw.body.copy())
    if not response.result:
        _empty(notes, what)
    return response.result.copy()


def listed[
    H: JobHarness
](mut h: H, mut notes: Notes) raises -> Optional[List[String]]:
    """The ids of every job the listing shows."""
    var raw = list_raw(h)
    if _failed(notes, "ListJobs", raw):
        return None
    var response = decode_proto[ListJobsResponse](raw.body.copy())
    var ids = List[String]()
    for i in range(len(response.jobs)):
        ids.append(response.jobs[i].id.copy())
    return Optional[List[String]](ids^)


def listed_jobs[
    H: JobHarness
](mut h: H, mut notes: Notes) raises -> Optional[List[Job]]:
    """Every job the listing shows."""
    var raw = list_raw(h)
    if _failed(notes, "ListJobs", raw):
        return None
    var response = decode_proto[ListJobsResponse](raw.body.copy())
    return Optional[List[Job]](response.jobs.copy())


def state_is(job: Optional[Job], state: Int) -> Bool:
    """Whether `job` was read and is in the proto state `state`."""
    return Bool(job) and job.value().state.value == state


def times_of(job: Optional[Job]) raises -> JobTimes:
    """The times of `job`; all zero for a job not read."""
    if job and job.value().times:
        return job.value().times.value().copy()
    return blank[JobTimes]()


def same_job(a: Optional[Job], b: Optional[Job]) raises -> Bool:
    """Whether `a` and `b` are the same answer: both none, or both the same
    job, field for field."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    return encode_proto(a.value()) == encode_proto(b.value())


def drive[
    H: JobHarness
](mut h: H, mut notes: Notes, id: String, steps: List[Step]) raises:
    """Makes `steps` on `id`, noting each one the service refused."""
    for i in range(len(steps)):
        var taken = h.step(id, steps[i])
        notes.expect(taken, id + ": " + String(steps[i]) + " is taken")


def to_running() -> List[Step]:
    """The steps that take a queued job to running."""
    return [Step.Place(), Step.Start(), Step.Run()]
