# =============================================================================
# test_connect.mojo: `JobClient.connect` checks its flags first, in order,
# and dials nothing.
#
# The port of the flag cases of crates/js-client/tests/js_client/jobs.rs: the
# server URL, then the token file, then (for `https://`) the `--ca-cert`; a
# plain-http server off the loopback; a token file others can read; the
# `--ca-cert` file that is missing or holds no certificate or a certificate
# that does not parse; and that `http://` never opens `--ca-cert`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from libc.process_calls import geteuid
from runtime_paths import test_tmpdir

from js_client import JobClient, JobError, REQUEST_LIMIT_SECONDS


def _write(name: String, content: String, mode: Int) raises -> String:
    """A file `name` in this test's scratch directory, holding `content`, with
    exactly `mode`."""
    var dir = test_tmpdir() + "/connect"
    _ = mkdirat(at_cwd(), dir, 0o700)
    var path = dir + "/" + name
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(content.as_bytes())
    fchmod(file.raw(), mode)
    file.close()
    return path^


def _refused(
    server: String, token_file: String, ca_cert: Optional[String]
) raises -> String:
    """The message `connect` refuses with, `accepted` when it does not."""
    try:
        var client = JobClient.connect(server, token_file, ca_cert, 20)
        _ = client^
    except e:
        assert_equal(e.kind, JobError.FLAG)
        return e.flag + ": " + e.text
    return String("accepted")


def test_the_request_limit_is_thirty_seconds() raises:
    """The limit `js` gives every call is the Rust client's."""
    assert_equal(REQUEST_LIMIT_SECONDS, 30)


def test_an_http_server_off_the_loopback_is_refused_before_anything_else() raises:
    """A plain-http server off the loopback is refused, and the server is
    checked before the token file: a missing token file does not show."""
    assert_equal(
        _refused("http://example.com", "/nonexistent/token", Optional[String]()),
        '--server: "http://example.com" is plain http to a host off the loopback: a bearer'
        " token never crosses a network in clear, use https://",
    )


def test_a_token_file_others_can_read_is_refused() raises:
    """A token file of mode 0644 is refused by name, with the whole text."""
    var path = _write("wide", "job-token-0123456789\n", 0o644)
    assert_equal(
        _refused("http://localhost:7070", path, Optional[String]()),
        "--token-file: "
        + path
        + " must be a regular file owned by you and readable only by you (mode 0600 or 0400),"
        " not mode 0644 owned by uid "
        + String(Int(geteuid())),
    )


def test_a_missing_token_file_is_refused_before_the_ca_cert() raises:
    """The token file is checked before the `--ca-cert`: both are missing and
    the token file is named."""
    var missing = test_tmpdir() + "/connect/none"
    assert_equal(
        _refused("https://jobs.example", missing, Optional[String](test_tmpdir() + "/connect/none.pem")),
        "--token-file: " + missing + " cannot be read: No such file or directory (os error 2)",
    )


def test_a_ca_cert_that_is_missing_or_holds_no_certificate_is_refused() raises:
    """A `--ca-cert` file that is missing is refused by name; one with no
    certificate says so; one whose certificate does not parse is refused by
    name too."""
    var token = _write("token", "job-token-0123456789\n", 0o600)
    var gone = test_tmpdir() + "/connect/missing.pem"
    var said = _refused("https://jobs.example", token, Optional[String](gone))
    assert_true(said.startswith("--ca-cert: " + gone + ": "), said)
    var junk = _write("junk.pem", "not a certificate\n", 0o600)
    assert_equal(
        _refused("https://jobs.example", token, Optional[String](junk)),
        "--ca-cert: " + junk + ": no certificate found",
    )
    var broken = _write(
        "broken.pem",
        "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n",
        0o600,
    )
    var parse = _refused("https://jobs.example", token, Optional[String](broken))
    assert_true(parse.startswith("--ca-cert: " + broken + ": "), parse)


def test_a_plain_http_server_never_opens_the_ca_cert() raises:
    """With `http://` the `--ca-cert` is ignored, not even opened: a path that
    does not exist is accepted, and nothing is dialled."""
    var token = _write("token_http", "job-token-0123456789\n", 0o400)
    var client = JobClient.connect(
        "http://localhost:7070", token, Optional[String](test_tmpdir() + "/connect/none.pem"), 20
    )
    assert_equal(client.base(), "http://localhost:7070")


def test_an_https_server_with_the_bundled_roots_is_accepted() raises:
    """With no `--ca-cert` an `https://` server is trusted by komira's bundled
    public roots, and nothing is dialled."""
    var token = _write("token_https", "job-token-0123456789\n", 0o600)
    var client = JobClient.connect("https://jobs.example:8443", token, Optional[String](), 20)
    assert_equal(client.base(), "https://jobs.example:8443")


def main() raises:
    test_the_request_limit_is_thirty_seconds()
    test_an_http_server_off_the_loopback_is_refused_before_anything_else()
    test_a_token_file_others_can_read_is_refused()
    test_a_missing_token_file_is_refused_before_the_ca_cert()
    test_a_ca_cert_that_is_missing_or_holds_no_certificate_is_refused()
    test_a_plain_http_server_never_opens_the_ca_cert()
    test_an_https_server_with_the_bundled_roots_is_accepted()
    print("test_connect: PASS")
