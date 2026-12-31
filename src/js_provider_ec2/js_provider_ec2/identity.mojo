# =============================================================================
# identity.mojo: the identity of a machine as the cloud signs it. An instance
# can read a document from the instance metadata service that names it (its
# id, its region, its image) and a signature over that document; a hello that
# carries both proves the machine is the instance it says it is, with no
# secret on the instance.
#
# The port of `identity.rs` of the Rust crate js-provider-ec2.
# =============================================================================

from crypto import hex_lower_array_32, rsa_pkcs1_sha256_verify, sha256_string
from encoding import base64_decode
from js_elastic import SignedIdentity
from json import parse_json_value

# The modulus of the 1024-bit RSA key the cloud publishes for the identity
# documents of its instances of every region, as upper-case hexadecimal. The
# public exponent is 65537.
comptime _AWS_MODULUS_HEX: StaticString = "87BD18DFFF4912B69276E3C921B4868DF2A903377B64C38563BC0F67BCF9766A724EF9E20152A3DF406D3D919970A56A66C8EF1B181D915AA5B10B0B81FDD7272286FAC38DB493D598E42D08206B4344D6AE37792EBC65E4C371C49C5D048D8AF4A5CC9652F072598E0AB30655E365FB63B5D24B5DE138870BE8D2C0F87F78FD"

# The public exponent of the pinned key.
comptime _EXPONENT: UInt64 = 65537


def _nibble(b: UInt8) -> UInt8:
    if b >= 0x41:
        return b - 0x41 + 10
    return b - 0x30


def aws_modulus() -> List[UInt8]:
    """The 128 bytes of the modulus the cloud publishes, big-endian."""
    var raw = _AWS_MODULUS_HEX.as_bytes()
    var out = List[UInt8]()
    for i in range(len(raw) // 2):
        out.append((_nibble(raw[2 * i]) << 4) | _nibble(raw[2 * i + 1]))
    return out^


@fieldwise_init
struct IdentityDocument(Copyable, Movable, Equatable, Writable):
    """What a verified identity document says: the instance it names, the
    region and the image."""

    # `instanceId`.
    var instance_id: String
    # `region`.
    var region: String
    # `imageId`.
    var image_id: String

    def __eq__(self, other: Self) -> Bool:
        return (
            self.instance_id == other.instance_id
            and self.region == other.region
            and self.image_id == other.image_id
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the three fields."""
        writer.write(
            "IdentityDocument { instance_id: ", self.instance_id, ", region: ", self.region,
            ", image_id: ", self.image_id, " }",
        )


trait IdentityVerifier(Copyable, Movable, Deinitable):
    """Checks the signed identity a machine's hello carries."""

    def verify(self, identity: SignedIdentity) -> Optional[IdentityDocument]:
        """The document when the signature is good and the document is a JSON
        object with the string fields `instanceId`, `region` and `imageId`;
        None for anything else."""
        ...


def _parse_document(text: String) -> Optional[IdentityDocument]:
    """The three string fields of the JSON object `text`; None when it is not
    JSON, not an object, or a field is missing or not a string."""
    try:
        var value = parse_json_value(text)
        return Optional[IdentityDocument](
            IdentityDocument(
                value.get("instanceId").as_string(),
                value.get("region").as_string(),
                value.get("imageId").as_string(),
            )
        )
    except:
        return Optional[IdentityDocument]()


struct AwsIdentityVerifier(IdentityVerifier):
    """Verifies an identity document against an RSA key (PKCS#1 v1.5,
    SHA-256, exponent 65537). `new` holds the key the cloud publishes; no
    other key is trusted."""

    var _modulus: List[UInt8]

    def __init__(out self, var modulus: List[UInt8]):
        self._modulus = modulus^

    @staticmethod
    def new() -> Self:
        """A verifier of the key the cloud publishes."""
        return Self(aws_modulus())

    @staticmethod
    def with_modulus(var modulus: List[UInt8]) -> Self:
        """A verifier of the key with this big-endian modulus (a test key)."""
        return Self(modulus^)

    def modulus(self) -> List[UInt8]:
        """A copy of the modulus of the key this verifier holds."""
        return self._modulus.copy()

    def verify(self, identity: SignedIdentity) -> Optional[IdentityDocument]:
        """The document when the signature, base64 of an RSA signature over
        the document's exact bytes, verifies under the key."""
        var signature = List[UInt8]()
        try:
            signature = base64_decode(identity.signature)
        except:
            return Optional[IdentityDocument]()
        if not rsa_pkcs1_sha256_verify(
            Span(self._modulus), _EXPONENT, identity.document.as_bytes(), Span(signature)
        ):
            return Optional[IdentityDocument]()
        return _parse_document(identity.document)


struct FakeIdentityVerifier(IdentityVerifier):
    """A verifier for tests: a signature is the lower-case hexadecimal SHA-256
    of a key, a newline and the document."""

    var _key: String

    def __init__(out self, var key: String):
        self._key = key^

    @staticmethod
    def new(key: String) -> Self:
        """A verifier of the signatures made with `key`."""
        return Self(key)

    def _mac(self, document: String) -> String:
        return hex_lower_array_32(sha256_string(self._key + "\n" + document))

    def sign(self, document: String) -> SignedIdentity:
        """The identity of `document`, signed with the key."""
        return SignedIdentity(document, self._mac(document))

    def verify(self, identity: SignedIdentity) -> Optional[IdentityDocument]:
        """The document when the signature is the one `sign` makes."""
        if identity.signature != self._mac(identity.document):
            return Optional[IdentityDocument]()
        return _parse_document(identity.document)
