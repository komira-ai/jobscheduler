# =============================================================================
# test_job_client.mojo: `JobClient` against an in-process gRPC server on
# loopback.
#
# komira has no server that speaks HTTP/2 without TLS, so the server is
# komira's `HttpServer` with `ConnectService` over TLS and ALPN `h2`, on
# 127.0.0.1 port 0, with the throwaway certificates of komira's http_core
# (staged by `test_data`), and the client is `JobClient` for
# `https://localhost:<port>` trusting that root as `--ca-cert`. The server
# steps on one thread while the client runs on another, as komira's own
# live-socket test does. A handler sees the path and the message bytes only,
# so what the client sends in `authorization` is not asserted here.
#
# The port of the call-level cases of crates/js-client/tests/js_client/jobs.rs
# that need a connection: a call returns the server's bytes, a definite status
# is a refusal, a refused token is its own error, an INTERNAL answer may have
# acted, the connection serves another call after a failed one, a refused
# port is unreached, and the loops run over the client.
# =============================================================================

from std.memory import Pointer
from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from atomic_alias import AtomicI64
from connect import ConnectService, format_connect_error
from fork_join import ForkJoinBody, fork_join
from grpc import GRPC_STATUS_INTERNAL, GRPC_STATUS_NOT_FOUND, GRPC_STATUS_UNAUTHENTICATED
from http_core.tls import TlsConfig, tls_init
from http_server.routing import Router
from http_server.server import HttpServer, HttpServerConfig
from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from proto_codec import decode_proto, encode_proto
from runtime_paths import test_tmpdir

from js_proto.job import Job, JobSpec, JobState
from js_proto.service import (
    CancelJobRequest,
    GetJobRequest,
    GetJobResponse,
    GetResultRequest,
    SubmitJobRequest,
    SubmitJobResponse,
)

from js_client import (
    CancelWatch,
    JobClient,
    JobError,
    Outcome,
    Waiter,
    submit_retrying,
    wait_for_terminal,
)

comptime _LEAF_CERT = "src/http_core/tests/fixtures/tls/leaf_cert.pem"
comptime _LEAF_KEY = "src/http_core/tests/fixtures/tls/leaf_key.pem"
comptime _ROOT_CA = "src/http_core/tests/fixtures/tls/root_ca.pem"
comptime _SERVE_POLL_TIMEOUT_US: Int32 = 5_000
# A bound on the steps of the server's loop, so a client that never finishes
# fails the test instead of hanging it.
comptime _SERVE_STEPS: Int = 24_000
comptime _SERVICE = "/jobscheduler.v1.JobService/"


# =============================================================================
# The server's handlers: thin functions of the path's message bytes.
# =============================================================================


def _get_job(codec_id: UInt8, req_body: List[UInt8]) raises -> List[UInt8]:
    """Answers the job the request names, running, or succeeded when its id is
    `j-done`."""
    var request = decode_proto[GetJobRequest](req_body.copy())
    var job = decode_proto[Job](List[UInt8]())
    job.id = request.job_id.copy()
    job.state = JobState(JobState.JOB_STATE_RUNNING)
    if request.job_id == "j-done":
        job.state = JobState(JobState.JOB_STATE_SUCCEEDED)
    return encode_proto(GetJobResponse(Optional[Job](job^)))


def _submit_job(codec_id: UInt8, req_body: List[UInt8]) raises -> List[UInt8]:
    """Answers the job the submit's spec names."""
    var request = decode_proto[SubmitJobRequest](req_body.copy())
    var job = decode_proto[Job](List[UInt8]())
    job.id = request.spec.value().job_id.copy()
    return encode_proto(SubmitJobResponse(Optional[Job](job^)))


def _get_result(codec_id: UInt8, req_body: List[UInt8]) raises -> List[UInt8]:
    raise Error(format_connect_error(GRPC_STATUS_NOT_FOUND, String("no result for j-9")))


def _cancel_job(codec_id: UInt8, req_body: List[UInt8]) raises -> List[UInt8]:
    raise Error(format_connect_error(GRPC_STATUS_UNAUTHENTICATED, String("who are you")))


def _get_logs(codec_id: UInt8, req_body: List[UInt8]) raises -> List[UInt8]:
    raise Error(format_connect_error(GRPC_STATUS_INTERNAL, String("log store down")))


