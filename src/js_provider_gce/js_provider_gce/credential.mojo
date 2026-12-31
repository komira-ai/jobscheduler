# =============================================================================
# credential.mojo: where the access token of every call comes from.
#
# The port of `http/credential.rs` of the Rust crate js-provider-gce. The key
# file of a service account, which `GOOGLE_APPLICATION_CREDENTIALS` names, is
# exchanged for an access token with a signed assertion; with no key file the
# metadata server of the machine hands out the token of its service account.
# The variable is the one environment variable this package reads: it is the
# provider-standard credential variable, asked through komira's `EnvSource`
# and for no other name.
#
# A token is kept while it has more than five minutes to live and for at most
# a day, whatever lifetime the answer states; a failed token call is not kept,
# so the next call asks again. No written form, error or log line of this
# module holds a private key, an assertion or an access token.
#
# What differs from the Rust crate: komira's reader checks a key file's
# `universe_domain` (another universe is `CredentialError.Refused`) and
# accepts a token lifetime of up to a year, which the cache then cuts to a
# day.
# =============================================================================

from std.memory import ArcPointer

from async_rt.reactor.reactor import Reactor
from async_rt.runtime.runtime_trait import Runtime
from atomic_alias import AtomicI64
from clock import MonotonicClock as _SystemMonotonic, now_unix_ms
from gcp_core import (
    AccessToken,
    AccessTokenFetcher,
    CachingTokenSource,
    EnvSource,
    FileSource,
    GcpConnectorTransport,
    METADATA_IP,
    METADATA_TOKEN_PATH,
    ProcessEnv,
    ProcessFiles,
    ServiceAccountKey,
    TokenEndpoint,
    TokenHttpRequest,
    TokenHttpResponse,
    jwt_grant_assertion,
    metadata_endpoint,
    metadata_token_request,
    parse_service_account_key,
    parse_token_response,
    service_account_grant_request,
)
from http_client import TlsTrust
from json import JsonValue, parse_json_value
from retry import MonotonicClock

from .error import ApiError
from .transport import Conn, client_config, connector

# The variable that names the service-account key file: the provider-standard
# credential variable.
comptime KEY_FILE_VARIABLE = "GOOGLE_APPLICATION_CREDENTIALS"
# The scopes an assertion asks for: Compute Engine, and the read-only Cloud
# Billing catalog.
comptime _SCOPE_COMPUTE = "https://www.googleapis.com/auth/compute"
comptime _SCOPE_BILLING = "https://www.googleapis.com/auth/cloud-billing.readonly"
# A token is fetched again once it has this long to live or less.
comptime REFRESH_BEFORE_MS: Int64 = 300_000
# The longest a token is kept, whatever lifetime the answer states.
comptime LONGEST_KEPT_MS: Int64 = 86_400_000
# What a failed token call says, so that a caller can tell a timeout from the
# rest. Neither holds anything of the answer.
comptime _TIMED_OUT = "js_provider_gce: the token call timed out"
comptime _NO_TOKEN = "js_provider_gce: no token"


struct CredentialError(Copyable, Movable, Equatable, Writable):
    """Why a service-account key file cannot be used. Written as a sentence
    that names the variable and the problem and never what the file holds."""

    # The kind of problem: one of the constants below.
    var kind: Int
    # The reader's words (`READ`), the field (`MISSING`) or komira's words
    # (`REFUSED`).
    var text: String

    # The file cannot be read.
    comptime READ: Int = 0
    # The file is not JSON.
    comptime NOT_JSON: Int = 1
    # The file is JSON of another type of credential.
    comptime NOT_SERVICE_ACCOUNT: Int = 2
    # The key lacks a text field.
    comptime MISSING: Int = 3
    # The `private_key` is not an RSA key in PKCS#8 PEM form.
    comptime BAD_PRIVATE_KEY: Int = 4
    # The key is for a universe or a token address komira refuses.
    comptime REFUSED: Int = 5

    def __init__(out self, kind: Int, var text: String):
        self.kind = kind
        self.text = text^

    @staticmethod
    def Read(text: String) -> Self:
        """The file the variable names cannot be read; `text` is the reader's
        own words."""
        return Self(Self.READ, text)

    @staticmethod
    def NotJson() -> Self:
        """The file is not JSON."""
        return Self(Self.NOT_JSON, String())

    @staticmethod
    def NotServiceAccount() -> Self:
        """The file is JSON whose `type` is not `service_account`."""
        return Self(Self.NOT_SERVICE_ACCOUNT, String())

    @staticmethod
    def Missing(field: String) -> Self:
        """The key lacks the text field `field`."""
        return Self(Self.MISSING, field)

    @staticmethod
    def BadPrivateKey() -> Self:
        """The `private_key` is not an RSA PKCS#8 PEM key."""
        return Self(Self.BAD_PRIVATE_KEY, String())

    @staticmethod
    def Refused(text: String) -> Self:
        """The key is refused by komira's reader, in its words `text` (they
        name the problem and hold nothing of the file's content)."""
        return Self(Self.REFUSED, text)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence of the kind, after the variable's name."""
        writer.write(KEY_FILE_VARIABLE, ": ")
        if self.kind == Self.READ:
            writer.write("the key file cannot be read (", self.text, ")")
        elif self.kind == Self.NOT_JSON:
            writer.write("the key file is not JSON")
        elif self.kind == Self.NOT_SERVICE_ACCOUNT:
            writer.write("the key file is not a service-account key")
        elif self.kind == Self.MISSING:
            writer.write("the service-account key has no text field ", self.text)
        elif self.kind == Self.BAD_PRIVATE_KEY:
            writer.write("the private_key is not an RSA PKCS#8 PEM key")
        else:
            writer.write("the service-account key is refused: ", self.text)


