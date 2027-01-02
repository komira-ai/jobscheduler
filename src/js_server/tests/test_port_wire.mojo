# =============================================================================
# test_port_wire.mojo: the job port with the JSON gateway and the gRPC binding
# over a job service, called on loopback by komira's `http_client` (HTTP/1.1)
# and by js_client's `JobClient` (gRPC over HTTP/2 with prior knowledge), both
# on the one port.
#
# The port of the cases of crates/js-lease-server/src/job_api/wiring_tests.rs
# that concern the port (the gateway is the only transport served, and its
# every call is behind the one bearer check, whose refusal is a 401 with an
# empty body), and of the end-to-end cases of the gateway through a listener.
# The server is `JobPort` over a `Gateway` over a `JobService` on a fake store
# and a manual clock, on 127.0.0.1 port 0, stepped a bounded number of times
# on one thread while the client runs on another (as test_job_client.mojo of
# js_client does it with komira's `fork_join`): nothing sleeps and nothing
# reads the machine's clock.
#
# The behaviour each test holds:
#   * a submit with the conformance client's token is answered 201 with the
#     job as JSON, and the job is read back with 200;
#   * a request with no token, or with a token no client holds, is answered
#     401 with an empty body, whichever call it names, and acts on nothing;
#   * the GetJob of a job of another client is 404 with exactly
#     `{"error":"unknown-job"}`: a job is not told apart from one that does
#     not exist;
#   * once the client is done, a drain of the port ends its idle connection,
#     cuts nothing and leaves no connection open;
#   * over gRPC on the same port, a call with a client's token is answered
#     (a submit, and the read of the job it made), one with a wrong token is
#     UNAUTHENTICATED (the client's `TOKEN` error, code 16) and one with no
#     token is `[grpc:16]` with an empty message (the Rust layer's text), the
#     job of another client is NOT_FOUND `unknown-job`, a second submit of a
#     job id with another job is ALREADY_EXISTS with the refusal's text, and an HTTP/1.1
#     request is still served on that port after the gRPC calls (the status
#     details of a refusal are held at the binding: test_grpc.mojo of
#     js_job_service; komira's client keeps only a status's code and text).
# =============================================================================

from std.memory import ArcPointer, Pointer
from std.testing import assert_equal, assert_false, assert_true

from async_rt.cancellation.token import CancellationToken
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from atomic_alias import AtomicI64
from clock import ManualClock
from fork_join import ForkJoinBody, fork_join
from http_client.body import BytesBody
from http_client.client import HttpClient, build_request_with_body
from http_client.header_map import HeaderMap
from http_client.url import Url
from grpc import CallOptions, GrpcClient, ProtocolGrpcProto
from http_core.codec.types import HttpMethod
from http_core.transport.kernel_tcp import KernelTcpConnector
from http_server.server import HttpServerConfig
from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_client import JobClient, JobError
from js_config.clients import Client, ClientClass, Clients, Role
from js_config.config import Limits
from js_gateway import Gateway
from js_jobs import JobStore, RandomIds
from js_proto.service import GetJobRequest
from js_state import Fake, Flaw

from js_job_service.grpc import JobGrpc
from js_job_service.service import JobService
from js_job_service.submit import SubmitCtx
from js_job_service.testing import CEILING_NS, START_NS, Fixed, client_of, submit_request, wire
from js_server.drain import Drain
from js_server.port import JobPort

comptime _Store = Fake
comptime _Service = JobService[_Store, RandomIds, Fixed, ManualClock]
comptime _G = Gateway[_Store, RandomIds, Fixed, ManualClock]
comptime _Grpc = JobGrpc[_Store, RandomIds, Fixed, ManualClock, ManualClock]
comptime _Port = JobPort[_G, _Grpc, ManualClock]

comptime _POLL_US = Int32(5_000)
# A bound on the steps of the server's loop, so a client that never finishes
# fails the test instead of hanging it.
comptime _SERVE_STEPS: Int = 24_000

comptime TOKEN_CONFORMANCE = "conformance-token-0123456789abcdefgh"
comptime TOKEN_ANOTHER = "another-token-0123456789-abcdefghijklmnop"
comptime SPEC = '{"spec":{"jobId":"j1","image":"team/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","command":"run","needs":{"cpuMillis":"1500","memoryBytes":"1073741824"},"wallLimitSeconds":600}}'


