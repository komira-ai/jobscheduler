# =============================================================================
# test_http.mojo: the one-request transport (`Exchange`): failures below HTTP,
# the limit on an answer, a redirect that is an answer, a proxy setting that is
# never read, what goes on the wire, and the class of a status.
#
# The port of the transport half of crates/js-lease-server/tests/network/
# tailscale_errors.rs (transport_failures_and_the_answer_limit), at the level
# of `Exchange`, and of the proxy test of crates/js-provider-lambdalabs. The
# test of a server that never answers does not read a clock: the call is
# bound by the limit the exchange was built with, and the test asserts that
# it fails and that the exchange carries that limit (`limit_ms`).
#
# `js_network.testing` is the support these tests stand on: `serve(server,
# leg)` runs a leg on a second thread while this thread steps the server;
# `ExchangeLeg(exchange, method, path, bearer, content_type, body)` makes one
# `send` and keeps `status`, `body` and `failure` (the text of the error, or
# none).
# =============================================================================

from std.os import getenv, setenv, unsetenv
from std.testing import assert_equal, assert_false, assert_true

from http_core.codec.types import HttpMethod

from js_network import ANSWER_LIMIT, ApiFailure, Exchange, classify
from js_network.testing import ExchangeLeg, serve
from js_provider_lambdalabs import CannedServer, Reply


def _leg(
    server: CannedServer,
    limit_ms: Int,
    method: HttpMethod,
    path: String,
    bearer: Optional[String] = None,
    content_type: Optional[String] = None,
    body: Optional[String] = None,
) raises -> ExchangeLeg:
    return ExchangeLeg(
        Exchange(False, server.url("http"), limit_ms), method, path, bearer.copy(), content_type.copy(), body.copy()
    )


def _json_padded(len: Int) -> String:
    """A JSON object followed by spaces, `len` bytes in all."""
    var out = String('{"a":1}')
    while out.byte_length() < len:
        out += " "
    return out^


def test_a_closed_port_is_a_transport_failure() raises:
    """A request to a port nothing listens on fails: the exchange raises."""
    var server = CannedServer.plain()
    var url = server.url("http")
    _ = server^
    var exchange = Exchange(False, url, 5000)
    var failed = False
    try:
        _ = exchange.send(HttpMethod.get(), String("/x"), None, None, None)
    except e:
        failed = True
        assert_true(String(e).byte_length() > 0)
    assert_true(failed)


def test_an_answer_cut_short_is_a_transport_failure() raises:
    """An answer that says 50 bytes and ends after one fails the request."""
    var server = CannedServer.plain()
    var head = String("HTTP/1.1 200 OK\r\ncontent-length: 50\r\n\r\n{")
    var bytes = List[UInt8]()
    bytes.extend(Span(head.as_bytes()))
    server.on("GET /x", Reply.raw(bytes^))
    var leg = _leg(server, 30000, HttpMethod.get(), "/x")
    serve(server, leg)
    assert_true(Bool(leg.failure))


def test_an_answer_of_exactly_the_limit_is_read_and_one_byte_more_is_refused() raises:
    """The limit holds to the byte: an answer of exactly `ANSWER_LIMIT` bytes
    is read whole, and one byte more fails the request."""
    assert_equal(ANSWER_LIMIT, 8 * 1024 * 1024)
    var exact = CannedServer.plain()
    exact.on("GET /x", Reply.json(200, _json_padded(ANSWER_LIMIT)))
    var read = _leg(exact, 60000, HttpMethod.get(), "/x")
    serve(exact, read)
    assert_false(Bool(read.failure))
    assert_equal(read.status, 200)
    assert_equal(read.body.byte_length(), ANSWER_LIMIT)

    var over = CannedServer.plain()
    over.on("GET /x", Reply.json(200, _json_padded(ANSWER_LIMIT + 1)))
    var refused = _leg(over, 60000, HttpMethod.get(), "/x")
    serve(over, refused)
    assert_true(Bool(refused.failure))


def test_a_server_that_never_answers_fails_as_a_transport_failure() raises:
    """A server that takes the request and says nothing fails the request at
    the limit the exchange was built with."""
    var server = CannedServer.plain()
    server.on("GET /x", Reply.hang())
    var leg = _leg(server, 300, HttpMethod.get(), "/x")
    assert_equal(leg.exchange.limit_ms(), 300)
    serve(server, leg)
    assert_true(Bool(leg.failure))


def test_a_redirect_is_an_answer_not_followed() raises:
    """A 302 with a location is returned as the answer, is not followed, and
    its class is an unexpected status; the server saw one request."""
    var server = CannedServer.plain()
    server.on("GET /x", Reply.json(302, "").with_header("location", server.url("http") + "/other"))
    server.on("GET /other", Reply.json(200, "{}"))
    var leg = _leg(server, 30000, HttpMethod.get(), "/x")
    serve(server, leg)
    assert_false(Bool(leg.failure))
    assert_equal(leg.status, 302)
    assert_true(classify(leg.status).value() == ApiFailure.unexpected(302))
    assert_equal(len(server.seen()), 1)
    assert_equal(server.seen()[0].target, "/x")


