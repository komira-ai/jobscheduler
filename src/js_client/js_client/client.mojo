# =============================================================================
# client.mojo: the client of the job service, `jobscheduler.v1.JobService`.
#
# The port of `jobs/mod.rs` and `jobs/wire.rs` of the Rust crate js-client,
# over komira's gRPC client. A `JobClient` talks to one origin and holds one
# token; every call is one unary gRPC call on one connection that the client
# keeps, limited to `limit_seconds` from its start to its whole answer. The
# connection keeps the rules of the Rust client: the same `--server` check
# (`ServerUrl.parse`), the same owner-only token file (`bearer`), and for
# `https://` the certificates of `--ca-cert` only or, without it, komira's
# bundled public roots, never the platform's store. The channel speaks gRPC to
# that one origin: `http://` (loopback only) is HTTP/2 with prior knowledge,
# `https://` is TLS with ALPN `h2`. It reads no proxy setting and follows no
# redirect. The bearer is sent as `authorization` metadata on every call.
#
# Nothing is dialled until the first call, so the flags are checked first, in
# order: the server URL, the token file, and for `https://` the `--ca-cert`.
#
# komira's client reports a failure as text; `classify_failure` (error.mojo)
# reads it. The client never retries and never changes a request: a caller
# that tries again sends the same request.
# =============================================================================

from async_rt.cancellation.token import CancellationToken
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from grpc import CallOptions, GrpcClient, ProtocolGrpcProto
from http_client import ClientTlsConnector, HttpClient, SchemeConnector, TlsTrust, Url
from http_core.tls import tls_init
from http_core.transport.kernel_tcp import KernelTcpConnector
from js_proto.service import (
    CancelJobRequest,
    CancelJobResponse,
    GetJobRequest,
    GetJobResponse,
    GetLogsRequest,
    GetLogsResponse,
    GetResultRequest,
    GetResultResponse,
    SubmitJobRequest,
    SubmitJobResponse,
)
from proto_codec import Serializable, decode_proto, encode_proto

from .error import CODE_INTERNAL, JobError, classify, classify_failure
from .loops import JobCalls
from .server_url import ServerUrl
from .token import bearer

# The most a call may take, from its start to its whole answer: the Rust
# client's `REQUEST_LIMIT`.
comptime REQUEST_LIMIT_SECONDS: Int = 30
"""The most a call may take, in seconds."""

comptime _SERVICE: StaticString = "/jobscheduler.v1.JobService/"
comptime _Tls = ClientTlsConnector[KernelTcpConnector]
comptime _Conn = SchemeConnector[KernelTcpConnector, _Tls]
comptime _Rt = BlockingRuntime[NoopSink]


def _ca_reason(path: String, text: String) -> String:
    """What is wrong with the `--ca-cert` file at `path`, from komira's text
    (`TlsTrust: <path> cannot be read: <why>` or `TlsTrust: <path>: no
    certificate found`), as `<path>: <why>`."""
    var read = String(" cannot be read: ")
    var at = text.find(read).or_else(-1)
    if at >= 0:
        return path + ": " + String(text[byte=at + read.byte_length() : text.byte_length()])
    if text.endswith(": no certificate found"):
        return path + ": no certificate found"
    return path + ": " + text


def _tls_connector(ca_cert: Optional[String]) raises JobError -> _Tls:
    """The TLS connector that trusts the certificates of the `--ca-cert` file
    only or, without one, komira's bundled public roots, and offers `h2`."""
    var connector = Optional[_Tls]()
    try:
        tls_init()
        if ca_cert:
            var trust = TlsTrust.from_pem_file(ca_cert.value())
            connector = Optional[_Tls](_Tls(KernelTcpConnector.new(), trust^, None, True))
        else:
            var trust = TlsTrust.bundled()
            connector = Optional[_Tls](_Tls(KernelTcpConnector.new(), trust^, None, True))
    except e:
        if ca_cert:
            raise JobError.flag_error(String("--ca-cert"), _ca_reason(ca_cert.value(), String(e)))
        raise JobError.unreached(String(e))
    return connector.take()


trait JobWire(JobCalls, Movable, Deinitable):
    """What a program that also makes a call by its path and message bytes
    needs of a client: the calls of the job service and `call`. `JobClient`
    is one; a test implements it with a fake that answers from a script."""

    def call(mut self, path: String, request: List[UInt8]) raises JobError -> List[UInt8]:
        """One unary call of `path` (`/jobscheduler.v1.JobService/GetJob`)
        with `request`, the message's bytes, answering the reply's bytes."""
        ...


