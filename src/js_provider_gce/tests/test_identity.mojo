# =============================================================================
# test_identity.mojo: the check of a machine's signed identity: the pinned
# keys, a throwaway test key, the verifier for tests, and a provider that
# compares what a token says with the instance it launched.
#
# The port of the eight tests of crates/js-provider-gce/tests/offline/
# identity.rs and of the two unit tests of crates/js-provider-gce/src/
# identity.rs (the_default_verifier_holds_the_pinned_keys and
# a_verifier_holds_one_key_for_each_pinned_key). The tokens are made up (a
# project, a zone and instances of the tests) and signed with a throwaway RSA
# key whose private half was destroyed; its modulus is in
# tests/fixtures/identity/modulus.hex, so `GoogleIdentityVerifier.with_keys`
# verifies them and the pinned keys do not.
#
# The API these tests assume (js_provider_gce/identity.mojo):
#   IdentityClaims(project_id, zone, instance_id, instance_name): Strings;
#     Copyable, Equatable, Writable.
#   trait IdentityVerifier(Copyable, Movable): verify(self, identity:
#     SignedIdentity) -> Optional[IdentityClaims].
#   google_keys() -> List[Tuple[String, List[UInt8]]]: the keys pinned in the
#     release (a key id and a big-endian modulus without leading zeros); empty.
#   GoogleIdentityVerifier.new() (the pinned keys), .with_keys(keys:
#     List[Tuple[String, List[UInt8]]]) (exponent 65537), key_count(self) ->
#     Int. The identity's own `signature` field is not read: the token is the
#     identity's `document`.
#   FakeIdentityVerifier.new(key: String); sign(self, document: String) ->
#     SignedIdentity (signature: lower-case hexadecimal SHA-256 of the key, a
#     newline and the document).
# And of js_provider_gce/testing.mojo (the rig, see test_acquire.mojo):
#   rig_checking[V: IdentityVerifier](config, verifier: V) -> Rig[V], a rig
#   whose provider checks identities with `verifier` (the verifier is a
#   constructor argument of the provider, there is no `with_verifier`).
#
# Catches: a verifier that accepts any key, rejects a good signature, reads the
# wrong fields, expects the signature apart from the token, does not check the
# signature against the exact header and claims, trusts a signature without
# reading the algorithm, the key id, the issuer and the claims, reads a
# malformed token before checking its shape, reads a document without checking
# its fields, a key table that drifts from what is pinned, and a provider that
# trusts a signature without comparing what it says with the instance it
# launched.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_not_equal, assert_true

from js_elastic import Hello, SignedIdentity

from js_provider_gce.identity import (
    FakeIdentityVerifier,
    GoogleIdentityVerifier,
    IdentityClaims,
    google_keys,
)
from js_provider_gce.testing import PROJECT, SCHEDULER, ZONE, ask, live, name_of, rig_checking

comptime _DIR: String = "src/js_provider_gce/tests/fixtures/identity/"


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
    """The bytes of hexadecimal text; a trailing newline or space is not read."""
    var raw = text.strip().as_bytes()
    var out = List[UInt8]()
    var at = 0
    while at + 1 < len(raw):
        out.append((_nibble(raw[at]) << 4) | _nibble(raw[at + 1]))
        at += 2
    return out^


def _keys(kid: String, var modulus: List[UInt8]) -> List[Tuple[String, List[UInt8]]]:
    var out = List[Tuple[String, List[UInt8]]]()
    out.append((kid, modulus^))
    return out^


def _test_key() raises -> GoogleIdentityVerifier:
    return GoogleIdentityVerifier.with_keys(_keys("test-key-1", _hex_bytes(_read("modulus.hex"))))


def _token(text: String) -> SignedIdentity:
    return SignedIdentity(document=text, signature="")


def _claims(project: String, instance_id: String) raises -> IdentityClaims:
    return IdentityClaims(
        project_id=project,
        zone=ZONE,
        instance_id=instance_id,
        instance_name=name_of(SCHEDULER, "verified"),
    )


def _verified(verifier: GoogleIdentityVerifier, text: String) -> Optional[IdentityClaims]:
    return verifier.verify(_token(text))


def _is(found: Optional[IdentityClaims], want: IdentityClaims) -> Bool:
    return Bool(found) and found.value() == want


def _rsplit_dot(text: String) -> Tuple[String, String]:
    """The text before the last dot and the text after it."""
    var at = text.rfind(".").or_else(-1)
    return (String(text[byte=:at]), String(text[byte = at + 1 :]))


def _split_dot(text: String) -> Tuple[String, String]:
    """The text before the first dot and the text after it."""
    var at = text.find(".").or_else(-1)
    return (String(text[byte=:at]), String(text[byte = at + 1 :]))


