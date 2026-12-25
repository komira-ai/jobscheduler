# =============================================================================
# test_size_class.mojo: `SizeClass.of_target`, which writes a build target's
# name as a label value, and the two label names.
#
# The ported cases of `a_target_is_its_words_joined_by_dots`,
# `the_class_starts_and_ends_with_a_letter_or_digit_and_a_bare_name_has_none`,
# `a_long_name_keeps_its_end_and_the_hash_of_the_whole`,
# `a_cut_at_a_separator_keeps_the_next_word_whole`, `the_hash_is_fnv1a_64` and
# `every_class_is_a_label_value` (crates/js-types/src/size_class.rs).
#
# The Rust tests call the private `fnv1a`; the port holds no such public
# name, so the test file carries its own FNV-1a (`_fnv1a`) to build the
# expected suffix of a long class, and the hash itself is held by classes
# whose suffix is written out as a constant.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    Labels,
    SIZE_CLASS_LABEL,
    SIZE_FALLBACK_LABEL,
    SizeClass,
)
from js_types.text_map import TextMap

comptime FNV_OFFSET: UInt64 = 0xCBF29CE484222325
comptime FNV_PRIME: UInt64 = 0x00000100000001B3


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _fnv1a(bytes: List[UInt8]) -> UInt64:
    var h = FNV_OFFSET
    for i in range(len(bytes)):
        h = (h ^ UInt64(bytes[i])) * FNV_PRIME
    return h


def _fnv1a_text(text: String) -> UInt64:
    var bytes = List[UInt8]()
    bytes.extend(Span(text.as_bytes()))
    return _fnv1a(bytes)


def _hex16(value: UInt64) -> String:
    """`value` as 16 lowercase hex digits."""
    var digits = String("0123456789abcdef")
    var out = String("")
    for i in range(16):
        var shift = UInt64(60 - 4 * i)
        var nibble = Int((value >> shift) & 0xF)
        out += chr(Int(digits.as_bytes()[nibble]))
    return out^


def _hash(target: String) -> UInt64:
    """The hash a long target's class ends with: of its dotted, lowered form
    (for the names these tests use, which hold no byte but letters, digits,
    `_`, `-`, `/` and `:`)."""
    var dotted = List[UInt8]()
    var b = target.as_bytes()
    for i in range(len(b)):
        var c = b[i]
        if c >= 65 and c <= 90:
            c += 32
        if c == 47 or c == 58:
            c = 46
        if c == 46 and (len(dotted) == 0 or dotted[len(dotted) - 1] == 46):
            continue
        dotted.append(c)
    while len(dotted) > 0 and dotted[len(dotted) - 1] == 46:
        _ = dotted.pop()
    return _fnv1a(dotted)


def _suffix(target: String) -> String:
    """`-` and the 16 hex digits of the hash of `target`."""
    return "-" + _hex16(_hash(target))


def _class(target: String) -> Optional[String]:
    var got = SizeClass.of_target(target)
    if got:
        return Optional[String](String(got.value().as_str()))
    return Optional[String]()


def _is(target: String, want: String) raises:
    """The class of `target` is `want`."""
    var got = _class(target)
    assert_true(Bool(got), target)
    assert_equal(got.value(), want, target)


def _none(target: String) raises:
    """`target` has no class."""
    assert_false(Bool(_class(target)), target)


def test_a_target_is_its_words_joined_by_dots() raises:
    """A target's name is written as its words joined by `.`, lowered, with
    `_` and `-` kept and the root package's empty segment gone; a separator
    is never kept, doubled or dropped, and no letter stays upper."""
    _is("root//crates/js-sched:js-sched", "root.crates.js-sched.js-sched")
    _is("cell//:name", "cell.name")
    _is("root//Foo/Bar:My_Test", "root.foo.bar.my_test")
    _is(
        "root//a:b (prelude//platforms:default#0123)",
        "root.a.b.prelude.platforms.default.0123",
    )
    _is("//pkg:" + chr(0xE9) + "t" + chr(0xE9), "pkg.t")
    _is("x", "x")


