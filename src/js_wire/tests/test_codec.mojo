# =============================================================================
# test_codec.mojo: the reading rules every message of the wire shares
# (codec.mojo), held to what serde_json reads for the Rust crate's derives.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue

from js_wire.codec import (
    DecodeError,
    def_strings,
    def_u64,
    opt_i32,
    opt_u64,
    parse_document,
    req_string,
    req_u64,
)


def _doc(text: String) raises -> JsonValue:
    return parse_document(text)


def _refused_u64(text: String) raises -> Bool:
    var doc = _doc(text)
    try:
        _ = req_u64(doc, "n")
    except e:
        return True
    return False


def test_a_u64_is_digits_alone() raises:
    """A `u64` member reads digits in range and refuses a fraction, an
    exponent, a sign, `-0`, a string and a value past `UInt64.MAX`."""
    assert_equal(req_u64(_doc('{"n": 18446744073709551615}'), "n"), UInt64.MAX)
    assert_true(_refused_u64('{"n": 1.0}'))
    assert_true(_refused_u64('{"n": 1e3}'))
    assert_true(_refused_u64('{"n": -1}'))
    assert_true(_refused_u64('{"n": -0}'))
    assert_true(_refused_u64('{"n": "1"}'))
    assert_true(_refused_u64('{"n": 18446744073709551616}'))


def test_a_known_member_twice_is_refused_and_an_unknown_one_is_not() raises:
    """A member the type names, given twice, is refused; one it does not
    name may repeat."""
    var message = String()
    try:
        _ = req_string(_doc('{"a": "x", "a": "y"}'), "a")
    except e:
        message = String(e)
    assert_equal(message, "duplicate field `a`")
    assert_equal(req_string(_doc('{"a": "x", "z": 1, "z": 2}'), "a"), "x")


def test_absent_null_and_default() raises:
    """An absent member with a default reads as the default, `null` there is
    refused, and an optional member reads none for both."""
    assert_equal(def_u64(_doc("{}"), "n", 7), UInt64(7))
    var refused = False
    try:
        _ = def_u64(_doc('{"n": null}'), "n")
    except e:
        refused = True
    assert_true(refused)
    assert_false(Bool(opt_u64(_doc('{"n": null}'), "n")))
    assert_false(Bool(opt_u64(_doc("{}"), "n")))
    assert_equal(len(def_strings(_doc("{}"), "s")), 0)
    var missing = String()
    try:
        _ = req_u64(_doc("{}"), "n")
    except e:
        missing = String(e)
    assert_equal(missing, "missing field `n`")


def test_a_signed_number_keeps_its_sign() raises:
    """An `i32` member reads a negative number and refuses one out of
    range."""
    assert_equal(opt_i32(_doc('{"n": -2147483648}'), "n").value(), Int32.MIN)
    var refused = False
    try:
        _ = opt_i32(_doc('{"n": 2147483648}'), "n")
    except e:
        refused = True
    assert_true(refused)


def main() raises:
    test_a_u64_is_digits_alone()
    test_a_known_member_twice_is_refused_and_an_unknown_one_is_not()
    test_absent_null_and_default()
    test_a_signed_number_keeps_its_sign()
    print("test_codec: PASS")
