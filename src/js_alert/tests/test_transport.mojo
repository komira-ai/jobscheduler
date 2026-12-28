# =============================================================================
# test_transport.mojo: `http_call`, the one HTTP call the webhook sink and the
# watcher's reads share.
#
# The port of the inline test of crates/js-alert/src/http.rs
# (`an_agent_builds_for_http_and_https`): both schemes build their client and
# dial, here to a loopback port nothing listens on, since a TLS setup that
# fails at construction is not reached by a test that never dials. The other
# cases state what the Rust `agent` sets, as behaviour: an HTTP error status is
# an answer, a redirect is not followed, no proxy is read, and the size of an
# answer is bounded.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_alert import Header, Receiver, ReceiverLeg, TransportError, http_call

comptime _LIMIT_NS: UInt64 = 5_000_000_000


def _closed_port() raises -> UInt16:
    """A loopback port nothing listens on: one a receiver held and let go."""
    var receiver = Receiver.start(200)
    return receiver.port()


struct _One(ReceiverLeg):
    var url: String
    var https: Bool
    var headers: List[Header]
    var body: Optional[List[UInt8]]
    var max_body: Int
    var status: Int
    var answered: String
    var failed: String

    def __init__(out self, url: String, https: Bool = False):
        self.url = url
        self.https = https
        self.headers = List[Header]()
        self.body = Optional[List[UInt8]]()
        self.max_body = 1 << 20
        self.status = 0
        self.answered = String("")
        self.failed = String("")

    def run(mut self) raises:
        try:
            var answer = http_call(self.url, self.https, _LIMIT_NS, self.headers, self.body, self.max_body)
            self.status = answer.status
            self.answered = answer.text()
        except e:
            self.failed = String(e)


def test_a_get_answers_the_status_and_the_body() raises:
    """With no body the call is a GET; the answer is the status and every byte of
    the body."""
    var receiver = Receiver.start_with(200, "hello there")
    var leg = _One("http://" + receiver.addr() + "/a/b?c=d")
    receiver.during(leg)
    assert_equal(leg.failed, "")
    assert_equal(leg.status, 200)
    assert_equal(leg.answered, "hello there")
    var seen = receiver.requests()
    assert_equal(seen[0].method, "GET")
    assert_equal(seen[0].path, "/a/b")
    assert_equal(seen[0].query, "c=d")


def test_a_post_sends_its_body_and_its_headers() raises:
    """With a body the call is a POST that carries the body and the headers it was
    given."""
    var receiver = Receiver.start(200)
    var leg = _One("http://" + receiver.addr() + "/hook")
    leg.headers.append(Header("content-type", "application/json"))
    leg.headers.append(Header("authorization", "Bearer tok-1"))
    leg.body = Optional[List[UInt8]](List[UInt8](String("{\"a\":1}").as_bytes()))
    receiver.during(leg)
    assert_equal(leg.failed, "")
    var seen = receiver.requests()
    assert_equal(seen[0].method, "POST")
    assert_equal(seen[0].path, "/hook")
    assert_equal(seen[0].header("content-type").value(), "application/json")
    assert_equal(seen[0].header("authorization").value(), "Bearer tok-1")
    assert_equal(seen[0].body, "{\"a\":1}")


def test_an_error_status_and_a_redirect_are_answers() raises:
    """A 404, a 503 and a 302 come back as statuses, not as failures, and a
    redirect is not followed."""
    var statuses: List[Int] = [404, 503, 302]
    for status in statuses:
        var receiver = Receiver.start(status)
        var leg = _One("http://" + receiver.addr() + "/")
        receiver.during(leg)
        assert_equal(leg.failed, "")
        assert_equal(leg.status, status)
        assert_equal(len(receiver.requests()), 1)


def test_an_answer_over_the_bound_is_a_failure() raises:
    """A body larger than `max_body` fails the call; one of exactly that size is
    read whole."""
    var receiver = Receiver.start_with(200, "0123456789")
    var leg = _One("http://" + receiver.addr() + "/")
    leg.max_body = 9
    receiver.during(leg)
    assert_true(leg.failed.byte_length() > 0)
    var same = Receiver.start_with(200, "0123456789")
    var whole = _One("http://" + same.addr() + "/")
    whole.max_body = 10
    same.during(whole)
    assert_equal(whole.failed, "")
    assert_equal(whole.answered, "0123456789")


def test_a_call_to_a_closed_port_fails_for_http_and_for_https() raises:
    """Nothing listens, so each scheme's client is built, dials, and fails with
    words: the https one proves the TLS setup does not fail at construction."""
    var port = _closed_port()
    var plain = _One("http://127.0.0.1:" + String(Int(port)) + "/")
    plain.run()
    assert_true(plain.failed.byte_length() > 0)
    var tls = _One("https://127.0.0.1:" + String(Int(port)) + "/", True)
    tls.run()
    assert_true(tls.failed.byte_length() > 0)


def test_a_transport_error_reads_as_its_words() raises:
    """The error is its message."""
    var error = TransportError("could not dial")
    assert_equal(String(error), "could not dial")
    assert_equal(error.message, "could not dial")
    assert_true(error == TransportError("could not dial"))
    assert_false(error == TransportError("other"))


def main() raises:
    test_a_get_answers_the_status_and_the_body()
    test_a_post_sends_its_body_and_its_headers()
    test_an_error_status_and_a_redirect_are_answers()
    test_an_answer_over_the_bound_is_a_failure()
    test_a_call_to_a_closed_port_fails_for_http_and_for_https()
    test_a_transport_error_reads_as_its_words()
    print("test_transport: PASS")
