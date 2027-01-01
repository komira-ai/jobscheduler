# =============================================================================
# test_http_setup.mojo: building a client: the base URL rules, the CA bundle,
# and what the client prints.
#
# The port of crates/js-provider-lambdalabs/tests/http/setup.rs (the five
# tests) and of the in-file test no_bundle_means_the_bundled_public_roots of
# crates/js-provider-lambdalabs/src/http.rs, whose subject (https with no
# bundle builds, and the bundled roots are the ones trusted) is the case "an
# https base URL needs no bundle". The two constants of `kind` are held here
# too.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_provider_lambdalabs import API_TIMEOUT_SECONDS, ApiKey, DEFAULT_API_URL, HttpApi, SetupError, parse_base

comptime _ROOT_CA = "src/http_core/tests/fixtures/tls/root_ca.pem"


def _dir(name: String) raises -> String:
    var path = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), path, 0o700)
    return path^


def _write(path: String, content: String, mode: Int) raises -> String:
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(content.as_bytes())
    fchmod(file.raw(), mode)
    file.close()
    return path


def _key() raises -> ApiKey:
    return ApiKey.from_file(_write(_dir("hs_key") + "/key", "setup-key-canary\n", 0o600))


def _refusal(url: String, bundle: Optional[String]) raises -> Optional[SetupError]:
    """The refusal of a client for `url`, none when it is built."""
    var key = _key()
    try:
        _ = HttpApi.connect(url, key, bundle, 30000)
    except e:
        return Optional[SetupError](e^)
    return Optional[SetupError]()


def test_the_defaults_are_lambdas_address_and_thirty_seconds() raises:
    """The address a client goes to unless the configuration says another, and
    the limit of one call."""
    assert_equal(DEFAULT_API_URL, "https://cloud.lambdalabs.com")
    assert_equal(API_TIMEOUT_SECONDS, 30)


def test_plain_http_is_accepted_for_loopback_addresses_only() raises:
    """Plain http to 127.x.x.x and ::1, with and without a port or a trailing
    slash, is accepted; any other address, a name, and 0.0.0.0 are refused as
    not loopback, quoting the authority."""
    var ok: List[String] = [
        "http://127.0.0.1:8080",
        "http://127.0.0.1:8080/",
        "http://127.5.5.5:1",
        "http://[::1]:8080",
        "http://127.0.0.1",
    ]
    for url in ok:
        assert_false(Bool(_refusal(url, Optional[String]())), url)
    var refused: List[String] = [
        "http://192.0.2.10:80",
        "http://203.0.113.5",
        "http://localhost:8080",
        "http://example.test:80",
        "http://0.0.0.0:80",
    ]
    var authorities: List[String] = [
        "192.0.2.10:80",
        "203.0.113.5",
        "localhost:8080",
        "example.test:80",
        "0.0.0.0:80",
    ]
    for i in range(len(refused)):
        var err = _refusal(refused[i], Optional[String]())
        assert_true(Bool(err), refused[i])
        assert_equal(err.value().kind, SetupError.PLAIN_HTTP_NOT_LOOPBACK, refused[i])
        assert_equal(
            String(err.value()),
            "plain http is accepted for a loopback address only, not " + authorities[i],
        )


def test_a_base_url_is_scheme_and_host_and_nothing_more() raises:
    """A text with no scheme, another scheme, no host, a path, a query, a
    fragment, a user, an `@`, a space, a line break or a backslash is refused
    as a base URL."""
    var bad: List[String] = [
        "",
        "127.0.0.1:8080",
        "ftp://127.0.0.1",
        "http://",
        "https://",
        "http://127.0.0.1:80/api",
        "http://127.0.0.1:80?x=1",
        "http://127.0.0.1:80#frag",
        "http://user@127.0.0.1:80",
        "http://127.0.0.1:1@203.0.113.9",
        "http://127.0.0.1 :80",
        "http://127.0.0.1\n:80",
        "http://127.0.0.1\\@x",
        "https://example.test/api/v1",
    ]
    for url in bad:
        var err = _refusal(url, Optional[String]())
        assert_true(Bool(err), url)
        assert_equal(err.value().kind, SetupError.BASE_URL, url)
        assert_equal(
            String(err.value()),
            "the base URL must be scheme://host[:port] with no path, user, query or fragment",
        )


