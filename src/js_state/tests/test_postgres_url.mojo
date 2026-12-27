# =============================================================================
# test_postgres_url.mojo: the pieces of a `postgres://` URL
# (`js_state.postgres.url`): percent-decoding in either case of the hex digits
# and the lossy UTF-8 of a decoded value, an IPv6 host in brackets, and the
# digits of a port. No test here starts a server or opens a connection.
#
# The Rust crate hands the decoded bytes to `String::from_utf8_lossy`; this
# port replaces each byte that does not start a well-formed sequence (see the
# banner of url.mojo). A test pins the whole text where the bytes are
# well-formed or a single byte is wrong, and only what must hold either way
# (no byte of the input is kept, what follows the break is read again) where
# a sequence is cut short.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state.postgres.url import host_port, parse_port, percent_decode


def _bad() -> String:
    """The replacement character U+FFFD."""
    return chr(0xFFFD)


def _all_replaced(text: String) -> Bool:
    """Whether `text` is at least one replacement character and nothing else."""
    return (
        text.byte_length() > 0
        and text.byte_length() % 3 == 0
        and text.replace(_bad(), "").byte_length() == 0
    )


def test_percent_escapes_take_either_case_of_every_hex_digit() raises:
    """Each of the hex digits A to F, in upper and lower case, decodes in the
    second place of an escape, and a multi-byte character decodes whatever the
    case of its escapes. Catches a digit past 9 read as no digit (the escape
    kept as written), or only one case of the letters read."""
    assert_equal(percent_decode("%4A%4B%4C%4D%4E%4F"), "JKLMNO")
    assert_equal(percent_decode("%6a%6b%6c%6d%6e%6f"), "jklmno")
    assert_equal(percent_decode("%2f%2F"), "//")
    assert_equal(percent_decode("%C3%A9"), "é")
    assert_equal(percent_decode("%c3%a9"), "é")
    assert_equal(percent_decode("%e2%82%aC"), "€")
    assert_equal(percent_decode("%f0%9F%98%80"), "😀")


def test_a_percent_sign_without_two_hex_digits_stays() raises:
    """A `%` that is not followed by two hex digits, or by fewer than two
    characters, is kept as written. Catches an escape that eats a character
    that is no digit, and a `%` at the end that reads past it."""
    assert_equal(percent_decode("100%"), "100%")
    assert_equal(percent_decode("%4"), "%4")
    assert_equal(percent_decode("%zz"), "%zz")
    assert_equal(percent_decode("%4g"), "%4g")
    assert_equal(percent_decode("%g4"), "%g4")
    assert_equal(percent_decode("a%41"), "aA")
    assert_equal(percent_decode(""), "")


def test_well_formed_multibyte_sequences_of_every_width_decode() raises:
    """The lowest and highest sequence of each width decodes to its character:
    U+0080, U+0800 (after E0), U+D7FF (before the surrogates, after ED),
    U+10000 (after F0) and U+10FFFF (after F4), with the text round them kept.
    Catches a range that refuses a well-formed sequence at its edge, such as
    E0 with A0 or F4 with 8F."""
    assert_equal(percent_decode("%C2%80"), chr(0x80))
    assert_equal(percent_decode("%DF%BF"), chr(0x7FF))
    assert_equal(percent_decode("%E0%A0%80"), chr(0x800))
    assert_equal(percent_decode("%ED%9F%BF"), chr(0xD7FF))
    assert_equal(percent_decode("%EE%80%80"), chr(0xE000))
    assert_equal(percent_decode("%EF%BF%BF"), chr(0xFFFF))
    assert_equal(percent_decode("%F0%90%80%80"), chr(0x10000))
    assert_equal(percent_decode("%F4%8F%BF%BF"), chr(0x10FFFF))
    assert_equal(percent_decode("a%C3%A9b%FFc"), "aéb" + _bad() + "c")