def _restore_env(names: List[String], before: List[String], unset: String):
    """Puts each variable back as it was, or removes it if it was not set."""
    for i in range(len(names)):
        if before[i] == unset:
            _ = unsetenv(names[i])
        else:
            _ = setenv(names[i], before[i], True)


def _through_proxy_env(mut target: CannedServer, names: List[String], proxy: String) raises -> Int:
    """Sets every proxy variable to `proxy`, makes one request, and gives the
    status."""
    for name in names:
        _ = setenv(name, proxy, True)
    target.on("GET /x", Reply.json(200, "{}"))
    var leg = _leg(target, 30000, HttpMethod.get(), "/x")
    serve(target, leg)
    if leg.failure:
        raise Error("the request failed: " + leg.failure.value())
    return leg.status


def test_no_proxy_setting_is_read() raises:
    """With every proxy variable naming a port nothing listens on, a request
    to a server that is up reaches it: the exchange never goes through a
    proxy."""
    var target = CannedServer.plain()
    var dead = CannedServer.plain()
    var proxy = "http://127.0.0.1:" + String(Int(dead.port()))
    _ = dead^
    var names: List[String] = ["HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"]
    var unset = "\x00unset"
    var before = List[String]()
    for name in names:
        before.append(getenv(name, unset))
    var status: Int
    try:
        status = _through_proxy_env(target, names, proxy)
    except e:
        _restore_env(names, before, unset)
        raise e^
    _restore_env(names, before, unset)
    assert_equal(status, 200)
    assert_equal(len(target.seen()), 1)


def test_classify_by_class() raises:
    """A success has no failure; 400 to 499 are rejected, 500 to 599 are
    unavailable, and every other status is unexpected."""
    for status in [200, 201, 204, 299]:
        assert_false(Bool(classify(status)), String(status))
    for status in [400, 401, 404, 499]:
        assert_true(classify(status).value() == ApiFailure.rejected(status), String(status))
    for status in [500, 503, 599]:
        assert_true(classify(status).value() == ApiFailure.unavailable(status), String(status))
    for status in [100, 199, 300, 302, 399, 600]:
        assert_true(classify(status).value() == ApiFailure.unexpected(status), String(status))


def test_methods_and_headers_on_the_wire() raises:
    """A request goes out with its method and path, the headers it was given
    with lower-case names, and its body whole with its length."""
    var server = CannedServer.plain()
    server.on("GET /g", Reply.json(200, "{}"))
    server.on("POST /p", Reply.json(200, "{}"))
    server.on("DELETE /d", Reply.json(204, ""))

    var get = _leg(server, 30000, HttpMethod.get(), "/g", Optional[String]("Bearer tok-1"))
    serve(server, get)
    var post = _leg(
        server,
        30000,
        HttpMethod.post(),
        "/p",
        None,
        Optional[String]("application/x-www-form-urlencoded"),
        Optional[String]("a=b&c=d"),
    )
    serve(server, post)
    var delete = _leg(server, 30000, HttpMethod.delete(), "/d", Optional[String]("Bearer tok-2"))
    serve(server, delete)
    assert_equal(get.status, 200)
    assert_equal(post.status, 200)
    assert_equal(delete.status, 204)

    var seen = server.seen()
    assert_equal(len(seen), 3)
    assert_equal(seen[0].method, "GET")
    assert_equal(seen[0].target, "/g")
    assert_equal(seen[0].header("authorization").value(), "Bearer tok-1")
    assert_equal(seen[1].method, "POST")
    assert_equal(seen[1].target, "/p")
    assert_false(Bool(seen[1].header("authorization")))
    assert_equal(seen[1].header("content-type").value(), "application/x-www-form-urlencoded")
    assert_equal(seen[1].header("content-length").value(), "7")
    assert_equal(seen[1].body_text(), "a=b&c=d")
    assert_equal(seen[2].method, "DELETE")
    assert_equal(seen[2].target, "/d")
    assert_equal(seen[2].header("authorization").value(), "Bearer tok-2")


def test_the_body_of_an_answer_is_read_as_text() raises:
    """The answer's status and body come back as they were sent, an empty body
    as an empty text."""
    var server = CannedServer.plain()
    server.on("GET /full", Reply.json(200, '{"k":"v"}'))
    server.on("GET /empty", Reply.json(204, ""))
    var full = _leg(server, 30000, HttpMethod.get(), "/full")
    serve(server, full)
    assert_equal(full.status, 200)
    assert_equal(full.body, '{"k":"v"}')
    var empty = _leg(server, 30000, HttpMethod.get(), "/empty")
    serve(server, empty)
    assert_equal(empty.status, 204)
    assert_equal(empty.body, "")


def main() raises:
    test_a_closed_port_is_a_transport_failure()
    test_an_answer_cut_short_is_a_transport_failure()
    test_an_answer_of_exactly_the_limit_is_read_and_one_byte_more_is_refused()
    test_a_server_that_never_answers_fails_as_a_transport_failure()
    test_a_redirect_is_an_answer_not_followed()
    test_no_proxy_setting_is_read()
    test_classify_by_class()
    test_methods_and_headers_on_the_wire()
    test_the_body_of_an_answer_is_read_as_text()
    print("test_http: PASS")
