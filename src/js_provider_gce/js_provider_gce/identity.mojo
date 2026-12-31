# =============================================================================
# identity.mojo: the identity of a machine as the cloud signs it. An instance
# can ask the metadata server for an identity token
# (`instance/service-accounts/default/identity` with `format=full`): a JSON Web
# Token, signed by Google with RS256, whose claims name the instance under
# `google.compute_engine` (its project, zone, id and name). A hello that
# carries one proves the machine is the instance it says it is, with no secret
# on the instance.
#
# The port of `identity.rs` of the Rust crate js-provider-gce.
#
# Keys. Google publishes the public keys of these tokens and rotates them, each
# key named by the `kid` of the token's header. `GoogleIdentityVerifier` checks
# a token against the keys pinned in `google_keys`, by key id. No key is pinned
# in this release: Google replaces its keys every few weeks, so a key pinned
# now would refuse every token soon after, and an agent sends an identity only
# when started with `--identity-source gce`. Until a key is pinned, every hello
# that carries an identity is refused, which is the safe answer; a hello
# without one is matched by its name and instance id.
#
# What is not checked. The token's `aud` and `exp`: the provider has no wall
# clock, and a token, however old, names only the instance it was issued to,
# which the provider compares with the instance it launched under that name.
#
# What differs from the Rust crate: the signature is checked by komira's
# `jose.JwsVerifier`, which pins RS256 and refuses a token whose header names
# another algorithm, another key, a `crit`, a `jwk` or the like, before any key
# work; Rust read the algorithm after it had checked the signature, with the
# same outcome.
# =============================================================================

from crypto import hex_lower, sha256_string
from jose import JwsVerifier
from json import JsonValue, parse_json_value
from jwks import Jwk, JwkSet

from js_elastic import SignedIdentity

from .http_json import member, text_of



def _exponent() -> List[UInt8]:
    """The public exponent of the keys, 65537, big-endian."""
    var out = List[UInt8]()
    out.append(0x01)
    out.append(0x00)
    out.append(0x01)
    return out^


# The issuers an identity token may name (`iss`).
comptime _ISSUER_URL = "https://accounts.google.com"
comptime _ISSUER_BARE = "accounts.google.com"


def google_keys() -> List[Tuple[String, List[UInt8]]]:
    """The public keys Google signs instance identity tokens with that this
    crate pins: the key id and the RSA modulus, big-endian without leading
    zeros; the exponent is 65537. Empty in this release (see the file
    header)."""
    return List[Tuple[String, List[UInt8]]]()


