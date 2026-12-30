# =============================================================================
# js_job_service/service.mojo -- the job service: JobService and its 14 calls
# =============================================================================
#
# The port of crates/js-lease-server/src/job_api/mod.rs: the service object
# `JobApi` and its implementation of `jobscheduler.v1.JobService`. Each call
# runs the gate of its caller first (a writer for SubmitJob and CancelJob, any
# admitted caller for the reads, an operator for the fleet calls), then the
# function of its group (submit.mojo, read.mojo, cancel.mojo), then
# writes the call's log line (log.mojo). A call raises a `CallStatus` where
# the Rust call returns `Err(Status)`.
#
# | module         | calls                                                                       |
# |----------------|-----------------------------------------------------------------------------|
# | `read.mojo`    | GetJob, ListJobs, GetResult, GetLogs                                         |
# | `submit.mojo`  | SubmitJob (with `validate.mojo`, the checks of a submitted job)              |
# | `cancel.mojo`  | CancelJob                                                                    |
# | (in `service.mojo`) | ListHosts, CordonHost, UncordonHost, ClearHostTaint, RetireHost, ListPools, ListProviders, GetUsage (UNIMPLEMENTED after the operator's gate) |
#
# A call that carries no caller (no bearer check admitted it) is UNAUTHENTICATED;
# a caller is made by `bearer.mojo`'s check of the `authorization` header and
# the name and the role come from the token, never from the request.
#
# Every read and write of the job tables goes through the gate of
# `STORE_CALLS` places (gate.mojo, tables.mojo).
#
# Differences from the Rust code:
#
#   - The calls are plain methods, not `async`: the store is shared by threads
#     and a call runs on the thread that makes it (decision D-g).
#   - The meter (`cost::served`) is not ported: J32 ports the metrics. The log
#     line is written to the `CallLog` the service holds.
#   - The groups' contexts are the service's fields: `submit` (none: SubmitJob
#     is UNIMPLEMENTED), `read` (`ReadCtx`); cancel needs none; the fleet has
#     none, its calls are UNIMPLEMENTED after the operator's gate (D-b); the
#     logs have none, so a stream is FAILED_PRECONDITION `no-log-sink` (D-c).
#   - `dispatch` takes a call by its path and its message's bytes, as the gRPC
#     binding gives them (decision D-a).
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_jobs import IdSource, JobStore
from js_proto.service import (
    CancelJobRequest,
    CancelJobResponse,
    ClearHostTaintRequest,
    ClearHostTaintResponse,
    CordonHostRequest,
    CordonHostResponse,
    GetJobRequest,
    GetJobResponse,
    GetLogsRequest,
    GetLogsResponse,
    GetResultRequest,
    GetResultResponse,
    GetUsageRequest,
    GetUsageResponse,
    ListHostsRequest,
    ListHostsResponse,
    ListJobsRequest,
    ListJobsResponse,
    ListPoolsRequest,
    ListPoolsResponse,
    ListProvidersRequest,
    ListProvidersResponse,
    RetireHostRequest,
    RetireHostResponse,
    SubmitJobRequest,
    SubmitJobResponse,
    UncordonHostRequest,
    UncordonHostResponse,
)
from js_state import Store

from js_job_service.cancel import cancel_job as cancel_job_of
from js_job_service.caller import Caller, admitted, operator, writer
from js_job_service.dispatch import (
    decode_request,
    encode_response,
    rpc_of,
)
from js_job_service.gate import Gate
from js_job_service.log import CallLog, Target
from js_job_service.read import ReadCtx
from js_job_service.read import get_job as get_job_of
from js_job_service.read import get_logs as get_logs_of
from js_job_service.read import get_result as get_result_of
from js_job_service.read import list_jobs as list_jobs_of
from js_job_service.status import CallStatus
from js_job_service.submit import Admission, SubmitCtx
from js_job_service.submit import submit_job as submit_job_of
from js_job_service.tables import Tables


