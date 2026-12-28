# =============================================================================
# test_names.mojo: the diff id and the error of a text that is not a name.
#
# The ported test of `diff_ids_follow_the_grammar`
# (crates/js-bundle/tests/vocab.rs), with the message of the error by exact
# equality, the boundary of the length, every byte of the hex part against the
# alphabet, and the order of ids. `tree_names_follow_the_grammar` of the same
# file stays for step J33 (`TreeName`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle import DiffId, FieldParseError

comptime _HEX16 = "0123456789abcdef"


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _refusal(text: String) -> String:
    """The message `DiffId.parse` refuses `text` with; empty when accepted."""
    try:
        _ = DiffId.parse(text)
    except e:
        return String(e)
    return String("")


def test_diff_ids_follow_the_grammar() raises:
    var ok = "sha256:" + _rep(_HEX16, 4)
    var id = DiffId.parse(ok)
    assert_equal(id.as_str(), ok)
    assert_equal(id.hex(), _rep(_HEX16, 4))
    assert_equal(String(id), ok)
    var hex = _rep("a", 64)
    var bad = List[String]()
    bad.append("")
    bad.append(hex)
    bad.append("sha512:" + hex)
    bad.append("sha256:" + _rep("a", 63))
    bad.append("sha256:" + _rep("a", 65))
    bad.append("sha256:" + _rep("A", 64))
    bad.append("sha256:" + _rep("a", 63) + "g")
    for text in bad:
        assert_true(_refusal(text).byte_length() > 0, text)


def test_a_refusal_names_the_kind_and_quotes_the_text() raises:
    assert_equal(_refusal("nope"), 'invalid diff id: "nope"')
    assert_equal(_refusal(""), 'invalid diff id: ""')
    assert_equal(_refusal('a"b\\c\n\t\r'), 'invalid diff id: "a\\"b\\\\c\\n\\t\\r"')
    assert_equal(_refusal(String("a") + chr(0) + chr(1) + chr(0x7F)), 'invalid diff id: "a\\0\\u{1}\\u{7f}"')
    assert_equal(_refusal("caf\u00e9"), 'invalid diff id: "caf\u00e9"')
    assert_equal(_refusal("\x1f"), 'invalid diff id: "\\u{1f}"')


def test_the_prefix_must_be_whole_and_lower_case() raises:
    var hex = _rep("b", 64)
    assert_equal(_refusal("SHA256:" + hex), 'invalid diff id: "SHA256:' + hex + '"')
    assert_equal(_refusal("sha256" + hex + "::"), 'invalid diff id: "sha256' + hex + '::"')
    assert_equal(_refusal("sha256 " + hex), 'invalid diff id: "sha256 ' + hex + '"')
    assert_equal(_refusal("sha256:sha256:" + hex), 'invalid diff id: "sha256:sha256:' + hex + '"')


def test_every_byte_of_the_hex_part_is_judged_by_the_alphabet() raises:
    for code in range(0, 128):
        var c = chr(code)
        var text = "sha256:" + _rep("0", 63) + c
        var in_alphabet = (code >= ord("0") and code <= ord("9")) or (code >= ord("a") and code <= ord("f"))
        assert_equal(_refusal(text).byte_length() == 0, in_alphabet, String("byte ", code))
    assert_true(_refusal("sha256:" + _rep("0", 63) + "\u00e9").byte_length() > 0)
    assert_true(_refusal("sha256:" + _rep("0", 62) + "\u00e9").byte_length() > 0)


def test_the_hex_part_is_exactly_64_digits() raises:
    for n in range(0, 70):
        assert_equal(_refusal("sha256:" + _rep("c", n)).byte_length() == 0, n == 64, String(n))


def test_ids_compare_and_order_by_text() raises:
    var a = DiffId.parse("sha256:" + _rep("a", 64))
    var a2 = DiffId.parse("sha256:" + _rep("a", 64))
    var b = DiffId.parse("sha256:" + _rep("b", 64))
    assert_true(a == a2)
    assert_false(a != a2)
    assert_true(a != b)
    assert_false(a == b)
    assert_true(a < b)
    assert_true(a <= b)
    assert_true(a <= a2)
    assert_true(b > a)
    assert_true(b >= a)
    assert_true(a >= a2)
    assert_false(b < a)
    assert_false(a > b)


def test_field_parse_errors_compare_by_kind_and_text() raises:
    var e = FieldParseError("version", "1")
    assert_true(e == FieldParseError("version", "1"))
    assert_true(e != FieldParseError("version", "2"))
    assert_true(e != FieldParseError("diff id", "1"))
    assert_false(e != FieldParseError("version", "1"))
    assert_equal(e.what, "version")
    assert_equal(e.text, "1")
    assert_equal(String(e), 'invalid version: "1"')


def main() raises:
    test_diff_ids_follow_the_grammar()
    test_a_refusal_names_the_kind_and_quotes_the_text()
    test_the_prefix_must_be_whole_and_lower_case()
    test_every_byte_of_the_hex_part_is_judged_by_the_alphabet()
    test_the_hex_part_is_exactly_64_digits()
    test_ids_compare_and_order_by_text()
    test_field_parse_errors_compare_by_kind_and_text()
    print("test_names: PASS")
