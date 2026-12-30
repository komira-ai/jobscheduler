# =============================================================================
# test_http_tls.mojo: the https path: trust comes from the bundle the caller
# names, and only from it.
#
# The port of crates/js-provider-lambdalabs/tests/http/tls.rs (the four
# tests). The Rust tests make a certificate for each case; here the throwaway
# certificates of komira's `http_core` test fixtures are staged by the BUCK
# file: a leaf for 127.0.0.1 signed by `root_ca.pem`, and a second root,
# `other_ca.pem`, that signed no server of these tests.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_provider_lambdalabs import ApiError, ApiKey, Asked, Call, CannedServer, HttpApi, Reply

comptime _LIST = "GET /api/v1/instances"
comptime _LEAF_CERT = "src/http_core/tests/fixtures/tls/leaf_cert.pem"
comptime _LEAF_KEY = "src/http_core/tests/fixtures/tls/leaf_key.pem"
comptime _ROOT_CA = "src/http_core/tests/fixtures/tls/root_ca.pem"
comptime _OTHER_CA = "src/http_core/tests/fixtures/tls/other_ca.pem"
comptime _DIR: String = "src/js_provider_lambdalabs/tests/fixtures/"
comptime _PATIENT_MS: Int = 30000


def _key(name: String) raises -> ApiKey:
    var dir = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/key"
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(String("tls-key\n").as_bytes())
    fchmod(file.raw(), 0o600)
    file.close()
    return ApiKey.from_file(path)


def _instances_body() raises -> String:
    with open(_DIR + "instances.json", "r") as f:
        return f.read()


def _api(server: CannedServer, name: String, bundle: Optional[String]) raises -> HttpApi:
    return HttpApi.connect(server.url("https"), _key(name), bundle, _PATIENT_MS)


def test_a_server_with_the_trusted_certificate_is_read() raises:
    """A server whose certificate the named bundle vouches for is read, and
    the key goes to it as a bearer token."""
    var server = CannedServer.tls(String(_LEAF_CERT), String(_LEAF_KEY))
    server.on(_LIST, Reply.json(200, _instances_body()))
    var api = _api(server, "tls_ok", Optional[String](String(_ROOT_CA)))
    var asked = server.ask(api, Call.ListInstances)
    assert_false(Bool(asked.error))
    assert_equal(len(asked.instances), 7)
    assert_equal(server.seen()[0].header("authorization").value(), "Bearer tls-key")


def test_a_server_with_another_certificate_is_refused_before_the_key_is_sent() raises:
    """A server whose certificate the named bundle does not vouch for is a
    transport failure and sees no request."""
    var server = CannedServer.tls(String(_LEAF_CERT), String(_LEAF_KEY))
    server.on(_LIST, Reply.json(200, _instances_body()))
    var api = _api(server, "tls_wrong", Optional[String](String(_OTHER_CA)))
    var asked = server.ask(api, Call.ListInstances)
    assert_true(Bool(asked.error))
    assert_equal(asked.error.value().kind, ApiError.TRANSPORT)
    assert_equal(len(server.seen()), 0)


def test_an_https_client_does_not_fall_back_to_plain_http() raises:
    """An https client that finds a plain http server fails as a transport
    failure; the server sees no request, so the key is not sent in the
    clear."""
    var server = CannedServer.plain()
    server.on(_LIST, Reply.json(200, _instances_body()))
    var api = HttpApi.connect(
        server.url("https"), _key("tls_downgrade"), Optional[String](String(_ROOT_CA)), _PATIENT_MS
    )
    var asked = server.ask(api, Call.ListInstances)
    assert_true(Bool(asked.error))
    assert_equal(asked.error.value().kind, ApiError.TRANSPORT)
    assert_equal(len(server.seen()), 0)


def test_with_no_bundle_a_self_signed_server_is_refused_before_the_key_is_sent() raises:
    """The bundled public roots do not hold a test certificate, so a client
    given no bundle refuses this server: the default is a root set, not
    "trust anything"."""
    var server = CannedServer.tls(String(_LEAF_CERT), String(_LEAF_KEY))
    server.on(_LIST, Reply.json(200, _instances_body()))
    var api = _api(server, "tls_no_bundle", Optional[String]())
    var asked = server.ask(api, Call.ListInstances)
    assert_true(Bool(asked.error))
    assert_equal(asked.error.value().kind, ApiError.TRANSPORT)
    assert_equal(len(server.seen()), 0)


def main() raises:
    test_a_server_with_the_trusted_certificate_is_read()
    test_a_server_with_another_certificate_is_refused_before_the_key_is_sent()
    test_an_https_client_does_not_fall_back_to_plain_http()
    test_with_no_bundle_a_self_signed_server_is_refused_before_the_key_is_sent()
    print("test_http_tls: PASS")
