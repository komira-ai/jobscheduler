# =============================================================================
# test_net.mojo: the download client: redirects, error statuses, the size limit
# and plain http.
#
# Ports crates/js-mdm/tests/net.rs:
# downloads_follow_redirects_and_refuse_errors_big_bodies_and_plain_http.
# The Rust test serves six requests from a thread on a loopback port. Here no
# socket and no thread are used: `get_with` is the body of `Net.get` over any
# komira `Connector`, and each test arms komira's `ScriptedConnector` with one
# scripted stream per request, in the order the requests are made, with the
# bytes the Rust server writes (`/ok`: 200 `hello`; `/redirect`: 302 to `/ok`;
# `/missing`: 404 `nope`; `/big`: 200 with 1000 `x`). The real TLS and TCP path
# is komira's own and is exercised by the program itself, not here.
#
# Tests with no Rust counterpart: the redirect limit (ten followed, the eleventh
# refused), an absolute `Location`, a 3xx without `Location`, a 500, `resolve_url`
# and `Net(True)` refusing a plain-http URL before it dials.
# =============================================================================

from std.testing import assert_equal, assert_true

from http_core.transport.scripted import ScriptedConnector, ScriptedStream

from js_mdm import Net, get_with, resolve_url
from js_mdm.fixtures import assert_bytes, bytes_of

comptime BASE = "http://127.0.0.1"


def _answer(head: String, extra: String, body: String) -> List[UInt8]:
    """What a server writes: a status line, the headers in `extra` (each ending
    in CRLF), a length, `Connection: close` and the body."""
    return bytes_of(
        "HTTP/1.1 "
        + head
        + "\r\n"
        + extra
        + "Content-Length: "
        + String(body.byte_length())
        + "\r\nConnection: close\r\n\r\n"
        + body
    )


def _ok() -> List[UInt8]:
    return _answer("200 OK", "", "hello")


def _redirect(location: String) -> List[UInt8]:
    return _answer("302 Found", "Location: " + location + "\r\n", "")


def _armed(streams: List[List[UInt8]]) -> ScriptedConnector:
    """A connector that serves `streams`, one per connection, in order."""
    var connector = ScriptedConnector()
    for i in range(len(streams)):
        # `arm` replaces the armed stream; `arm_next` queues one for each later dial.
        if i == 0:
            connector.arm(ScriptedStream.from_read_script(streams[i].copy()))
        else:
            connector.arm_next(ScriptedStream.from_read_script(streams[i].copy()))
    return connector^


def _one(stream: List[UInt8]) -> List[List[UInt8]]:
    var out = List[List[UInt8]]()
    out.append(stream.copy())
    return out^


def _why(var connector: ScriptedConnector, url: String, limit: Int, https_only: Bool) -> String:
    """The reason `get_with` fails; empty when it does not."""
    try:
        _ = get_with(connector^, url, limit, https_only)
    except e:
        return String(e)
    return String("")


def test_a_200_answer_is_the_body() raises:
    var got = get_with(_armed(_one(_ok())), BASE + "/ok", 100, False)
    assert_bytes(got, bytes_of("hello"), "/ok")


def test_a_redirect_with_a_path_is_followed() raises:
    """`/redirect` answers 302 with `Location: /ok`, a path with no host, and the
    second request's body is the result."""
    var streams = List[List[UInt8]]()
    streams.append(_redirect("/ok"))
    streams.append(_ok())
    var got = get_with(_armed(streams), BASE + "/redirect", 100, False)
    assert_bytes(got, bytes_of("hello"), "/redirect")


def test_an_error_status_is_an_error_not_a_body() raises:
    """A 404 is `answered 404`, a 500 is `answered 500`: the body is never
    returned as the download."""
    var missing = _answer("404 Not Found", "", "nope")
    assert_equal(_why(_armed(_one(missing)), BASE + "/missing", 100, False), "answered 404")
    var broken = _answer("500 Internal Server Error", "", "oops")
    assert_equal(_why(_armed(_one(broken)), BASE + "/broken", 100, False), "answered 500")


def test_a_body_above_the_limit_is_an_error() raises:
    """A 1000 byte body fails at a limit of 10 and is read at a limit of 2000."""
    var big = _answer("200 OK", "", String("x") * 1000)
    assert_true(_why(_armed(_one(big)), BASE + "/big", 10, False).byte_length() > 0, "limit 10")
    var got = get_with(_armed(_one(big)), BASE + "/big", 2000, False)
    assert_equal(len(got), 1000)


def test_plain_http_is_refused_before_a_connection_when_https_only() raises:
    """With `https_only` an `http://` URL is refused before any connection: the
    connector holds no stream, so a dial would fail with another reason."""
    assert_equal(
        _why(ScriptedConnector(), BASE + "/ok", 100, True),
        "http://127.0.0.1/ok: not https",
    )
    var strict = Net(True)
    var refused = False
    try:
        _ = strict.get(BASE + "/ok", 100)
    except e:
        refused = True
        assert_equal(String(e), "http://127.0.0.1/ok: not https")
    assert_true(refused, "Net(True) dialled a plain-http URL")


def test_an_absolute_location_is_followed() raises:
    var streams = List[List[UInt8]]()
    streams.append(_redirect("http://127.0.0.1/ok"))
    streams.append(_ok())
    var got = get_with(_armed(streams), BASE + "/redirect", 100, False)
    assert_bytes(got, bytes_of("hello"), "an absolute Location")


def test_ten_redirects_are_followed_and_the_eleventh_is_refused() raises:
    """At most ten redirects are followed, as ureq's default: a chain of ten and
    then the answer is read, a chain of eleven is `too many redirects`."""
    var ten = List[List[UInt8]]()
    for _ in range(10):
        ten.append(_redirect("/next"))
    ten.append(_ok())
    var got = get_with(_armed(ten), BASE + "/start", 100, False)
    assert_bytes(got, bytes_of("hello"), "ten redirects")

    var eleven = List[List[UInt8]]()
    for _ in range(11):
        eleven.append(_redirect("/next"))
    eleven.append(_ok())
    assert_equal(_why(_armed(eleven), BASE + "/start", 100, False), "too many redirects")


def test_a_redirect_without_a_location_is_an_error() raises:
    var no_location = _answer("302 Found", "", "")
    var why = _why(_armed(_one(no_location)), BASE + "/start", 100, False)
    assert_true("Location" in why, why)


def test_a_location_is_resolved_against_the_url_it_answered() raises:
    """An absolute URL stays; `/path` replaces the path; a relative path
    replaces the last segment; a base with no path takes `/`."""
    assert_equal(resolve_url("http://h:1/a/b", "/c"), "http://h:1/c")
    assert_equal(resolve_url("http://h:1/a/b", "c"), "http://h:1/a/c")
    assert_equal(resolve_url("http://h:1/a/b?q=1", "https://other/z"), "https://other/z")
    assert_equal(resolve_url("http://h:1", "x"), "http://h:1/x")
    assert_equal(resolve_url("https://h/a/b?q=1", "/c?d=2"), "https://h/c?d=2")


def main() raises:
    test_a_200_answer_is_the_body()
    test_a_redirect_with_a_path_is_followed()
    test_an_error_status_is_an_error_not_a_body()
    test_a_body_above_the_limit_is_an_error()
    test_plain_http_is_refused_before_a_connection_when_https_only()
    test_an_absolute_location_is_followed()
    test_ten_redirects_are_followed_and_the_eleventh_is_refused()
    test_a_redirect_without_a_location_is_an_error()
    test_a_location_is_resolved_against_the_url_it_answered()
