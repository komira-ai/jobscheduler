# =============================================================================
# test_agent_wire.mojo: a host and the built program over the wire, on the
# program's TLS agent listener (`--tls-cert`, `--tls-key`,
# `--agent-client-ca`), as the Rust server's tests drive it
# (crates/js-lease-server/tests/server/agents_support.rs, jobs_support.rs,
# auth.rs).
#
# The host is a plain HTTPS client presenting a certificate of the test host
# CA (`js_server.testing.HostCa`), which the program admits by its
# `--agent-client-ca`; the program serves komira's `localhost` certificate.
# With a certificate, the job port is TLS too (as in the Rust server): its
# line says `tls=true`, the start says gRPC is not served there (HTTP/1.1
# only, unlike Rust), and the job is submitted to the gateway over
# `https://127.0.0.1:<port>`, trusting the root that signed the certificate.
# The program's `--metrics-listen` is on a loopback port: a scrape after the
# placement reads the job tables and the registry's hosts through the job
# side's metrics routes (`JobMetricsRoutes`).
# =============================================================================

from std.testing import assert_equal, assert_true

from http_core.codec.types import HttpMethod

from js_server_wire.agent import Certs, HostSession, hello_json, starts
from js_server_wire.calls import AgentCaller, gateway
from js_server_wire.running import LINE_POLLS, Running, port_of, value_after
from js_server_wire.setup import PROGRAM, files, job_args, joined, scratch, staged, tls_args

comptime _JOB = '{"spec":{"jobId":"wire-job","image":"team/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","command":"run","needs":{"cpuMillis":"1500","memoryBytes":"1073741824"},"wallLimitSeconds":"600"}}'
comptime _RELOADED = "tls reloaded: the renewed certificate is served from the next handshake"


comptime _NO_GRPC = "WARN the job port over TLS serves the gateway (HTTP/1.1) only: gRPC is served on a job port without TLS"
"""What the program says at the start about its job port over TLS."""

struct _Started(Movable):
    var running: Running
    var agent_port: UInt16
    var job_port: UInt16
    var metrics_port: UInt16
    var certs: Certs

    def __init__(
        out self, var running: Running, agent_port: UInt16, job_port: UInt16, metrics_port: UInt16, var certs: Certs
    ):
        self.running = running^
        self.agent_port = agent_port
        self.job_port = job_port
        self.metrics_port = metrics_port
        self.certs = certs^


def _start(name: String) raises -> _Started:
    """The program with the job service on and its agent listener on TLS,
    admitting the hosts of a new test CA, and its metrics on a loopback port."""
    var dir = scratch(name)
    files(dir)
    var certs = Certs(dir)
    var args = joined(job_args(dir, "1h"), tls_args(dir, certs.ca()))
    args.append(String("--metrics-listen"))
    args.append(String("127.0.0.1:0"))
    var running = Running.start(staged(String(PROGRAM)), args)
    var listening = running.stdout_line("listening on ")
    var agent_port = port_of(String(listening[byte = "listening on ".byte_length() :]))
    var said = running.stderr_line("listening for the job service")
    assert_equal(value_after(said, "tls="), "true", said)
    var warned = running.stderr_line("the job port over TLS serves")
    assert_true(_NO_GRPC in warned, warned)
    var job_port = port_of(value_after(said, "addr="))
    var metrics = running.stderr_line("serving the metrics addr=")
    var metrics_port = port_of(value_after(metrics, "addr="))
    return _Started(running^, agent_port, job_port, metrics_port, certs^)


def _failed(mut started: _Started, e: Error) -> Error:
    """`e` with everything the program wrote, once it is stopped."""
    started.running.terminate()
    try:
        _ = started.running.wait()
    except:
        pass
    return Error(String(e) + "\n--- stdout:\n" + started.running.stdout + "\n--- stderr:\n" + started.running.stderr)


def _stop(mut started: _Started) raises:
    started.running.terminate()
    var exit = started.running.wait()
    assert_equal(Int(exit.exit_code), 0, started.running.stderr)


def test_a_host_is_welcomed_heard_and_given_the_job_placed_on_it() raises:
    """`farm-1`, by its certificate, says hello (200, a session) and beats
    (200, no start); a job submitted through the gateway on the TLS job port
    is then placed on it by the program's pass, and a heartbeat's reply
    carries the job's start. A scrape then reads the job tables and the
    host: no job queued, and `farm-1` booked with the job's CPU and memory."""
    var started = _start("agent_wire_job")
    try:
        _placed(started)
    except e:
        raise _failed(started, e)


