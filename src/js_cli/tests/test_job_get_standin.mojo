# =============================================================================
# test_job_get_standin.mojo: `run_with` for `js job get` against a stand-in job
# service on loopback.
#
# The stand-in is komira's `HttpServer` with `ConnectService` over TLS and ALPN
# `h2` on 127.0.0.1 port 0, with the throwaway certificates of komira's
# http_core (staged by `test_data`); `run_with` runs on another thread with the
# real services, `--server https://localhost:<port>`, a token file of mode 0600
# in the scratch directory and the fixture root as `--ca-cert`. A handler sees
# the path and the message bytes only, so the token the client sends is not
# asserted here.
#
# Cases: the answer printed as the Rust text rendering, the same answer with
# `--json`, and a NOT_FOUND answer that is a refusal with exit 3.
# =============================================================================

from std.memory import Pointer
from std.pathlib import Path
from std.testing import assert_equal, assert_true

from atomic_alias import AtomicI64
from connect import ConnectService, format_connect_error
from fork_join import ForkJoinBody, fork_join
from grpc import GRPC_STATUS_NOT_FOUND
from http_core.tls import TlsConfig, tls_init
from http_server.routing import Router
from http_server.server import HttpServer, HttpServerConfig
from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from proto_codec import decode_proto, encode_proto
from runtime_paths import test_tmpdir

from js_proto.job import Job, JobState
from js_proto.service import GetJobRequest, GetJobResponse

from js_cli import MemoryOutput, SystemServices, run_with

comptime _LEAF_CERT = "src/http_core/tests/fixtures/tls/leaf_cert.pem"
comptime _LEAF_KEY = "src/http_core/tests/fixtures/tls/leaf_key.pem"
comptime _ROOT_CA = "src/http_core/tests/fixtures/tls/root_ca.pem"
comptime _SERVE_POLL_TIMEOUT_US: Int32 = 5_000
# A bound on the steps of the server's loop, so a client that never finishes
# fails the test instead of hanging it.
comptime _SERVE_STEPS: Int = 24_000
comptime _SERVICE = "/jobscheduler.v1.JobService/"


def _get_job(codec_id: UInt8, req_body: List[UInt8]) raises -> List[UInt8]:
    """Answers the job the request names: running, or the NOT_FOUND status for
    `j-none`."""
    var request = decode_proto[GetJobRequest](req_body.copy())
    if request.job_id == "j-none":
        raise Error(format_connect_error(GRPC_STATUS_NOT_FOUND, String("no job j-none")))
    var job = decode_proto[Job](List[UInt8]())
    job.id = request.job_id.copy()
    job.state = JobState(JobState.JOB_STATE_RUNNING)
    return encode_proto(GetJobResponse(Optional[Job](job^)))


def _service() -> ConnectService:
    var service = ConnectService(String("jobscheduler.v1.JobService"))
    service.register_method(String(_SERVICE) + "GetJob", _get_job)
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


def _token_file() raises -> String:
    """A token file of mode 0600 in the scratch directory."""
    var dir = test_tmpdir() + "/js_cli_standin"
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/token"
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(String("job-token-0123456789\n").as_bytes())
    fchmod(file.raw(), 0o600)
    file.close()
    return path^


struct _Ran(Movable):
    var status: Int
    var out: String
    var err: String

    def __init__(out self, status: Int, var out_: String, var err: String):
        self.status = status
        self.out = out_^
        self.err = err^


struct _Leg(_ClientLeg):
    """One `js job get` run with `extra` flags after the connection's."""

    var port: UInt16
    var token_file: String
    var job: String
    var json: Bool
    var ran: Optional[_Ran]

    def __init__(out self, port: UInt16, var token_file: String, var job: String, json: Bool):
        self.port = port
        self.token_file = token_file^
        self.job = job^
        self.json = json
        self.ran = None

    def run(mut self) raises:
        var args = List[String]()
        args.append("job")
        args.append("get")
        if self.json:
            args.append("--json")
        args.append("--job-id")
        args.append(self.job.copy())
        args.append("--server")
        args.append("https://localhost:" + String(Int(self.port)))
        args.append("--token-file")
        args.append(self.token_file.copy())
        args.append("--ca-cert")
        args.append(String(_ROOT_CA))
        var services = SystemServices()
        var stdout = MemoryOutput()
        var stderr = MemoryOutput()
        var status = run_with(args, stdout.copy(), stderr.copy(), services)
        self.ran = _Ran(status, stdout.text(), stderr.text())


def _go(job: String, json: Bool) raises -> _Ran:
    var server = _server()
    var port = server.local_port()
    var loop = _ServeLoop(server^)
    var leg = _Leg(port, _token_file(), job.copy(), json)
    _serve_while(loop, leg)
    return leg.ran.take()


def test_job_get_prints_the_job_a_stand_in_server_answers() raises:
    """`js job get` against the stand-in prints exactly the text rendering of
    the GetJobResponse it answers and exits 0; with `--json` the same answer
    is one line of proto3 JSON; nothing is on stderr."""
    var text = _go("j-7", False)
    assert_equal(text.status, 0)
    assert_equal(text.out, "job.id: j-7\njob.state: running\n")
    assert_equal(text.err, "")
    var json = _go("j-7", True)
    assert_equal(json.status, 0)
    assert_equal(json.out, '{"job":{"id":"j-7","state":"JOB_STATE_RUNNING"}}\n')
    assert_equal(json.err, "")


def test_a_job_the_stand_in_does_not_know_is_a_refusal_with_exit_3() raises:
    """A NOT_FOUND answer is `js: refused: <the server's text>`, exit 3, with
    nothing on stdout; as JSON the line is an object."""
    var text = _go("j-none", False)
    assert_equal(text.status, 3)
    assert_equal(text.out, "")
    assert_equal(text.err, "js: refused: no job j-none\n")
    var json = _go("j-none", True)
    assert_equal(json.status, 3)
    assert_equal(json.err, '{"error":"refused","message":"refused: no job j-none"}\n')


def main() raises:
    tls_init()
    test_job_get_prints_the_job_a_stand_in_server_answers()
    test_a_job_the_stand_in_does_not_know_is_a_refusal_with_exit_3()
    print("test_job_get_standin: PASS")
