# =============================================================================
# calls.mojo: the calls a test makes of the running program.
#
#   * `grpc_call`: one unary call of the job service over HTTP/2 with prior
#     knowledge on the job port, with the client token, answering the reply's
#     bytes or raising the `CallStatus` the program answered: its code, its
#     message and, from `grpc-status-details-bin`, the refusal a refused
#     submit carries (komira's `GrpcClient` raises the code and the message
#     alone, so the call reads the trailer block itself, as komira's own
#     test of the details does).
#   * `gateway`: one HTTP/1.1 request of the gateway on the job port, with
#     the client token as its bearer.
#   * `AgentCaller`: HTTPS requests to the agent listener, presenting a host
#     certificate or none, trusting komira's test root; and to the job port
#     of a program with a certificate, which is TLS too (as in the Rust
#     server), with the client token.
# =============================================================================

from async_rt.cancellation.token import CancellationToken
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from grpc import (
    CallOptions,
    GrpcError,
    ProtocolGrpcProto,
    base64_decode_standard,
    build_unary_request_headers,
    decode_unary_response,
    encode_unary_request,
    parse_grpc_status_trailers,
)
from http_client import ClientIdentity, ClientTlsConnector, HttpClientConfig, TlsTrust
from http_client.body import BytesBody
from http_client.client import HttpClient, build_request_with_body, build_streaming_request
from http_client.header_map import HeaderMap
from http_client.request_writer import method_post
from http_client.response_body import collect_body
from http_client.url import Url
from http_core.codec.types import HttpMethod
from http_core.transport.kernel_tcp import KernelTcpConnector
from proto_codec import decode_proto
from protobuf import pb_read_len_field, pb_read_tag, pb_skip_field

from js_job_service.status import CallStatus
from js_proto.job import Refusal

from .setup import TLS, TOKEN, staged

comptime _Rt = BlockingRuntime[NoopSink]
comptime _Tls = ClientTlsConnector[KernelTcpConnector]


def _field(bytes: List[UInt8], number: Int) raises -> List[UInt8]:
    """The bytes of the first length-delimited field `number` of the message
    `bytes`; empty when it has none."""
    var pos = 0
    while pos < len(bytes):
        var tag = pb_read_tag(Span(bytes), pos)
        if tag.wire_type == 2:
            var field = pb_read_len_field(Span(bytes), tag.new_pos)
            if tag.field_number == number:
                var out = List[UInt8]()
                for i in range(field.payload_start, field.payload_end):
                    out.append(bytes[i])
                return out^
            pos = field.new_pos
        else:
            pos = pb_skip_field(Span(bytes), tag.new_pos, tag.wire_type)
    return List[UInt8]()


def refusal_of(details: List[UInt8]) raises -> Optional[Refusal]:
    """The refusal `details` carries (a `google.rpc.Status` whose detail, an
    `Any`, holds a `Refusal`); none when it carries no detail."""
    var any = _field(details, 3)
    if len(any) == 0:
        return None
    return Optional[Refusal](decode_proto[Refusal](_field(any, 2)))


def status_of(error: GrpcError) -> CallStatus:
    """The `CallStatus` of the status the program answered; its refusal is
    none when the details do not read as one."""
    var status = CallStatus(error.code, error.message.copy())
    if error.details:
        var text = String(unsafe_from_utf8=Span(error.details.value()))
        try:
            status.refusal = refusal_of(base64_decode_standard(text))
        except:
            status.refusal = None
    return status^


@fieldwise_init
struct _Raw(Movable):
    var error: GrpcError
    var body: List[UInt8]
    var http_status: UInt16


def _exchange(port: UInt16, path: String, body: List[UInt8]) raises -> _Raw:
    """The exchange of one unary call: the status the program stated (in the
    trailers, or in the headers of a trailers-only answer), the body and the
    HTTP status."""
    var http = HttpClient[KernelTcpConnector].with_defaults(KernelTcpConnector.new())
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var opts = CallOptions()
    opts.raw_metadata.set(String("authorization"), "Bearer " + String(TOKEN))
    var headers = build_unary_request_headers[ProtocolGrpcProto](opts, 0)
    var request = build_streaming_request[BytesBody](
        method_post(),
        Url.http(String("127.0.0.1"), port, path.copy()),
        headers^,
        BytesBody.from_bytes(encode_unary_request[ProtocolGrpcProto](Span(body))),
    )
    var response = http.send_grpc_pooled_h2c[_Rt, BytesBody](request^, reactor)
    var status = UInt16(Int(response.status))
    var token = CancellationToken.new()
    var bytes = collect_body[_Rt](response.body, reactor, token)
    # komira's trailer parser reads the code and the message only; the
    # details (`grpc-status-details-bin`) are read here from the same block.
    var error: GrpcError
    var details: Optional[String]
    if response.trailers.contains(String("grpc-status")):
        error = parse_grpc_status_trailers(response.trailers)
        details = response.trailers.get("grpc-status-details-bin")
    else:
        error = parse_grpc_status_trailers(response.headers)
        details = response.headers.get("grpc-status-details-bin")
    if details:
        error.details = Optional[List[UInt8]](List[UInt8](details.value().as_bytes()))
    return _Raw(error^, bytes^, status)