def test_bytes_that_are_not_utf8_become_replacement_characters() raises:
    """A continuation byte with no lead, a lead that no well-formed text has
    (C0, C1, F5 to FF), an overlong or surrogate or too large sequence, and a
    sequence cut short by the end of the text each leave only replacement
    characters, and the text after a broken sequence is read again from its next
    byte. Catches a decoded value that carries bytes that are not UTF-8 (a
    configuration that holds a text the rest of the store cannot print), and a
    break that swallows the character after it."""
    for single in ["%80", "%BF", "%C0%80", "%C1%BF", "%F5%80%80%80", "%FE", "%FF"]:
        assert_true(_all_replaced(percent_decode(String(single))), String(single))
    assert_equal(percent_decode("%FF"), _bad())
    assert_equal(percent_decode("%80%80"), _bad() + _bad())
    # E0 needs A0 to BF after it, ED needs 80 to 9F, F0 needs 90 to BF, F4
    # needs 80 to 8F.
    for edge in ["%E0%9F%BF", "%ED%A0%80", "%F0%8F%BF%BF", "%F4%90%80%80"]:
        assert_true(_all_replaced(percent_decode(String(edge))), String(edge))
    # A sequence cut short by the end of the text.
    for cut in ["%C3", "%E2", "%E2%82", "%F0", "%F0%9F", "%F0%9F%98"]:
        assert_true(_all_replaced(percent_decode(String(cut))), String(cut))
    # A sequence broken by a byte that is not a continuation: the break is
    # marked and the byte after it is read again, here as the letter A.
    for broken in ["%C3A", "%E2%82A", "%E2A%82", "%F0%9F%98A", "%F0%9FA%80"]:
        var text = percent_decode(String(broken))
        assert_true(text.startswith(_bad()), String(broken))
        assert_true("A" in text, String(broken))
    assert_equal(percent_decode("%C3A"), _bad() + "A")


def test_a_host_in_brackets_is_an_ipv6_address_with_an_optional_port() raises:
    """`[::1]` is the host `::1` with no port, `[::1]:5433` has the port,
    text after the bracket that is no port is dropped from the host, and a
    host with no bracket is cut at its last colon. Catches an IPv6 address cut
    at one of its own colons, and the brackets left in the host."""
    var bare = host_port("[::1]")
    assert_equal(bare.host, "::1")
    assert_false(Bool(bare.port))
    var with_port = host_port("[2001:db8::7]:5433")
    assert_equal(with_port.host, "2001:db8::7")
    assert_equal(with_port.port.value(), "5433")
    var stray = host_port("[::1]x")
    assert_equal(stray.host, "::1")
    assert_false(Bool(stray.port))
    var empty_port = host_port("[::1]:")
    assert_equal(empty_port.host, "::1")
    assert_equal(empty_port.port.value(), "")
    var named = host_port("db.example:5433")
    assert_equal(named.host, "db.example")
    assert_equal(named.port.value(), "5433")
    var plain = host_port("db.example")
    assert_equal(plain.host, "db.example")
    assert_false(Bool(plain.port))


def test_a_port_has_one_to_five_digits_and_is_in_range() raises:
    """A port is one to five digits from 1 to 65535; six digits, even with
    leading zeros, and anything that is not a digit are no port. Catches a
    long run of digits that overflows into a small port, and a sign or blank
    taken as part of one."""
    assert_equal(Int(parse_port("1").value()), 1)
    assert_equal(Int(parse_port("5432").value()), 5432)
    assert_equal(Int(parse_port("00080").value()), 80)
    assert_equal(Int(parse_port("65535").value()), 65535)
    assert_false(Bool(parse_port("")))
    assert_false(Bool(parse_port("0")))
    assert_false(Bool(parse_port("65536")))
    assert_false(Bool(parse_port("123456")))
    assert_false(Bool(parse_port("0000080")))
    assert_false(Bool(parse_port("4294967297")))
    assert_false(Bool(parse_port("+80")))
    assert_false(Bool(parse_port("80 ")))
    assert_false(Bool(parse_port("8o")))


def main() raises:
    test_percent_escapes_take_either_case_of_every_hex_digit()
    test_a_percent_sign_without_two_hex_digits_stays()
    test_well_formed_multibyte_sequences_of_every_width_decode()
    test_bytes_that_are_not_utf8_become_replacement_characters()
    test_a_host_in_brackets_is_an_ipv6_address_with_an_optional_port()
    test_a_port_has_one_to_five_digits_and_is_in_range()
    print("test_postgres_url: PASS")