def test_the_pinned_keys_reject_a_token_of_another_key() raises:
    """The pinned verifier, made with `new`, holds the keys of `google_keys()`
    and rejects a token signed by the test key; the test verifier holds one
    key. It catches a verifier that accepts any key."""
    var identity = _token(_read("good.jwt"))
    assert_equal(GoogleIdentityVerifier.new().key_count(), len(google_keys()))
    assert_false(Bool(GoogleIdentityVerifier.new().verify(identity)))
    assert_equal(_test_key().key_count(), 1)


def test_a_token_signed_by_the_key_is_accepted_with_its_claims() raises:
    """Tokens signed by the key are accepted and read into the project, zone,
    instance id and instance name of their `google.compute_engine` claim,
    whether they name the instance of the tests, another instance, another
    project, or give the issuer without its scheme. It catches a verifier that
    rejects a good signature, reads the wrong fields, or checks the claims
    against the instance (the provider does that)."""
    var verifier = _test_key()
    assert_true(_is(_verified(verifier, _read("good.jwt")), _claims(PROJECT, "1")))
    assert_true(_is(_verified(verifier, _read("other-instance.jwt")), _claims(PROJECT, "2")))
    assert_true(_is(_verified(verifier, _read("other-project.jwt")), _claims("other-project", "1")))
    assert_true(_is(_verified(verifier, _read("bare-issuer.jwt")), _claims(PROJECT, "1")))


def test_the_signature_field_of_the_identity_is_not_read() raises:
    """The identity's own `signature` field is not read: a token is accepted
    whatever the field says. It catches a verifier that expects the signature
    apart from the token."""
    var identity = SignedIdentity(document=_read("good.jwt"), signature="not read")
    assert_true(_is(_test_key().verify(identity), _claims(PROJECT, "1")))


def test_a_token_with_a_bad_signature_is_rejected() raises:
    """A token whose signature bytes are altered, whose signature is not base64
    or is empty, whose claims changed after it was signed, or that is signed by
    a key the verifier does not hold, is rejected. It catches a verifier that
    does not check the signature against the exact header and claims."""
    var verifier = _test_key()
    var good = _read("good.jwt")
    assert_false(Bool(_verified(verifier, _read("altered-signature.jwt"))))
    var signed_and_signature = _rsplit_dot(good)
    var signed = signed_and_signature[0]
    var signature = signed_and_signature[1]
    assert_false(Bool(_verified(verifier, signed + ".!!!")))
    assert_false(Bool(_verified(verifier, signed + ".")))
    var header_and_claims = _split_dot(signed)
    var other_signed = _rsplit_dot(_read("other-instance.jwt"))[0]
    var other_claims = _split_dot(other_signed)[1]
    assert_not_equal(header_and_claims[1], other_claims)
    assert_false(Bool(_verified(verifier, header_and_claims[0] + "." + other_claims + "." + signature)))
    var stranger = GoogleIdentityVerifier.with_keys(_keys("test-key-1", List[UInt8](length=256, fill=0xFF)))
    assert_false(Bool(_verified(stranger, good)))


def test_a_signed_token_that_does_not_say_what_it_must_is_rejected() raises:
    """A correctly signed token is still rejected when its header does not say
    RS256, names no key or a key the verifier does not hold, or when its claims
    name a different issuer, none, no `google` claim, no `compute_engine`
    claim, or lack one of the four fields, or are not base64 or not JSON. It
    catches a verifier that trusts a signature without reading the algorithm,
    the key id, the issuer and the claims."""
    var verifier = _test_key()
    var cases: List[String] = [
        "hs256",
        "no-alg",
        "no-kid",
        "unknown-kid",
        "other-issuer",
        "no-issuer",
        "no-google",
        "no-compute-engine",
        "missing-claim",
        "claims-not-base64",
        "claims-not-json",
    ]
    for stem in cases:
        assert_false(Bool(_verified(verifier, _read(stem + ".jwt"))), stem)


def test_text_that_is_not_a_token_is_rejected() raises:
    """Text that is not a token is rejected: empty, no dot, one dot, a header
    that is not base64 or not JSON, and a header that is JSON but not an object
    with a key id. It catches a verifier that reads a malformed token before
    checking its shape."""
    var verifier = _test_key()
    var cases: List[String] = [
        "",
        "e30",
        "e30.e30",
        "!!!.e30.c2ln",
        "bm90IGpzb24.e30.c2ln",
        "W10.e30.c2ln",
        "e30.e30.c2ln",
        "e30.e30.e30.c2ln",
    ]
    for text in cases:
        assert_false(Bool(_verified(verifier, text)), text)


