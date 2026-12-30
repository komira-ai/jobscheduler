# =============================================================================
# test_oauth.mojo: the OAuth client file: read from a path the configuration
# names under the posture of every secret file of the service (a regular
# file, owner-only, owned by the user running it), and never quoted back in an
# error.
#
# The port of crates/js-lease-server/tests/network/oauth_file.rs (the five
# tests) and of the two inline tests of src/network/oauth.rs. The posture of
# the file is read from real files in the run's scratch directory
# (`OAuthClient.from_host_file`); what the file holds is read through files
# held in memory (`OAuthClient.from_file[F: SecretFiles](files, path)`). A
# value of the wrong kind, or a member that is missing, is reported at the
# first line that starts with the member's name, or line 1.
# =============================================================================

from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from libc.process_calls import geteuid
from runtime_paths import test_tmpdir
from std.testing import assert_equal, assert_true

from js_config.refusal import BadValue
from js_config.secret import SecretFiles, untrusted_reason
from js_elastic import Secret

from js_network import OAUTH_FILE_LIMIT, NetworkError, OAuthClient

comptime CLIENT_SECRET = "cs-0123456789abcdef-secret"
comptime ABSENT = "No such file or directory (os error 2)"


struct MemoryFiles(SecretFiles, Copyable, Movable):
    """Files held in memory: a path and the bytes it holds."""

    var paths: List[String]
    var contents: List[List[UInt8]]

    def __init__(out self):
        self.paths = List[String]()
        self.contents = List[List[UInt8]]()

    def add(mut self, path: String, var bytes: List[UInt8]):
        self.paths.append(path.copy())
        self.contents.append(bytes^)

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return self.contents[i].copy()
        raise BadValue(path + ": " + String(ABSENT))

    def read_plain(self, path: String) raises BadValue -> String:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return String(unsafe_from_utf8=Span(self.contents[i]))
        raise BadValue(String(ABSENT))


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _text(id: String, secret: String) -> String:
    return 'client_id = "' + id + '"\nclient_secret = "' + secret + '"\n'


def _dir(name: String) raises -> String:
    var path = test_tmpdir() + "/" + name
    _ = mkdirat(at_cwd(), path, 0o700)
    return path^


def _write(dir: String, name: String, text: String, mode: Int) raises -> String:
    """A file `name` in `dir` holding `text`, with exactly `mode`."""
    var path = dir + "/" + name
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(text.as_bytes())
    fchmod(file.raw(), mode)
    file.close()
    return path^


def _file_refusal(path: String) raises -> NetworkError:
    """The error `from_host_file` gives for `path`."""
    var refused = Optional[NetworkError]()
    try:
        _ = OAuthClient.from_host_file(path)
    except e:
        refused = e^
    if not refused:
        raise Error(path + " was accepted")
    return refused.take()


def _memory_refusal(files: MemoryFiles, path: String) raises -> NetworkError:
    """The error `from_file` gives for `path` of `files`."""
    var refused = Optional[NetworkError]()
    try:
        _ = OAuthClient.from_file(files, path)
    except e:
        refused = e^
    if not refused:
        raise Error(path + " was accepted")
    return refused.take()


def _held(bytes: List[UInt8]) -> MemoryFiles:
    var files = MemoryFiles()
    files.add("/c/client", bytes.copy())
    return files^


def test_an_owner_only_file_is_read() raises:
    """A 0600 file and a 0400 file with both fields are read, and the client
    prints its id and `***`, never the secret."""
    var dir = _dir("oauth_ok")
    var text = _text("cid-7", CLIENT_SECRET)
    var modes: List[Int] = [0o600, 0o400]
    var names: List[String] = ["client-600", "client-400"]
    for i in range(len(modes)):
        var path = _write(dir, names[i], text, modes[i])
        var client = OAuthClient.from_host_file(path)
        assert_equal(client.id_text(), "cid-7")
        assert_equal(String(client), 'OAuthClient { id: "cid-7", secret: *** }')