def _clients() -> Clients:
    """The conformance client and another client, one token each."""
    var each = List[Client]()
    each.append(client_of("conformance", Role.Client, TOKEN_CONFORMANCE))
    each.append(client_of("another", Role.Client, TOKEN_ANOTHER))
    return Clients(each^, List[ClientClass](), List[String]())


def _service() raises -> ArcPointer[_Service]:
    var clock = ManualClock(START_NS)
    var store = ArcPointer[_Store](Fake.with_flaw(clock.copy(), Flaw.NONE))
    var opened = Optional[JobStore[_Store, RandomIds]]()
    try:
        opened = Optional[JobStore[_Store, RandomIds]](JobStore[_Store, RandomIds].new(store.copy(), RandomIds()))
    except e:
        raise Error("the job tables open: " + String(e))
    var jobs = ArcPointer[JobStore[_Store, RandomIds]](opened.take())
    var ctx = SubmitCtx[Fixed](CEILING_NS, Fixed(True))
    var service = _Service(jobs^, ManualClock(), Optional[SubmitCtx[Fixed]](ctx^))
    return ArcPointer[_Service](service^)


def _port(clock: ManualClock, requests: Drain) raises -> _Port:
    """The job port over one service, for the gateway and the gRPC binding."""
    var service = _service()
    return _Port(
        Limits.default(),
        HttpServerConfig.default_ephemeral(),
        _clients(),
        _G(service.copy()),
        _Grpc(service^, _clients(), clock.copy()),
        clock.copy(),
        requests,
    )


# =============================================================================
# One server and one client on two threads.
# =============================================================================


trait _ClientLeg(Movable):
    def run(mut self) raises:
        ...


struct _ServeLoop(Movable):
    """The port, stepped one bounded poll at a time by thread 0 only."""

    var port: _Port

    def __init__(out self, var port: _Port):
        self.port = port^

    def step(mut self) raises:
        _ = self.port.step(_POLL_US)


struct _StopFlag(Movable):
    var stop: AtomicI64

    def __init__(out self):
        self.stop = AtomicI64(Int64(0))


struct _Duet[
    C: _ClientLeg, so: MutOrigin, co: MutOrigin, fo: MutOrigin
](ForkJoinBody):
    """The two-thread body of `_serve_while`."""

    # SAFETY: the three fields borrow `_serve_while`'s locals with concrete
    # origins; that frame outlives both threads because `fork_join` joins
    # inside it. `run` mutates through an immutably borrowed `self`, which is
    # sound because tid 0 alone dereferences `server`, tid 1 alone
    # dereferences `client`, and `flag` is only touched through its AtomicI64.
    var server: Pointer[_ServeLoop, Self.so]
    var client: Pointer[Self.C, Self.co]
    var flag: Pointer[_StopFlag, Self.fo]

    def __init__(
        out self,
        server: Pointer[_ServeLoop, Self.so],
        client: Pointer[Self.C, Self.co],
        flag: Pointer[_StopFlag, Self.fo],
    ):
        self.server = server
        self.client = client
        self.flag = flag

    def run(self, tid: Int) raises:
        if tid == 0:
            var steps = 0
            while self.flag[].stop.load() == Int64(0):
                if steps >= _SERVE_STEPS:
                    raise Error("serve_while: the client did not finish")
                steps += 1
                self.server[].step()
            return
        try:
            self.client[].run()
        finally:
            _ = self.flag[].stop.fetch_add(Int64(1))


def _serve_while[C: _ClientLeg](mut server: _ServeLoop, mut client: C) raises:
    """Steps `server` on one thread while `client.run()` runs on another. On a
    failure `fork_join` rethrows the lowest tid's error."""
    var flag = _StopFlag()
    var duet = _Duet(Pointer(to=server), Pointer(to=client), Pointer(to=flag))
    fork_join(duet, 2)
    _ = duet^
    _ = flag^


# =============================================================================
# The client leg
# =============================================================================


struct _Answer(Movable):
    var status: Int
    var body: String

    def __init__(out self, status: Int, var body: String):
        self.status = status
        self.body = body^


