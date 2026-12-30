# =============================================================================
# oauth.mojo: the Tailscale OAuth client, an id and a secret, read from a file
# that only its owner can use, the posture of every secret file of the service.
#
# The port of crates/js-lease-server/src/network/oauth.rs. What differs from
# the Rust crate: the file's TOML is read with komira's `toml` into a table
# whose two keys are looked for by hand (an unknown key, a missing key and a
# value that is not a string refuse the file as Rust's `deny_unknown_fields`
# does); komira's parser gives a place for a syntax error only, so the line of
# a refused key is the first line that starts with that key and `=`, and the
# first line when there is none.
# =============================================================================

from js_config.secret import HostFiles, is_utf8
from js_elastic import Secret
from js_types import debug_quoted
from toml import TomlKind, TomlValue, parse_toml

from .mode import NetworkError

comptime OAUTH_FILE_LIMIT: Int = 4096
"""The most bytes an OAuth client file may hold; it is two short lines."""

comptime _ID_KEY = "client_id"
comptime _SECRET_KEY = "client_secret"


struct OAuthClient(Movable, Writable):
    """An OAuth client of a tailnet. It is held so that its secret cannot be
    printed: its text form shows the id and `***`."""

    var id: String
    """The client's id."""
    var secret: Secret
    """The client's secret."""

    def __init__(out self, id: String, var secret: Secret):
        """A client of `id` and `secret`."""
        self.id = id.copy()
        self.secret = secret^

    @staticmethod
    def from_file(path: String) raises NetworkError -> Self:
        """Reads the client from the TOML file at `path` (`client_id` and
        `client_secret`). The file must be a regular file owned by the user
        running the service, mode 0600 or 0400, of at most `OAUTH_FILE_LIMIT`
        bytes.

        Raises `NetworkError.ClientFile` saying which rule the file broke. The
        words hold nothing the file says."""
        var bytes = List[UInt8]()
        try:
            bytes = HostFiles().read_private(path)
        except e:
            raise NetworkError.ClientFile(e.reason)
        if len(bytes) > OAUTH_FILE_LIMIT:
            raise _refuse(path, "is longer than the limit")
        if not is_utf8(bytes):
            raise _refuse(path, "is not UTF-8 text")
        var text = String(from_utf8_lossy=Span(bytes))
        var doc = TomlValue(TomlKind.TABLE)
        var keys = List[String]()
        try:
            doc = parse_toml(text.as_bytes())
            keys = doc.keys()
        except e:
            raise _invalid(path, max(e.line, 1))
        for ref key in keys:
            if key != _ID_KEY and key != _SECRET_KEY:
                raise _invalid(path, _line_of(text, key))
        var id = _field(doc, _ID_KEY, text, path)
        var secret = _field(doc, _SECRET_KEY, text, path)
        if id.byte_length() == 0 or secret.byte_length() == 0:
            raise _refuse(path, "client_id and client_secret must not be empty")
        return Self(id, Secret(secret^))

    def grant_body(self) -> Secret:
        """The `application/x-www-form-urlencoded` body of the client-credentials
        grant."""
        return Secret(
            "grant_type=client_credentials&client_id="
            + form_encode(self.id)
            + "&client_secret="
            + form_encode(self.secret.expose())
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the id and `***`."""
        writer.write("OAuthClient { id: ", debug_quoted(self.id), ", secret: ", self.secret, " }")


def _refuse(path: String, why: String) -> NetworkError:
    """A `ClientFile` error that names `path` and `why`."""
    return NetworkError.ClientFile(path + ": " + why)


def _invalid(path: String, line: Int) -> NetworkError:
    """The refusal of a file that is not a client, which names the line of the
    fault and nothing the file says: a parser's own words, or a type error,
    can quote the value it stopped at, and the value may be the secret."""
    return _refuse(path, "is not a valid client file (line " + String(line) + ")")


def _field(doc: TomlValue, key: String, text: String, path: String) raises NetworkError -> String:
    """The string `key` holds in `doc`; refused when it is missing (the first
    line is named) or is not a string (the line of the key is named)."""
    if not doc.has(key):
        raise _invalid(path, 1)
    try:
        return doc.get(key).as_string()
    except _:
        raise _invalid(path, _line_of(text, key))


def _skip_blanks(bytes: Span[UInt8, _], start: Int) -> Int:
    """The index of the first byte at or after `start` that is not a space or
    a tab."""
    var i = start
    while i < len(bytes) and (bytes[i] == UInt8(ord(" ")) or bytes[i] == UInt8(ord("\t"))):
        i += 1
    return i


def _line_of(text: String, key: String) -> Int:
    """The 1-based number of the first line of `text` that starts with `key`
    and then `=` (blanks allowed between); 1 when there is none, as for a key
    written in quotes."""
    var lines = text.split("\n")
    var width = key.byte_length()
    for n in range(len(lines)):
        var line = String(lines[n])
        var bytes = line.as_bytes()
        var at = _skip_blanks(bytes, 0)
        if at + width > len(bytes) or String(line[byte = at : at + width]) != key:
            continue
        var after = _skip_blanks(bytes, at + width)
        if after < len(bytes) and bytes[after] == UInt8(ord("=")):
            return n + 1
    return 1


def form_encode(text: String) -> String:
    """`text` percent-encoded for a form: the unreserved characters (letters,
    digits, `-`, `.`, `_`, `~`) stay, every other byte is `%XX`."""
    var out = List[UInt8]()
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = bytes[i]
        var plain = (
            (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
            or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
            or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
            or b == UInt8(ord("-"))
            or b == UInt8(ord("."))
            or b == UInt8(ord("_"))
            or b == UInt8(ord("~"))
        )
        if plain:
            out.append(b)
        else:
            out.append(UInt8(ord("%")))
            out.append(_hex_digit(b >> 4))
            out.append(_hex_digit(b & 0xF))
    return String(from_utf8_lossy=Span(out))


def _hex_digit(n: UInt8) -> UInt8:
    """The uppercase hex digit of `n` (0 to 15)."""
    if n < 10:
        return UInt8(ord("0")) + n
    return UInt8(ord("A")) + n - 10
