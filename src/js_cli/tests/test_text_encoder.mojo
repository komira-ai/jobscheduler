# =============================================================================
# test_text_encoder.mojo: the pieces `answer_text` is made of: the short name
# of an enum value, the text of bytes, and what the text encoder writes for
# each kind of field (scalars, lists, maps by every kind of key).
# =============================================================================

from std.testing import assert_equal

from js_cli import TextEncoder, clean_text, lossy_text, lossy_utf8, short_name
from js_proto.job import JobState, ProviderSource


def _bytes(codes: List[Int]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(codes)):
        out.append(UInt8(codes[i]))
    return out^


def _utf8(codes: List[Int]) -> String:
    var bytes = _bytes(codes)
    return String(unsafe_from_utf8=Span(bytes))


def _fffds(count: Int) -> String:
    """`count` replacement characters."""
    var out = String()
    for _ in range(count):
        out += _utf8([0xEF, 0xBF, 0xBD])
    return out^


comptime _STATES = "JOB_STATE_UNSPECIFIED,JOB_STATE_QUEUED,JOB_STATE_FAILED_TO_START"


def test_a_short_name_drops_the_shared_prefix_to_its_last_underscore() raises:
    assert_equal(short_name(_STATES, "JOB_STATE_FAILED_TO_START"), "failed-to-start")
    assert_equal(short_name(_STATES, "JOB_STATE_QUEUED"), "queued")
    assert_equal(short_name(_STATES, "JOB_STATE_UNSPECIFIED"), "unspecified")


def test_a_short_name_of_a_single_value_enum_is_its_last_word() raises:
    assert_equal(short_name("ONLY_ONE", "ONLY_ONE"), "one")


def test_a_short_name_keeps_the_whole_name_when_the_names_share_no_underscore_prefix() raises:
    assert_equal(short_name("ALPHA_X,BETA_Y", "ALPHA_X"), "alpha-x")
    assert_equal(short_name("A_B,A_C", "A_C"), "c")


def test_a_value_the_enum_does_not_have_is_returned_as_it_is() raises:
    assert_equal(short_name(_STATES, "99"), "99")
    assert_equal(short_name("", "-3"), "-3")


def test_the_real_enum_reads_through_its_own_names() raises:
    assert_equal(short_name(JobState.known_json_names(), JobState(9).json_name()), "failed-to-start")
    assert_equal(short_name(JobState.known_json_names(), JobState(99).json_name()), "99")
    assert_equal(short_name(JobState.known_json_names(), JobState(4).json_name()), "running")


def test_a_byte_that_starts_no_sequence_is_one_replacement_character() raises:
    var fffd = _utf8([0xEF, 0xBF, 0xBD])
    assert_equal(lossy_text(_bytes([0x6F, 0xFF, 0x6B])), "o" + fffd + "k")
    assert_equal(lossy_text(_bytes([0x80])), fffd)
    assert_equal(lossy_text(_bytes([0xC0, 0xAF])), _fffds(2))
    assert_equal(lossy_text(_bytes([0xF5, 0x80])), _fffds(2))


def test_an_ill_formed_sequence_is_one_replacement_character_up_to_its_bad_byte() raises:
    var fffd = _utf8([0xEF, 0xBF, 0xBD])
    # A lead byte cut off by the end, or by a byte that is not a continuation.
    assert_equal(lossy_text(_bytes([0xE2, 0x82])), fffd)
    assert_equal(lossy_text(_bytes([0xE2, 0x82, 0x41])), fffd + "A")
    assert_equal(lossy_text(_bytes([0xF0, 0x9F, 0x98])), fffd)
    assert_equal(lossy_text(_bytes([0xC3])), fffd)
    # A surrogate, an overlong three-byte form, and a value past U+10FFFF.
    assert_equal(lossy_text(_bytes([0xED, 0xA0, 0x80])), _fffds(3))
    assert_equal(lossy_text(_bytes([0xE0, 0x80, 0x80])), _fffds(3))
    assert_equal(lossy_text(_bytes([0xF4, 0x90, 0x80, 0x80])), _fffds(4))
    assert_equal(lossy_text(_bytes([0xF0, 0x80, 0x80, 0x80])), _fffds(4))