@fieldwise_init
struct IdentityClaims(Copyable, Movable, Equatable, Writable):
    """The claims of an identity token the provider checks: those of
    `google.compute_engine`."""

    # `project_id`.
    var project_id: String
    # `zone`.
    var zone: String
    # `instance_id`, the instance's id in decimal.
    var instance_id: String
    # `instance_name`.
    var instance_name: String

    def __eq__(self, other: Self) -> Bool:
        return (
            self.project_id == other.project_id
            and self.zone == other.zone
            and self.instance_id == other.instance_id
            and self.instance_name == other.instance_name
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the four claims in the form `IdentityClaims { ... }`."""
        writer.write(
            "IdentityClaims { project_id: ",
            self.project_id,
            ", zone: ",
            self.zone,
            ", instance_id: ",
            self.instance_id,
            ", instance_name: ",
            self.instance_name,
            " }",
        )


trait IdentityVerifier(Copyable, Movable, Deinitable):
    """A check of a machine's signed identity."""

    def verify(self, identity: SignedIdentity) -> Optional[IdentityClaims]:
        """The claims `identity` carries, when its signature verifies and its
        claims hold the four strings of `IdentityClaims`; none otherwise."""
        ...


def _text_field(value: JsonValue, name: String) -> Optional[String]:
    var found = member(value, name)
    if not found:
        return None
    return text_of(found.value())


def _claims_of(value: JsonValue) -> Optional[IdentityClaims]:
    """The claims of the object `value`: its four string fields."""
    var project = _text_field(value, "project_id")
    var zone = _text_field(value, "zone")
    var instance = _text_field(value, "instance_id")
    var name = _text_field(value, "instance_name")
    if not project or not zone or not instance or not name:
        return None
    return IdentityClaims(project.take(), zone.take(), instance.take(), name.take())


def _verified_payload(keys: List[Tuple[String, List[UInt8]]], token: String) -> Optional[JsonValue]:
    """The claims object of `token`, when its signature verifies under the
    key its header names and the claims are a JSON object."""
    try:
        var set = List[Jwk]()
        var exponent = _exponent()
        for entry in keys:
            try:
                set.append(Jwk.rsa(Span(entry[1]), Span(exponent), kid=Optional[String](entry[0])))
            except:
                pass
        var verifier = JwsVerifier("RS256", JwkSet(set^, List[String]()))
        var payload = verifier.verify(token).payload()
        var claims = parse_json_value(String(unsafe_from_utf8=Span(payload)))
        if claims.is_object():
            return Optional[JsonValue](claims^)
    except:
        pass
    return None


@fieldwise_init
struct GoogleIdentityVerifier(IdentityVerifier, Copyable, Movable):
    """The verifier of the identity tokens Google signs: RS256 over the
    token's header and claims, under the pinned key its header names. The
    token is the identity's `document`, as the metadata server serves it; it
    carries its own signature, so the identity's `signature` is not read."""

    var _keys: List[Tuple[String, List[UInt8]]]

    @staticmethod
    def new() -> Self:
        """The verifier for the pinned keys (`google_keys`)."""
        return Self(google_keys())

    @staticmethod
    def with_keys(var keys: List[Tuple[String, List[UInt8]]]) -> Self:
        """The verifier for other keys, such as a test key: each a key id and
        an RSA modulus in big-endian order without leading zeros, with the
        exponent 65537."""
        return Self(keys^)

    def key_count(self) -> Int:
        """How many keys it holds."""
        return len(self._keys)

    def verify(self, identity: SignedIdentity) -> Optional[IdentityClaims]:
        """The claims of the token in `identity.document` when its RS256
        signature verifies under a pinned key, its issuer is Google's and its
        `google.compute_engine` claim holds the four strings."""
        var payload = _verified_payload(self._keys, identity.document)
        if not payload:
            return None
        var claims = payload.take()
        var issuer = _text_field(claims, "iss")
        if not issuer or (issuer.value() != _ISSUER_URL and issuer.value() != _ISSUER_BARE):
            return None
        var google = member(claims, "google")
        if not google:
            return None
        var engine = member(google.value(), "compute_engine")
        if not engine:
            return None
        return _claims_of(engine.value())


@fieldwise_init
struct FakeIdentityVerifier(IdentityVerifier, Copyable, Movable):
    """A verifier for tests that signs and checks with a shared test key
    instead of the cloud's: the document is the JSON object of the claims (the
    fields of `IdentityClaims`), and its signature is the lower-case
    hexadecimal SHA-256 of the key, a newline and the document."""

    var _key: String

    @staticmethod
    def new(key: String) -> Self:
        """A verifier whose test key is `key`."""
        return Self(key)

    def _mac(self, document: String) -> String:
        var digest = sha256_string(self._key + "\n" + document)
        return hex_lower(Span(digest))

    def sign(self, document: String) -> SignedIdentity:
        """The identity a machine would send for `document`, signed with the
        test key."""
        return SignedIdentity(document=document, signature=self._mac(document))

    def verify(self, identity: SignedIdentity) -> Optional[IdentityClaims]:
        """The claims of the document when the signature is the key's and the
        document is an object with the four string fields."""
        var signed = identity.signature == self._mac(identity.document)
        try:
            var value = parse_json_value(identity.document)
            if signed:
                return _claims_of(value)
        except:
            pass
        return None
