# =============================================================================
# oauth.mojo: the Tailscale OAuth client: an id and a secret, read from a file
# that only its owner can use, the posture of every secret file of the service.
#
# The port of `oauth.rs` of `crates/js-lease-server/src/network`. The refusal of
# a file holds nothing the file says: komira's TOML error is used for its line
# only, never for its message, which can quote the value the parser stopped at.
# A value of the wrong kind, or a member that is missing, is reported at the
# first line that starts with the member's name, or line 1 (komira's TOML
# values carry no position).
# =============================================================================

from js_config.secret import HostFiles, SecretFiles, is_utf8
from js_elastic import Secret
from js_types import debug_quoted
from oauth import client_secret_form
from secret_store import SecretValue
from toml import TomlValue, parse_toml

from .error import NetworkError

# The most bytes an OAuth client file may hold; it is two short lines.
comptime OAUTH_FILE_LIMIT: Int = 4096

comptime _ID: StaticString = "client_id"
comptime _SECRET: StaticString = "client_secret"


def _refuse(path: String, why: String) -> NetworkError:
    """The refusal of the file at `path` for `why`."""
    return NetworkError.client_file(String(path, ": ", why))


def _line_of(text: String, key: String) -> Int:
    """The number of the first line of `text` that starts with `key`, or 1."""
    var lines = text.split("\n")
    for i in range(len(lines)):
        if String(lines[i]).startswith(key):
            return i + 1
    return 1


def _invalid(path: String, line: Int) -> NetworkError:
    return _refuse(path, String("is not a valid client file (line ", line, ")"))


struct OAuthClient(Movable, Writable):
    """An OAuth client of a tailnet. It is held so that its secret cannot be
    printed: the text form shows the id and `***`."""

    var _id: String
    var _secret: Secret

    def __init__(out self, var id: String, var secret: Secret):
        """A client of `id` and `secret`."""
        self._id = id^
        self._secret = secret^

    @staticmethod
    def from_file[F: SecretFiles](files: F, path: String) raises NetworkError -> OAuthClient:
        """Reads the client from the TOML file at `path` (`client_id` and
        `client_secret`) through `files`. The file must be one `files` reads as
        private (a regular file owned by the user running the service, mode
        0600 or 0400) of at most `OAUTH_FILE_LIMIT` bytes. Raises
        `NetworkError.client_file` saying which rule the file broke; the
        message holds nothing the file says."""
        var bytes = List[UInt8]()
        try:
            bytes = files.read_private(path)
        except e:
            raise NetworkError.client_file(e.reason.copy())
        if len(bytes) > OAUTH_FILE_LIMIT:
            raise _refuse(path, "is longer than the limit")
        if not is_utf8(bytes):
            raise _refuse(path, "is not UTF-8 text")
        var text = String(unsafe_from_utf8=Span(bytes))
        var id = String()
        var secret = String()
        var table: TomlValue
        var bad = String()
        try:
            table = parse_toml(Span(bytes))
        except e:
            raise _invalid(path, e.line)
        try:
            for key in table.keys():
                if key != _ID and key != _SECRET and bad.byte_length() == 0:
                    bad = key.copy()
        except _:
            raise _invalid(path, 1)
        if bad.byte_length() != 0:
            raise _invalid(path, _line_of(text, bad))
        try:
            id = table.get(String(_ID)).as_string()
        except _:
            raise _invalid(path, _line_of(text, String(_ID)))
        try:
            secret = table.get(String(_SECRET)).as_string()
        except _:
            raise _invalid(path, _line_of(text, String(_SECRET)))
        if id.byte_length() == 0 or secret.byte_length() == 0:
            raise _refuse(path, "client_id and client_secret must not be empty")
        return OAuthClient(id^, Secret(secret^))

    @staticmethod
    def from_host_file(path: String) raises NetworkError -> OAuthClient:
        """Reads the client from the file at `path` of this host."""
        return Self.from_file(HostFiles(), path)

    def id_text(self) -> String:
        """The client's id."""
        return self._id.copy()

    def grant_body(self) raises NetworkError -> Secret:
        """The `application/x-www-form-urlencoded` body of the
        client-credentials grant, as a secret. Raises
        `NetworkError.misconfigured` for a client secret that is too long to
        hold."""
        try:
            var value = SecretValue.from_string(self._secret.expose())
            return Secret(client_secret_form(value, client_id=self._id, scope=String()))
        except:
            raise NetworkError.misconfigured(String("the OAuth client secret is too long"))

    def write_to(self, mut writer: Some[Writer]):
        """Writes the id and `***`."""
        writer.write("OAuthClient { id: ", debug_quoted(self._id), ", secret: ", self._secret, " }")