def test_parse_base_gives_the_scheme_and_the_base_without_a_trailing_slash() raises:
    """The base is `scheme://authority`, the slash after it dropped, and the
    scheme says whether the client speaks TLS."""
    var plain = parse_base("http://127.0.0.1:8080/")
    assert_false(plain.https)
    assert_equal(plain.base, "http://127.0.0.1:8080")
    var secure = parse_base("https://example.test")
    assert_true(secure.https)
    assert_equal(secure.base, "https://example.test")


def test_an_https_base_url_needs_no_bundle_and_a_bundle_must_hold_a_certificate() raises:
    """With no bundle the bundled public roots are trusted, so the client
    builds; a bundle that is missing, or holds no certificate, is refused
    naming the file; one that holds a certificate builds."""
    assert_false(Bool(_refusal("https://example.test", Optional[String]())))
    var dir = _dir("hs_bundles")
    var missing = dir + "/absent.pem"
    var empty = _write(dir + "/empty.pem", "nothing here\n", 0o644)
    var refused: List[String] = [missing, empty]
    for path in refused:
        var err = _refusal("https://example.test", Optional[String](path))
        assert_true(Bool(err), path)
        assert_equal(err.value().kind, SetupError.CA_BUNDLE, path)
        assert_equal(err.value().path, path)
        assert_true(String(err.value()).startswith(path + ": "), String(err.value()))
    assert_true(String(_refusal("https://example.test", Optional[String](empty)).value()).endswith("no certificate found"))
    assert_false(Bool(_refusal("https://example.test", Optional[String](String(_ROOT_CA)))))


def test_a_bundle_is_ignored_for_plain_http() raises:
    """A bundle that is not there is never read for plain http."""
    var missing = _dir("hs_ignored") + "/absent.pem"
    assert_false(Bool(_refusal("http://127.0.0.1:1", Optional[String](missing))))


def test_the_client_prints_its_address_and_never_the_key() raises:
    """A client prints its base address, the trailing slash dropped, and holds
    nothing of the key in the text."""
    var api = HttpApi.connect("http://127.0.0.1:8080/", _key(), Optional[String](), 30000)
    var shown = String(api)
    assert_true(shown.find("http://127.0.0.1:8080").or_else(-1) >= 0, shown)
    assert_true(shown.find("canary").or_else(-1) < 0 and shown.find("Bearer").or_else(-1) < 0, shown)
    assert_equal(api.base(), "http://127.0.0.1:8080")


def test_the_client_keeps_the_limit_it_was_given() raises:
    """The limit of one call, in milliseconds, is the one the client was built
    with."""
    var api = HttpApi.connect("http://127.0.0.1:8080", _key(), Optional[String](), 300)
    assert_equal(api.limit_ms(), 300)


def test_setup_errors_compare_by_kind_and_fields() raises:
    """Two setup errors are equal when their kind and fields are."""
    var base = _refusal("http://127.0.0.1/api", Optional[String]()).value().copy()
    assert_true(base == _refusal("", Optional[String]()).value())
    var plain = _refusal("http://203.0.113.5", Optional[String]()).value().copy()
    assert_true(plain != base)
    assert_true(plain != _refusal("http://203.0.113.6", Optional[String]()).value())
    var missing = _dir("hs_compare") + "/absent.pem"
    var a = _refusal("https://example.test", Optional[String](missing)).value().copy()
    assert_true(a == _refusal("https://example.test", Optional[String](missing)).value())
    assert_true(a != base)


def main() raises:
    test_the_defaults_are_lambdas_address_and_thirty_seconds()
    test_plain_http_is_accepted_for_loopback_addresses_only()
    test_a_base_url_is_scheme_and_host_and_nothing_more()
    test_parse_base_gives_the_scheme_and_the_base_without_a_trailing_slash()
    test_an_https_base_url_needs_no_bundle_and_a_bundle_must_hold_a_certificate()
    test_a_bundle_is_ignored_for_plain_http()
    test_the_client_prints_its_address_and_never_the_key()
    test_the_client_keeps_the_limit_it_was_given()
    test_setup_errors_compare_by_kind_and_fields()
    print("test_http_setup: PASS")