def _call(
    port: UInt16, method: HttpMethod, path: String, token: Optional[String], body: String
) raises -> _Answer:
    """One request to the port, with `token` as its bearer when there is one."""
    var client = HttpClient[KernelTcpConnector].with_defaults(KernelTcpConnector.new())
    var rt = BlockingRuntime[NoopSink].new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var headers = HeaderMap()
    if token:
        headers.append(String("Authorization"), "Bearer " + token.value())
    var url = Url.http(String("127.0.0.1"), port, path.copy())
    var request = build_request_with_body[BytesBody](
        method, url^, headers^, BytesBody.from_bytes(List[UInt8](body.as_bytes()))
    )
    var answered = client.send_buffered[BlockingRuntime[NoopSink], BytesBody](request^, reactor)
    var bytes = answered.body.take_bytes()
    return _Answer(Int(answered.status), String(unsafe_from_utf8=Span(bytes)))


struct _Calls(_ClientLeg):
    var port: UInt16

    def __init__(out self, port: UInt16):
        self.port = port

    def run(mut self) raises:
        self._a_submit_with_the_conformance_token_is_201_and_the_job_reads_back()
        self._a_request_with_no_token_or_a_wrong_one_is_401_with_an_empty_body()
        self._the_job_of_another_client_is_404_unknown_job()

    def _a_submit_with_the_conformance_token_is_201_and_the_job_reads_back(mut self) raises:
        var token = Optional[String](String(TOKEN_CONFORMANCE))
        var submitted = _call(self.port, HttpMethod.post(), "/v1/jobs", token, String(SPEC))
        assert_equal(submitted.status, 201)
        assert_true(submitted.body.find('"id":"j1"').or_else(-1) >= 0, submitted.body)
        assert_true(submitted.body.find('"state":"JOB_STATE_QUEUED"').or_else(-1) >= 0, submitted.body)
        var read = _call(self.port, HttpMethod.get(), "/v1/jobs/j1", token, String(""))
        assert_equal(read.status, 200)
        assert_true(read.body.find('"id":"j1"').or_else(-1) >= 0, read.body)

    def _a_request_with_no_token_or_a_wrong_one_is_401_with_an_empty_body(mut self) raises:
        var none = _call(self.port, HttpMethod.post(), "/v1/jobs", None, String(SPEC))
        assert_equal(none.status, 401)
        assert_equal(none.body, "")
        var wrong = Optional[String](String("not-a-clients-token-0123456789"))
        var refused = _call(self.port, HttpMethod.get(), "/v1/jobs/j1", wrong, String(""))
        assert_equal(refused.status, 401)
        assert_equal(refused.body, "")
        var hosts = _call(self.port, HttpMethod.get(), "/v1/hosts", None, String(""))
        assert_equal(hosts.status, 401)
        assert_equal(hosts.body, "")

    def _the_job_of_another_client_is_404_unknown_job(mut self) raises:
        var another = Optional[String](String(TOKEN_ANOTHER))
        var read = _call(self.port, HttpMethod.get(), "/v1/jobs/j1", another, String(""))
        assert_equal(read.status, 404)
        assert_equal(read.body, '{"error":"unknown-job"}')


def test_the_port_serves_the_gateway_behind_one_bearer_check() raises:
    var clock = ManualClock()
    var requests = Drain()
    var port = _port(clock, requests)
    var calls = _Calls(port.local_port())
    var loop = _ServeLoop(port^)
    _serve_while(loop, calls)
    assert_equal(requests.running(), 0)
    # The client is gone and its idle connection may still be open: a drain
    # ends it, cuts nothing and leaves nothing open.
    assert_equal(loop.port.drain(clock.copy(), _POLL_US), 0)
    assert_equal(loop.port.connections(), 0)
    assert_true(requests.draining())


# =============================================================================
# gRPC on the same port
# =============================================================================


def _token_file(name: String, token: String) raises -> String:
    """A token file of mode 0600 in this test's scratch directory."""
    var dir = test_tmpdir() + "/port_wire"
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/" + name
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes((token + "\n").as_bytes())
    fchmod(file.raw(), 0o600)
    file.close()
    return path^


def _client(port: UInt16, name: String, token: String) raises -> JobClient:
    return JobClient.connect(
        "http://127.0.0.1:" + String(Int(port)),
        _token_file(name, token),
        Optional[String](),
        20,
    )