def _message(raw: _Raw) raises -> List[UInt8]:
    """The message of an answer that succeeded."""
    var inner = decode_unary_response[ProtocolGrpcProto](Span(raw.body), raw.http_status)
    var out = List[UInt8]()
    for i in range(len(inner)):
        out.append(inner[i])
    return out^


def grpc_call(port: UInt16, path: String, body: List[UInt8]) raises CallStatus -> List[UInt8]:
    """The unary call `path` with the message `body` to the job port `port`,
    as the client of `TOKEN`: the reply's message, or the status the program
    answered. A call that fails on the way (no connection, a broken answer)
    raises UNKNOWN with the failure's text."""
    var raw: _Raw
    try:
        raw = _exchange(port, path, body)
    except e:
        raise CallStatus(UInt8(2), String(e))
    if raw.error.code != 0:
        raise status_of(raw.error)
    try:
        return _message(raw)
    except e:
        raise CallStatus(UInt8(2), String(e))


@fieldwise_init
struct Answer(Copyable, Movable):
    """An HTTP answer: its status and its body as text."""

    var status: Int
    """The status."""
    var body: String
    """The body."""


def gateway(port: UInt16, method: HttpMethod, path: String, body: String) raises -> Answer:
    """One request of the gateway on the job port `port`, with the client
    token as its bearer."""
    var client = HttpClient[KernelTcpConnector].with_defaults(KernelTcpConnector.new())
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var headers = HeaderMap()
    headers.append(String("Authorization"), "Bearer " + String(TOKEN))
    var request = build_request_with_body[BytesBody](
        method,
        Url.http(String("127.0.0.1"), port, path.copy()),
        headers^,
        BytesBody.from_bytes(List[UInt8](body.as_bytes())),
    )
    var answered = client.send_buffered[_Rt, BytesBody](request^, reactor)
    var bytes = answered.body.take_bytes()
    return Answer(Int(answered.status), String(unsafe_from_utf8=Span(bytes)))


struct AgentCaller(Movable):
    """An HTTPS client of the program, trusting komira's test root (which
    signed the certificate the program serves, for `localhost` and
    `127.0.0.1`), presenting the certificate `cert` with its key, or none:
    the agent listener on `https://localhost:<port>`, or (`job_port`) the job
    port of a program with a certificate, which is TLS too, on
    `https://127.0.0.1:<port>`."""

    var http: HttpClient[_Tls]
    var rt: _Rt
    var base: String

    def __init__(out self, port: UInt16, cert: Optional[Tuple[String, String]]) raises:
        var trust = TlsTrust.from_pem_file(staged(String(TLS) + "root_ca.pem"))
        var identity = Optional[ClientIdentity]()
        if cert:
            identity = ClientIdentity(cert.value()[0], cert.value()[1])
        var tls = _Tls(KernelTcpConnector.new(), trust^, identity)
        self.http = HttpClient[_Tls](config=HttpClientConfig.defaults(), connector=tls^)
        self.rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
        self.base = "https://localhost:" + String(Int(port))

    @staticmethod
    def job_port(port: UInt16) raises -> AgentCaller:
        """A client of the TLS job port `port`, presenting no certificate."""
        var caller = AgentCaller(port, None)
        caller.base = "https://127.0.0.1:" + String(Int(port))
        return caller^

    def __deinit__(deinit self):
        # The client first: its connections are registered with the
        # runtime's reactor, which must outlive them.
        _ = self.http^
        _ = self.rt^
        _ = self.base^

    def post(mut self, path: String, body: String) raises -> Answer:
        """`POST path` with the JSON `body`."""
        return self.send(method_post(), path, body, False)

    def send(mut self, method: HttpMethod, path: String, body: String, bearer: Bool) raises -> Answer:
        """`method path` with the JSON `body`, with the client token as its
        bearer when `bearer`."""
        var headers = HeaderMap()
        headers.append("Content-Type", "application/json")
        if bearer:
            headers.append(String("Authorization"), "Bearer " + String(TOKEN))
        var request = build_request_with_body(method, Url.parse(self.base + path), headers^, BytesBody.from_str(body))
        ref reactor = self.rt.reactor()
        try:
            var response = self.http.send_buffered[_Rt](request^, reactor)
            return Answer(Int(response.status), String(unsafe_from_utf8=Span(response.body.bytes_ref())))
        except e:
            raise Error(self.base + path + ": " + String(e))
