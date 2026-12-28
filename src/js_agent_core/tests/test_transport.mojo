# The transport, ported from the tests of crates/js-agent/src/transport.rs and login.rs: it is
# built only for an `https://` server, refuses a `--ca-cert`, `--host-cert` or `--host-key` it
# cannot use by naming that flag, presents the host's certificate to a stand-in server on loopback,
# reads a `Retry-After` in milliseconds and a body that is not JSON as none, says a server it cannot
# reach is out of reach, and never prints a body.
#
# Catches: a host certificate sent over plain http (the identity would ride in the clear), a
# missing file blamed on the wrong flag, a request made without the client certificate, a
# `Retry-After` read as milliseconds, a body that is not JSON taken for an answer, and an answer
# whose text leaks what the server sent.

from std.testing import assert_equal, assert_false, assert_true

from js_client import JobError

from js_agent_core.standin import CA_CERT, HOST_CERT, HOST_KEY, Canned, StandIn
from js_agent_core.transport import Answer, HttpTransport, body_of


def _flag_of(server: String, cert: String, key: String, ca: Optional[String]) -> String:
    try:
        _ = HttpTransport.connect(server, cert, key, ca)
    except e:
        return e.flag.copy()
    return String("none")


def test_only_an_https_server_is_accepted() raises:
    assert_equal(_flag_of("http://localhost:1", String(HOST_CERT), String(HOST_KEY), String(CA_CERT)), "--server")
    assert_equal(_flag_of("not a url", String(HOST_CERT), String(HOST_KEY), String(CA_CERT)), "--server")
    try:
        _ = HttpTransport.connect("http://localhost:1", String(HOST_CERT), String(HOST_KEY), String(CA_CERT))
    except e:
        assert_equal(e.text, "the host identity is a client certificate, presented only over https://")


def test_each_file_it_cannot_use_names_its_flag() raises:
    var server = String("https://localhost:1")
    assert_equal(_flag_of(server, String(HOST_CERT), String(HOST_KEY), String("missing-ca.pem")), "--ca-cert")
    assert_equal(_flag_of(server, String("missing-cert.pem"), String(HOST_KEY), String(CA_CERT)), "--host-cert")
    assert_equal(_flag_of(server, String(HOST_CERT), String("missing-key.pem"), String(CA_CERT)), "--host-key")
    assert_equal(_flag_of(server, String(HOST_CERT), String(HOST_KEY), String(CA_CERT)), "none")
    assert_equal(_flag_of(server, String(HOST_CERT), String(HOST_KEY), None), "none", "the bundled roots serve")


def test_a_post_presents_the_host_certificate_and_reads_the_answer() raises:
    var answers = List[Canned]()
    answers.append(Canned.waiting(503, "7", '{"error":"overloaded"}'))
    answers.append(Canned(200, String("Content-Type: text/html\r\n"), String("<html>proxy</html>"), False))
    var standin = StandIn.start(answers^)
    var transport = HttpTransport.connect(standin.url(), String(HOST_CERT), String(HOST_KEY), String(CA_CERT))
    var shed = transport.post("/v1/agent/hello", '{"a":1}')
    assert_equal(shed.status, 503)
    assert_equal(shed.retry_after_ms.value(), 7_000, "Retry-After is whole seconds on the wire")
    assert_true(Bool(shed.body))
    var page = transport.post("/v1/agent/heartbeat", "{}")
    assert_equal(page.status, 200)
    assert_false(Bool(page.body), "a body that is not JSON is none")
    assert_false(Bool(page.retry_after_ms))
    var heard = standin.finish()
    assert_equal(len(heard), 2)
    assert_equal(heard[0].path, "/v1/agent/hello")
    assert_equal(heard[0].body, '{"a":1}')
    assert_equal(heard[1].path, "/v1/agent/heartbeat")
    assert_true(len(heard[0].client_leaf) > 0, "the host certificate was presented")
    assert_true(len(heard[1].client_leaf) > 0)


def test_a_server_out_of_reach_is_said_so() raises:
    var standin = StandIn.start(List[Canned]())
    var url = standin.url()
    _ = standin.finish()
    var transport = HttpTransport.connect(url, String(HOST_CERT), String(HOST_KEY), String(CA_CERT))
    var said = String()
    try:
        _ = transport.post("/v1/agent/hello", "{}")
    except e:
        said = String(e)
    assert_true(said.startswith("cannot talk to " + url + ": "), said)


def test_an_answer_never_prints_its_body() raises:
    var bytes = List[UInt8]()
    for b in String('{"secret":"s3cr3t"}').as_bytes():
        bytes.append(b)
    var answer = Answer(200, body_of(bytes), UInt64(2_000))
    assert_equal(String(answer), "Answer { status: 200, body: <redacted>, retry_after_ms: 2000 }")
    assert_equal(String(Answer(404, None, None)), "Answer { status: 404, body: <redacted>, retry_after_ms: none }")
    assert_false(Bool(body_of(List[UInt8]())))


def main() raises:
    test_only_an_https_server_is_accepted()
    test_each_file_it_cannot_use_names_its_flag()
    test_a_post_presents_the_host_certificate_and_reads_the_answer()
    test_a_server_out_of_reach_is_said_so()
    test_an_answer_never_prints_its_body()
    print("test_transport: PASS")
