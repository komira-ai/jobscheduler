# =============================================================================
# presigned.mojo: the minter of a store with no STS: a prefix grant per host, built here with no call to the store.
#
# The port of crates/js-logmint/src/presigned.rs. For a `MintRequest` it builds a `PrefixGrant` of the host's own prefix
# (`host_prefix` of the request's log prefix and host: the same host name `StsMinter` gives the host's session), in the
# request's bucket, expiring at the clock's now plus the request's lifetime (cut down to the whole second), derived from
# the signing key the minter holds; and returns `PrefixGrant.credential`. The store holds the same signing key and checks
# every request against the grant.
#
# What the credential can do: put and delete any object under the host's prefix until it expires. What it cannot do: read
# or list any object, or touch any object outside the host's prefix, another host's included. A mint makes no request, so
# it is never unavailable. It is refused only for a request no grant can be built for: a host prefix longer than the
# object layout allows, or an expiry past what the clock can hold.
# =============================================================================

from clock import Clock

from ._rules import checked_expiry
from .credential import Credential, MintRequest, Minter
from .error import MintError, Refusal
from .grant import PrefixGrant

comptime _NO_GRANT = "no grant can be built for the expiry or the signing key"


struct PresignedPrefixMinter[C: Clock](Minter, Movable, Writable):
    """The minter that derives a prefix grant per host from one signing key."""

    var _clock: Self.C
    var _key: Credential

    def __init__(out self, var clock: Self.C, var key: Credential):
        """A minter that derives grants from the signing key `key` (its access key id and secret; its session token and
        expiry are not read), at the times `clock` reads."""
        self._clock = clock^
        self._key = key^

    def mint(mut self, request: MintRequest) raises MintError -> Credential:
        """A credential for `request`'s host: a grant of the host's own prefix until the clock's now plus the lifetime.
        Raises a refused `MintError` when the host's prefix is longer than the layout allows or no grant can be built
        for the expiry or the signing key."""
        var prefix = request.host_prefix()
        var expires = checked_expiry(self._clock.now_ns(), request.ttl_secs)
        if not expires:
            raise MintError.refused(Refusal.answer(_NO_GRANT))
        try:
            var grant = PrefixGrant.new(
                self._key.access_key_id, request.bucket.as_str(), prefix.as_str(), expires.value()
            )
            return grant.credential(self._key.secret_access_key)
        except _:
            raise MintError.refused(Refusal.answer(_NO_GRANT))

    def write_to(self, mut writer: Some[Writer]):
        """Writes `PresignedPrefixMinter { key: Credential { access_key_id: "<id>", .. }, .. }`: never the secret."""
        writer.write("PresignedPrefixMinter { key: ", self._key, ", .. }")
