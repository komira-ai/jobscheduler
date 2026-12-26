# =============================================================================
# test_identity.mojo: the signed identity of a hello: its wire form, its
# bounds (identity.mojo).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue

from js_wire.check import At
from js_wire.codec import DecodeError, begin_object, end_object, parse_document, put_string, text_of
from js_wire.error import Rule, ValidationError
from js_wire.identity import SignedIdentity, check_identity, opt_identity, put_opt_identity
from js_wire.limits import MAX_IDENTITY_DOCUMENT_LEN, MAX_IDENTITY_SIGNATURE_LEN
from js_wire.refusal import INVALID_HELLO


def refused(document: String, signature: String) -> ValidationError:
    try:
        check_identity(At("identity", INVALID_HELLO), SignedIdentity(document.copy(), signature.copy()))
    except e:
        return e
    return ValidationError("", Rule.Empty, "accepted")


def expect_refused(document: String, signature: String, field: String, rule: Rule) raises:
    var e = refused(document, signature)
    assert_equal(String(e.field), field)
    assert_true(e.rule == rule, field + ": " + String(e.rule))
    assert_equal(e.code, INVALID_HELLO)


def test_the_identity_wire_form() raises:
    """An identity writes as the object `{"document", "signature"}` with both
    texts as given (a document over several lines, an empty signature) and
    reads back the same."""
    var sent = SignedIdentity('{\n  "instanceId" : "i-0abc"\n}', "")
    var buf = List[UInt8]()
    sent.write_json(buf)
    assert_equal(text_of(buf), '{"document":"{\\n  \\"instanceId\\" : \\"i-0abc\\"\\n}","signature":""}')
    assert_true(SignedIdentity.from_json(parse_document(text_of(buf))) == sent)
    assert_false(SignedIdentity.from_json(parse_document(text_of(buf))) != sent)
    assert_true(SignedIdentity.from_json(parse_document('{"signature":"s","document":"d","x":1}')) == SignedIdentity("d", "s"))


def test_a_malformed_identity_does_not_decode() raises:
    """An identity without its `signature` or `document`, whose fields are not
    texts, or that is not an object is a decode error, not an identity made
    up of defaults; an absent or `null` identity member is none."""
    for bad in ['{"document":"d"}', '{"signature":"s"}', '{"document":1,"signature":"s"}', '"d"', "[]"]:
        var got = False
        try:
            _ = SignedIdentity.from_json(parse_document(bad))
        except e:
            got = True
        assert_true(got, bad)
        var member = False
        try:
            _ = opt_identity(parse_document('{"identity":' + bad + "}"), "identity")
        except e:
            member = True
        assert_true(member, bad)
    assert_false(Bool(opt_identity(parse_document("{}"), "identity")))
    assert_false(Bool(opt_identity(parse_document('{"identity":null}'), "identity")))
    var got = opt_identity(parse_document('{"identity":{"document":"d","signature":"s"}}'), "identity")
    assert_true(got.value() == SignedIdentity("d", "s"))


def test_an_identity_member_is_left_out_when_none() raises:
    """A hello's identity member is written when present and left out when
    none."""
    var buf = List[UInt8]()
    var sep = begin_object(buf)
    put_opt_identity(buf, sep, "identity", None)
    end_object(buf)
    assert_equal(text_of(buf), "{}")
    buf = List[UInt8]()
    sep = begin_object(buf)
    put_string(buf, sep, "a", "b")
    put_opt_identity(buf, sep, "identity", Optional[SignedIdentity](SignedIdentity("d", "s")))
    end_object(buf)
    assert_equal(text_of(buf), '{"a":"b","identity":{"document":"d","signature":"s"}}')


def test_an_identity_is_held_to_its_bounds() raises:
    """A document of one byte and one at `MAX_IDENTITY_DOCUMENT_LEN`, an empty
    signature and one at `MAX_IDENTITY_SIGNATURE_LEN`, and texts with line
    breaks are accepted; an empty document and either text one byte over its
    cap are refused naming the field."""
    var document = String("d") * MAX_IDENTITY_DOCUMENT_LEN
    var signature = String("s") * MAX_IDENTITY_SIGNATURE_LEN
    check_identity(At("identity", INVALID_HELLO), SignedIdentity("d", ""))
    check_identity(At("identity", INVALID_HELLO), SignedIdentity(document.copy(), signature.copy()))
    check_identity(At("identity", INVALID_HELLO), SignedIdentity('{\n\t"a": 1\n}\n', "c2ln\nbmF0dXJl\n"))
    expect_refused("", "", "identity.document", Rule.Empty)
    expect_refused(document + "d", "", "identity.document", Rule.TooLong)
    expect_refused("d", signature + "s", "identity.signature", Rule.TooLong)


def main() raises:
    test_the_identity_wire_form()
    test_a_malformed_identity_does_not_decode()
    test_an_identity_member_is_left_out_when_none()
    test_an_identity_is_held_to_its_bounds()
    print("test_identity: PASS")