struct JobService[S: Store, I: IdSource, A: Admission, K: Clock](Movable):
    """The job service: the job store, the clock, and the context of each call
    group."""

    var tables: Tables[Self.S, Self.I, Self.K]
    """The job tables behind the gate of their calls."""
    var submit: Optional[SubmitCtx[Self.A]]
    """The submit group's context; none: SubmitJob is UNIMPLEMENTED."""
    var read: ReadCtx
    """The read group's context."""
    var log: CallLog
    """Where each call's line is written."""

    def __init__(
        out self,
        jobs: ArcPointer[JobStore[Self.S, Self.I]],
        var clock: Self.K,
        var submit: Optional[SubmitCtx[Self.A]],
    ):
        """The job service over the job tables `jobs`, with `clock` the
        service's (the gate's wait is measured on it; the times of the job
        tables are the store's), and `submit` the submit group's context
        (none: SubmitJob answers UNIMPLEMENTED, as Rust's default context
        does)."""
        var log = CallLog()
        self.tables = Tables[Self.S, Self.I, Self.K](jobs, clock^, log)
        self.log = log^
        self.submit = submit^
        self.read = ReadCtx()

    def with_store_calls(var self, size: Int, wait_ns: UInt64) -> Self:
        """The service with at most `size` calls on the job tables at once,
        each waiting `wait_ns` at most for a place; every other part is kept."""
        self.tables.gate = Gate(size, wait_ns)
        return self^

    def with_read(var self, var read: ReadCtx) -> Self:
        """The service with `read` as the read group's context."""
        self.read = read^
        return self^

    def with_log(var self, log: CallLog) -> Self:
        """The service writing its lines (and the causes of its failed calls)
        to `log`."""
        self.log = log.copy()
        self.tables.log = log.copy()
        return self^

    def _said(
        self,
        call: String,
        caller: Optional[Caller],
        var target: Target,
        failed: Optional[CallStatus],
    ) raises CallStatus:
        """Writes the call's line and raises the status the call failed with,
        if it did."""
        self.log.call(call, caller, target, failed)
        if failed:
            raise failed.value().copy()

    def _refused(
        self, call: String, caller: Optional[Caller], target: Target
    ) -> CallStatus:
        """The status of a fleet call, which it is made to raise. The fleet's
        sources (the registry's hosts, the scaler's pools, the usage rows)
        come with J27, J29 and J30, so the operator gate runs and the call then
        answers UNIMPLEMENTED `unimplemented`, as the Rust service does while
        its fleet context is unset (`fleet::Ctx::default`, decision D-b of step
        J28). The call's line is written."""
        var failed = CallStatus.unimplemented()
        try:
            operator(caller)
        except status:
            failed = status^
        self.log.call(call, caller, target, Optional[CallStatus](failed.copy()))
        return failed^

    # -- the calls -------------------------------------------------------------

    def submit_job(
        self, caller: Optional[Caller], request: SubmitJobRequest
    ) raises CallStatus -> SubmitJobResponse:
        """`SubmitJob`: the caller must be able to write."""
        var job = String()
        if request.spec:
            job = request.spec.value().job_id.copy()
        var answer = Optional[SubmitJobResponse]()
        var failed = Optional[CallStatus]()
        try:
            var who = writer(caller)
            answer = Optional[SubmitJobResponse](
                submit_job_of(self.tables, self.submit, who, request)
            )
            if answer.value().job:
                job = answer.value().job.value().id.copy()
        except status:
            failed = Optional[CallStatus](status^)
        self._said("SubmitJob", caller, Target.job(job^), failed)
        return answer.take()

    def get_job(
        self, caller: Optional[Caller], request: GetJobRequest
    ) raises CallStatus -> GetJobResponse:
        """`GetJob`: any admitted caller."""
        var answer = Optional[GetJobResponse]()
        var failed = Optional[CallStatus]()
        try:
            var who = admitted(caller)
            answer = Optional[GetJobResponse](
                get_job_of(self.tables, who, request)
            )
        except status:
            failed = Optional[CallStatus](status^)
        self._said("GetJob", caller, Target.job(request.job_id.copy()), failed)
        return answer.take()

    def list_jobs(
        self, caller: Optional[Caller], request: ListJobsRequest
    ) raises CallStatus -> ListJobsResponse:
        """`ListJobs`: any admitted caller."""
        var answer = Optional[ListJobsResponse]()
        var failed = Optional[CallStatus]()
        try:
            var who = admitted(caller)
            answer = Optional[ListJobsResponse](
                list_jobs_of(self.tables, self.read, who, request)
            )
        except status:
            failed = Optional[CallStatus](status^)
        self._said("ListJobs", caller, Target.nothing(), failed)
        return answer.take()

    def cancel_job(
        self, caller: Optional[Caller], request: CancelJobRequest
    ) raises CallStatus -> CancelJobResponse:
        """`CancelJob`: the caller must be able to write."""
        var answer = Optional[CancelJobResponse]()
        var failed = Optional[CallStatus]()
        try:
            var who = writer(caller)
            answer = Optional[CancelJobResponse](
                cancel_job_of(self.tables, who, request)
            )
        except status:
            failed = Optional[CallStatus](status^)
        self._said("CancelJob", caller, Target.job(request.job_id.copy()), failed)
        return answer.take()

    def get_result(
        self, caller: Optional[Caller], request: GetResultRequest
    ) raises CallStatus -> GetResultResponse:
        """`GetResult`: any admitted caller."""
        var answer = Optional[GetResultResponse]()
        var failed = Optional[CallStatus]()
        try:
            var who = admitted(caller)
            answer = Optional[GetResultResponse](
                get_result_of(self.tables, who, request)
            )
        except status:
            failed = Optional[CallStatus](status^)
        self._said("GetResult", caller, Target.job(request.job_id.copy()), failed)
        return answer.take()

    def get_logs(
        self, caller: Optional[Caller], request: GetLogsRequest
    ) raises CallStatus -> GetLogsResponse:
        """`GetLogs`: any admitted caller."""
        var answer = Optional[GetLogsResponse]()
        var failed = Optional[CallStatus]()
        try:
            var who = admitted(caller)
            answer = Optional[GetLogsResponse](
                get_logs_of(self.tables, who, request)
            )
        except status:
            failed = Optional[CallStatus](status^)
        self._said("GetLogs", caller, Target.job(request.job_id.copy()), failed)
        return answer.take()

    def list_hosts(
        self, caller: Optional[Caller], request: ListHostsRequest
    ) raises CallStatus -> ListHostsResponse:
        """`ListHosts`: an operator's call; UNIMPLEMENTED after the gate."""
        raise self._refused("ListHosts", caller, Target.nothing())

    def cordon_host(
        self, caller: Optional[Caller], request: CordonHostRequest
    ) raises CallStatus -> CordonHostResponse:
        """`CordonHost`: an operator's call; UNIMPLEMENTED after the gate."""
        raise self._refused("CordonHost", caller, Target.host(request.host_id.copy()))

    def uncordon_host(
        self, caller: Optional[Caller], request: UncordonHostRequest
    ) raises CallStatus -> UncordonHostResponse:
        """`UncordonHost`: an operator's call; UNIMPLEMENTED after the gate."""
        raise self._refused("UncordonHost", caller, Target.host(request.host_id.copy()))

    def clear_host_taint(
        self, caller: Optional[Caller], request: ClearHostTaintRequest
    ) raises CallStatus -> ClearHostTaintResponse:
        """`ClearHostTaint`: an operator's call; UNIMPLEMENTED after the gate."""
        raise self._refused("ClearHostTaint", caller, Target.host(request.host_id.copy()))

    def retire_host(
        self, caller: Optional[Caller], request: RetireHostRequest
    ) raises CallStatus -> RetireHostResponse:
        """`RetireHost`: an operator's call; UNIMPLEMENTED after the gate."""
        raise self._refused("RetireHost", caller, Target.host(request.host_id.copy()))

    def list_pools(
        self, caller: Optional[Caller], request: ListPoolsRequest
    ) raises CallStatus -> ListPoolsResponse:
        """`ListPools`: an operator's call; UNIMPLEMENTED after the gate."""
        raise self._refused("ListPools", caller, Target.nothing())

    def list_providers(
        self, caller: Optional[Caller], request: ListProvidersRequest
    ) raises CallStatus -> ListProvidersResponse:
        """`ListProviders`: an operator's call; UNIMPLEMENTED after the gate."""
        raise self._refused("ListProviders", caller, Target.nothing())

    def get_usage(
        self, caller: Optional[Caller], request: GetUsageRequest
    ) raises CallStatus -> GetUsageResponse:
        """`GetUsage`: an operator's call; UNIMPLEMENTED after the gate."""
        raise self._refused("GetUsage", caller, Target.nothing())

    # -- by path ---------------------------------------------------------------

    def dispatch(
        self, caller: Optional[Caller], path: String, body: List[UInt8]
    ) raises CallStatus -> List[UInt8]:
        """The call `path` names (`/jobscheduler.v1.JobService/<Rpc>`), made
        as `caller` with the request message in `body`; the response message's
        bytes. A path that names none of the 14 calls is UNIMPLEMENTED; a body
        that is too long is OUT_OF_RANGE, one that does not decode INTERNAL, as
        tonic answers them."""
        var named = rpc_of(path)
        if not named:
            raise CallStatus.unimplemented()
        var rpc = named.take()
        if rpc == "SubmitJob":
            return encode_response(
                self.submit_job(caller, decode_request[SubmitJobRequest](body))
            )
        if rpc == "GetJob":
            return encode_response(
                self.get_job(caller, decode_request[GetJobRequest](body))
            )
        if rpc == "ListJobs":
            return encode_response(
                self.list_jobs(caller, decode_request[ListJobsRequest](body))
            )
        if rpc == "CancelJob":
            return encode_response(
                self.cancel_job(caller, decode_request[CancelJobRequest](body))
            )
        if rpc == "GetResult":
            return encode_response(
                self.get_result(caller, decode_request[GetResultRequest](body))
            )
        if rpc == "GetLogs":
            return encode_response(
                self.get_logs(caller, decode_request[GetLogsRequest](body))
            )
        # The fleet calls answer UNIMPLEMENTED after their gate (D-b), so no
        # response is ever encoded for them.
        if rpc == "ListHosts":
            _ = self.list_hosts(caller, decode_request[ListHostsRequest](body))
        elif rpc == "CordonHost":
            _ = self.cordon_host(caller, decode_request[CordonHostRequest](body))
        elif rpc == "UncordonHost":
            _ = self.uncordon_host(
                caller, decode_request[UncordonHostRequest](body)
            )
        elif rpc == "ClearHostTaint":
            _ = self.clear_host_taint(
                caller, decode_request[ClearHostTaintRequest](body)
            )
        elif rpc == "RetireHost":
            _ = self.retire_host(caller, decode_request[RetireHostRequest](body))
        elif rpc == "ListPools":
            _ = self.list_pools(caller, decode_request[ListPoolsRequest](body))
        elif rpc == "ListProviders":
            _ = self.list_providers(
                caller, decode_request[ListProvidersRequest](body)
            )
        else:
            _ = self.get_usage(caller, decode_request[GetUsageRequest](body))
        raise CallStatus.unimplemented()
