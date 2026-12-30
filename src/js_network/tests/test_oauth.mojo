# =============================================================================
# test_oauth.mojo: the Tailscale OAuth client and the file it is read from
# (js_network.oauth).
#
# The port of the inline tests of crates/js-lease-server/src/network/oauth.rs
# (`a_form_value_is_percent_encoded`,
# `the_grant_body_names_the_client_and_debug_hides_the_secret`) and of
# crates/js-lease-server/tests/network/oauth_file.rs (`an_owner_only_file_is_read`,
# `a_file_others_can_use_is_refused`, `the_file_may_hold_at_most_the_limit`,
# `content_that_is_not_a_client_is_refused_without_quoting_it`,
# `a_secret_of_the_wrong_type_is_not_quoted_back`), case for case. The refusals
# of the file's own mode and owner are the reasons of js_config's private-file
# read, which this package uses as it is; the Rust test of the refusal's text
# checks `contains("readable only by that user")` and the path, as here.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Secret
from js_network import OAUTH_FILE_LIMIT, OAuthClient
from js_network.oauth import form_encode
from js_network._testing import CLIENT_SECRET, Scratch


def _refusal(path: String) raises -> String:
    """The text of the `ClientFile` refusal of the file at `path` (without the
    `network: oauth client file: ` the error prints in front); fails when the
    file is accepted or the refusal is of another kind."""
    try:
        _ = OAuthClient.from_file(path)
    except e:
        assert_true(e.is_client_file(), String(e))
        var text = String(e)
        var prefix = "network: oauth client file: "
        assert_true(text.startswith(prefix), text)
        return String(text[byte = prefix.byte_length() :])
    raise Error("accepted: " + path)


def _good_text() -> String:
    return 'client_id = "cid"\nclient_secret = "' + String(CLIENT_SECRET) + '"\n'


def test_a_form_value_is_percent_encoded() raises:
    """Asserts that a form value keeps unreserved characters and encodes the rest
    by byte, so a secret with `&`, `=`, `+`, a space or a multi-byte character
    cannot add a field or be misread. Catches an encoder that leaves `&` or `+`
    as they are, or encodes a character by code point."""
    assert_equal(form_encode("aZ09-._~"), "aZ09-._~")
    assert_equal(form_encode("a&b=c+d e"), "a%26b%3Dc%2Bd%20e")
    assert_equal(form_encode("é"), "%C3%A9")
    assert_equal(form_encode(""), "")


def test_the_grant_body_names_the_client_and_debug_hides_the_secret() raises:
    """Asserts that the grant body carries the three fields with the secret
    encoded, and that the client prints its id and `***` and never the secret.
    Catches a body with a raw secret and a text form that shows it."""
    var client = OAuthClient("id-1", Secret("sh/ss"))
    assert_equal(
        client.grant_body().expose(),
        "grant_type=client_credentials&client_id=id-1&client_secret=sh%2Fss",
    )
    var shown = String(client)
    assert_true("id-1" in shown, shown)
    assert_true("***" in shown, shown)
    assert_false("sh/ss" in shown, shown)


def test_an_owner_only_file_is_read() raises:
    """Asserts that a 0600 file and a 0400 file with both fields are read, and
    that the client prints its id and `***`. Catches a read that refuses 0400 or
    prints the secret."""
    var scratch = Scratch()
    var modes = List[Int]()
    modes.append(0o600)
    modes.append(0o400)
    for mode in modes:
        var path = scratch.write("client-" + String(mode), 'client_id = "cid-7"\nclient_secret = "' + String(CLIENT_SECRET) + '"\n', mode)
        var client = OAuthClient.from_file(path)
        var shown = String(client)
        assert_true("cid-7" in shown and "***" in shown, shown)
        assert_false(String(CLIENT_SECRET) in shown, shown)
        assert_equal(
            client.grant_body().expose(),
            "grant_type=client_credentials&client_id=cid-7&client_secret=" + String(CLIENT_SECRET),
        )


def test_a_file_others_can_use_is_refused() raises:
    """Asserts that a file others can read or write, and one in a mode that adds
    owner bits beyond 0600, are refused with a message that names the path and
    holds nothing the file says. Catches a read that trusts a group-readable
    file or quotes the content."""
    var scratch = Scratch()
    var modes = List[Int]()
    modes.append(0o644)
    modes.append(0o640)
    modes.append(0o604)
    modes.append(0o660)
    modes.append(0o700)
    for mode in modes:
        var path = scratch.write("client-" + String(mode), _good_text(), mode)
        var why = _refusal(path)
        assert_true("readable only by that user" in why, String(mode) + ": " + why)
        assert_true(path in why, why)
        assert_false(String(CLIENT_SECRET) in why, why)


