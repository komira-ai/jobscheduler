# =============================================================================
# test_json_text.mojo: `parse_json_text` words a refused JSON text as
# `serde_json::from_str` does (the reason and `at line L column C`), for each
# way a text can be refused, and accepts every text serde_json accepts.
# =============================================================================

from std.testing import assert_equal

from js_cli import parse_json_text


def _why(text: String) -> String:
    """The refusal of `text`, or `ok:` and its compact JSON."""
    try:
        return "ok:" + parse_json_text(text).serialize()
    except e:
        return String(e)


def test_an_object_that_ends_early_is_eof_while_parsing_an_object() raises:
    assert_equal(_why("{"), "EOF while parsing an object at line 1 column 1")
    assert_equal(_why('{"a"'), "EOF while parsing an object at line 1 column 4")
    assert_equal(_why('{"a":1,'), "EOF while parsing an object at line 1 column 7")
    assert_equal(_why('{"a":1'), "EOF while parsing an object at line 1 column 6")
    assert_equal(_why('{"a":'), "EOF while parsing a value at line 1 column 5")


def test_an_empty_text_is_eof_while_parsing_a_value_at_column_0() raises:
    assert_equal(_why(""), "EOF while parsing a value at line 1 column 0")
    assert_equal(_why("  \n "), "EOF while parsing a value at line 2 column 1")


def test_a_list_that_ends_early_is_eof_while_parsing_a_list() raises:
    assert_equal(_why("["), "EOF while parsing a list at line 1 column 1")
    assert_equal(_why("[1"), "EOF while parsing a list at line 1 column 2")
    assert_equal(_why("[1,"), "EOF while parsing a list at line 1 column 3")


def test_a_second_value_is_trailing_characters_at_the_column_after_its_first_byte() raises:
    assert_equal(_why('{"jobId": "j-1"} {}'), "trailing characters at line 1 column 18")
    assert_equal(_why("1 2"), "trailing characters at line 1 column 3")
    assert_equal(_why("{}\n\n x"), "trailing characters at line 3 column 2")


def test_text_that_starts_no_value_is_expected_value() raises:
    assert_equal(_why("x"), "expected value at line 1 column 1")
    assert_equal(_why("[x]"), "expected value at line 1 column 2")
    assert_equal(_why('{"a": }'), "expected value at line 1 column 7")
    assert_equal(_why("[,1]"), "expected value at line 1 column 2")


def test_a_missing_comma_or_colon_is_named() raises:
    assert_equal(_why("[1 2]"), "expected `,` or `]` at line 1 column 4")
    assert_equal(_why('{"a":1 "b":2}'), "expected `,` or `}` at line 1 column 8")
    assert_equal(_why('{"a" 1}'), "expected `:` at line 1 column 6")
    assert_equal(_why("{1:2}"), "key must be a string at line 1 column 2")
    assert_equal(_why("{,}"), "key must be a string at line 1 column 2")


def test_a_trailing_comma_is_named() raises:
    assert_equal(_why("[1,]"), "trailing comma at line 1 column 4")
    assert_equal(_why('{"a":1,}'), "trailing comma at line 1 column 8")


def test_a_bad_literal_is_expected_ident() raises:
    assert_equal(_why("nul"), "EOF while parsing a value at line 1 column 3")
    assert_equal(_why("nulx"), "expected ident at line 1 column 4")
    assert_equal(_why("tru"), "EOF while parsing a value at line 1 column 3")
    assert_equal(_why("trux"), "expected ident at line 1 column 4")
    assert_equal(_why("falsy"), "expected ident at line 1 column 5")