struct JobClient(JobWire):
    """A client of the job service at one origin, holding one token. It never
    prints the token: a server's text that repeats it reads `<token>` in an
    error. A call that fails says whether it may have taken effect
    (`JobError.may_have_acted`). The client is not `Copyable` and every call
    takes it by `mut`: one call at a time is in flight."""

    var _grpc: GrpcClient[_Conn]
    var _rt: _Rt
    var _cancel: CancellationToken
    var _bearer: String
    var _secret: String
    var _base: String
    var _limit: Int

    def __init__(
        out self,
        var grpc: GrpcClient[_Conn],
        var rt: _Rt,
        header: String,
        secret: String,
        base: String,
        limit: Int,
    ):
        self._grpc = grpc^
        self._rt = rt^
        self._cancel = CancellationToken.new()
        self._bearer = header.copy()
        self._secret = secret.copy()
        self._base = base.copy()
        self._limit = limit

    @staticmethod
    def connect(
        server: String,
        token_file: String,
        ca_cert: Optional[String],
        limit_seconds: Int,
    ) raises JobError -> JobClient:
        """Checks the flags and builds the client: the URL, the owner-only
        token file and, for `https://`, the roots to trust. Every call is
        limited to `limit_seconds` from its start to its whole answer,
        connecting included; a call that runs out of time is `UNREACHED` when
        it never got to write its request and `MAY_HAVE_ACTED` after. Nothing
        is dialled until the first call.

        Raises a `FLAG` `JobError` naming `--server`, `--token-file` or
        `--ca-cert` when that flag, or the file it names, is unusable."""
        var url = ServerUrl.parse(server)
        var header = bearer(token_file)
        var secret = String(header[byte=7 : header.byte_length()])
        var conn = _Conn(plain=KernelTcpConnector.new())
        if url.https:
            conn = _Conn(tls=_tls_connector(ca_cert))
        var http = HttpClient[_Conn].with_request_timeout_us(conn^, limit_seconds * 1_000_000)
        var origin = Optional[Url]()
        var rt = Optional[_Rt]()
        try:
            origin = Optional[Url](Url.parse(url.base + "/"))
            rt = Optional[_Rt](_Rt.new(NoopSink(_placeholder=UInt8(0))))
        except e:
            raise JobError.flag_error(String("--server"), "is not a URI")
        var grpc = GrpcClient[_Conn](http^, origin.take(), not url.https)
        return JobClient(grpc^, rt.take(), header, secret, url.base, limit_seconds)

    def base(self) -> String:
        """The origin the client talks to: `http://host:port` or
        `https://host:port`."""
        return self._base.copy()

    def call(mut self, path: String, request: List[UInt8]) raises JobError -> List[UInt8]:
        """One unary call of `path` (`/jobscheduler.v1.JobService/GetJob`)
        with `request`, the message's bytes, answering the reply's bytes.

        Raises the classified failure: a refused token, a definite refusal
        (`REJECTED`), a connection that failed before the write (`UNREACHED`)
        or a lost answer (`MAY_HAVE_ACTED`)."""
        var opts = CallOptions()
        var reply = List[UInt8]()
        try:
            opts.raw_metadata.set(String("authorization"), self._bearer.copy())
            ref reactor = self._rt.reactor()
            var answer = self._grpc.unary_call[_Rt, ProtocolGrpcProto](
                path, Span(request), opts, 0, reactor, self._cancel
            )
            reply = answer.message_bytes.copy()
        except e:
            raise classify_failure(self._base, self._secret, self._limit, String(e))
        return reply^

    def _typed[
        Q: Serializable, A: Serializable
    ](mut self, rpc: String, request: Q) raises JobError -> A:
        """The call `rpc` of the service with the message `request`, answered
        as `A`."""
        var bytes: List[UInt8]
        try:
            bytes = encode_proto(request)
        except e:
            raise JobError.unreached("cannot encode the request: " + String(e))
        var reply = self.call(String(_SERVICE) + rpc, bytes)
        try:
            return decode_proto[A](reply^)
        except e:
            raise classify(
                self._base,
                self._secret,
                True,
                CODE_INTERNAL,
                "failed to decode Protobuf message: " + String(e),
            )

    def submit_job(mut self, request: SubmitJobRequest) raises JobError -> SubmitJobResponse:
        """`SubmitJob`."""
        return self._typed[SubmitJobRequest, SubmitJobResponse]("SubmitJob", request)

    def get_job(mut self, request: GetJobRequest) raises JobError -> GetJobResponse:
        """`GetJob`."""
        return self._typed[GetJobRequest, GetJobResponse]("GetJob", request)

    def cancel_job(mut self, request: CancelJobRequest) raises JobError -> CancelJobResponse:
        """`CancelJob`."""
        return self._typed[CancelJobRequest, CancelJobResponse]("CancelJob", request)

    def get_result(mut self, request: GetResultRequest) raises JobError -> GetResultResponse:
        """`GetResult`."""
        return self._typed[GetResultRequest, GetResultResponse]("GetResult", request)

    def get_logs(mut self, request: GetLogsRequest) raises JobError -> GetLogsResponse:
        """`GetLogs`."""
        return self._typed[GetLogsRequest, GetLogsResponse]("GetLogs", request)
