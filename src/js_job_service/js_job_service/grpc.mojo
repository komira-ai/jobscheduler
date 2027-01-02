# =============================================================================
# js_job_service/grpc.mojo -- the job service's gRPC binding
# =============================================================================
#
# The gRPC half of crates/js-lease-server/src/job_api: komira's `GrpcDispatch`
# seam over a `JobService`, behind the same bearer check as the JSON gateway
# (`bearer` of caller.mojo, and `identify`). A gRPC call on the h2 serve loop
# reaches `dispatch_grpc` with its path, its content type, its request metadata
# and its body (one 5-byte envelope and the request message). The adapter:
#
#   * reads the `authorization` metadata, names the caller as the `Bearer`
#     middleware does (`bearer` of the value, then `identify` against the
#     clients) and, for a call that presents no client's token, answers
#     UNAUTHENTICATED with an empty message before it looks at the path or the
#     body (the Rust layer answers a gRPC request with `Status::unauthenticated("")`
#     ahead of the routes);
#   * unwraps the envelope, calls `JobService.dispatch(caller, path, message)`
#     and wraps the response message in an envelope;
#   * answers a refused call (`CallStatus`) with its gRPC code, its message
#     percent-encoded (`grpc-message`) and, when the refusal is of a submit,
#     the details `CallStatus.details()` (`grpc-status-details-bin`).
#
# `grpc_now_ns` is read from the clock the adapter is given, which is the clock
# the serve loop enforces `grpc-timeout` against.
#
# Differences from the Rust service:
#
#   - Every call is unary (the service has no streaming call): a streaming
#     request is answered UNIMPLEMENTED, as komira's default does.
#   - A request whose content type is not `application/grpc...` (komira's seam
#     also hands the h2 Connect and JSON content types to this adapter) is not
#     served over h2: it is answered 401 with an empty body when it presents no
#     client's token, as the Rust layer answers it, and 415 when it does (the
#     Rust server's h2 JSON gateway is served on HTTP/1.1 only here).
#   - A body that is no single uncompressed envelope is INTERNAL with komira's
#     text (`[grpc:N] connect.grpc: ...`), not tonic's.
#   - The clients are the set the adapter was given (no reload, as `Bearer`).
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from connect import (
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_OK,
    grpc_decode_unary,
    grpc_encode_unary,
    grpc_percent_encode_message,
)
from http_core.transport.grpc_emit import (
    GRPC_KIND_UNARY,
    GrpcDispatch,
    GrpcResponse,
    GrpcStreamDispatch,
    GrpcStreamResponse,
)
from http_core.transport.grpc_metadata import GrpcMetadata
from js_config.clients import Clients
from js_jobs import IdSource
from js_state import Store

from js_job_service.bearer import AUTHORIZATION
from js_job_service.caller import Caller, bearer, identify
from js_job_service.service import JobService
from js_job_service.status import CallStatus
from js_job_service.submit import Admission

comptime GRPC_CONTENT_TYPE = "application/grpc"
"""The content type of a gRPC response, and the prefix of a gRPC request's."""


def caller_of_metadata(clients: Clients, metadata: GrpcMetadata) -> Optional[Caller]:
    """The client whose token the call's `authorization` metadata presents as
    `Bearer <token>`; none when it presents none, or another's. The first
    `authorization` field is the one read."""
    var value = metadata.get(String(AUTHORIZATION))
    if not value:
        return None
    var token = bearer(value.value())
    if not token:
        return None
    var text = token.take()
    return identify(clients, text.as_bytes())


def is_grpc(content_type: String) -> Bool:
    """True when `content_type` is a gRPC request's: it starts with
    `application/grpc`."""
    return content_type.startswith(String(GRPC_CONTENT_TYPE))