struct _GrpcCalls(_ClientLeg):
    var port: UInt16

    def __init__(out self, port: UInt16):
        self.port = port

    def run(mut self) raises:
        self._a_call_with_the_clients_token_is_answered()
        self._a_wrong_token_is_unauthenticated()
        self._no_token_is_unauthenticated_with_an_empty_message()
        self._the_job_of_another_client_is_unknown()
        self._a_second_submit_of_a_job_id_is_refused()
        self._an_http_request_is_still_served_on_the_port()

    def _a_call_with_the_clients_token_is_answered(mut self) raises:
        var client = _client(self.port, "conformance", String(TOKEN_CONFORMANCE))
        var made = client.submit_job(submit_request(wire("j1")))
        assert_equal(made.job.value().id, "j1")
        var read = client.get_job(GetJobRequest(job_id="j1"))
        assert_equal(read.job.value().id, "j1")

    def _a_wrong_token_is_unauthenticated(mut self) raises:
        var client = _client(self.port, "wrong", String("not-a-clients-token-0123456789"))
        var failed = False
        try:
            _ = client.get_job(GetJobRequest(job_id="j1"))
        except e:
            failed = True
            assert_equal(e.kind, JobError.TOKEN)
            assert_equal(e.code, 16)
            assert_equal(e.message(), "the server refused the token (unauthenticated)")
        assert_true(failed, "the call must fail")

    def _no_token_is_unauthenticated_with_an_empty_message(mut self) raises:
        var http = HttpClient[KernelTcpConnector].with_defaults(KernelTcpConnector.new())
        var origin = Url.parse("http://127.0.0.1:" + String(Int(self.port)) + "/")
        var grpc = GrpcClient[KernelTcpConnector](http^, origin^, True)
        var rt = BlockingRuntime[NoopSink].new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        var cancel = CancellationToken.new()
        var text = String()
        try:
            _ = grpc.unary_call[BlockingRuntime[NoopSink], ProtocolGrpcProto](
                "/jobscheduler.v1.JobService/GetJob", Span(List[UInt8]()), CallOptions(), 0, reactor, cancel
            )
        except e:
            text = String(e)
        assert_equal(String(text.strip()), "[grpc:16]")

    def _the_job_of_another_client_is_unknown(mut self) raises:
        var client = _client(self.port, "another", String(TOKEN_ANOTHER))
        var failed = False
        try:
            _ = client.get_job(GetJobRequest(job_id="j1"))
        except e:
            failed = True
            assert_equal(e.kind, JobError.REJECTED)
            assert_equal(e.message(), "unknown-job (not-found)")
        assert_true(failed, "the call must fail")

    def _a_second_submit_of_a_job_id_is_refused(mut self) raises:
        var client = _client(self.port, "conformance", String(TOKEN_CONFORMANCE))
        var other = wire("j1")
        other.command = String("other")
        var failed = False
        try:
            _ = client.submit_job(submit_request(other))
        except e:
            failed = True
            assert_equal(e.kind, JobError.REJECTED)
            assert_equal(e.code, 6)
            assert_true(e.message().endswith(" (already-exists)"), e.message())
            assert_false(e.may_have_acted())
        assert_true(failed, "the call must fail")

    def _an_http_request_is_still_served_on_the_port(mut self) raises:
        var token = Optional[String](String(TOKEN_CONFORMANCE))
        var read = _call(self.port, HttpMethod.get(), "/v1/jobs/j1", token, String(""))
        assert_equal(read.status, 200)
        assert_true(read.body.find('"id":"j1"').or_else(-1) >= 0, read.body)
        var none = _call(self.port, HttpMethod.get(), "/v1/jobs/j1", None, String(""))
        assert_equal(none.status, 401)
        assert_equal(none.body, "")


def test_the_port_serves_grpc_and_http_on_one_port_behind_one_bearer_check() raises:
    var clock = ManualClock()
    var requests = Drain()
    var port = _port(clock, requests)
    var calls = _GrpcCalls(port.local_port())
    var loop = _ServeLoop(port^)
    _serve_while(loop, calls)
    assert_equal(requests.running(), 0)
    assert_equal(loop.port.drain(clock.copy(), _POLL_US), 0)
    assert_equal(loop.port.connections(), 0)


def main() raises:
    test_the_port_serves_the_gateway_behind_one_bearer_check()
    print("test_the_port_serves_the_gateway_behind_one_bearer_check: PASS")
    test_the_port_serves_grpc_and_http_on_one_port_behind_one_bearer_check()
    print("test_the_port_serves_grpc_and_http_on_one_port_behind_one_bearer_check: PASS")
