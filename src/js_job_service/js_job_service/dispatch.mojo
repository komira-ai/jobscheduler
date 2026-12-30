# =============================================================================
# js_job_service/dispatch.mojo -- the path of a call, and its message's bytes
# =============================================================================
#
# What `JobService.dispatch` needs of the gRPC wiring of crates/js-lease-
# server/src/job_api/wiring.rs and of tonic's decoding of a request: the
# service's 14 calls (`SERVED_CALLS`, as wiring.rs lists them), the path a
# call is made at (`/jobscheduler.v1.JobService/<Rpc>`), and the decoding of a
# request message and the encoding of a response message.
#
# A request message is decoded as tonic's prost codec decodes it:
#
#   - a message longer than `BODY_LIMIT` (64 KiB, `js_api_gateway::BODY_LIMIT`,
#     the limit the Rust service sets with `max_decoding_message_size`) is
#     OUT_OF_RANGE with tonic's text;
#   - a message that does not decode is INTERNAL (tonic maps a prost decode
#     error to INTERNAL, whose message is the error's text).
#
# The gRPC binding itself (a komira `GrpcDispatch` conformer) is not written in
# this step (decision D-a): komira's h2 seam passes no request headers, so no
# bearer token reaches a handler. The service exposes `dispatch(caller, path,
# body)` so the binding is a thin adapter later.
#
# Differences from the Rust code:
#
#   - `SERVED_CALLS` is `served_calls()`, a function: this repository's Mojo
#     does not rely on a `comptime` list of strings. `SERVED_CALL_COUNT` is its
#     length.
# =============================================================================

from proto_codec import Serializable, decode_proto, encode_proto

from js_job_service.status import CallStatus

comptime SERVICE_PATH = "/jobscheduler.v1.JobService/"
"""The path every call of the job service begins with."""

comptime BODY_LIMIT: Int = 64 * 1024
"""The largest request message the service decodes: 64 KiB."""

comptime SERVED_CALL_COUNT: Int = 14
"""How many calls the service has."""


def served_calls() -> List[String]:
    """The 14 calls of the job service, by their rpc names, in the order
    wiring.rs lists them."""
    var calls = List[String]()
    calls.append("SubmitJob")
    calls.append("GetJob")
    calls.append("ListJobs")
    calls.append("CancelJob")
    calls.append("GetResult")
    calls.append("GetLogs")
    calls.append("ListHosts")
    calls.append("CordonHost")
    calls.append("UncordonHost")
    calls.append("ClearHostTaint")
    calls.append("RetireHost")
    calls.append("ListPools")
    calls.append("ListProviders")
    calls.append("GetUsage")
    return calls^


def rpc_of(path: String) -> Optional[String]:
    """The rpc name `path` calls (`/jobscheduler.v1.JobService/GetJob` calls
    `GetJob`); none for a path that is not one of the service's 14 calls."""
    var prefix = String(SERVICE_PATH)
    if not path.startswith(prefix):
        return None
    var name = String(path[byte = prefix.byte_length() :])
    var all = served_calls()
    for i in range(len(all)):
        if all[i] == name:
            return Optional[String](name^)
    return None


def decode_request[T: Serializable](body: List[UInt8]) raises CallStatus -> T:
    """The request message `T` the bytes `body` hold; OUT_OF_RANGE past
    `BODY_LIMIT`, INTERNAL for bytes that do not decode."""
    if len(body) > BODY_LIMIT:
        raise CallStatus.out_of_range(
            "Error, decoded message length too large: found "
            + String(len(body))
            + " bytes, the limit is: "
            + String(BODY_LIMIT)
            + " bytes"
        )
    try:
        return decode_proto[T](body.copy())
    except e:
        raise CallStatus.internal(
            "failed to decode Protobuf message: " + String(e)
        )


def encode_response[T: Serializable](response: T) raises CallStatus -> List[UInt8]:
    """The bytes of the response message `response`; INTERNAL when it cannot
    be encoded."""
    try:
        return encode_proto(response)
    except e:
        raise CallStatus.internal(
            "failed to encode Protobuf message: " + String(e)
        )
