# Ported from the inline test of crates/js-registry/src/credential.rs, with
# Mojo-only cases for host certificates and bindings.

from std.testing import assert_equal, assert_false, assert_true

from js_registry import Binding, Credential
from js_types import HostId
from js_wire import Taint


# (ported)
def test_a_credential_round_trips_through_hex_and_nothing_else_parses() raises:
    var credential = Credential.of_token("a-join-token-of-some-length-0123456789")
    var text = credential.to_hex()
    assert_equal(text.byte_length(), 64)
    assert_true(text == text.lower())
    var back = Credential.from_hex(text)
    assert_true(Bool(back))
    assert_true(back.value() == credential)
    assert_false(Bool(Credential.from_hex(String(text[byte=1:]))))
    assert_false(Bool(Credential.from_hex(text + "0")))
    assert_false(Bool(Credential.from_hex(text.upper())))
    assert_false(Bool(Credential.from_hex("g" + String(text[byte=1:]))))
    assert_false(Bool(Credential.from_hex(String(text[byte=0:63]) + "g")))
    assert_false(Bool(Credential.from_hex("")))


def test_a_host_certificate_credential_differs_from_a_token_and_per_host() raises:
    var a = Credential.of_host_certificate(HostId.new("a"))
    var b = Credential.of_host_certificate(HostId.new("b"))
    assert_true(a == Credential.of_host_certificate(HostId.new("a")))
    assert_true(a != b)
    assert_true(a != Credential.of_token("a"))


def test_a_binding_admits_its_credential_and_instance_only() raises:
    var binding = Binding(Credential.of_token("t"), None)
    assert_true(binding.admits(Credential.of_token("t"), None))
    assert_false(binding.admits(Credential.of_token("u"), None))
    assert_true(binding.credential() == Credential.of_token("t"))
    assert_false(Bool(binding.instance()))


def test_a_binding_keeps_its_taint_and_cordon() raises:
    var taint = Taint(String("residue"), Optional[String](), Optional[String]())
    var binding = Binding(Credential.of_token("t"), None).with_taint(Optional[Taint](taint^)).with_cordon(Optional[UInt64](5))
    assert_equal(binding.taint().value().reason, "residue")
    assert_equal(binding.cordon_until_ms().value(), UInt64(5))
    var plain = Binding(Credential.of_token("t"), None)
    assert_false(Bool(plain.taint()))
    assert_false(Bool(plain.cordon_until_ms()))
    assert_true(binding != plain)
    assert_true(plain == Binding(Credential.of_token("t"), None))


def main() raises:
    test_a_credential_round_trips_through_hex_and_nothing_else_parses()
    test_a_host_certificate_credential_differs_from_a_token_and_per_host()
    test_a_binding_admits_its_credential_and_instance_only()
    test_a_binding_keeps_its_taint_and_cordon()
    print("test_credential: PASS")