def test_well_formed_multibyte_text_is_kept() raises:
    var text = _utf8([0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80, 0xED, 0x9F, 0xBF, 0xF4, 0x8F, 0xBF, 0xBF])
    assert_equal(lossy_text(_bytes([0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80, 0xED, 0x9F, 0xBF, 0xF4, 0x8F, 0xBF, 0xBF])), text)
    assert_equal(len(lossy_utf8(_bytes([0xE1, 0x80, 0x80, 0xEE, 0x80, 0x80]))), 6)


def test_a_bytes_text_loses_controls_but_keeps_line_feeds_and_tabs() raises:
    assert_equal(lossy_text(_bytes([0x61, 0x1B, 0x0D, 0x09, 0x7F, 0x0A, 0x62, 0x0A])), "a\t\nb")
    # C1 controls (U+0080 to U+009F) go; U+00A0 stays.
    assert_equal(lossy_text(_bytes([0xC2, 0x80, 0xC2, 0x9F, 0xC2, 0xA0])), _utf8([0xC2, 0xA0]))
    assert_equal(lossy_text(_bytes([0x0A, 0x0A])), "\n")
    assert_equal(lossy_text(List[UInt8]()), "")


def test_clean_text_drops_every_control_character() raises:
    assert_equal(clean_text(_utf8([0x61, 0x0A, 0x62, 0x09, 0x63, 0x1B, 0x64, 0x7F, 0x65])), "abcde")
    assert_equal(clean_text(""), "")


def test_the_encoder_writes_each_scalar_kind_as_a_line_under_its_proto_name() raises:
    var enc = TextEncoder[False]()
    enc.write_string_field(1, "hostId", "h")
    enc.write_i64_field(2, "atMs", Int64(-5))
    enc.write_i32_field(3, "exitCode", Int32(-1))
    enc.write_u64_field(4, "big", UInt64(18446744073709551615))
    enc.write_u32_field(5, "port", UInt32(80))
    enc.write_sint64_field(6, "a", Int64(-2))
    enc.write_sint32_field(7, "b", Int32(-3))
    enc.write_fixed64_field(8, "c", UInt64(4))
    enc.write_fixed32_field(9, "d", UInt32(5))
    enc.write_sfixed64_field(10, "e", Int64(-6))
    enc.write_sfixed32_field(11, "f", Int32(-7))
    enc.write_bool_field(12, "yes", True)
    enc.write_bool_field(13, "no", False)
    enc.write_enum_field[JobState](14, "state", JobState(4))
    assert_equal(
        enc.text(),
        "host_id: h\nat_ms: -5\nexit_code: -1\nbig: 18446744073709551615\nport: 80\na: -2\nb: -3\nc: 4\nd: 5\ne: -6\nf: -7\nyes: true\nno: false\nstate: running\n",
    )


def test_the_encoder_writes_floats_as_the_protobuf_text_format_does() raises:
    var inf = Float64(1e308) * Float64(10.0)
    var enc = TextEncoder[False]()
    enc.write_f64_field(1, "a", Float64(3.0))
    enc.write_f64_field(2, "b", Float64(1.5))
    enc.write_f64_field(3, "c", inf)
    enc.write_f64_field(4, "d", -inf)
    enc.write_f64_field(5, "e", inf - inf)
    enc.write_f64_field(6, "z", Float64(0.0))
    enc.write_f32_field(7, "f", Float32(2.5))
    assert_equal(enc.text(), "a: 3.0\nb: 1.5\nc: inf\nd: -inf\ne: NaN\nz: 0.0\nf: 2.5\n")


