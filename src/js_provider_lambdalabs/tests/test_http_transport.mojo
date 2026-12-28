# =============================================================================
# test_http_transport.mojo: failures below HTTP: nobody answering, an answer
# cut short or too big, and a proxy setting that is never read.
#
# The port of crates/js-provider-lambdalabs/tests/http/transport.rs (the four
# tests) and of proxy.rs. The Rust test of a server that never answers races a
# 300 ms limit against a thread that gives up after twenty seconds; here the
# call is bound by the same limit and the test asserts that it fails and
# that the client carries the limit (`limit_ms`), never how long the failure
# took. The proxy test runs in this process: the proxy variables name a
# closed port, and the read of a server that is up must still succeed, which
# it could not through that proxy.
# =============================================================================

from std.os import getenv, setenv, unsetenv
from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_provider_lambdalabs import ApiError, ApiKey, Asked, Call, CannedServer, HttpApi, Reply

comptime _LIST = "GET /api/v1/instances"
comptime _TYPES = "GET /api/v1/instance-types"
comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"


def _key(name: String) raises -> ApiKey:
    var dir = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/key"
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(String("k\n").as_bytes())
    fchmod(file.raw(), 0o600)
    file.close()
    return ApiKey.from_file(path)


def _connect(server: CannedServer, name: String, limit_ms: Int) raises -> HttpApi:
    return HttpApi.connect(server.url("http"), _key(name), Optional[String](), limit_ms)


def _err(var asked: Asked) raises -> ApiError:
    if not asked.error:
        raise Error("the call succeeded")
    return asked.error.take()


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def test_a_server_that_hangs_up_is_a_transport_failure() raises:
    """A connection closed with no reply is a transport failure whose text is
    cut to 200 characters."""
    var server = CannedServer.plain()
    server.on(_LIST, Reply.close())
    var err = _err(server.ask(_connect(server, "ht_hangup", 10000), Call.ListInstances))
    assert_equal(err.kind, ApiError.TRANSPORT)
    assert_true(err.text.byte_length() <= 200, err.text)
    assert_true(String(err).startswith("cannot talk to the API: "), String(err))


def test_a_server_that_never_answers_fails_at_the_limit() raises:
    """A server that holds the connection and says nothing fails the call as a
    transport failure, twice over: a failed list is an error, never an empty
    list; the limit of the call is the one the client was built with."""
    var server = CannedServer.plain()
    server.on(_LIST, Reply.hang())
    var api = _connect(server, "ht_hang", 300)
    assert_equal(api.limit_ms(), 300)
    var first = server.ask(api, Call.ListInstances)
    assert_true(Bool(first.error))
    assert_equal(first.error.value().kind, ApiError.TRANSPORT)
    assert_equal(len(first.instances), 0)
    var second = server.ask(api, Call.ListInstances)
    assert_true(Bool(second.error))


def test_an_answer_over_the_size_limit_is_a_transport_failure() raises:
    """An answer of more than 8 MiB is a transport failure even when what is
    in front is valid JSON, which a client that read it all would take for an
    empty list."""
    var server = CannedServer.plain()
    var body = String('{"data": []}') + _rep(" ", 8 * 1024 * 1024)
    server.on(_LIST, Reply.json(200, body))
    var err = _err(server.ask(_connect(server, "ht_big", 30000), Call.ListInstances))
    assert_equal(err.kind, ApiError.TRANSPORT)


def test_an_answer_cut_short_is_a_transport_failure() raises:
    """An answer that says 500 bytes and ends after a few is a transport
    failure."""
    var server = CannedServer.plain()
    var head = String(
        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 500\r\nconnection: close\r\n\r\n{\"data\": ["
    )
    var bytes = List[UInt8]()
    bytes.extend(Span(head.as_bytes()))
    server.on(_LIST, Reply.raw(bytes^))
    var err = _err(server.ask(_connect(server, "ht_cut", 30000), Call.ListInstances))
    assert_equal(err.kind, ApiError.TRANSPORT)


def _restore_env(names: List[String], before: List[String], unset: String):
    """Puts each variable back as it was, or removes it if it was not set."""
    for i in range(len(names)):
        if before[i] == unset:
            _ = unsetenv(names[i])
        else:
            _ = setenv(names[i], before[i], True)


def _ask_through_proxy_env(mut target: CannedServer, names: List[String], proxy: String) raises -> Asked:
    """Sets every proxy variable to `proxy` and reads the instance types."""
    for name in names:
        _ = setenv(name, proxy, True)
    with open(_DIR + "instance_types.json", "r") as f:
        target.on(_TYPES, Reply.json(200, f.read()))
    return target.ask(_connect(target, "ht_proxy", 30000), Call.InstanceTypes)


def test_the_agent_reads_no_proxy_setting() raises:
    """With every proxy variable naming a port nothing listens on, a read of a
    server that is up reaches it and the answer is read: the client never goes
    through a proxy, and the package reads no environment variable."""
    var target = CannedServer.plain()
    var dead = CannedServer.plain()
    var proxy = "http://127.0.0.1:" + String(Int(dead.port()))
    _ = dead^
    var names: List[String] = ["HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"]
    var unset = "\x00unset"
    var before = List[String]()
    for name in names:
        before.append(getenv(name, unset))
    var asked: Asked
    try:
        asked = _ask_through_proxy_env(target, names, proxy)
    except e:
        _restore_env(names, before, unset)
        raise e^
    _restore_env(names, before, unset)
    assert_false(Bool(asked.error))
    assert_equal(len(asked.offers), 4)
    assert_equal(len(target.seen()), 1)


def main() raises:
    test_a_server_that_hangs_up_is_a_transport_failure()
    test_a_server_that_never_answers_fails_at_the_limit()
    test_an_answer_over_the_size_limit_is_a_transport_failure()
    test_an_answer_cut_short_is_a_transport_failure()
    test_the_agent_reads_no_proxy_setting()
    print("test_http_transport: PASS")