def _text_field(doc: JsonValue, name: String) -> Optional[String]:
    """The text member `name` of the object `doc`, when it is one."""
    try:
        if doc.is_object() and doc.has(name) and doc.get(name).is_string():
            return Optional[String](doc.get(name).as_string())
    except:
        pass
    return Optional[String]()


def _link_local() -> TokenEndpoint:
    return TokenEndpoint(String("http"), String(METADATA_IP), 80, String(METADATA_TOKEN_PATH))


struct Credentials(Copyable, Movable, Writable):
    """Where the credential comes from: a service account's key, exchanged for
    tokens at the key's token address, or the service account of the machine,
    read from the metadata server. Written as `ServiceAccount(<email>)` or
    `MetadataServer`, never with a key."""

    var _key: Optional[ServiceAccountKey]
    var _metadata: TokenEndpoint

    def __init__(out self, var key: Optional[ServiceAccountKey], var metadata: TokenEndpoint):
        self._key = key^
        self._metadata = metadata^

    @staticmethod
    def metadata_server() -> Self:
        """The metadata server at its link-local address."""
        return Self(Optional[ServiceAccountKey](), _link_local())

    @staticmethod
    def metadata_at(authority: String) raises -> Self:
        """The metadata server at `authority` (`host:port`), over plain http:
        for a server of a test."""
        return Self(Optional[ServiceAccountKey](), metadata_endpoint(authority))

    @staticmethod
    def from_sources[E: EnvSource, F: FileSource](mut env: E, mut files: F) raises CredentialError -> Self:
        """The credential `env` and `files` give: when the variable
        `KEY_FILE_VARIABLE` is set and not empty, the service-account key in
        the file it names, else the metadata server. `env` is asked for no
        other name, and `files` is read only for that file.

        Raises `CredentialError` when the variable names a file that cannot be
        read or does not hold a usable service-account key."""
        var path = env.get(KEY_FILE_VARIABLE)
        if path.byte_length() == 0:
            return Self.metadata_server()
        var text: String
        try:
            text = files.read(path)
        except e:
            raise CredentialError.Read(String(e))
        return Self._from_key_text(text)

    @staticmethod
    def standard() raises CredentialError -> Self:
        """The provider-standard credential: `from_sources` over the process
        environment and the file system. It is the one place this package
        reads the environment."""
        var env = ProcessEnv()
        var files = ProcessFiles()
        return Self.from_sources(env, files)

    @staticmethod
    def _from_key_text(text: String) raises CredentialError -> Self:
        var doc: JsonValue
        try:
            doc = parse_json_value(text)
        except:
            raise CredentialError.NotJson()
        var kind = _text_field(doc, "type")
        if not kind or kind.value() != "service_account":
            raise CredentialError.NotServiceAccount()
        var fields: List[String] = ["private_key", "client_email", "token_uri"]
        for field in fields:
            if not _text_field(doc, field):
                raise CredentialError.Missing(field)
        try:
            return Self(
                Optional[ServiceAccountKey](parse_service_account_key(text, String(KEY_FILE_VARIABLE))),
                _link_local(),
            )
        except e:
            if "private_key" in String(e):
                raise CredentialError.BadPrivateKey()
            raise CredentialError.Refused(String(e))

    def is_service_account(self) -> Bool:
        """Whether the credential is a service account's key."""
        return Bool(self._key)

    def token_is_https(self) -> Bool:
        """Whether the token address is an `https` one: a service account's
        key names it; the metadata server is plain http."""
        return Bool(self._key) and self._key.value().token_endpoint.scheme == "https"

    def is_metadata_server(self) -> Bool:
        """Whether the credential is the metadata server."""
        return not Bool(self._key)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `ServiceAccount(<email>)` or `MetadataServer`."""
        if self._key:
            writer.write("ServiceAccount(", self._key.value().client_email, ")")
        else:
            writer.write("MetadataServer")


struct _Time(Movable):
    """The clock's state, shared by the copies of one `TokenTime`."""

    # Whether the time is set by hand.
    var manual: Bool
    # The Unix time a manual clock started at, in seconds.
    var start_s: Int64
    # How far a manual clock has been moved, in milliseconds.
    var moved_ms: AtomicI64

    def __init__(out self, manual: Bool, start_s: Int64):
        self.manual = manual
        self.start_s = start_s
        self.moved_ms = AtomicI64(Int64(0))