def test_the_encoder_writes_list_elements_of_each_kind_by_index() raises:
    var enc = TextEncoder[False]()
    enc.begin_list_field(1, "xs")
    enc.write_string_element(1, "s\n")
    enc.write_bytes_element(1, _bytes([0x62, 0x0A]))
    enc.write_i64_element(1, Int64(-1))
    enc.write_i32_element(1, Int32(-2))
    enc.write_u64_element(1, UInt64(3))
    enc.write_u32_element(1, UInt32(4))
    enc.write_f64_element(1, Float64(2.0))
    enc.write_f32_element(1, Float32(0.5))
    enc.write_sint64_element(1, Int64(-5))
    enc.write_sint32_element(1, Int32(-6))
    enc.write_fixed64_element(1, UInt64(7))
    enc.write_fixed32_element(1, UInt32(8))
    enc.write_sfixed64_element(1, Int64(-9))
    enc.write_sfixed32_element(1, Int32(-10))
    enc.write_bool_element(1, True)
    enc.write_enum_element[JobState](1, JobState(2))
    enc.write_message_element[ProviderSource](1, ProviderSource(String("p"), String("r")))
    enc.end_list_field()
    assert_equal(
        enc.text(),
        "xs[0]: s\nxs[1]:\nb\nxs[2]: -1\nxs[3]: -2\nxs[4]: 3\nxs[5]: 4\nxs[6]: 2.0\nxs[7]: 0.5\nxs[8]: -5\nxs[9]: -6\nxs[10]: 7\nxs[11]: 8\nxs[12]: -9\nxs[13]: -10\nxs[14]: true\nxs[15]: placed\nxs[16].provider: p\nxs[16].ref: r\n",
    )


def test_an_enum_value_the_enum_does_not_name_prints_as_its_number_and_is_noted() raises:
    var enc = TextEncoder[False]()
    enc.write_enum_field[JobState](1, "state", JobState(99))
    enc.begin_list_field(2, "states")
    enc.write_enum_element[JobState](2, JobState(4))
    enc.write_enum_element[JobState](2, JobState(-3))
    enc.end_list_field()
    assert_equal(enc.text(), "state: 99\nstates[0]: running\nstates[1]: -3\n")
    assert_equal(len(enc.unknown), 2)
    assert_equal(enc.unknown[0], "state")
    assert_equal(enc.unknown[1], "states[1]")


def test_an_empty_list_and_an_empty_map_write_nothing() raises:
    var enc = TextEncoder[False]()
    enc.begin_list_field(1, "xs")
    enc.end_list_field()
    enc.begin_map_field(2, "m")
    enc.end_map_field()
    assert_equal(enc.text(), "")
    assert_equal(len(enc.maps), 1)
    assert_equal(enc.maps[0], "m")


def _entry_with_i64(mut enc: TextEncoder[False], key: Int64, value: String) raises:
    enc.begin_map_entry()
    enc.write_i64_field(1, "key", key)
    enc.write_string_field(2, "value", value)
    enc.end_map_entry()


def test_a_map_of_signed_keys_prints_in_numeric_order() raises:
    var enc = TextEncoder[False]()
    enc.begin_map_field(1, "m")
    _entry_with_i64(enc, Int64(3), "c")
    _entry_with_i64(enc, Int64(-100), "a")
    _entry_with_i64(enc, Int64(-5), "b")
    _entry_with_i64(enc, Int64(9223372036854775807), "z")
    _entry_with_i64(enc, Int64(-9223372036854775807) - 1, "y")
    enc.end_map_field()
    assert_equal(enc.text(), "m.-9223372036854775808: y\nm.-100: a\nm.-5: b\nm.3: c\nm.9223372036854775807: z\n")


def test_a_map_of_unsigned_keys_prints_in_numeric_order() raises:
    var enc = TextEncoder[False]()
    enc.begin_map_field(1, "m")
    for key in [UInt64(10), UInt64(9), UInt64(100)]:
        enc.begin_map_entry()
        enc.write_u64_field(1, "key", key)
        enc.write_bool_field(2, "value", True)
        enc.end_map_entry()
    enc.end_map_field()
    assert_equal(enc.text(), "m.9: true\nm.10: true\nm.100: true\n")


