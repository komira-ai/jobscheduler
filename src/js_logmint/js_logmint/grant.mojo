# =============================================================================
# grant.mojo: a prefix grant, the upload credential of a store that has no STS (the mint side).
#
# The port of `PrefixGrant::new`, `token`, `credential`, the accessors and `grant_key_id` of
# crates/js-logstore/src/presigned.rs. The server holds a long-lived signing key (an access key id and a secret the store
# also holds). For a host it builds a grant: the signing key's id, the bucket, a prefix and an absolute expiry, written as
# one token,
#
#     jspp1:<signing key id>:<bucket>:<expiry, whole seconds since the Unix epoch>:<prefix>
#
# and hands the host `PrefixGrant.credential`: a `Credential` whose session token is that token, whose secret is the
# lower-case hex HMAC-SHA256 of the token under the signing secret, whose access key id is `JSPP` and the first 32 hex
# digits of the token's SHA-256, and whose expiry is the grant's. The host never sees the signing secret, and cannot
# change the prefix or the expiry without changing the token, and so the secret it would need.
#
# Not ported: the store's side, `PrefixGrant::parse`, `check` and `PrefixSigner`, which stay for js-logstore's port. A
# grant's expiry is a `UInt64` count of nanoseconds, so an expiry before the Unix epoch cannot be given.
# =============================================================================

from crypto import hex_lower, hmac_sha256, sha256

from ._rules import MAX_PREFIX_LEN, NS_PER_SEC, bucket_ok, is_alnum, segments_ok
from .credential import Credential
from .error import GrantError

comptime GRANT_TOKEN_VERSION: String = "jspp1"
"""The first field of every grant token: the version of its form."""

comptime GRANT_KEY_ID_PREFIX: String = "JSPP"
"""What the access key id of every grant's credential begins with."""

comptime MAX_SIGNING_KEY_ID_LEN: Int = 128
"""The longest signing key id, in bytes."""

comptime _KEY_ID_DIGITS = 32


def grant_key_id(token: String) -> String:
    """The access key id of the credential of the grant whose token is `token`: `JSPP` and the first 32 hex digits of the
    token's SHA-256."""
    var digest = sha256(token.as_bytes())
    var hex = hex_lower(Span(digest))
    return GRANT_KEY_ID_PREFIX + String(hex[byte=0:_KEY_ID_DIGITS])


struct PrefixGrant(Copyable, Equatable, Movable):
    """What a grant allows: puts and deletes under `prefix` of `bucket` until the expiry, signed with a secret derived from
    the signing key `signing_key_id`."""

    var _signing_key_id: String
    var _bucket: String
    var _prefix: String
    var _expires_at_secs: UInt64

    def __init__(out self, *, var _key: String, var _bucket: String, var _prefix: String, _secs: UInt64):
        self._signing_key_id = _key^
        self._bucket = _bucket^
        self._prefix = _prefix^
        self._expires_at_secs = _secs

    @staticmethod
    def new(
        signing_key_id: String, bucket: String, prefix: String, expires_at_ns: UInt64
    ) raises GrantError -> PrefixGrant:
        """The grant of `prefix` in `bucket`, derived from the signing key `signing_key_id`, until `expires_at_ns`
        nanoseconds since the Unix epoch, cut down to the whole second. Raises `GrantError.malformed` naming the field
        that breaks its rule: the key id is not 1 to 128 ASCII letters and digits, the bucket is not 3 to 63 bytes of
        `[a-z0-9.-]`, the prefix does not end in `/` or its `/`-separated segments (up to 512 bytes before that `/`) are
        not each non-empty, not `.` or `..` and of `[A-Za-z0-9._-]`, or the expiry is under one whole second after the
        epoch."""
        var key_bytes = signing_key_id.as_bytes()
        var key_ok = len(key_bytes) >= 1 and len(key_bytes) <= MAX_SIGNING_KEY_ID_LEN
        for i in range(len(key_bytes)):
            if not is_alnum(key_bytes[i]):
                key_ok = False
        if not key_ok:
            raise GrantError.malformed("the signing key id")
        if not bucket_ok(bucket):
            raise GrantError.malformed("the bucket")
        if not prefix.endswith("/"):
            raise GrantError.malformed("the prefix")
        var inner = String(prefix[byte = 0 : prefix.byte_length() - 1])
        if inner.byte_length() > MAX_PREFIX_LEN or not segments_ok(inner):
            raise GrantError.malformed("the prefix")
        var secs = expires_at_ns // NS_PER_SEC
        if secs == 0:
            raise GrantError.malformed("the expiry")
        return PrefixGrant(_key=signing_key_id.copy(), _bucket=bucket.copy(), _prefix=prefix.copy(), _secs=secs)

    def token(self) -> String:
        """The token: `jspp1:<signing key id>:<bucket>:<expiry in seconds>:<prefix>`."""
        return (
            GRANT_TOKEN_VERSION
            + ":"
            + self._signing_key_id
            + ":"
            + self._bucket
            + ":"
            + String(self._expires_at_secs)
            + ":"
            + self._prefix
        )

    def credential(self, signing_secret: String) -> Credential:
        """The credential a host signs with under this grant, derived with `signing_secret`, the secret of the signing key
        the grant names."""
        var token = self.token()
        var mac = hmac_sha256(signing_secret.as_bytes(), token.as_bytes())
        return Credential(
            grant_key_id(token),
            hex_lower(Span(mac)),
            Optional[String](token.copy()),
            self._expires_at_secs * NS_PER_SEC,
        )

    def signing_key_id(self) -> String:
        """The id of the signing key the grant's secret is derived from."""
        return self._signing_key_id.copy()

    def bucket(self) -> String:
        """The bucket."""
        return self._bucket.copy()

    def prefix(self) -> String:
        """The prefix, ending in `/`."""
        return self._prefix.copy()

    def expires_at_secs(self) -> UInt64:
        """The first second, since the Unix epoch, at which the grant is no longer valid."""
        return self._expires_at_secs

    def __eq__(self, other: Self) -> Bool:
        """Whether both grant the same prefix of the same bucket from the same key until the same second."""
        return (
            self._signing_key_id == other._signing_key_id
            and self._bucket == other._bucket
            and self._prefix == other._prefix
            and self._expires_at_secs == other._expires_at_secs
        )

    def __ne__(self, other: Self) -> Bool:
        """Whether they differ."""
        return not (self == other)