def test_a_file_others_can_use_is_refused() raises:
    """A file others can read or write, a file with no owner write and read
    mix, a missing file and a directory are refused as a client file fault;
    the message names the path and holds nothing the file says."""
    var dir = _dir("oauth_mode")
    var text = _text("cid", CLIENT_SECRET)
    var modes: List[Int] = [0o644, 0o640, 0o604, 0o660, 0o700]
    var uid = UInt32(Int(geteuid()))
    for mode in modes:
        var path = _write(dir, "client-" + String(mode), text, mode)
        var err = _file_refusal(path)
        assert_equal(err.kind, NetworkError.CLIENT_FILE, String(mode))
        assert_equal(err.text, untrusted_reason(path, UInt32(mode), uid))
        assert_true(err.text.find(CLIENT_SECRET) < 0, err.text)
    var missing = dir + "/absent"
    var gone = _file_refusal(missing)
    assert_equal(gone.kind, NetworkError.CLIENT_FILE)
    assert_equal(gone.text, missing + ": " + String(ABSENT))
    var on_dir = _file_refusal(dir)
    assert_equal(on_dir.kind, NetworkError.CLIENT_FILE)
    assert_true(on_dir.text.find("regular file") >= 0, on_dir.text)


def test_a_memory_file_that_is_missing_is_a_client_file_fault() raises:
    """The reason a `SecretFiles` gives for a path it cannot read is the whole
    text of the error, as a client file fault."""
    var err = _memory_refusal(MemoryFiles(), "/c/none")
    assert_equal(err.kind, NetworkError.CLIENT_FILE)
    assert_equal(err.text, "/c/none: " + String(ABSENT))
    assert_equal(String(err), "network: oauth client file: /c/none: " + String(ABSENT))


def _padded(total: Int) -> String:
    """A client file of exactly `total` bytes: both members, then a comment."""
    var out = _text("cid", CLIENT_SECRET) + "# "
    while out.byte_length() < total:
        out += "x"
    return out^


def test_the_file_may_hold_at_most_the_limit() raises:
    """The size limit holds to the byte: a file of exactly the limit is read
    and one byte more is refused."""
    assert_equal(OAUTH_FILE_LIMIT, 4096)
    var at = MemoryFiles()
    at.add("/c/at", _bytes(_padded(OAUTH_FILE_LIMIT)))
    assert_equal(OAuthClient.from_file(at, "/c/at").id_text(), "cid")
    var over = MemoryFiles()
    over.add("/c/over", _bytes(_padded(OAUTH_FILE_LIMIT + 1)))
    var err = _memory_refusal(over, "/c/over")
    assert_equal(err.kind, NetworkError.CLIENT_FILE)
    assert_equal(err.text, "/c/over: is longer than the limit")


def test_content_that_is_not_a_client_is_refused_without_quoting_it() raises:
    """Invalid UTF-8, TOML that does not parse (with the secret on the failing
    line), an unknown member, a missing member and an empty id or secret are
    refused; no message holds the secret or what the file says."""
    var names: List[String] = ["utf8", "syntax", "unknown", "missing", "empty-id", "empty-secret"]
    var contents = List[List[UInt8]]()
    var bad_utf8 = List[UInt8]()
    bad_utf8.append(UInt8(0xFF))
    bad_utf8.append(UInt8(0xFE))
    contents.append(bad_utf8^)
    contents.append(_bytes('client_id = "cid"\nclient_secret = ' + CLIENT_SECRET + "\n"))
    contents.append(_bytes(_text("c", CLIENT_SECRET) + "extra = 1\n"))
    contents.append(_bytes('client_secret = "' + CLIENT_SECRET + '"\n'))
    contents.append(_bytes(_text("", CLIENT_SECRET)))
    contents.append(_bytes('client_id = "cid"\nclient_secret = ""\n'))
    var invalid = ": is not a valid client file"
    var expected: List[String] = [
        ": is not UTF-8 text",
        invalid + " (line 2)",
        "",
        "",
        ": client_id and client_secret must not be empty",
        ": client_id and client_secret must not be empty",
    ]
    for i in range(len(names)):
        var path = "/c/" + names[i]
        var files = MemoryFiles()
        files.add(path, contents[i].copy())
        var err = _memory_refusal(files, path)
        assert_equal(err.kind, NetworkError.CLIENT_FILE, names[i])
        if expected[i] != "":
            assert_equal(err.text, path + expected[i], names[i])
        else:
            assert_true(err.text.startswith(path + invalid + " (line "), names[i] + ": " + err.text)
        assert_true(err.text.find(CLIENT_SECRET) < 0, names[i] + ": " + err.text)
        assert_true(String(err).find(CLIENT_SECRET) < 0, names[i])


