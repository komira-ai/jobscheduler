# =============================================================================
# test_history_key.mojo: `HistoryKey`, the key a job's usage history is kept
# under, and the two faults of a text that is not one.
#
# The ported cases of
# `a_printable_key_of_1_to_512_bytes_is_kept_as_it_is`,
# `an_empty_or_long_key_or_one_with_a_control_or_non_ascii_byte_is_refused`
# and `each_fault_has_its_code_and_message`
# (crates/js-types/src/history_key.rs), with the boundary bytes of the
# printable range (0x1f, 0x20, 0x7e, 0x7f) and of the length.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import HistoryKey, HistoryKeyError, MAX_HISTORY_KEY_LEN


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _fault(text: String) -> Optional[HistoryKeyError]:
    """The fault `HistoryKey.parse` refuses `text` with, or None."""
    try:
        _ = HistoryKey.parse(text)
    except e:
        return Optional[HistoryKeyError](e.copy())
    return Optional[HistoryKeyError]()


def test_a_printable_key_of_1_to_512_bytes_is_kept_as_it_is() raises:
    """A build target's full path with its action kind is kept byte for byte,
    at every length from 1 to the bound, with every printable byte."""
    var printable = String("")
    for c in range(0x20, 0x7F):
        printable += chr(c)
    var cut = _rep("src/", 50)  # 200 bytes of a long target path
    var longest = _rep("x", MAX_HISTORY_KEY_LEN)
    var keys: List[String] = [
        "a",
        " ",
        "komira//src/json:json mojo_compile",
        printable,
        cut,
        longest,
    ]
    for i in range(len(keys)):
        assert_equal(HistoryKey.parse(keys[i]).as_str(), keys[i])
    assert_equal(MAX_HISTORY_KEY_LEN, 512)
    assert_equal(printable.byte_length(), 95)


def test_an_empty_or_long_key_or_one_with_a_control_or_non_ascii_byte_is_refused() raises:
    """An empty key and one a byte over the bound are refused as `Length`,
    also when the long one holds a bad byte too; a line break, a tab, NUL,
    DEL, a unit separator and a non-ASCII letter are refused as `Byte`."""
    var over = _rep("x", MAX_HISTORY_KEY_LEN + 1)
    assert_true(_fault("").value() == HistoryKeyError.Length)
    assert_true(_fault(over).value() == HistoryKeyError.Length)
    assert_true(_fault(over + "\n").value() == HistoryKeyError.Length)
    var bad: List[String] = [
        "two\nlines",
        "tab\there",
        "nul" + chr(0),
        "del" + chr(0x7F),
        "us" + chr(0x1F),
        String(chr(0xE9)),
    ]
    for i in range(len(bad)):
        assert_true(_fault(bad[i]).value() == HistoryKeyError.Byte, bad[i])


def test_each_fault_has_its_code_and_message() raises:
    """Each fault has its own code word and its exact message."""
    assert_equal(HistoryKeyError.Length.code(), "bad-length")
    assert_equal(HistoryKeyError.Byte.code(), "not-printable-ascii")
    assert_equal(String(HistoryKeyError.Length), "a history key is 1 to 512 bytes")
    assert_equal(
        String(HistoryKeyError.Byte),
        "a history key holds only printable ASCII (0x20 to 0x7e)",
    )


def test_the_printable_range_ends_at_0x20_and_0x7e() raises:
    """0x20 and 0x7e are kept as a one-byte key; 0x1f and 0x7f next to them
    are refused."""
    assert_false(Bool(_fault(String(chr(0x20)))))
    assert_false(Bool(_fault(String(chr(0x7E)))))
    assert_true(_fault(String(chr(0x1F))).value() == HistoryKeyError.Byte)
    assert_true(_fault(String(chr(0x7F))).value() == HistoryKeyError.Byte)
    assert_true(_fault(String(chr(0x80))).value() == HistoryKeyError.Byte)


def test_the_length_bound_is_counted_in_bytes() raises:
    """512 bytes are kept and 513 are refused; a non-ASCII character of two
    bytes after 511 ASCII bytes makes 513 and is refused as `Length`, and 256
    of them (512 bytes) are refused as `Byte`."""
    assert_false(Bool(_fault(_rep("k", 512))))
    assert_true(_fault(_rep("k", 513)).value() == HistoryKeyError.Length)
    assert_true(_fault(_rep("k", 511) + chr(0xE9)).value() == HistoryKeyError.Length)
    assert_true(_fault(_rep(String(chr(0xE9)), 256)).value() == HistoryKeyError.Byte)


def test_faults_are_told_apart_and_keys_compare_by_text() raises:
    """The two faults are not equal; keys with the same text are equal and
    order by their text."""
    assert_false(HistoryKeyError.Length == HistoryKeyError.Byte)
    assert_true(HistoryKeyError.Byte == HistoryKeyError.Byte)
    assert_true(HistoryKey.parse("a b") == HistoryKey.parse("a b"))
    assert_false(HistoryKey.parse("a b") == HistoryKey.parse("a c"))
    assert_true(HistoryKey.parse("a") < HistoryKey.parse("b"))


def test_every_comparison_operator_of_a_key_follows_its_text() raises:
    """`!=`, `<=`, `>` and `>=` of keys agree with the order of the text."""
    assert_true(HistoryKey.parse("a") != HistoryKey.parse("b"))
    assert_true(HistoryKey.parse("a") <= HistoryKey.parse("b"))
    assert_true(HistoryKey.parse("b") > HistoryKey.parse("a"))
    assert_true(HistoryKey.parse("b") >= HistoryKey.parse("b"))
    assert_false(HistoryKey.parse("a") >= HistoryKey.parse("b"))


def main() raises:
    test_a_printable_key_of_1_to_512_bytes_is_kept_as_it_is()
    test_an_empty_or_long_key_or_one_with_a_control_or_non_ascii_byte_is_refused()
    test_each_fault_has_its_code_and_message()
    test_the_printable_range_ends_at_0x20_and_0x7e()
    test_the_length_bound_is_counted_in_bytes()
    test_faults_are_told_apart_and_keys_compare_by_text()
    test_every_comparison_operator_of_a_key_follows_its_text()
    print("test_history_key: PASS")
