# =============================================================================
# test_text.mojo: text from a registry or a caller, made safe to put in an
# error: cut to a bounded length, control characters escaped, URLs without
# anything that is a secret.
#
# The ported tests of crates/js-oci/src/text.rs (`text_cut_at_a_character_boundary`
# as `test_text_is_cut_at_a_character_boundary`, `control_characters_and_quotes_are_escaped`,
# `urls_lose_their_userinfo_query_and_fragment`).
#
# Difference from the Rust tests: `url` is `url_shown` here, and `escape` is Rust's `str::escape_debug` for the characters
# the tests reach (controls, quotes, backslash): a combining mark or an
# unassigned code point is not escaped (stated in the README).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_oci import clip, escape, shown, url_shown


def _repeat(text: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _has_none_of(text: String, chars: List[Int]) -> Bool:
    for ch in text.codepoints():
        for i in range(len(chars)):
            if Int(ch) == chars[i]:
                return False
    return True


def _controls() -> List[Int]:
    var out = List[Int]()
    out.append(0x1B)
    out.append(0x0D)
    out.append(0x0A)
    out.append(0x09)
    return out^


def test_text_is_cut_at_a_character_boundary() raises:
    assert_equal(clip("short"), "short")
    assert_equal(clip(_repeat("a", 128)), _repeat("a", 128))
    assert_equal(clip(_repeat("a", 129)), _repeat("a", 128) + chr(0x2026))
    # 127 bytes, then a two-byte character straddling the limit.
    var straddle = _repeat("a", 127) + chr(0xE9) + "tail"
    assert_equal(clip(straddle), _repeat("a", 127) + chr(0x2026))
    assert_true(clip(_repeat("z", 64 << 10)).byte_length() < 140)


def test_control_characters_and_quotes_are_escaped() raises:
    var hostile = "a" + chr(0x1B) + "[31m" + chr(0x0D) + chr(0x0A) + "b" + chr(0x09) + '"c" \\ d'
    var out = escape(hostile)
    assert_true(_has_none_of(out, _controls()), out)
    assert_true(out.find("\\u{1b}").or_else(-1) >= 0, out)
    assert_true(out.find("\\r\\n").or_else(-1) >= 0, out)
    assert_equal(shown("x" + chr(0x0A) + "y"), '"x\\ny"')
    assert_true(shown(_repeat(chr(0x1B), 10000)).byte_length() < 1024)


def _url_cases() -> List[Tuple[String, String]]:
    var cases = List[Tuple[String, String]]()
    cases.append(("https://cdn.test/b?sig=SECRET", "https://cdn.test/b"))
    cases.append(("https://cdn.test/b#SECRET", "https://cdn.test/b"))
    cases.append(("https://cdn.test/b?x=1#SECRET", "https://cdn.test/b"))
    cases.append(("https://u:SECRET@cdn.test:8443/b/c", "https://cdn.test:8443/b/c"))
    cases.append(("https://u:SECRET@cdn.test?q=1", "https://cdn.test"))
    cases.append(("https://u@v@cdn.test/x", "https://cdn.test/x"))
    cases.append(("https://cdn.test#SECRET", "https://cdn.test"))
    cases.append(("https://[::1]:5000/x?SECRET", "https://[::1]:5000/x"))
    cases.append(("//u:SECRET@h/x", "//h/x"))
    cases.append(("//u:SECRET@h:8443?q=SECRET", "//h:8443"))
    cases.append(("/relative?SECRET", "/relative"))
    cases.append(("/r?u=https://x", "/r"))
    cases.append(("not a url", "not a url"))
    cases.append(("sch eme://h/p?SECRET", "sch eme://h/p"))
    cases.append(("", ""))
    return cases^


def test_urls_lose_their_userinfo_query_and_fragment() raises:
    for pair in _url_cases():
        assert_equal(url_shown(pair[0]), pair[1], pair[0])
    assert_true(url_shown("https://h/" + _repeat("p", 64 << 10)).byte_length() < 140)
    assert_true(_has_none_of(url_shown("https://h/a" + chr(0x1B) + "[0m" + chr(0x0D) + chr(0x0A)), _controls()))


def main() raises:
    test_text_is_cut_at_a_character_boundary()
    test_control_characters_and_quotes_are_escaped()
    test_urls_lose_their_userinfo_query_and_fragment()
    print("test_text: PASS")
