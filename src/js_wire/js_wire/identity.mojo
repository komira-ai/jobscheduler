# =============================================================================
# identity.mojo: the signed identity of a hello (`Hello.identity`).
#
# The port of `js_elastic::SignedIdentity` (crates/js-elastic/src/ids.rs), the
# `signed_identity` module of crates/js-agent-wire/src/hello.rs (its wire form,
# which Rust fixes by hand because the type has no serde form of its own) and
# `check_identity` of the same file.
#
# On the wire it is `{"document": .., "signature": ..}`, both strings, both
# required; a hello leaves the member out when it has none (`opt_identity`,
# `put_opt_identity`).
# =============================================================================

from json import JsonValue

from .check import At
from .codec import (
    DecodeError,
    Sep,
    begin_object,
    end_object,
    expect_object,
    member,
    opt_value,
    put_string,
    req_string,
)
from .error import Rule, ValidationError
from .limits import MAX_IDENTITY_DOCUMENT_LEN, MAX_IDENTITY_SIGNATURE_LEN


@fieldwise_init
struct SignedIdentity(Copyable, Movable, Equatable):
    """The identity document a cloud's metadata service serves to the machine,
    and its signature, as served. It is public data, not a secret: anyone may
    read it, and only the cloud's key can make a signature that verifies."""

    # The document, as served.
    var document: String
    # The signature over the document, base64 text, as served.
    var signature: String

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `{"document", "signature"}`; both members are required and
        both are strings."""
        expect_object(v, "SignedIdentity")
        return Self(req_string(v, "document"), req_string(v, "signature"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `{"document":..,"signature":..}`."""
        var sep = begin_object(buf)
        put_string(buf, sep, "document", self.document)
        put_string(buf, sep, "signature", self.signature)
        end_object(buf)

    def __eq__(self, other: Self) -> Bool:
        return self.document == other.document and self.signature == other.signature

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def opt_identity(obj: JsonValue, name: StringSlice) raises DecodeError -> Optional[SignedIdentity]:
    """The identity member `name` of the object `obj`: none when it is absent
    or `null`, a `DecodeError` when it is present and malformed."""
    var got = opt_value(obj, name)
    if not got:
        return None
    return SignedIdentity.from_json(got.value())


def put_opt_identity(mut buf: List[UInt8], mut sep: Sep, name: StringSlice, value: Optional[SignedIdentity]):
    """The member `name` with the identity, left out when none."""
    if value:
        member(buf, sep, name)
        value.value().write_json(buf)


def check_identity(at: At, identity: SignedIdentity) raises ValidationError:
    """A signed identity: a document of 1 to `MAX_IDENTITY_DOCUMENT_LEN` bytes
    and a signature of at most `MAX_IDENTITY_SIGNATURE_LEN` (empty for a token
    that carries its own). Their bytes are the cloud's, as served (an EC2
    document is JSON over several lines), so only their size is checked here;
    the provider checks the signature."""
    var document = at.at("identity.document")
    if identity.document.byte_length() == 0:
        raise document.fail(Rule.Empty)
    if identity.document.byte_length() > MAX_IDENTITY_DOCUMENT_LEN:
        raise document.fail(Rule.TooLong)
    if identity.signature.byte_length() > MAX_IDENTITY_SIGNATURE_LEN:
        raise at.at("identity.signature").fail(Rule.TooLong)
