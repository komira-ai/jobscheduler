# =============================================================================
# credential.mojo: the credential a mint hands out, and the request that asks for one.
#
# The port of `Credential` of crates/js-logstore/src/credential.rs and of `MintRequest`, `Minter` and
# `MintRequest::host_prefix` of crates/js-logmint/src/lib.rs. What differs from the Rust crates: a credential's expiry is
# `expires_at_ns`, nanoseconds since the Unix epoch (Rust's `SystemTime`), so the fraction of a second of an STS answer
# is kept; a request's lifetime is `ttl_secs`, whole seconds (the STS takes no more); `Minter.mint` takes `mut self`
# (a minter shared between threads is a handle), and raises `MintError`.
# =============================================================================

from .error import MintError, Refusal
from .names import Bucket, LogPrefix, host_prefix


struct Credential(Copyable, Equatable, Movable, Writable):
    """A key to sign requests with, and when it stops being valid. It writes its access key id only: the secret access
    key and the session token appear in no text of this package."""

    var access_key_id: String
    """The access key id: not secret, it names the key."""
    var secret_access_key: String
    """The secret access key. Secret."""
    var session_token: Optional[String]
    """The session token of a temporary credential, sent with every request. Secret."""
    var expires_at_ns: UInt64
    """The first instant, in nanoseconds since the Unix epoch, at which the credential is no longer valid."""

    def __init__(
        out self,
        access_key_id: String,
        secret_access_key: String,
        session_token: Optional[String],
        expires_at_ns: UInt64,
    ):
        """A credential of these four parts."""
        self.access_key_id = access_key_id.copy()
        self.secret_access_key = secret_access_key.copy()
        self.session_token = session_token.copy()
        self.expires_at_ns = expires_at_ns

    def __eq__(self, other: Self) -> Bool:
        """Whether the key id, the secret, the token (present or not) and the expiry are all equal."""
        if self.access_key_id != other.access_key_id or self.secret_access_key != other.secret_access_key:
            return False
        if self.expires_at_ns != other.expires_at_ns:
            return False
        if Bool(self.session_token) != Bool(other.session_token):
            return False
        if self.session_token:
            return self.session_token.value() == other.session_token.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        """Whether any part differs."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Credential { access_key_id: "<id>", .. }`."""
        writer.write('Credential { access_key_id: "', self.access_key_id, '", .. }')


comptime _PREFIX_TOO_LONG = "the host's prefix is longer than the object layout allows"


struct MintRequest(Copyable, Equatable, Movable):
    """What to mint: a credential for `host` that may put and delete under the host's own prefix (`host_prefix`) under
    the log prefix `prefix` of `bucket`, for `ttl_secs`. The credential is for the host, not for a job: every log object
    of the host's jobs is under the host's prefix and in its scope; no other host's is."""

    var bucket: Bucket
    """The bucket of the log store."""
    var prefix: LogPrefix
    """The configured log prefix."""
    var host: String
    """The host's agent id: `host_segment` names the host by it, in the STS session and in the host's own prefix."""
    var ttl_secs: UInt64
    """How long the credential is asked to live, in whole seconds."""

    def __init__(out self, var bucket: Bucket, var prefix: LogPrefix, host: String, ttl_secs: UInt64):
        """A request for `host`'s credential in `bucket` under `prefix`, to live `ttl_secs` seconds."""
        self.bucket = bucket^
        self.prefix = prefix^
        self.host = host.copy()
        self.ttl_secs = ttl_secs

    def host_prefix(self) raises MintError -> LogPrefix:
        """The host's own prefix, `host_prefix` of the log prefix and the host: what every minter scopes the credential
        to, and where each job of the host is placed. Raises a refused `MintError` when the log prefix leaves no room
        for the host's segment (the configuration is checked at start so that it never does)."""
        try:
            return host_prefix(self.prefix, self.host)
        except _:
            raise MintError.refused(Refusal.answer(_PREFIX_TOO_LONG))

    def __eq__(self, other: Self) -> Bool:
        """Whether the bucket, the log prefix, the host and the lifetime are all equal."""
        return (
            self.bucket == other.bucket
            and self.prefix == other.prefix
            and self.host == other.host
            and self.ttl_secs == other.ttl_secs
        )

    def __ne__(self, other: Self) -> Bool:
        """Whether any part differs."""
        return not (self == other)


trait Minter(Movable, Deinitable):
    """Mints host credentials."""

    def mint(mut self, request: MintRequest) raises MintError -> Credential:
        """A credential for `request`'s host, scoped to the host's own prefix (`MintRequest.host_prefix`): by session
        policy (`StsMinter`) or by prefix grant (`PresignedPrefixMinter`). Raises an unavailable `MintError` when retrying
        later may succeed, a refused one when it will not."""
        ...