def test_the_class_starts_and_ends_with_a_letter_or_digit_and_a_bare_name_has_none() raises:
    """The class starts and ends with a letter or a digit whatever surrounds
    the name, and a name with no letter or digit has none."""
    _is("-_//:a_-", "a")
    _is("_a-", "a")
    _none("")
    _none("//:")
    _none("-_-")
    _none("...")
    _none(String(chr(0x65E5)) + chr(0x672C))


def test_a_long_name_keeps_its_end_and_the_hash_of_the_whole() raises:
    """A name of 63 bytes is kept whole and one of 64 keeps its last 46 bytes,
    `-` and the hash of the whole dotted name, 63 bytes in all; two long names
    that differ only in case or separators are one class; a cut inside a word
    starts the kept part at the next word; two long names that end alike are
    two classes."""
    var fits = "a" + _rep("b", 62)
    _is(fits, fits)
    var long = "a" + _rep("b", 63)
    var hashed = _class(long).value()
    assert_equal(hashed.byte_length(), 63)
    assert_equal(hashed, _rep("b", 46) + _suffix(long))
    var other = "c" + _rep("b", 63)
    assert_true(_class(other).value() != hashed)
    assert_equal(_class(long).value(), hashed)
    var deep = "root//" + _rep("pkg/", 20) + ":test"
    var upper = "ROOT//" + _rep("PKG:", 20) + "/TEST"
    assert_equal(_class(upper).value(), _class(deep).value())
    var kept = _class(deep).value()
    var tail = ".test" + _suffix(deep)
    assert_equal(kept, _rep("pkg.", 9) + "pkg" + tail)


def test_a_cut_at_a_separator_keeps_the_next_word_whole() raises:
    """A cut that lands on a separator starts at the next word, one that lands
    just after a separator keeps every word after it whole, and a kept part
    that starts with `-` starts after it."""
    var on = _rep("a", 30) + ":" + _rep("b", 45)
    _is(on, _rep("b", 45) + _suffix(on))
    var after = _rep("a", 29) + ":" + _rep("b", 46)
    _is(after, _rep("b", 46) + _suffix(after))
    var whole = _rep("a", 29) + ":" + _rep("b", 20) + ":" + _rep("c", 25)
    _is(whole, _rep("b", 20) + "." + _rep("c", 25) + _suffix(whole))
    var dash = _rep("a", 40) + "-" + _rep("b", 45)
    _is(dash, _rep("b", 45) + _suffix(dash))


def test_the_hash_is_fnv1a_64() raises:
    """The hash is FNV-1a of 64 bits: its value for known input is fixed, so a
    class never changes under a history already kept by it; the classes below
    end in the digits of that hash of their whole name."""
    assert_equal(_fnv1a_text(""), UInt64(0xCBF29CE484222325))
    assert_equal(_fnv1a_text("a"), UInt64(0xAF63DC4C8601EC8C))
    assert_equal(_fnv1a_text("foobar"), UInt64(0x85944171F73967E8))
    _is("a" + _rep("b", 63), _rep("b", 46) + "-16a1d065369639a6")
    _is(_rep("a", 70), _rep("a", 46) + "-505e1ef28863accb")
    _is("A--" + _rep("b", 80), _rep("b", 46) + "-bd80521a60a7c1ba")


def test_every_class_is_a_label_value() raises:
    """Every class is a value the label accepts, and reads back from the
    label set under the label's name."""
    var targets: List[String] = [
        "root//crates/js-sched:js-sched",
        "root//" + _rep("Deep/", 40) + ":t",
        _rep("a", 40) + chr(0xE9) + _rep("b", 40),
        "cell//:name",
    ]
    for i in range(len(targets)):
        var size_class = SizeClass.of_target(targets[i]).value().copy()
        var supplied = TextMap()
        _ = supplied.insert(String(SIZE_CLASS_LABEL), String(size_class.as_str()))
        var labels = Labels.from_caller(supplied)
        assert_equal(labels.get(SIZE_CLASS_LABEL).value(), size_class.as_str())


