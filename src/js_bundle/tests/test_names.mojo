# =============================================================================
# test_names.mojo: the diff id and the error of a text that is not a name.
#
# The ported test of `diff_ids_follow_the_grammar`
# (crates/js-bundle/tests/vocab.rs), with the message of the error by exact
# equality, the boundary of the length, every byte of the hex part against the
# alphabet, and the order of ids. `tree_names_follow_the_grammar` of the same
# file is ported as `test_tree_names_follow_the_grammar`, and the crate-private
# `DiffId::from_sha256` of the extractor as `DiffId.from_sha256`, held by the
# known SHA-256 of the empty text and of `abc`.
# =============================================================================

from crypto import sha256
from std.testing import assert_equal, assert_false, assert_true

from js_bundle import DiffId, FieldParseError, TreeName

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


def _tree_refusal(text: String) -> String:
    """The message `TreeName.parse` refuses `text` with; empty when accepted."""
    try:
        _ = TreeName.parse(text)
    except e:
        return String(e)
    return String("")


def test_tree_names_follow_the_grammar() raises:
    assert_equal(TreeName.MAX_LEN, 32)
    var ok = List[String]()
    ok.append("a")
    ok.append("job")
    ok.append("zig-0")
    ok.append("a0")
    ok.append(_rep("a", 32))
    for text in ok:
        assert_equal(TreeName.parse(text).as_str(), text)
    var bad = List[String]()
    bad.append("")
    bad.append("0a")
    bad.append("-a")
    bad.append("A")
    bad.append("aB")
    bad.append("a_b")
    bad.append("a b")
    bad.append("a/b")
    bad.append("\u00e9")
    bad.append(_rep("a", 33))
    for text in bad:
        assert_true(_tree_refusal(text).byte_length() > 0, text)
    assert_equal(_tree_refusal("A"), 'invalid tree name: "A"')
    assert_equal(String(TreeName.parse("job")), "job")


def test_tree_names_compare_by_text() raises:
    var a = TreeName.parse("a")
    var b = TreeName.parse("b")
    assert_true(a == TreeName.parse("a"))
    assert_true(a != b)
    assert_true(a < b)
    assert_true(b > a)
    assert_true(a <= a)
    assert_true(b >= a)


def test_a_diff_id_is_made_of_a_sha256_digest() raises:
    var empty = List[UInt8]()
    assert_equal(
        DiffId.from_sha256(sha256(Span(empty))).as_str(),
        "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    )
    var abc = List[UInt8](Span("abc".as_bytes()))
    var id = DiffId.from_sha256(sha256(Span(abc)))
    assert_equal(id.hex(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    # what it makes is a diff id as `parse` reads it
    assert_true(DiffId.parse(id.as_str()) == id)


def main() raises:
    test_diff_ids_follow_the_grammar()
    test_a_refusal_names_the_kind_and_quotes_the_text()
    test_the_prefix_must_be_whole_and_lower_case()
    test_every_byte_of_the_hex_part_is_judged_by_the_alphabet()
    test_the_hex_part_is_exactly_64_digits()
    test_ids_compare_and_order_by_text()
    test_field_parse_errors_compare_by_kind_and_text()
    test_tree_names_follow_the_grammar()
    test_tree_names_compare_by_text()
    test_a_diff_id_is_made_of_a_sha256_digest()
    print("test_names: PASS")
