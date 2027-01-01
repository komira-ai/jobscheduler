# =============================================================================
# test_identity.mojo: the check of a machine's signed identity: the pinned
# AWS key, a throwaway test key, and the verifier for tests.
#
# The port of the unit test of crates/js-provider-ec2/src/identity.rs
# (the_pinned_aws_key_is_the_published_modulus) and of the four tests of
# crates/js-provider-ec2/tests/offline/identity.rs. The documents are made up
# (an account of zeros, a region of the tests) and signed with a throwaway RSA
# key whose private half was destroyed; its modulus is given here, so
# `AwsIdentityVerifier.with_modulus` verifies them and the pinned AWS key does
# not. The fixtures are the files of crates/js-provider-ec2/tests/fixtures/
# identity, staged by the BUCK file.
#
# The API these tests assume (js_provider_ec2/identity.mojo):
#   IdentityDocument(instance_id, region, image_id): Strings; Equatable.
#   trait IdentityVerifier: verify(self, identity: SignedIdentity)
#     -> Optional[IdentityDocument].
#   AwsIdentityVerifier.new() (the pinned key), AwsIdentityVerifier.with_modulus(
#     modulus: List[UInt8]) (big-endian, exponent 65537); modulus(self) ->
#     List[UInt8] (a copy of the key it holds); aws_modulus() -> List[UInt8] (the
#     pinned 128 bytes). Both verifiers are Copyable and Movable.
#   FakeIdentityVerifier.new(key: String); sign(self, document: String) ->
#     SignedIdentity (signature: lower-case hex SHA-256 of the key, a newline and
#     the document).
# A signature that cannot be decoded, or does not verify, gives None; a document
# that is not a JSON object with the string fields instanceId, region and imageId
# gives None.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import SignedIdentity

from js_provider_ec2.identity import (
    AwsIdentityVerifier,
    FakeIdentityVerifier,
    IdentityDocument,
    IdentityVerifier,
    aws_modulus,
)

comptime _DIR: String = "src/js_provider_ec2/tests/fixtures/identity/"

# The modulus of the throwaway test key.
comptime _TEST_MODULUS_HEX: String = "B6C8460E14E6B4919F1A8741ADD7C0C0735B67A95027DE80451183F0A00EB6ABF1F2CAF2BAE681A7F643D5F43917C3D1ECE1F44BA57385713D07CF77D9C399147CD392A4BDBD6A0D492E2ECC9902D40ADB3EE08FA125EA24FB98E0039165983D1FE41F1DCCE2FDA40DA1D5918B730B0C7AE31CCF94E5BD2AE8995E962430FA9F"

# The modulus AWS publishes, as upper-case hexadecimal.
comptime _AWS_MODULUS_HEX: String = "87BD18DFFF4912B69276E3C921B4868DF2A903377B64C38563BC0F67BCF9766A724EF9E20152A3DF406D3D919970A56A66C8EF1B181D915AA5B10B0B81FDD7272286FAC38DB493D598E42D08206B4344D6AE37792EBC65E4C371C49C5D048D8AF4A5CC9652F072598E0AB30655E365FB63B5D24B5DE138870BE8D2C0F87F78FD"


def _read(name: String) raises -> String:
    with open(_DIR + name, "r") as f:
        return f.read()


def _nibble(b: UInt8) -> UInt8:
    if b >= 0x61:
        return b - 0x61 + 10
    if b >= 0x41:
        return b - 0x41 + 10
    return b - 0x30


def _hex_bytes(text: String) -> List[UInt8]:
    var raw = text.as_bytes()
    var out = List[UInt8]()
    var at = 0
    while at + 1 < len(raw):
        out.append((_nibble(raw[at]) << 4) | _nibble(raw[at + 1]))
        at += 2
    return out^


def _upper_hex(bytes: List[UInt8]) -> String:
    var digits = "0123456789ABCDEF".as_bytes()
    var out = List[UInt8]()
    for b in bytes:
        out.append(digits[Int(b >> 4)])
        out.append(digits[Int(b & 0xF)])
    return String(unsafe_from_utf8=Span(out))


def _test_key() -> AwsIdentityVerifier:
    return AwsIdentityVerifier.with_modulus(_hex_bytes(_TEST_MODULUS_HEX))


def _signed(document: String, signature: String) -> SignedIdentity:
    return SignedIdentity(document, signature)


def _document(instance_id: String, region: String, image_id: String) -> IdentityDocument:
    return IdentityDocument(instance_id, region, image_id)


def _verified[V: IdentityVerifier](verifier: V, identity: SignedIdentity) -> Optional[IdentityDocument]:
    """The document through the trait, as a provider holds its verifier."""
    return verifier.verify(identity)


def test_the_pinned_aws_key_is_the_published_modulus() raises:
    """The pinned key is the 128-byte modulus AWS publishes, byte for byte, and
    the default verifier holds it. It catches a mistyped byte in the table."""
    var pinned = aws_modulus()
    assert_equal(len(pinned), 128)
    assert_equal(_upper_hex(pinned), _AWS_MODULUS_HEX)
    assert_equal(_upper_hex(AwsIdentityVerifier.new().modulus()), _AWS_MODULUS_HEX)
    assert_equal(_upper_hex(_test_key().modulus()), _TEST_MODULUS_HEX)