def _service() -> ConnectService:
    var service = ConnectService(String("jobscheduler.v1.JobService"))
    service.register_method(String(_SERVICE) + "GetJob", _get_job)
    service.register_method(String(_SERVICE) + "SubmitJob", _submit_job)
    service.register_method(String(_SERVICE) + "GetResult", _get_result)
    service.register_method(String(_SERVICE) + "CancelJob", _cancel_job)
    service.register_method(String(_SERVICE) + "GetLogs", _get_logs)
    return service^


def _server_tls_config() raises -> TlsConfig:
    var config = TlsConfig()
    config.set_cipher_preferences(String("default_tls13"))
    config.load_cert(
        Path(String(_LEAF_CERT)).read_text(), Path(String(_LEAF_KEY)).read_text()
    )
    var alpn = List[String]()
    alpn.append(String("h2"))
    alpn.append(String("http/1.1"))
    config.set_alpn_protocols(alpn)
    return config^


def _server() raises -> HttpServer[ConnectService]:
    return HttpServer[ConnectService](
        config=HttpServerConfig.default_ephemeral(),
        router=Router(),
        tls_config=_server_tls_config(),
        grpc=_service(),
    )


# =============================================================================
# One server and one client on two threads.
# =============================================================================


trait _ClientLeg(Movable):
    def run(mut self) raises:
        ...


struct _ServeLoop(Movable):
    """The server, stepped one bounded poll at a time by thread 0 only."""

    var server: HttpServer[ConnectService]

    def __init__(out self, var server: HttpServer[ConnectService]):
        self.server = server^

    def step(mut self) raises:
        _ = self.server.serve_one_iteration(_SERVE_POLL_TIMEOUT_US)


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
# Helpers
# =============================================================================


def _token_file() raises -> String:
    """A token file of mode 0600 holding `job-token-0123456789`."""
    var dir = test_tmpdir() + "/job_client"
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/token"
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(String("job-token-0123456789\n").as_bytes())
    fchmod(file.raw(), 0o600)
    file.close()
    return path^


struct _Paces(Waiter, Movable):
    var asked: List[Int]

    def __init__(out self):
        self.asked = List[Int]()

    def wait(mut self, seconds: Int):
        self.asked.append(seconds)


struct _Never(CancelWatch, Movable):
    def __init__(out self):
        pass

    def requested(mut self) -> Bool:
        return False


# =============================================================================
# The client leg
# =============================================================================


struct _Calls(_ClientLeg):
    var port: UInt16
    var token_file: String
    var calls: Int

    def __init__(out self, port: UInt16, var token_file: String):
        self.port = port
        self.token_file = token_file^
        self.calls = 0

    def run(mut self) raises:
        var base = "https://localhost:" + String(Int(self.port))
        var client = JobClient.connect(
            base, self.token_file, Optional[String](String(_ROOT_CA)), 20
        )
        assert_equal(client.base(), base)
        self._raw_bytes_come_back(client)
        self._a_definite_status_is_a_refusal(client)
        self._the_connection_serves_another_call(client)
        self._a_refused_token_is_its_own_error(client)
        self._an_internal_answer_may_have_acted(client)
        self._the_loops_run_over_the_client(client)

    def _raw_bytes_come_back(mut self, mut client: JobClient) raises:
        """A call answers the server's bytes for the request's bytes."""
        var request = encode_proto(GetJobRequest(String("j-7")))
        var reply = client.call(String(_SERVICE) + "GetJob", request)
        self.calls += 1
        var read = decode_proto[GetJobResponse](reply^)
        assert_equal(read.job.value().id, "j-7")
        assert_equal(read.job.value().state.number(), JobState.JOB_STATE_RUNNING)

    def _a_definite_status_is_a_refusal(mut self, mut client: JobClient) raises:
        """A NOT_FOUND answer is a refusal with the server's text, not a lost
        call."""
        var returned0 = False
        try:
            _ = client.get_result(GetResultRequest(String("j-9")))
            returned0 = True
        except e:
            self.calls += 1
            assert_equal(e.kind, JobError.REJECTED)
            assert_equal(e.message(), "no result for j-9 (not-found)")
            assert_false(e.may_have_acted())
        assert_false(returned0, "the call must fail")

    def _the_connection_serves_another_call(mut self, mut client: JobClient) raises:
        """After a refused call the same client answers the next."""
        var read = client.get_job(GetJobRequest(String("j-8")))
        self.calls += 1
        assert_equal(read.job.value().id, "j-8")

    def _a_refused_token_is_its_own_error(mut self, mut client: JobClient) raises:
        """UNAUTHENTICATED is the refusal of the token, whatever the text."""
        var returned1 = False
        try:
            _ = client.cancel_job(CancelJobRequest(String("j-1")))
            returned1 = True
        except e:
            self.calls += 1
            assert_equal(e.kind, JobError.TOKEN)
            assert_equal(e.message(), "the server refused the token (unauthenticated)")
        assert_false(returned1, "the call must fail")

    def _an_internal_answer_may_have_acted(mut self, mut client: JobClient) raises:
        """INTERNAL after the request was written may have acted, and names
        the origin."""
        var returned2 = False
        try:
            _ = client.call(String(_SERVICE) + "GetLogs", List[UInt8]())
            returned2 = True
        except e:
            self.calls += 1
            assert_true(e.may_have_acted())
            assert_equal(
                e.message(),
                "no answer from "
                + client.base()
                + " after the request was sent: log store down",
            )
        assert_false(returned2, "the call must fail")

    def _the_loops_run_over_the_client(mut self, mut client: JobClient) raises:
        """`wait_for_terminal` reads `j-done` once, and `submit_retrying`
        sends one submit that the server answers."""
        var paces = _Paces()
        var never = _Never()
        var outcome = wait_for_terminal(client, paces, "j-done", never)
        self.calls += 1
        assert_equal(outcome.code, Outcome.SUCCEEDED.code)
        assert_equal(len(paces.asked), 0)
        var spec = decode_proto[JobSpec](List[UInt8]())
        spec.job_id = String("nightly-1")
        var answer = submit_retrying(client, paces, SubmitJobRequest(Optional[JobSpec](spec^)))
        self.calls += 1
        assert_equal(answer.job.value().id, "nightly-1")


