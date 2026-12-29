# =============================================================================
# test_key.mojo: the grammar of a profile key.
#
# The port of the tests of crates/js-usage/src/key.rs:
# the_grammar_admits_only_lowercase_names_of_1_to_128_bytes,
# a_name_starts_with_a_digit_or_a_lowercase_letter and
# a_key_prints_as_its_name_and_orders_by_it.
#
# Catches: a grammar that lets a path separator, dot-dot trick, uppercase or
# percent escape through, one that refuses the legal edge lengths, and a name
# such as `..` or `-rf` that a path or a flag would misread.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_usage import BadKey, MAX_KEY_LEN, ProfileKey


def _refused(text: String) -> Optional[BadKey]:
    """Why `text` is not a key, or empty when it is one."""
    try:
        _ = ProfileKey.parse(text)
    except e:
        return Optional[BadKey](e)
    return Optional[BadKey]()


def _says(text: String, why: BadKey) -> Bool:
    var found = _refused(text)
    return Bool(found) and found.value() == why


def _repeat(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def test_the_grammar_admits_only_lowercase_names_of_1_to_128_bytes() raises:  # (ported)
    assert_equal(MAX_KEY_LEN, 128)
    var ok = List[String]()
    ok.append("a")
    ok.append("0")
    ok.append("x.y_z-9")
    ok.append("a..")
    ok.append(_repeat("a", 128))
    for i in range(len(ok)):
        assert_equal(ProfileKey.parse(ok[i]).as_str(), ok[i])
    assert_true(_says("", BadKey.Length))
    assert_true(_says(_repeat("a", 129), BadKey.Length))
    var bytes = List[String]()
    bytes.append("a/b")
    bytes.append("a b")
    bytes.append("aA")
    bytes.append("a%2e")
    bytes.append("aé")
    bytes.append("a\n")
    bytes.append("a:b")
    bytes.append("a*")
    for i in range(len(bytes)):
        assert_true(_says(bytes[i], BadKey.Byte), bytes[i])
    var firsts = List[String]()
    firsts.append("A")
    firsts.append("%2e")
    firsts.append("é")
    firsts.append("/a")
    firsts.append(" a")
    for i in range(len(firsts)):
        assert_true(_says(firsts[i], BadKey.First), firsts[i])


def test_a_name_starts_with_a_digit_or_a_lowercase_letter() raises:  # (ported)
    var bad = List[String]()
    bad.append(".")
    bad.append("..")
    bad.append(".a")
    bad.append("_a")
    bad.append("-a")
    bad.append("-")
    for i in range(len(bad)):
        assert_true(_says(bad[i], BadKey.First), bad[i])
    assert_true(_says("-A", BadKey.First))
    assert_true(_says("aA", BadKey.Byte))
    assert_true("starts" in String(BadKey.First))


def test_a_key_prints_as_its_name_and_orders_by_it() raises:  # (ported)
    var a = ProfileKey.parse("a")
    var b = ProfileKey.parse("b")
    assert_equal(String(a), "a")
    assert_true(a < b)
    assert_true(a <= b)
    assert_true(b > a)
    assert_true(b >= a)
    assert_true(a != b)
    assert_true(a == ProfileKey.parse("a"))
    assert_equal(String(BadKey.Length), "a profile key is 1 to 128 bytes")
    assert_true("only" in String(BadKey.Byte))


def test_a_name_longer_than_another_with_the_same_start_orders_after_it() raises:
    """Keys order bytewise by their text: the shorter prefix is the smaller, and a
    digit is before a letter."""
    assert_true(ProfileKey.parse("ab") < ProfileKey.parse("abc"))
    assert_true(ProfileKey.parse("9") < ProfileKey.parse("a"))
    assert_false(ProfileKey.parse("b") < ProfileKey.parse("a"))


def main() raises:
    test_the_grammar_admits_only_lowercase_names_of_1_to_128_bytes()
    test_a_name_starts_with_a_digit_or_a_lowercase_letter()
    test_a_key_prints_as_its_name_and_orders_by_it()
    test_a_name_longer_than_another_with_the_same_start_orders_after_it()
    print("test_key: PASS")