def status_response(status: CallStatus) -> GrpcResponse:
    """The gRPC answer to a refused call: no body, 200 with the status in the
    trailer, the message percent-encoded and, for a status that carries a
    refusal, its details."""
    var details = Optional[List[UInt8]]()
    var code = status.code
    var message = status.message.copy()
    try:
        var bytes = status.details()
        if len(bytes) > 0:
            details = Optional[List[UInt8]](bytes^)
    except e:
        code = GRPC_STATUS_INTERNAL
        message = "failed to encode Protobuf message: " + String(e)
    var encoded = String()
    if message.byte_length() > 0:
        encoded = grpc_percent_encode_message(message)
    return GrpcResponse(
        List[UInt8](),
        UInt16(200),
        code,
        encoded^,
        String(GRPC_CONTENT_TYPE),
        True,
        grpc_status_details=details^,
    )


def _answer[
    S: Store, I: IdSource, A: Admission, K: Clock
](
    service: ArcPointer[JobService[S, I, A, K]],
    who: Optional[Caller],
    path: String,
    request_body: List[UInt8],
) raises CallStatus -> List[UInt8]:
    """The response message of the call `path` made as `who` with the
    envelope `request_body`; INTERNAL when the body is no single uncompressed
    envelope."""
    var message = List[UInt8]()
    try:
        message = List[UInt8](grpc_decode_unary(Span(request_body)))
    except e:
        raise CallStatus.internal(String(e))
    return service[].dispatch(who, path, message^)


struct JobGrpc[S: Store, I: IdSource, A: Admission, K: Clock, C: Clock](
    GrpcDispatch, GrpcStreamDispatch
):
    """The gRPC binding of a job service: the calls of komira's h2 serve loop
    made as the client their `authorization` metadata names, on `service`.
    `C` is the clock the serve loop enforces `grpc-timeout` against."""

    var _service: ArcPointer[JobService[Self.S, Self.I, Self.A, Self.K]]
    var _clients: Clients
    var _clock: Self.C

    def __init__(
        out self,
        service: ArcPointer[JobService[Self.S, Self.I, Self.A, Self.K]],
        var clients: Clients,
        var clock: Self.C,
    ):
        """The binding of `service` that admits the calls that present the
        token of one of `clients`, reading the time of `grpc-timeout` from
        `clock`."""
        self._service = service
        self._clients = clients^
        self._clock = clock^

    def dispatch_grpc(
        mut self,
        path: String,
        content_type: String,
        metadata: GrpcMetadata,
        request_body: List[UInt8],
    ) -> GrpcResponse:
        """Serves one unary call: UNAUTHENTICATED (empty message) for a call
        that presents no client's token, else the service's answer or its
        refusal. See the module header."""
        var who = caller_of_metadata(self._clients, metadata)
        if not is_grpc(content_type):
            var status = UInt16(401)
            if who:
                status = UInt16(415)
            return GrpcResponse(
                List[UInt8](), status, UInt8(0), String(), content_type.copy(), False
            )
        if not who:
            return status_response(CallStatus.unauthenticated())
        var answer = List[UInt8]()
        try:
            answer = _answer(self._service, who, path, request_body)
        except refused:
            return status_response(refused)
        return GrpcResponse(
            grpc_encode_unary(Span(answer)),
            UInt16(200),
            GRPC_STATUS_OK,
            String(),
            String(GRPC_CONTENT_TYPE),
            True,
        )

    def grpc_now_ns(self) -> UInt64:
        """The time of the clock the binding was given."""
        return self._clock.now_ns()

    def dispatch_grpc_stream(
        mut self,
        path: String,
        content_type: String,
        kind: UInt8,
        metadata: GrpcMetadata,
        request_body: List[UInt8],
    ) -> GrpcStreamResponse:
        """No call of the service streams: UNIMPLEMENTED, komira's default."""
        return GrpcStreamResponse.unimplemented()

    def grpc_stream_kind(self, path: String) -> UInt8:
        """Every call is unary."""
        return GRPC_KIND_UNARY