def test_the_pinned_aws_key_rejects_a_document_of_another_key() raises:
    """The key AWS publishes does not verify a document signed by the test
    key, so the pinned verifier rejects it. It catches a verifier that accepts
    any key."""
    var identity = _signed(_read("doc.json"), _read("doc.sig"))
    assert_false(Bool(AwsIdentityVerifier.new().verify(identity)))
    assert_false(Bool(_verified(AwsIdentityVerifier.new(), identity)))


def test_a_document_signed_by_the_key_is_accepted_with_its_fields() raises:
    """A document signed by the key is accepted and read into its instance id,
    region and image id, whichever of the signed documents it is. It catches a
    verifier that rejects a good signature and one that reads the wrong
    fields."""
    var verifier = _test_key()
    var doc = verifier.verify(_signed(_read("doc.json"), _read("doc.sig")))
    assert_true(Bool(doc))
    assert_true(doc.value() == _document("i-0123456789abcdef0", "region-a", "ami-0123456789abcdef0"))
    var other = verifier.verify(_signed(_read("other.json"), _read("other.sig")))
    assert_true(Bool(other))
    assert_true(other.value() == _document("i-0fedcba9876543210", "region-a", "ami-0fedcba9876543210"))
    var region = _verified(verifier, _signed(_read("region.json"), _read("region.sig")))
    assert_true(Bool(region))
    assert_true(region.value() == _document("i-0123456789abcdef0", "region-b", "ami-0123456789abcdef0"))


def test_a_changed_document_or_a_bad_signature_is_rejected() raises:
    """A document with one byte changed, another document's signature, a
    signature that is not base64, a signature that is base64 of the wrong
    length, an empty signature and a signature with its first character
    changed are all rejected. It catches a verifier that checks the signature
    against anything but the document's exact bytes."""
    var verifier = _test_key()
    var doc = _read("doc.json")
    var doc_sig = _read("doc.sig")
    var other = _read("other.json")
    var other_sig = _read("other.sig")
    var changed = String(doc.replace("arm64", "arm65"))
    assert_true(changed != doc)
    assert_false(Bool(verifier.verify(_signed(changed, doc_sig))))
    assert_false(Bool(verifier.verify(_signed(doc, other_sig))))
    assert_false(Bool(verifier.verify(_signed(other, doc_sig))))
    assert_false(Bool(verifier.verify(_signed(doc, "not base64 !!"))))
    assert_false(Bool(verifier.verify(_signed(doc, "c2lnbmF0dXJl"))))
    assert_false(Bool(verifier.verify(_signed(doc, ""))))
    var first = String("s") if doc_sig.startswith("r") else String("r")
    var flipped = first + String(doc_sig[byte = 1:])
    assert_false(Bool(verifier.verify(_signed(doc, flipped))))
    # The unchanged pair is still good.
    assert_true(Bool(verifier.verify(_signed(doc, doc_sig))))


def test_the_fake_verifier_checks_its_own_signature_and_the_fields() raises:
    """The fake verifier accepts what it signed, reading the same three
    fields, and rejects a document or signature changed, a signature made with
    another key, and a document that is correctly signed but is not a JSON
    object with the three string fields (not JSON, a field missing, a field
    that is not a string, a JSON value that is not an object). It catches a
    document read without checking its fields."""
    var fake = FakeIdentityVerifier.new("test-key")
    var good = String('{"instanceId":"i-01234567","region":"region-a","imageId":"ami-01234567"}')
    var identity = fake.sign(good)
    assert_equal(identity.document, good)
    assert_equal(identity.signature, "b24a5d186f4d7ebc1b1981677b84b20f4289d15547381567d6a621d672e6de3a")
    var verified = fake.verify(identity)
    assert_true(Bool(verified))
    assert_true(verified.value() == _document("i-01234567", "region-a", "ami-01234567"))
    assert_true(Bool(_verified(fake, identity)))
    var changed = _signed(String(good.replace("region-a", "region-b")), identity.signature)
    assert_false(Bool(fake.verify(changed)))
    assert_false(Bool(fake.verify(_signed(good, "00"))))
    assert_false(Bool(fake.verify(_signed(good, ""))))
    assert_false(Bool(FakeIdentityVerifier.new("other-key").verify(identity)))
    var documents: List[String] = [
        "not json",
        "[]",
        '{"region":"region-a","imageId":"ami-01234567"}',
        '{"instanceId":"i-01234567","imageId":"ami-01234567"}',
        '{"instanceId":"i-01234567","region":"region-a"}',
        '{"instanceId":7,"region":"region-a","imageId":"ami-01234567"}',
    ]
    for document in documents:
        assert_false(Bool(fake.verify(fake.sign(document))), document)


def main() raises:
    test_the_pinned_aws_key_is_the_published_modulus()
    test_the_pinned_aws_key_rejects_a_document_of_another_key()
    test_a_document_signed_by_the_key_is_accepted_with_its_fields()
    test_a_changed_document_or_a_bad_signature_is_rejected()
    test_the_fake_verifier_checks_its_own_signature_and_the_fields()
    print("test_identity: PASS")