def test_a_map_of_bool_keys_prints_false_before_true() raises:
    var enc = TextEncoder[False]()
    enc.begin_map_field(1, "m")
    enc.begin_map_entry()
    enc.write_bool_field(1, "key", True)
    enc.write_u32_field(2, "value", UInt32(1))
    enc.end_map_entry()
    enc.begin_map_entry()
    enc.write_bool_field(1, "key", False)
    enc.write_u32_field(2, "value", UInt32(0))
    enc.end_map_entry()
    enc.end_map_field()
    assert_equal(enc.text(), "m.false: 0\nm.true: 1\n")


def test_a_map_value_that_is_a_message_prints_under_the_key() raises:
    var enc = TextEncoder[False]()
    enc.begin_map_field(1, "m")
    enc.begin_map_entry()
    enc.write_string_field(1, "key", "b")
    enc.write_message_field[ProviderSource](2, "value", ProviderSource(String("p"), String("")))
    enc.end_map_entry()
    enc.begin_map_entry()
    enc.write_string_field(1, "key", "a")
    enc.write_bytes_field(2, "value", _bytes([0x78]))
    enc.end_map_entry()
    enc.end_map_field()
    assert_equal(enc.text(), "m.a:\nx\nm.b.provider: p\n")


def test_a_message_field_is_written_under_its_name_and_in_the_order_of_its_number() raises:
    var enc = TextEncoder[False]()
    enc.write_u32_field(5, "later", UInt32(1))
    enc.write_message_field[ProviderSource](2, "src", ProviderSource(String("p"), String("r")))
    enc.write_u32_field(1, "first", UInt32(2))
    assert_equal(enc.text(), "first: 2\nsrc.provider: p\nsrc.ref: r\nlater: 1\n")


def test_a_full_run_writes_the_fields_a_set_run_leaves_out() raises:
    var fewer = TextEncoder[False]()
    var full = TextEncoder[True]()
    ProviderSource(String("p"), String("")).encode[TextEncoder[False]](fewer)
    ProviderSource(String("p"), String("")).encode[TextEncoder[True]](full)
    assert_equal(fewer.text(), "provider: p\n")
    assert_equal(full.text(), "provider: p\nref: \n")


def main() raises:
    test_a_short_name_drops_the_shared_prefix_to_its_last_underscore()
    test_a_short_name_of_a_single_value_enum_is_its_last_word()
    test_a_short_name_keeps_the_whole_name_when_the_names_share_no_underscore_prefix()
    test_a_value_the_enum_does_not_have_is_returned_as_it_is()
    test_the_real_enum_reads_through_its_own_names()
    test_a_byte_that_starts_no_sequence_is_one_replacement_character()
    test_an_ill_formed_sequence_is_one_replacement_character_up_to_its_bad_byte()
    test_well_formed_multibyte_text_is_kept()
    test_a_bytes_text_loses_controls_but_keeps_line_feeds_and_tabs()
    test_clean_text_drops_every_control_character()
    test_the_encoder_writes_each_scalar_kind_as_a_line_under_its_proto_name()
    test_the_encoder_writes_floats_as_the_protobuf_text_format_does()
    test_the_encoder_writes_list_elements_of_each_kind_by_index()
    test_an_enum_value_the_enum_does_not_name_prints_as_its_number_and_is_noted()
    test_an_empty_list_and_an_empty_map_write_nothing()
    test_a_map_of_signed_keys_prints_in_numeric_order()
    test_a_map_of_unsigned_keys_prints_in_numeric_order()
    test_a_map_of_bool_keys_prints_false_before_true()
    test_a_map_value_that_is_a_message_prints_under_the_key()
    test_a_message_field_is_written_under_its_name_and_in_the_order_of_its_number()
    test_a_full_run_writes_the_fields_a_set_run_leaves_out()
    print("test_text_encoder: PASS")