def test_a_secret_of_the_wrong_type_is_not_quoted_back() raises:
    """A client secret that is a number (which a parser's own message would
    quote) is refused with a message and a text form that hold no part of the
    digits, and the line of the fault is named; so is an id of the wrong
    type."""
    var digits = "918273645"
    var files = _held(_bytes('client_id = "cid"\nclient_secret = ' + digits + "\n"))
    var err = _memory_refusal(files, "/c/client")
    var parts: List[String] = [digits, "9182", "73645"]
    for part in parts:
        assert_true(err.text.find(part) < 0, err.text)
        assert_true(String(err).find(part) < 0, String(err))
    assert_equal(err.text, "/c/client: is not a valid client file (line 2)")
    var typed_id = _held(_bytes('client_id = 5\nclient_secret = "s"\n'))
    assert_equal(
        _memory_refusal(typed_id, "/c/client").text,
        "/c/client: is not a valid client file (line 1)",
    )


def test_a_form_value_is_percent_encoded() raises:
    """The grant body keeps unreserved characters and encodes every other byte,
    so a secret with `&`, `=`, `+`, a space or a multi-byte character cannot
    add a field or be misread."""
    var base = "grant_type=client_credentials&client_id=id-1&client_secret="
    var secrets: List[String] = ["aZ09-._~", "a&b=c+d e", "é", ""]
    var forms: List[String] = ["aZ09-._~", "a%26b%3Dc%2Bd%20e", "%C3%A9", ""]
    for i in range(len(secrets)):
        var client = OAuthClient(String("id-1"), Secret(secrets[i].copy()))
        assert_equal(client.grant_body().expose(), base + forms[i])
    var odd_id = OAuthClient(String("a b&c"), Secret(String("s")))
    assert_equal(
        odd_id.grant_body().expose(),
        "grant_type=client_credentials&client_id=a%20b%26c&client_secret=s",
    )


def test_the_grant_body_names_the_client_and_debug_hides_the_secret() raises:
    """The grant body carries the three fields, and the client prints its id
    and `***`."""
    var client = OAuthClient(String("id-1"), Secret(String("sh/ss")))
    assert_equal(
        client.grant_body().expose(),
        "grant_type=client_credentials&client_id=id-1&client_secret=sh%2Fss",
    )
    var shown = String(client)
    assert_equal(shown, 'OAuthClient { id: "id-1", secret: *** }')
    assert_equal(String(client.grant_body()), "***")


def test_a_secret_too_long_to_hold_is_a_misconfiguration() raises:
    """A client secret over the 4096 bytes a secret value holds fails the
    grant body as misconfigured, without quoting the secret."""
    var long = String("")
    for _ in range(OAUTH_FILE_LIMIT + 1):
        long += "x"
    var client = OAuthClient(String("id-1"), Secret(long.copy()))
    var refused = Optional[NetworkError]()
    try:
        _ = client.grant_body()
    except e:
        refused = e^
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, NetworkError.MISCONFIGURED)
    assert_equal(String(refused.value()), "network: the OAuth client secret is too long")


def main() raises:
    test_an_owner_only_file_is_read()
    test_a_file_others_can_use_is_refused()
    test_a_memory_file_that_is_missing_is_a_client_file_fault()
    test_the_file_may_hold_at_most_the_limit()
    test_content_that_is_not_a_client_is_refused_without_quoting_it()
    test_a_secret_of_the_wrong_type_is_not_quoted_back()
    test_a_form_value_is_percent_encoded()
    test_the_grant_body_names_the_client_and_debug_hides_the_secret()
    test_a_secret_too_long_to_hold_is_a_misconfiguration()
    print("test_oauth: PASS")
