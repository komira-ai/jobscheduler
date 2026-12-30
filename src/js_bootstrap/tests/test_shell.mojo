# =============================================================================
# test_shell.mojo: the quoting of every value that reaches the script.
#
# The port of the three inline tests of crates/js-lease-server/src/bootstrap/shell.rs:
#   - a_word_is_quoted_unless_it_is_plain
#   - a_unit_value_escapes_what_systemd_expands
#   - a_digest_is_lowercase_hex
# every assertion kept. Added: a word of one character per plain class, a word
# with a byte outside ASCII (quoted), a quote at the ends of a word, and the
# digest of all zero bytes (zero-padded). Nothing of the Rust tests is left out.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bootstrap import hex, single_quoted, unit_quoted, word


def _digest(byte: UInt8) -> List[UInt8]:
    """A SHA-256 of 32 copies of `byte`."""
    var out = List[UInt8]()
    for _ in range(32):
        out.append(byte)
    return out^


def test_a_word_is_quoted_unless_it_is_plain() raises:
    """Asserts that a word with only plain characters stays bare, that an empty
    word and one with a space, a quote, a glob, a `$`, a newline or a `;` is
    quoted, and that a single quote inside is closed, escaped and reopened.
    Catches a word that reaches the script unquoted and adds shell syntax."""
    assert_equal(
        word("--state=/var/lib/x_y@1.2,3:4+5%6-7"),
        "--state=/var/lib/x_y@1.2,3:4+5%6-7",
    )
    assert_equal(word(""), "''")
    var odd = List[String]()
    odd.append("a b")
    odd.append("a*b")
    odd.append("$HOME")
    odd.append("a\nb")
    odd.append("a;b")
    odd.append("it's")
    odd.append("`x`")
    odd.append("~")
    for i in range(len(odd)):
        assert_true(word(odd[i]).startswith("'"), odd[i])
    assert_equal(word("it's"), "'it'\\''s'")
    assert_equal(single_quoted("plain"), "'plain'")


def test_a_word_of_each_plain_class_stays_bare() raises:
    """Asserts that one character of each plain class (lower case, upper case,
    digit, and each of `_ @ % + = : , . / -`) is a bare word. Catches a plain
    class dropped from the rule, which would quote a flag or a path."""
    var plain = List[String]()
    plain.append("a")
    plain.append("Z")
    plain.append("7")
    plain.append("_")
    plain.append("@")
    plain.append("%")
    plain.append("+")
    plain.append("=")
    plain.append(":")
    plain.append(",")
    plain.append(".")
    plain.append("/")
    plain.append("-")
    for i in range(len(plain)):
        assert_equal(word(plain[i]), plain[i])


def test_a_word_with_other_characters_is_quoted() raises:
    """Asserts that a byte outside ASCII, a tab, a double quote, a backslash,
    `!`, `#`, `&`, `(`, `<`, `>`, `?`, `[`, `{`, `|` and `^` each make the word
    quoted whole. Catches a plain class wider than the shell's."""
    var odd = List[String]()
    odd.append("café")
    odd.append("a\tb")
    odd.append("a\"b")
    odd.append("a\\b")
    odd.append("a!b")
    odd.append("a#b")
    odd.append("a&b")
    odd.append("a(b")
    odd.append("a<b")
    odd.append("a>b")
    odd.append("a?b")
    odd.append("a[b")
    odd.append("a{b")
    odd.append("a|b")
    odd.append("a^b")
    for i in range(len(odd)):
        assert_equal(word(odd[i]), "'" + odd[i] + "'")


def test_a_quote_at_the_ends_of_a_word_is_escaped() raises:
    """Asserts that a word that is one quote, and one that starts and ends with
    a quote, are closed, escaped and reopened at each quote. Catches an escape
    that handles only a quote inside the word."""
    assert_equal(single_quoted("'"), "''\\'''")
    assert_equal(single_quoted("'a'"), "''\\''a'\\'''")
    assert_equal(word("'"), "''\\'''")
    assert_equal(single_quoted(""), "''")


def test_a_unit_value_escapes_what_systemd_expands() raises:
    """Asserts that a unit value escapes the four characters systemd expands
    and keeps the rest. Catches a unit value in which a scheduler URL expands
    a specifier or a variable, or adds an argument."""
    assert_equal(
        unit_quoted("a\\b\"c%d$e f"), "\"a\\\\b\\\"c%%d$$e f\""
    )
    assert_equal(unit_quoted(""), "\"\"")


def test_a_digest_is_lowercase_hex() raises:
    """Asserts that a digest is 64 lowercase hex digits, two per byte,
    zero-padded. Catches a digest printed with upper case, without padding or
    with a byte missing."""
    var digest = _digest(0xAB)
    digest[0] = 0x01
    digest[31] = 0xF0
    var text = hex(digest)
    assert_equal(text.byte_length(), 64)
    assert_true(text.startswith("01abab"))
    assert_true(text.endswith("abf0"))


def test_a_digest_of_zero_bytes_is_64_zero_digits() raises:
    """Asserts that a digest of zero bytes is 64 zeros: every byte is padded to
    two digits. Catches a digest that prints a small byte as one digit."""
    assert_equal(hex(_digest(0)), "0" * 64)
    assert_equal(hex(_digest(0x0F)), "0f" * 32)


def main() raises:
    test_a_word_is_quoted_unless_it_is_plain()
    test_a_word_of_each_plain_class_stays_bare()
    test_a_word_with_other_characters_is_quoted()
    test_a_quote_at_the_ends_of_a_word_is_escaped()
    test_a_unit_value_escapes_what_systemd_expands()
    test_a_digest_is_lowercase_hex()
    test_a_digest_of_zero_bytes_is_64_zero_digits()
