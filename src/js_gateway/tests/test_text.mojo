# =============================================================================
# test_text.mojo: percent-decoding, the job id grammar and the exact-integer
# test (js_gateway.text, js_gateway.jsonx).
#
# The port of the `unescape`, `job_id_fault` and `path_value_ok` cases of
# crates/js-api-gateway/src/tests.rs and tests/requests.rs, with the UTF-8
# check that the Rust crate leaves to the standard library.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue

from js_gateway.jsonx import bytes_less, is_exact_integer, order_of_keys, sorted_members, sorted_value
from js_gateway.table import FieldKind, FieldShape, MessageInfo, Schema
from js_gateway.text import job_id_fault, path_value_ok, unescape, valid_utf8


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


def test_percent_escapes_decode_once() raises:
    assert_equal(unescape("a%20b", False).value(), "a b")
    assert_equal(unescape("%41%62", False).value(), "Ab")
    assert_equal(unescape("%2541", False).value(), "%41")
    assert_equal(unescape("plain", False).value(), "plain")


def test_plus_is_a_space_in_a_query_only() raises:
    assert_equal(unescape("a+b", True).value(), "a b")
    assert_equal(unescape("a+b", False).value(), "a+b")
    assert_equal(unescape("a%2Bb", True).value(), "a+b")


def test_a_malformed_escape_does_not_decode() raises:
    assert_false(Bool(unescape("%", False)))
    assert_false(Bool(unescape("%4", False)))
    assert_false(Bool(unescape("%zz", False)))
    assert_false(Bool(unescape("ab%g1", False)))


def test_a_decoded_text_that_is_not_utf8_does_not_decode() raises:
    assert_false(Bool(unescape("%ff", False)))
    assert_false(Bool(unescape("%c3", False)))
    assert_equal(unescape("%C3%A9", False).value(), "\u00e9")


def test_utf8_follows_rfc_3629() raises:
    assert_true(valid_utf8(_bytes(0x61, 0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80)))
    assert_true(valid_utf8(List[UInt8]()))
    assert_false(valid_utf8(_bytes(0xC0, 0x80)))
    assert_false(valid_utf8(_bytes(0xC1, 0xBF)))
    assert_false(valid_utf8(_bytes(0xE0, 0x80, 0x80)))
    assert_false(valid_utf8(_bytes(0xED, 0xA0, 0x80)))
    assert_false(valid_utf8(_bytes(0xF0, 0x80, 0x80, 0x80)))
    assert_false(valid_utf8(_bytes(0xF4, 0x90, 0x80, 0x80)))
    assert_false(valid_utf8(_bytes(0xF5, 0x80, 0x80, 0x80)))
    assert_false(valid_utf8(_bytes(0x80)))
    assert_false(valid_utf8(_bytes(0xE2, 0x82)))
    assert_false(valid_utf8(_bytes(0xE2, 0x41, 0xAC)))
    assert_false(valid_utf8(_bytes(0xE2, 0x82, 0x41)))
    assert_false(valid_utf8(_bytes(0xC3)))


def test_a_job_id_is_one_to_a_hundred_bytes_of_the_alphabet() raises:
    assert_false(Bool(job_id_fault("build-1.2_x")))
    assert_false(Bool(job_id_fault(String("a") * 100)))
    assert_equal(job_id_fault("").value(), "is empty")
    assert_equal(job_id_fault(String("a") * 101).value(), "is 101 bytes, more than 100")


def test_a_job_id_fault_names_the_offset_of_the_first_bad_byte() raises:
    assert_equal(
        job_id_fault("ab cd").value(),
        "has a byte other than a letter, a digit, '.', '_' or '-' at offset 2",
    )
    assert_equal(
        job_id_fault("/x").value(),
        "has a byte other than a letter, a digit, '.', '_' or '-' at offset 0",
    )
    # A bad byte is judged before the length.
    assert_equal(
        job_id_fault(String("a") * 150 + "!").value(),
        "has a byte other than a letter, a digit, '.', '_' or '-' at offset 150",
    )


def test_a_path_variable_is_a_job_id_or_not_empty() raises:
    assert_true(path_value_ok("job_id", "x-1"))
    assert_false(path_value_ok("job_id", ""))
    assert_false(path_value_ok("job_id", "a b"))
    assert_true(path_value_ok("host_id", "anything at all"))
    assert_false(path_value_ok("host_id", ""))