def test_a_bad_number_is_invalid_number_or_eof() raises:
    assert_equal(_why("-"), "EOF while parsing a value at line 1 column 1")
    assert_equal(_why("-x"), "invalid number at line 1 column 2")
    assert_equal(_why("01"), "invalid number at line 1 column 2")
    assert_equal(_why("1."), "EOF while parsing a value at line 1 column 2")
    assert_equal(_why("1.x"), "invalid number at line 1 column 3")
    assert_equal(_why("1e"), "EOF while parsing a value at line 1 column 2")
    assert_equal(_why("1ex"), "invalid number at line 1 column 3")
    assert_equal(_why("1e+"), "EOF while parsing a value at line 1 column 3")
    assert_equal(_why("1e+x"), "invalid number at line 1 column 4")


def test_a_bad_string_is_named() raises:
    assert_equal(_why('"abc'), "EOF while parsing a string at line 1 column 4")
    assert_equal(_why('"a\\'), "EOF while parsing a string at line 1 column 3")
    assert_equal(_why('"a\\x"'), "invalid escape at line 1 column 4")
    assert_equal(_why('"a\nb"'), "control character (\\u0000-\\u001F) found while parsing a string at line 2 column 0")
    assert_equal(_why('"\\u12'), "EOF while parsing a string at line 1 column 5")
    assert_equal(_why('"\\u12g4"'), "invalid escape at line 1 column 7")


def test_a_lone_surrogate_in_an_escape_is_named() raises:
    assert_equal(_why('"\\udc00"'), "lone leading surrogate in hex escape at line 1 column 7")
    assert_equal(_why('"\\ud800"'), "unexpected end of hex escape at line 1 column 8")
    assert_equal(_why('"\\ud800\\x"'), "unexpected end of hex escape at line 1 column 9")
    assert_equal(_why('"\\ud800\\u0041"'), "lone leading surrogate in hex escape at line 1 column 13")
    assert_equal(_why('"\\ud800'), "EOF while parsing a string at line 1 column 7")
    assert_equal(_why('"\\ud800\\'), "EOF while parsing a string at line 1 column 8")
    assert_equal(_why('"\\ud800\\u12'), "EOF while parsing a string at line 1 column 11")
    assert_equal(_why('"\\ud800\\u12g4"'), "invalid escape at line 1 column 13")


def test_nesting_of_128_levels_is_the_recursion_limit() raises:
    var deep = String()
    for _ in range(127):
        deep += "["
    for _ in range(127):
        deep += "]"
    assert_equal(_why(deep), "ok:" + deep)
    assert_equal(_why("[" + deep + "]"), "recursion limit exceeded at line 1 column 128")


def test_valid_json_is_read_with_its_escapes() raises:
    var want = 'ok:{"a":[1,2.5e3,-0,true,false,null,"x\\nA' + chr(0x1F600) + '"]}'
    assert_equal(_why(' {"a": [1, 2.5e3, -0, true, false, null, "x\\n\\u0041\\ud83d\\ude00"]} '), want)
    assert_equal(_why("{}"), "ok:{}")
    assert_equal(_why("[]"), "ok:[]")
    assert_equal(_why('"\\/\\b\\f\\r\\t\\"\\\\"'), 'ok:"/\\b\\f\\r\\t\\"\\\\"')
    assert_equal(_why("0"), "ok:0")
    assert_equal(_why("1e5"), "ok:1e5")
    assert_equal(_why("1.5E-3"), "ok:1.5E-3")


def main() raises:
    test_an_object_that_ends_early_is_eof_while_parsing_an_object()
    test_an_empty_text_is_eof_while_parsing_a_value_at_column_0()
    test_a_list_that_ends_early_is_eof_while_parsing_a_list()
    test_a_second_value_is_trailing_characters_at_the_column_after_its_first_byte()
    test_text_that_starts_no_value_is_expected_value()
    test_a_missing_comma_or_colon_is_named()
    test_a_trailing_comma_is_named()
    test_a_bad_literal_is_expected_ident()
    test_a_bad_number_is_invalid_number_or_eof()
    test_a_bad_string_is_named()
    test_a_lone_surrogate_in_an_escape_is_named()
    test_nesting_of_128_levels_is_the_recursion_limit()
    test_valid_json_is_read_with_its_escapes()