def _placed(mut started: _Started) raises:
    """The checks of `test_a_host_is_welcomed_heard_and_given_the_job_placed_on_it` on the started program."""
    var host = AgentCaller(started.agent_port, started.certs.of("farm_1"))
    var welcomed = host.post("/v1/agent/hello", hello_json("farm-1"))
    assert_equal(welcomed.status, 200, welcomed.body)
    var session = HostSession.of("farm-1", welcomed.body)
    var first = host.post("/v1/agent/heartbeat", session.beat())
    assert_equal(first.status, 200, first.body)
    assert_equal(len(starts(first.body)), 0, first.body)
    var jobs = AgentCaller.job_port(started.job_port)
    var submitted = jobs.send(HttpMethod.post(), "/v1/jobs", String(_JOB), True)
    assert_true(submitted.status == 200 or submitted.status == 201, submitted.body)
    var given = List[String]()
    for _ in range(LINE_POLLS):
        var beat = host.post("/v1/agent/heartbeat", session.beat())
        assert_equal(beat.status, 200, beat.body)
        given = starts(beat.body)
        if len(given) > 0:
            break
    assert_equal(len(given), 1, "a heartbeat's reply carries the job's start")
    assert_equal(given[0], "wire-job")
    # The metrics listener is plain HTTP; the scrape ignores the bearer.
    var scraped = gateway(started.metrics_port, HttpMethod.get(), String("/metrics"), String())
    assert_equal(scraped.status, 200, scraped.body)
    for line in [
        'js_jobs{state="queued"} 0\n',
        'js_host_cpu_booked_millicores{host="farm-1"} 1500\n',
        'js_host_memory_booked_bytes{host="farm-1"} 1073741824\n',
    ]:
        assert_true(String(line) in scraped.body, String(line) + " in the scrape:\n" + scraped.body)
    _stop(started)


def test_a_host_without_a_certificate_or_with_anothers_is_refused() raises:
    """No certificate: 401 `host-certificate-required`. `farm-2`'s
    certificate saying hello as `farm-1`: 403 `certificate-host-mismatch`.
    A certificate of the wrong shape, though it chains to the CA, gets no
    answer."""
    var started = _start("agent_wire_refused")
    try:
        _refused(started)
    except e:
        raise _failed(started, e)


def _refused(mut started: _Started) raises:
    """The checks of `test_a_host_without_a_certificate_or_with_anothers_is_refused` on the started program."""
    var bare = AgentCaller(started.agent_port, None)
    var none = bare.post("/v1/agent/hello", hello_json("farm-1"))
    assert_equal(none.status, 401)
    assert_equal(none.body, '{"error":"host-certificate-required"}')
    var other = AgentCaller(started.agent_port, started.certs.of("farm_2"))
    var mismatch = other.post("/v1/agent/hello", hello_json("farm-1"))
    assert_equal(mismatch.status, 403)
    assert_equal(mismatch.body, '{"error":"certificate-host-mismatch"}')
    for shape in ["authority", "server_too", "no_usage", "two_names", "no_name", "bad_id"]:
        var answered = True
        try:
            var wrong = AgentCaller(started.agent_port, started.certs.of(String(shape)))
            _ = wrong.post("/v1/agent/hello", hello_json("farm-1"))
        except:
            answered = False
        assert_true(not answered, String(shape))
    _stop(started)


def test_sighup_serves_the_certificate_read_again() raises:
    """SIGHUP to a program on TLS: it reads its certificate and key again and
    says so in the Rust server's words; a host is still welcomed after it."""
    var started = _start("agent_wire_reload")
    try:
        _reloaded(started)
    except e:
        raise _failed(started, e)


def _reloaded(mut started: _Started) raises:
    """The checks of `test_sighup_serves_the_certificate_read_again` on the started program."""
    started.running.hang_up()
    var said = started.running.stderr_line("tls reload")
    assert_true(_RELOADED in said, said)
    var host = AgentCaller(started.agent_port, started.certs.of("farm_1"))
    var welcomed = host.post("/v1/agent/hello", hello_json("farm-1"))
    assert_equal(welcomed.status, 200, welcomed.body)
    _stop(started)


def main() raises:
    test_a_host_is_welcomed_heard_and_given_the_job_placed_on_it()
    test_a_host_without_a_certificate_or_with_anothers_is_refused()
    test_sighup_serves_the_certificate_read_again()
    print("test_agent_wire: PASS")