def test_the_fake_verifier_checks_its_own_signature_and_the_fields() raises:
    """The fake verifier accepts what it signed, reading the same four fields,
    and rejects a document or signature changed, a signature made with another
    key, and a document that is correctly signed but is not a JSON object with
    the four string fields (not JSON, each field missing, a field that is not a
    string, a JSON value that is not an object). It catches a document read
    without checking its fields."""
    var fake = FakeIdentityVerifier.new("test-key")
    var good = String(
        '{"project_id":"sample-project","zone":"region-one-a","instance_id":"7","instance_name":"js-host"}'
    )
    var identity = fake.sign(good)
    assert_equal(identity.document, good)
    var want = IdentityClaims(
        project_id="sample-project", zone="region-one-a", instance_id="7", instance_name="js-host"
    )
    assert_true(_is(fake.verify(identity), want))
    var changed = SignedIdentity(
        document=String(good.replace("region-one-a", "region-one-b")), signature=identity.signature
    )
    assert_false(Bool(fake.verify(changed)))
    var unsigned = SignedIdentity(document=identity.document, signature="00")
    assert_false(Bool(fake.verify(unsigned)))
    assert_false(Bool(FakeIdentityVerifier.new("other-key").verify(identity)))
    var documents: List[String] = [
        "not json",
        "[]",
        '{"zone":"region-one-a","instance_id":"7","instance_name":"js-host"}',
        '{"project_id":"sample-project","instance_id":"7","instance_name":"js-host"}',
        '{"project_id":"sample-project","zone":"region-one-a","instance_name":"js-host"}',
        '{"project_id":"sample-project","zone":"region-one-a","instance_id":"7"}',
        '{"project_id":"sample-project","zone":"region-one-a","instance_id":7,"instance_name":"js-host"}',
    ]
    for document in documents:
        assert_false(Bool(fake.verify(fake.sign(document))), document)


def _hello(name: String, instance: Optional[String], identity: String) -> Hello:
    return Hello(name=name, instance_id=instance.copy(), identity=Optional[SignedIdentity](_token(identity)))


def test_a_provider_accepts_only_the_token_of_the_instance_it_launched() raises:
    """A provider checking tokens against the test key matches the hello of the
    instance it launched when the token names that instance (project, zone, id
    and name), and refuses the token of another instance and the token of
    another project, though both are signed by the key. It catches a provider
    that trusts a signature without comparing what it says with the instance it
    launched."""
    var r = rig_checking(live(2), _test_key())
    var request = ask("verified")
    var answer = r.provider.acquire(request)
    assert_true(answer.is_accepted(), String(answer))
    var held = answer.held.value().id.copy()
    var name = name_of(SCHEDULER, "verified")
    var instances: List[Optional[String]] = [Optional[String](), Optional[String](held.as_str())]
    for instance in instances:
        var good = r.provider.verify_instance(_hello(name, instance, _read("good.jwt")))
        assert_true(Bool(good) and good.value() == held)
        assert_false(Bool(r.provider.verify_instance(_hello(name, instance, _read("other-instance.jwt")))))
        assert_false(Bool(r.provider.verify_instance(_hello(name, instance, _read("other-project.jwt")))))
        assert_false(Bool(r.provider.verify_instance(_hello(name, instance, _read("altered-signature.jwt")))))


def test_the_default_verifier_holds_the_pinned_keys() raises:
    """The default verifier holds the pinned keys, none in this release, and so
    refuses a token whatever it says. It catches a key table that drifts from
    what the module documentation says is pinned."""
    assert_equal(GoogleIdentityVerifier.new().key_count(), len(google_keys()))
    assert_equal(GoogleIdentityVerifier.new().key_count(), 0)
    assert_false(Bool(GoogleIdentityVerifier.new().verify(_token("e30.e30.c2ln"))))


def test_a_verifier_holds_one_key_for_each_pinned_key() raises:
    """A verifier made from keys holds one key for each, whatever the pinned
    table holds in this release."""
    var three = List[UInt8]()
    three.append(1)
    three.append(2)
    three.append(3)
    var one = List[UInt8]()
    one.append(4)
    var keys = List[Tuple[String, List[UInt8]]]()
    keys.append(("one", three^))
    keys.append(("two", one^))
    assert_equal(GoogleIdentityVerifier.with_keys(keys^).key_count(), 2)


def main() raises:
    test_the_pinned_keys_reject_a_token_of_another_key()
    test_a_token_signed_by_the_key_is_accepted_with_its_claims()
    test_the_signature_field_of_the_identity_is_not_read()
    test_a_token_with_a_bad_signature_is_rejected()
    test_a_signed_token_that_does_not_say_what_it_must_is_rejected()
    test_text_that_is_not_a_token_is_rejected()
    test_the_fake_verifier_checks_its_own_signature_and_the_fields()
    test_a_provider_accepts_only_the_token_of_the_instance_it_launched()
    test_the_default_verifier_holds_the_pinned_keys()
    test_a_verifier_holds_one_key_for_each_pinned_key()
    print("test_identity: PASS")