def test_a_number_is_an_exact_integer_within_64_bits() raises:
    assert_true(is_exact_integer(JsonValue.from_number("0")))
    assert_true(is_exact_integer(JsonValue.from_number("18446744073709551615")))
    assert_false(is_exact_integer(JsonValue.from_number("18446744073709551616")))
    assert_false(is_exact_integer(JsonValue.from_number("99999999999999999999")))
    assert_true(is_exact_integer(JsonValue.from_number("-9223372036854775808")))
    assert_false(is_exact_integer(JsonValue.from_number("-9223372036854775809")))
    assert_false(is_exact_integer(JsonValue.from_number("1.5")))
    assert_false(is_exact_integer(JsonValue.from_number("1e3")))
    assert_false(is_exact_integer(JsonValue.from_number("-")))
    assert_false(is_exact_integer(JsonValue.from_number("")))


def test_keys_sort_by_their_bytes() raises:
    assert_true(bytes_less("a", "b"))
    assert_true(bytes_less("a", "ab"))
    assert_false(bytes_less("ab", "a"))
    assert_true(bytes_less("Z", "a"))
    var keys = List[String]()
    keys.append("b")
    keys.append("a")
    keys.append("b")
    keys.append("A")
    var order = order_of_keys(keys)
    assert_equal(order[0], 3)
    assert_equal(order[1], 1)
    assert_equal(order[2], 0)
    assert_equal(order[3], 2)


def test_a_value_is_written_with_its_objects_in_key_order() raises:
    var inner = JsonValue.empty_object()
    inner.obj_keys.append("z")
    inner.children.append(JsonValue.from_bool(True))
    inner.obj_keys.append("y")
    inner.children.append(JsonValue.from_number("1"))
    var list = JsonValue.empty_array()
    list.children.append(inner^)
    var object = JsonValue.empty_object()
    object.obj_keys.append("b")
    object.children.append(list^)
    object.obj_keys.append("a")
    object.children.append(JsonValue.from_string("s"))
    assert_equal(
        sorted_value(object).serialize(),
        '{"a":"s","b":[{"y":1,"z":true}]}',
    )


def test_a_value_that_is_not_an_object_has_no_members() raises:
    assert_equal(len(sorted_members(JsonValue.from_bool(True))), 0)


def test_a_field_is_found_by_its_proto_name_and_a_message_by_its_full_name() raises:
    var first = MessageInfo(String("a.First"))
    first.add("job_id", "jobId", 1, FieldKind.STRING, FieldShape.SINGLE, "", 0, False)
    var second = MessageInfo(String("a.Second"))
    second.add("page_size", "pageSize", 2, FieldKind.STRING, FieldShape.SINGLE, "", 0, False)
    assert_equal(first.by_name("job_id"), 0)
    assert_equal(first.by_name("pageSize"), -1)
    var messages = List[MessageInfo]()
    messages.append(first^)
    messages.append(second^)
    var schema = Schema(messages^)
    assert_equal(schema.find("a.First"), 0)
    assert_equal(schema.find("a.Second"), 1)
    assert_equal(schema.find("a.Missing"), 2)


def main() raises:
    test_percent_escapes_decode_once()
    print("test_percent_escapes_decode_once: PASS")
    test_plus_is_a_space_in_a_query_only()
    print("test_plus_is_a_space_in_a_query_only: PASS")
    test_a_malformed_escape_does_not_decode()
    print("test_a_malformed_escape_does_not_decode: PASS")
    test_a_decoded_text_that_is_not_utf8_does_not_decode()
    print("test_a_decoded_text_that_is_not_utf8_does_not_decode: PASS")
    test_utf8_follows_rfc_3629()
    print("test_utf8_follows_rfc_3629: PASS")
    test_a_job_id_is_one_to_a_hundred_bytes_of_the_alphabet()
    print("test_a_job_id_is_one_to_a_hundred_bytes_of_the_alphabet: PASS")
    test_a_job_id_fault_names_the_offset_of_the_first_bad_byte()
    print("test_a_job_id_fault_names_the_offset_of_the_first_bad_byte: PASS")
    test_a_path_variable_is_a_job_id_or_not_empty()
    print("test_a_path_variable_is_a_job_id_or_not_empty: PASS")
    test_a_number_is_an_exact_integer_within_64_bits()
    print("test_a_number_is_an_exact_integer_within_64_bits: PASS")
    test_keys_sort_by_their_bytes()
    print("test_keys_sort_by_their_bytes: PASS")
    test_a_value_is_written_with_its_objects_in_key_order()
    print("test_a_value_is_written_with_its_objects_in_key_order: PASS")
    test_a_value_that_is_not_an_object_has_no_members()
    print("test_a_value_that_is_not_an_object_has_no_members: PASS")
    test_a_field_is_found_by_its_proto_name_and_a_message_by_its_full_name()
    print("test_a_field_is_found_by_its_proto_name_and_a_message_by_its_full_name: PASS")
