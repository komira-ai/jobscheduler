# =============================================================================
# test_start_classes.mojo: `StartKind`, `EgressClass` and `PrincipalClass`.
#
# The port of the parts of crates/js-agent-wire/tests/start_classes.rs that need
# no `JobStartSpec`, and of the serde form of `StartKind` (kind.rs): each is its
# own text on the wire, and any other text is a decode error, so an agent never
# runs a job with a list, a class or a kind it did not name.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.class_ import EGRESS_TARGET_CAPABILITY, EgressClass, PrincipalClass
from js_wire.codec import DecodeError, parse_document, text_of
from js_wire.kind import StartKind


def _kind_text(kind: StartKind) -> String:
    var buf = List[UInt8]()
    kind.write_json(buf)
    return text_of(buf)


def _egress_text(c: EgressClass) -> String:
    var buf = List[UInt8]()
    c.write_json(buf)
    return text_of(buf)


def _principal_text(c: PrincipalClass) -> String:
    var buf = List[UInt8]()
    c.write_json(buf)
    return text_of(buf)


def _kind_refused(text: String) raises -> Bool:
    try:
        _ = StartKind.from_json(parse_document(text))
    except e:
        return True
    return False


def _egress_refused(text: String) raises -> Bool:
    try:
        _ = EgressClass.from_json(parse_document(text))
    except e:
        return True
    return False


def _principal_refused(text: String) raises -> Bool:
    try:
        _ = PrincipalClass.from_json(parse_document(text))
    except e:
        return True
    return False


def test_the_classes_encode_their_names_and_read_back() raises:
    """`target`, `trusted` and `untrusted` are each written as their
    kebab-case text, read back to themselves, and the capability a host
    reports the egress class under is `egress-target`."""
    assert_equal(_egress_text(EgressClass.Target), '"target"')
    assert_equal(_principal_text(PrincipalClass.Trusted), '"trusted"')
    assert_equal(_principal_text(PrincipalClass.Untrusted), '"untrusted"')
    assert_true(EgressClass.from_json(parse_document('"target"')) == EgressClass.Target)
    assert_true(PrincipalClass.from_json(parse_document('"trusted"')) == PrincipalClass.Trusted)
    assert_true(PrincipalClass.from_json(parse_document('"untrusted"')) == PrincipalClass.Untrusted)
    assert_equal(String(EGRESS_TARGET_CAPABILITY), "egress-target")
    assert_equal(String(EgressClass.Target.name()), "target")
    assert_equal(String(PrincipalClass.Trusted.name()), "trusted")
    assert_equal(String(PrincipalClass.Untrusted.name()), "untrusted")


def test_a_class_this_version_does_not_know_fails_to_decode() raises:
    """A value of either class this version does not know, an empty text, a
    text of another case and a value that is not a string all fail to decode,
    and the refusal names the text."""
    assert_true(_egress_refused('"open"'))
    assert_true(_egress_refused('""'))
    assert_true(_egress_refused('"Target"'))
    assert_true(_egress_refused("1"))
    assert_true(_egress_refused("null"))
    assert_true(_principal_refused('"admin"'))
    assert_true(_principal_refused('""'))
    assert_true(_principal_refused('"Trusted"'))
    assert_true(_principal_refused("true"))
    var message = String()
    try:
        _ = PrincipalClass.from_json(parse_document('"admin"'))
    except e:
        message = String(e)
    assert_equal(message, "unknown variant `admin` for `PrincipalClass`")


def test_the_classes_compare_and_print() raises:
    """Two values of a class are equal only when they are the same value, and
    each prints its Rust `Debug` name."""
    assert_true(EgressClass.Target == EgressClass.Target)
    assert_false(EgressClass.Target != EgressClass.Target)
    assert_true(PrincipalClass.Trusted != PrincipalClass.Untrusted)
    assert_false(PrincipalClass.Trusted == PrincipalClass.Untrusted)
    assert_equal(String(EgressClass.Target), "Target")
    assert_equal(String(PrincipalClass.Trusted), "Trusted")
    assert_equal(String(PrincipalClass.Untrusted), "Untrusted")


def test_a_start_kind_is_its_snake_case_text() raises:
    """`action` and `vm` are the two kinds: each is written as its text and
    read back, the default is `Action`, and only `Action` is left out of a
    start."""
    assert_equal(_kind_text(StartKind.Action), '"action"')
    assert_equal(_kind_text(StartKind.Vm), '"vm"')
    assert_true(StartKind.from_json(parse_document('"action"')) == StartKind.Action)
    assert_true(StartKind.from_json(parse_document('"vm"')) == StartKind.Vm)
    assert_true(StartKind.default() == StartKind.Action)
    assert_true(StartKind.Action.is_action())
    assert_false(StartKind.Vm.is_action())
    assert_equal(String(StartKind.Action.name()), "action")
    assert_equal(String(StartKind.Vm.name()), "vm")


def test_an_unknown_start_kind_is_a_decode_error() raises:
    """A kind this version does not know, an empty text, a text of another
    case and a value that is not a string are decode errors, so an agent never
    runs a start in something it cannot name."""
    assert_true(_kind_refused('"container"'))
    assert_true(_kind_refused('""'))
    assert_true(_kind_refused('"Vm"'))
    assert_true(_kind_refused("0"))
    assert_true(_kind_refused("null"))
    var message = String()
    try:
        _ = StartKind.from_json(parse_document('"container"'))
    except e:
        message = String(e)
    assert_equal(message, "unknown variant `container` for `StartKind`")


def test_a_start_kind_compares_and_prints() raises:
    """Two kinds are equal only when they are the same kind, and each prints
    its Rust `Debug` name."""
    assert_true(StartKind.Vm == StartKind.Vm)
    assert_false(StartKind.Vm != StartKind.Vm)
    assert_true(StartKind.Vm != StartKind.Action)
    assert_false(StartKind.Vm == StartKind.Action)
    assert_equal(String(StartKind.Action), "Action")
    assert_equal(String(StartKind.Vm), "Vm")


def main() raises:
    test_the_classes_encode_their_names_and_read_back()
    test_a_class_this_version_does_not_know_fails_to_decode()
    test_the_classes_compare_and_print()
    test_a_start_kind_is_its_snake_case_text()
    test_an_unknown_start_kind_is_a_decode_error()
    test_a_start_kind_compares_and_prints()
    print("test_start_classes: PASS")