def test_the_label_names_are_size_class_and_size_fallback() raises:
    """The two label names are `size-class` and `size-fallback`."""
    assert_equal(String(SIZE_CLASS_LABEL), "size-class")
    assert_equal(String(SIZE_FALLBACK_LABEL), "size-fallback")


def test_a_cut_word_is_dropped_and_a_class_of_one_long_word_is_kept() raises:
    """When the cut falls inside a word, the kept part starts at the next
    word; when the 46 bytes are one word, nothing is dropped from them."""
    var cut = _rep("x", 30) + "/" + _rep("y", 40) + "/" + _rep("z", 10)
    _is(cut, _rep("z", 10) + "-ea0c3ebffdab80cd")
    var word = _rep("a", 40) + chr(0xE9) + _rep("b", 40)
    _is(word, _rep("b", 40) + "-b6ff2d1a5e9ac799")


def test_a_run_of_separators_is_one_dot_in_the_kept_part() raises:
    """A long name of one-letter words keeps its last 46 bytes from the first
    whole word in them, with the dots as they stand."""
    var words = _rep("a.b.", 30)
    _is(words, "b.a.b.a.b.a.b.a.b.a.b.a.b.a.b.a.b.a.b.a.b.a.b-da0e3a123fbd9289")
    var leading = _rep("-", 30) + _rep("a", 50)
    _is(leading, _rep("a", 50))


def test_non_ascii_characters_are_one_separator_and_case_is_ascii_only() raises:
    """A run of non-ASCII characters is a single `.`; `a-----b` keeps its
    dashes; the class of a name is the same however its separators are
    written."""
    _is("a" + chr(0xE9) + chr(0xE9) + chr(0x4F8B) + "b", "a.b")
    _is("a-----b", "a-----b")
    _is("A//B:C", "a.b.c")
    _is("a b", "a.b")
    _is("a.b", "a.b")
    _is("a b", String(_class("a/b").value()))
    _is("a" + _rep("/", 5) + "b", "a.b")


def test_size_classes_compare_and_order_by_text() raises:
    """Two classes of one name are equal, of different names are not, and
    classes order by their text."""
    var a = SizeClass.of_target("a").value().copy()
    var b = SizeClass.of_target("b").value().copy()
    assert_true(a == SizeClass.of_target("A").value())
    assert_false(a == b)
    assert_true(a < b)


def test_every_comparison_operator_of_a_class_follows_its_text() raises:
    """`!=`, `<=`, `>` and `>=` of classes agree with the order of the text."""
    var a = SizeClass.of_target("a").value().copy()
    var b = SizeClass.of_target("b").value().copy()
    assert_true(a != b)
    assert_true(a <= b)
    assert_true(b > a)
    assert_true(b >= b)
    assert_false(a >= b)


def main() raises:
    test_a_target_is_its_words_joined_by_dots()
    test_the_class_starts_and_ends_with_a_letter_or_digit_and_a_bare_name_has_none()
    test_a_long_name_keeps_its_end_and_the_hash_of_the_whole()
    test_a_cut_at_a_separator_keeps_the_next_word_whole()
    test_the_hash_is_fnv1a_64()
    test_every_class_is_a_label_value()
    test_the_label_names_are_size_class_and_size_fallback()
    test_a_cut_word_is_dropped_and_a_class_of_one_long_word_is_kept()
    test_a_run_of_separators_is_one_dot_in_the_kept_part()
    test_non_ascii_characters_are_one_separator_and_case_is_ascii_only()
    test_size_classes_compare_and_order_by_text()
    test_every_comparison_operator_of_a_class_follows_its_text()
    print("test_size_class: PASS")