def test_a_missing_file_and_a_directory_are_refused() raises:
    """Asserts that a missing file is refused naming it, and that a directory is
    refused as not a regular file. Catches a read that mistakes a directory for
    an empty file."""
    var scratch = Scratch()
    _ = scratch.write("present", "", 0o600)
    assert_true("absent" in _refusal(scratch.dir + "/absent"))
    assert_true("regular file" in _refusal(scratch.dir))


def test_the_file_may_hold_at_most_the_limit() raises:
    """Asserts that the size limit holds to the byte: a file of exactly
    `OAUTH_FILE_LIMIT` bytes is read and one byte more is refused as longer than
    the limit, naming the path. Catches a limit off by one."""
    var scratch = Scratch()
    var base = _good_text() + "# "
    var at = base + String("x") * (OAUTH_FILE_LIMIT - base.byte_length())
    var over = base + String("x") * (OAUTH_FILE_LIMIT + 1 - base.byte_length())
    assert_equal(at.byte_length(), OAUTH_FILE_LIMIT)
    assert_equal(over.byte_length(), OAUTH_FILE_LIMIT + 1)
    var path_at = scratch.write("at", at, 0o600)
    _ = OAuthClient.from_file(path_at)
    var path_over = scratch.write("over", over, 0o600)
    assert_equal(_refusal(path_over), path_over + ": is longer than the limit")


def test_the_limit_is_four_kibibytes() raises:
    """Asserts the limit's value. Catches a limit that grew."""
    assert_equal(OAUTH_FILE_LIMIT, 4096)


def test_content_that_is_not_a_client_is_refused_without_quoting_it() raises:
    """Asserts that content that is not a client is refused without quoting it:
    invalid UTF-8, TOML that does not parse (with the secret on the failing
    line, which the refusal names by number), an unknown field, a missing field,
    and an empty id or secret. Catches a refusal that repeats a line of the
    file."""
    var scratch = Scratch()
    var secret = String(CLIENT_SECRET)

    var bad_utf8 = List[UInt8]()
    bad_utf8.append(0xFF)
    bad_utf8.append(0xFE)
    var path = scratch.write_bytes("utf8", bad_utf8, 0o600)
    assert_equal(_refusal(path), path + ": is not UTF-8 text")

    path = scratch.write("syntax", 'client_id = "cid"\nclient_secret = ' + secret + "\n", 0o600)
    var why = _refusal(path)
    assert_equal(why, path + ": is not a valid client file (line 2)")
    assert_false(secret in why, why)

    path = scratch.write("unknown", 'client_id = "c"\nclient_secret = "' + secret + '"\nextra = 1\n', 0o600)
    why = _refusal(path)
    assert_true("not a valid client file" in why, why)
    assert_false(secret in why, why)

    path = scratch.write("missing", 'client_secret = "' + secret + '"\n', 0o600)
    why = _refusal(path)
    assert_true("not a valid client file" in why, why)
    assert_false(secret in why, why)

    path = scratch.write("empty-id", 'client_id = ""\nclient_secret = "' + secret + '"\n', 0o600)
    why = _refusal(path)
    assert_equal(why, path + ": client_id and client_secret must not be empty")
    assert_false(secret in why, why)

    path = scratch.write("empty-secret", 'client_id = "cid"\nclient_secret = ""\n', 0o600)
    assert_equal(_refusal(path), path + ": client_id and client_secret must not be empty")


def test_a_secret_of_the_wrong_type_is_not_quoted_back() raises:
    """Asserts that a client secret of the wrong type (an unquoted number, which a
    parser's own message would quote) is refused with a message that holds no
    part of the digits, and that the line of the fault is named. Catches a
    refusal built from the parser's message."""
    var scratch = Scratch()
    var digits = "918273645"
    var path = scratch.write("typed", 'client_id = "cid"\nclient_secret = ' + digits + "\n", 0o600)
    var why = _refusal(path)
    var parts = List[String]()
    parts.append(String(digits))
    parts.append("9182")
    parts.append("73645")
    for part in parts:
        assert_false(part in why, why)
    assert_true("(line 2)" in why, why)


def main() raises:
    test_a_form_value_is_percent_encoded()
    test_the_grant_body_names_the_client_and_debug_hides_the_secret()
    test_an_owner_only_file_is_read()
    test_a_file_others_can_use_is_refused()
    test_a_missing_file_and_a_directory_are_refused()
    test_the_file_may_hold_at_most_the_limit()
    test_the_limit_is_four_kibibytes()
    test_content_that_is_not_a_client_is_refused_without_quoting_it()
    test_a_secret_of_the_wrong_type_is_not_quoted_back()
    print("test_oauth: PASS")
