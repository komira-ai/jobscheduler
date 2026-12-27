# =============================================================================
# dispatch.mojo: the calls of the job service by name.
#
# The messages of js_proto are types, so a call named at run time is reached
# by a chain of arms, one per call of `jobscheduler.v1.JobService`, each
# naming its request and response message. A test holds the arms to
# `calls()` and `commands()` of js_job_surface: every call of the table is
# served, and a name no arm has is refused.
# =============================================================================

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
from proto_codec import Serializable, decode_json, decode_proto, encode_proto

from .text import answer_json, answer_text


# The calls this module serves, as `calls()` names them.
comptime _RPCS = "SubmitJob GetJob ListJobs CancelJob GetResult GetLogs ListHosts CordonHost UncordonHost ClearHostTaint RetireHost ListPools ListProviders GetUsage"


def serves(rpc: String) -> Bool:
    """Whether `rpc`, the name of a call of the job service such as `GetJob`,
    is one `request_bytes` and `answer` serve."""
    var names = String(_RPCS)
    for name in names.split(" "):
        if String(name) == rpc:
            return True
    return False


def _unknown(rpc: String) -> Error:
    """The refusal of a call no arm serves."""
    return Error(rpc + " is not a call of the job service")


def _request[T: Serializable & Deinitable](request_json: String) raises -> List[UInt8]:
    """The wire bytes of the `T` that `request_json` (proto3 JSON) names."""
    return encode_proto(decode_json[T](request_json))


def _decode[T: Serializable & Deinitable](bytes: List[UInt8], response: String) raises -> T:
    """The `T` that `bytes` hold; a refusal names the response message."""
    try:
        return decode_proto[T](bytes.copy())
    except e:
        raise Error(response + ": " + String(e))


def _answer[T: Serializable & Deinitable](bytes: List[UInt8], json: Bool, response: String) raises -> String:
    """The text, or the JSON, of the `T` that `bytes` hold; a refusal of the
    bytes names the response message."""
    var message = _decode[T](bytes, response)
    if json:
        return answer_json(message)
    return answer_text(message)


def request_bytes(rpc: String, request_json: String) raises -> List[UInt8]:
    """The wire bytes of the request of call `rpc` that `request_json` holds
    in proto3 JSON. The JSON is read strictly: a field the request does not
    have, or an enum name it does not know, raises the decoder's refusal. An
    `rpc` no arm serves raises."""
    if rpc == "SubmitJob":
        return _request[SubmitJobRequest](request_json)
    if rpc == "GetJob":
        return _request[GetJobRequest](request_json)
    if rpc == "ListJobs":
        return _request[ListJobsRequest](request_json)
    if rpc == "CancelJob":
        return _request[CancelJobRequest](request_json)
    if rpc == "GetResult":
        return _request[GetResultRequest](request_json)
    if rpc == "GetLogs":
        return _request[GetLogsRequest](request_json)
    if rpc == "ListHosts":
        return _request[ListHostsRequest](request_json)
    if rpc == "CordonHost":
        return _request[CordonHostRequest](request_json)
    if rpc == "UncordonHost":
        return _request[UncordonHostRequest](request_json)
    if rpc == "ClearHostTaint":
        return _request[ClearHostTaintRequest](request_json)
    if rpc == "RetireHost":
        return _request[RetireHostRequest](request_json)
    if rpc == "ListPools":
        return _request[ListPoolsRequest](request_json)
    if rpc == "ListProviders":
        return _request[ListProvidersRequest](request_json)
    if rpc == "GetUsage":
        return _request[GetUsageRequest](request_json)
    raise _unknown(rpc)


def answer(rpc: String, bytes: List[UInt8], json: Bool) raises -> String:
    """An answer of call `rpc`, its wire bytes `bytes`, as text lines, or as
    one line of proto3 JSON when `json`. Bytes that are not the call's
    response raise `<response message>: <the decoder's refusal>`. An `rpc` no
    arm serves raises."""
    if rpc == "SubmitJob":
        return _answer[SubmitJobResponse](bytes, json, "jobscheduler.v1.SubmitJobResponse")
    if rpc == "GetJob":
        return _answer[GetJobResponse](bytes, json, "jobscheduler.v1.GetJobResponse")
    if rpc == "ListJobs":
        return _answer[ListJobsResponse](bytes, json, "jobscheduler.v1.ListJobsResponse")
    if rpc == "CancelJob":
        return _answer[CancelJobResponse](bytes, json, "jobscheduler.v1.CancelJobResponse")
    if rpc == "GetResult":
        return _answer[GetResultResponse](bytes, json, "jobscheduler.v1.GetResultResponse")
    if rpc == "GetLogs":
        return _answer[GetLogsResponse](bytes, json, "jobscheduler.v1.GetLogsResponse")
    if rpc == "ListHosts":
        return _answer[ListHostsResponse](bytes, json, "jobscheduler.v1.ListHostsResponse")
    if rpc == "CordonHost":
        return _answer[CordonHostResponse](bytes, json, "jobscheduler.v1.CordonHostResponse")
    if rpc == "UncordonHost":
        return _answer[UncordonHostResponse](bytes, json, "jobscheduler.v1.UncordonHostResponse")
    if rpc == "ClearHostTaint":
        return _answer[ClearHostTaintResponse](bytes, json, "jobscheduler.v1.ClearHostTaintResponse")
    if rpc == "RetireHost":
        return _answer[RetireHostResponse](bytes, json, "jobscheduler.v1.RetireHostResponse")
    if rpc == "ListPools":
        return _answer[ListPoolsResponse](bytes, json, "jobscheduler.v1.ListPoolsResponse")
    if rpc == "ListProviders":
        return _answer[ListProvidersResponse](bytes, json, "jobscheduler.v1.ListProvidersResponse")
    if rpc == "GetUsage":
        return _answer[GetUsageResponse](bytes, json, "jobscheduler.v1.GetUsageResponse")
    raise _unknown(rpc)