def test_calls_over_tls_return_the_servers_bytes_and_classify_its_answers() raises:
    """Over a TLS connection with the fixture root as the only trust: a call
    returns the server's bytes, a NOT_FOUND answer is a refusal (`REJECTED`)
    with its text, the same client answers a call after it, UNAUTHENTICATED is
    a refused token, INTERNAL may have acted, and the loops run over the
    client; the server answers each call once."""
    var server = _server()
    var port = server.local_port()
    var loop = _ServeLoop(server^)
    var leg = _Calls(port, _token_file())
    _serve_while(loop, leg)
    var stats = loop.server.serve_for_iterations(0, Int32(0))
    assert_equal(leg.calls, 7)
    assert_equal(Int(stats.reqs_handled), leg.calls)


def _closed_port() raises -> UInt16:
    """A loopback port nothing listens on: one a server held and let go."""
    var server = _server()
    return server.local_port()


def test_a_refused_port_is_unreached() raises:
    """A call to a port nothing listens on fails before its request is
    written: `cannot reach <origin>: <why>`, not a lost call, and worth another
    try."""
    var port = _closed_port()
    var base = "http://127.0.0.1:" + String(Int(port))
    var client = JobClient.connect(base, _token_file(), Optional[String](), 5)
    var returned3 = False
    try:
        _ = client.get_job(GetJobRequest(String("j-1")))
        returned3 = True
    except e:
        assert_equal(e.kind, JobError.UNREACHED)
        assert_true(e.message().startswith("cannot reach " + base + ": "), e.message())
        assert_false(e.may_have_acted())
        assert_true(e.again())
    assert_false(returned3, "the call must fail")


def test_an_https_client_to_a_closed_port_is_unreached() raises:
    """An `https://` client to a port that is closed fails before the write
    too, naming the origin."""
    var port = _closed_port()
    var base = "https://localhost:" + String(Int(port))
    var client = JobClient.connect(base, _token_file(), Optional[String](String(_ROOT_CA)), 5)
    var returned4 = False
    try:
        _ = client.get_job(GetJobRequest(String("j-1")))
        returned4 = True
    except e:
        assert_equal(e.kind, JobError.UNREACHED)
        assert_true(e.message().startswith("cannot reach " + base + ": "), e.message())
    assert_false(returned4, "the call must fail")


def main() raises:
    tls_init()
    test_calls_over_tls_return_the_servers_bytes_and_classify_its_answers()
    test_a_refused_port_is_unreached()
    test_an_https_client_to_a_closed_port_is_unreached()
    print("test_job_client: PASS")