struct TokenTime(Copyable, Movable, MonotonicClock):
    """The time of the tokens: when a token expires and what an assertion
    states as its time. A copy shares the clock. The system's, or one a test
    sets and moves by hand."""

    var _cell: ArcPointer[_Time]

    def __init__(out self, manual: Bool, start_s: Int64):
        self._cell = ArcPointer[_Time](_Time(manual, start_s))

    @staticmethod
    def system() -> Self:
        """The machine's clocks."""
        return Self(False, Int64(0))

    @staticmethod
    def manual(unix_s: Int64) -> Self:
        """A clock that reads `unix_s` (Unix seconds) until it is moved."""
        return Self(True, unix_s)

    def advance_ms(self, ms: Int):
        """Moves a manual clock on by `ms` milliseconds; the system's does not
        move."""
        if self._cell[].manual:
            _ = self._cell[].moved_ms.fetch_add(Int64(ms))

    def now_ms(mut self) -> Int64:
        """Milliseconds on a clock that never goes back (the cache's)."""
        if self._cell[].manual:
            return self._cell[].moved_ms.load()
        return Int64(Int(_SystemMonotonic().now_ns() // 1_000_000))

    def now_unix_seconds(self) -> Int64:
        """Seconds since the Unix epoch (the assertion's)."""
        if self._cell[].manual:
            return self._cell[].start_s + self._cell[].moved_ms.load() // 1000
        return Int64(Int(now_unix_ms() // 1000))


struct GceFetcher(AccessTokenFetcher, Movable):
    """One fetch of a token: a GET to the metadata server, or the exchange of
    a signed assertion at the key's token address, over a transport bound by
    the client's limit. A failure is one of two texts, and holds nothing of
    the answer."""

    var _transport: GcpConnectorTransport[Conn]
    var _credentials: Credentials
    var _time: TokenTime

    def __init__(out self, var transport: GcpConnectorTransport[Conn], var credentials: Credentials, var time: TokenTime):
        self._transport = transport^
        self._credentials = credentials^
        self._time = time^

    def fetch[RT: Runtime](mut self, now_ms: Int64, mut reactor: Reactor[RT.Sink]) raises -> AccessToken:
        """One token, its call driven on `reactor`, the reactor of the
        caller's runtime `RT`."""
        var request: TokenHttpRequest
        var scopes = List[String]()
        scopes.append(String(_SCOPE_COMPUTE))
        scopes.append(String(_SCOPE_BILLING))
        var what: String
        if self._credentials._key:
            what = "the token endpoint"
            var key = self._credentials._key.value().copy()
            var assertion: String
            try:
                assertion = jwt_grant_assertion(key, scopes, String(), self._time.now_unix_seconds())
            except:
                raise Error(_NO_TOKEN)
            request = service_account_grant_request(key, assertion)
        else:
            what = "the metadata server"
            request = metadata_token_request(self._credentials._metadata, List[String]())
        var answer: TokenHttpResponse
        try:
            answer = self._transport.send[RT](request, reactor)
        except e:
            var text = String(e)
            if text.startswith("HttpError[TIMEOUT]") or text.startswith("HttpError[CONNECT_TIMEOUT]"):
                raise Error(_TIMED_OUT)
            raise Error(_NO_TOKEN)
        var token: AccessToken
        try:
            token = parse_token_response(answer, what, now_ms)
        except:
            raise Error(_NO_TOKEN)
        if token.expires_at_ms > now_ms + LONGEST_KEPT_MS:
            token.expires_at_ms = now_ms + LONGEST_KEPT_MS
        return token^


comptime TokenSource = CachingTokenSource[GceFetcher, TokenTime]


def token_source(
    credentials: Credentials, limit_ms: Int, time: TokenTime, trust: Optional[TlsTrust]
) raises -> TokenSource:
    """The cache of the tokens of `credentials`, whose token calls are bound by
    `limit_ms` and read the time of `time`; `trust` is what an `https` token
    address is trusted by."""
    var transport = GcpConnectorTransport[Conn](
        client_config(limit_ms), connector(credentials.token_is_https(), trust)
    )
    return TokenSource(
        GceFetcher(transport^, credentials.copy(), time.copy()), time.copy(), REFRESH_BEFORE_MS
    )


def token_failure(text: String) -> ApiError:
    """The error of a failed token call, from the text `GceFetcher` raised: a
    timeout is `Timeout`, any other failure `NoCredential`."""
    if text == _TIMED_OUT:
        return ApiError.Timeout()
    return ApiError.NoCredential()
