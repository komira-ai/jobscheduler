# =============================================================================
# test_codec_frame.mojo: the frame of a row (crates/js-jobs/src/codec.rs): the
# format byte and the field framing, the value readers and writers, the fields
# a build does not know, and the texts of `DecodeError`.
#
# The ported tests of crates/js-jobs/src/codec_tests.rs that need no job or
# allocation record (`a_row_whose_framing_is_broken_says_how`,
# `a_decode_error_says_what_and_which_field`, `every_store_time_is_written_as_it_is`,
# `a_field_this_build_does_not_know_is_written_back`) and the host ports cases of
# codec_port_tests.rs, plus tests of each reader and of the removal of a tag by a
# typed read. Differences from the Rust code: the rows are built with `Writer`
# and literal bytes instead of records; the proptest truncation property is a
# sweep over every prefix of a fixed row.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_state import StoreTime
from js_jobs._ordered import OrderedMap, map_eq
from js_jobs.codec.core import (
    Carried,
    FORMAT,
    Fields,
    Writer,
    be_i32,
    be_i64,
    be_u16,
    be_u32,
    be_u64,
    bool_of,
    bytes_map_of,
    host_ports_of,
    i32_of,
    i64_of,
    items_of,
    pairs_of,
    text_map_of,
    text_of,
    texts_of,
    time_bytes,
    time_of,
    u16_of,
    u16s_of,
    u32_of,
    u64_of,
)
from js_jobs.codec.error import DecodeError


def _b(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _text(value: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def _cat(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    var out = a.copy()
    out.extend(Span(b))
    return out^


def _item(value: List[UInt8]) -> List[UInt8]:
    """A list item: its length as 4 bytes, then the bytes."""
    return _cat(be_u32(UInt32(len(value))), value)


def _field(tag: Int, value: List[UInt8]) -> List[UInt8]:
    """One field as a row holds it."""
    return _cat(_cat(be_u16(UInt16(tag)), be_u32(UInt32(len(value)))), value)


def _parse(row: List[UInt8], newest: UInt8) -> Optional[DecodeError]:
    try:
        _ = Fields.parse(row, newest)
    except e:
        return e^
    return None


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a row")
    assert_equal(why.value(), expected, what)


def _read_u64(value: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = u64_of(9, value)
    except e:
        return e^
    return None


def _read_time(value: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = time_of(23, value)
    except e:
        return e^
    return None


def _read_bool(value: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = bool_of(28, value)
    except e:
        return e^
    return None


def _read_text(value: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = text_of(33, value)
    except e:
        return e^
    return None


def _read_texts(value: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = texts_of(3, value)
    except e:
        return e^
    return None


def _read_map(value: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = text_map_of(5, value)
    except e:
        return e^
    return None


def _read_host_ports(value: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = host_ports_of(13, value)
    except e:
        return e^
    return None


def _read_marker(row: List[UInt8], tag: UInt16) raises -> Optional[DecodeError]:
    var fields = Fields.of(row)
    try:
        _ = fields.has(tag)
    except e:
        return e^
    return None


def test_a_row_whose_framing_is_broken_says_how() raises:
    """A row too short for its format byte, tag, length or value, a format
    byte of 0, and a tag written twice are each refused with the error that
    names them. Catches a framing error read as a row, or a read past the end
    of a length."""
    var truncated = DecodeError.truncated()
    _expect(_parse(List[UInt8](), FORMAT), DecodeError.empty(), "empty")
    _expect(_parse(_b(0), FORMAT), DecodeError.bad_format(), "format 0")
    _expect(_parse(_b(1, 0), FORMAT), truncated, "half a tag")
    _expect(_parse(_b(1, 0, 1, 0, 0), FORMAT), truncated, "half a length")
    _expect(
        _parse(_b(1, 0, 1, 0, 0, 0, 5, 97), FORMAT), truncated, "short value"
    )
    _expect(
        _parse(_b(1, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0), FORMAT),
        DecodeError.duplicate_tag(1),
        "a tag twice",
    )
    assert_false(
        Bool(_parse(_b(1, 0, 1, 0, 0, 0, 0), FORMAT)),
        "a row of one empty field parses",
    )
    assert_false(Bool(_parse(_b(1), FORMAT)), "a row of no fields parses")


def test_a_row_cut_anywhere_is_refused_unless_it_ends_between_fields() raises:
    """Every prefix of a three-field row is refused as truncated (or empty)
    except the prefixes that end between two fields. Catches a reader that
    accepts a row cut inside a tag, a length or a value."""
    var writer = Writer()
    writer.put_text(2, "a")
    writer.put_u64(7, 1)
    var row = writer.finish(Carried())
    assert_equal(len(row), 22, "the row's length")
    for cut in range(len(row)):
        var prefix = List[UInt8](row[0:cut])
        var why = _parse(prefix, FORMAT)
        if cut == 0:
            _expect(why, DecodeError.empty(), "cut 0")
        elif cut == 1 or cut == 8:
            assert_false(Bool(why), "a cut between fields reads: " + String(cut))
        else:
            _expect(why, DecodeError.truncated(), "cut " + String(cut))
    assert_false(Bool(_parse(row, FORMAT)), "the whole row reads")


def test_the_format_byte_is_checked_empty_then_newer_then_bad_format() raises:
    """A format byte above the newest the reader accepts is `Newer` (even
    with a broken body), 0 is `BadFormat`, and a reader that accepts format 2
    takes it. Catches checks in another order, or a later format read as this
    one."""
    _expect(_parse(_b(2), FORMAT), DecodeError.newer(), "format 2 for a reader of 1")
    _expect(
        _parse(_b(3, 0), 2), DecodeError.newer(), "format 3 beats a broken body"
    )
    assert_false(Bool(_parse(_b(2), 2)), "format 2 for a reader of 2")
    assert_false(Bool(_parse(_b(1), 2)), "format 1 for a reader of 2")
    _expect(_parse(_b(0), 2), DecodeError.bad_format(), "format 0 for a reader of 2")
    _expect(_parse(List[UInt8](), 2), DecodeError.empty(), "no bytes")
    var fields = Fields.parse(_b(2), 2)
    assert_equal(Int(fields.format), 2, "the format byte is kept")


def test_a_decode_error_says_what_and_which_field() raises:
    """Each variant writes the Rust text, with the tag of the field it names,
    and its Debug text. Catches an error text that does not say what is wrong
    and where."""
    assert_equal(String(DecodeError.empty()), "the row is empty")
    assert_equal(String(DecodeError.bad_format()), "the row's format byte is 0")
    assert_equal(
        String(DecodeError.newer()), "the row was written by a later build"
    )
    assert_equal(
        String(DecodeError.truncated()), "the row ends inside a field"
    )
    assert_equal(
        String(DecodeError.wrong_key()), "the row names another job than its key"
    )
    assert_equal(String(DecodeError.duplicate_tag(7)), "field 7 appears twice")
    assert_equal(String(DecodeError.missing(7)), "field 7 is missing")
    assert_equal(
        String(DecodeError.bad_length(7)), "field 7 has the wrong length"
    )
    assert_equal(String(DecodeError.not_utf8(7)), "field 7 is not UTF-8")
    assert_equal(
        String(DecodeError.bad_value(7)),
        "field 7 holds a value that is not valid",
    )
    assert_equal(DecodeError.truncated().debug(), "Truncated")
    assert_equal(DecodeError.wrong_key().debug(), "WrongKey")
    assert_equal(DecodeError.empty().debug(), "Empty")
    assert_equal(DecodeError.bad_format().debug(), "BadFormat")
    assert_equal(DecodeError.newer().debug(), "Newer")
    assert_equal(DecodeError.duplicate_tag(1).debug(), "DuplicateTag { tag: 1 }")
    assert_equal(DecodeError.missing(7).debug(), "Missing { tag: 7 }")
    assert_equal(DecodeError.bad_length(8).debug(), "BadLength { tag: 8 }")
    assert_equal(DecodeError.not_utf8(9).debug(), "NotUtf8 { tag: 9 }")
    assert_equal(DecodeError.bad_value(65535).debug(), "BadValue { tag: 65535 }")


def test_a_decode_error_is_equal_by_variant_and_tag() raises:
    """Two errors are equal when variant and tag are, and the predicates tell
    the variants apart. Catches an equality that ignores the tag or the
    variant."""
    assert_equal(DecodeError.missing(7), DecodeError.missing(7))
    assert_true(DecodeError.missing(7) != DecodeError.missing(8), "tags differ")
    assert_true(DecodeError.missing(7) != DecodeError.bad_value(7), "kinds differ")
    assert_true(DecodeError.newer().is_newer(), "newer")
    assert_false(DecodeError.empty().is_newer(), "empty is not newer")
    assert_true(DecodeError.empty().is_empty(), "empty")
    assert_true(DecodeError.bad_format().is_bad_format(), "bad format")
    assert_true(DecodeError.truncated().is_truncated(), "truncated")
    assert_true(DecodeError.duplicate_tag(1).is_duplicate_tag(), "duplicate")
    assert_true(DecodeError.missing(1).is_missing(), "missing")
    assert_true(DecodeError.bad_length(1).is_bad_length(), "bad length")
    assert_true(DecodeError.not_utf8(1).is_not_utf8(), "not utf8")
    assert_true(DecodeError.wrong_key().is_wrong_key(), "wrong key")
    assert_true(DecodeError.bad_value(1).is_bad_value(), "bad value")
    assert_equal(Int(DecodeError.bad_value(41).tag()), 41, "the tag")
    assert_equal(Int(DecodeError.newer().tag()), 0, "no tag")
    assert_true(DecodeError.bad_value(1).has_tag(), "names a field")
    assert_false(DecodeError.wrong_key().has_tag(), "names none")


def test_every_store_time_is_written_as_it_is() raises:
    """The largest reading of the store's clock is written as seconds and
    nanoseconds and reads back as it is; a time of whole seconds has zero
    nanoseconds; nanoseconds that make a whole second, or more nanoseconds than
    a `UInt64` holds, are refused. Catches a time cut to fit, or a nanosecond
    field read unchecked."""
    var latest = StoreTime(UInt64.MAX)
    var value = time_bytes(latest)
    assert_equal(len(value), 12, "twelve bytes")
    assert_true(
        value == _cat(be_u64(18_446_744_073), be_u32(709_551_615)),
        "the largest time as seconds then nanoseconds",
    )
    assert_equal(time_of(23, value), latest, "reads back")
    assert_true(
        time_bytes(StoreTime(5_000_000_000)) == _cat(be_u64(5), be_u32(0)),
        "whole seconds",
    )
    assert_equal(time_of(23, time_bytes(StoreTime(0))), StoreTime(0), "zero")
    _expect(
        _read_time(_cat(be_u64(0), be_u32(1_000_000_000))),
        DecodeError.bad_value(23),
        "nanoseconds that make a second",
    )
    assert_false(
        Bool(_read_time(_cat(be_u64(0), be_u32(999_999_999)))),
        "the last nanosecond",
    )
    _expect(
        _read_time(_cat(be_u64(18_446_744_074), be_u32(0))),
        DecodeError.bad_value(23),
        "more seconds than a UInt64 of nanoseconds",
    )
    _expect(
        _read_time(_cat(be_u64(18_446_744_073), be_u32(709_551_616))),
        DecodeError.bad_value(23),
        "one nanosecond past the largest",
    )
    _expect(_read_time(_b(1, 2, 3)), DecodeError.bad_length(23), "a short time")


def test_a_field_this_build_does_not_know_is_written_back() raises:
    """A tag the reader does not take stays in `carried()` with its bytes, and
    writing the row with it puts the field back. Catches a reader that drops a
    field it does not know, or a writer that does not put it back, so a build
    one release back would lose a newer build's data."""
    var row = _cat(_b(1), _cat(_field(1, _text("job")), _field(900, _text("later"))))
    var fields = Fields.of(row)
    assert_equal(fields.need_text(1), "job", "the known field")
    var carried = fields.carried()
    assert_equal(len(carried), 1, "one field carried")
    var kept = carried.get(900)
    assert_true(Bool(kept), "the unknown field is carried")
    assert_true(kept.value() == _text("later"), "its bytes are kept")
    assert_false(Bool(carried.get(1)), "the known field is not carried")

    var writer = Writer()
    writer.put_text(1, "job")
    var again = writer.finish(carried)
    assert_true(again == row, "the row is written back as it was")


def test_a_written_field_wins_over_a_carried_one_and_fields_are_in_tag_order() raises:
    """A field put on the writer replaces a carried field of the same tag, a
    second put of a tag replaces the first, and the row lists its fields in
    ascending tag order whatever the order of the puts. Catches a carried field
    that overrides a new value, or an encoding that depends on put order."""
    var carried = Carried()
    carried.insert(5, _text("old"))
    carried.insert(900, _text("later"))
    var writer = Writer()
    writer.put_u64(7, 1)
    writer.put_text(5, "x")
    writer.put_text(5, "new")
    writer.put_text(2, "a")
    var row = writer.finish_as(2, carried)
    var expected = _b(2)
    expected = _cat(expected, _field(2, _text("a")))
    expected = _cat(expected, _field(5, _text("new")))
    expected = _cat(expected, _field(7, be_u64(1)))
    expected = _cat(expected, _field(900, _text("later")))
    assert_true(row == expected, "the bytes of the row")
    assert_equal(Int(Fields.parse(row, 2).format), 2, "the format byte")
    assert_equal(len(carried), 2, "finish leaves the carried fields as they were")


def test_a_typed_read_removes_its_field() raises:
    """A typed read takes its tag out of the fields: a second read of it finds
    nothing, `has` consumes its marker, and what is left is carried. Catches a
    read that leaves its field to be carried back beside the record's own
    value."""
    var writer = Writer()
    writer.put_marker(6)
    writer.put_u64(7, 1)
    writer.put_text(27, "h")
    var fields = Fields.of(writer.finish(Carried()))
    assert_equal(len(fields), 3, "three fields")
    assert_true(fields.has(6), "the marker is there")
    assert_false(fields.has(6), "and gone once read")
    assert_equal(fields.need_u64(7), 1, "the number")
    assert_false(Bool(fields.opt_u64(7)), "gone once read")
    assert_equal(len(fields.tags()), 1, "one field left")
    var peek = fields.get_raw(27)
    assert_true(Bool(peek), "peeking sees it")
    assert_equal(len(fields), 1, "peeking removes nothing")
    var taken = fields.take_raw(27)
    assert_true(taken.value() == _text("h"), "take_raw returns the bytes")
    assert_false(Bool(fields.take_raw(27)), "and removes them")
    assert_equal(len(fields.carried()), 0, "nothing is carried")


def test_a_field_the_row_lacks_reads_as_none_and_a_required_one_is_missing() raises:
    """An optional read of a tag the row lacks is `None` for every value type,
    and a needed one is `Missing` with the tag. Catches a default read as a
    value, or a missing required field read as a default."""
    var fields = Fields.of(_b(1))
    assert_false(Bool(fields.opt_u8(1)), "u8")
    assert_false(Bool(fields.opt_u16(1)), "u16")
    assert_false(Bool(fields.opt_u32(1)), "u32")
    assert_false(Bool(fields.opt_u64(1)), "u64")
    assert_false(Bool(fields.opt_i32(1)), "i32")
    assert_false(Bool(fields.opt_i64(1)), "i64")
    assert_false(Bool(fields.opt_bool(1)), "bool")
    assert_false(Bool(fields.opt_time(1)), "time")
    assert_false(Bool(fields.opt_text(1)), "text")
    assert_false(Bool(fields.opt_texts(1)), "texts")
    assert_false(Bool(fields.opt_text_map(1)), "text map")
    assert_false(Bool(fields.opt_bytes_map(1)), "bytes map")
    assert_false(fields.has(1), "marker")
    var seen = 0
    try:
        _ = fields.need_u64(16)
    except e:
        assert_equal(e, DecodeError.missing(16), "need_u64")
        seen += 1
    try:
        _ = fields.need_text(22)
    except e:
        assert_equal(e, DecodeError.missing(22), "need_text")
        seen += 1
    try:
        _ = fields.need_time(23)
    except e:
        assert_equal(e, DecodeError.missing(23), "need_time")
        seen += 1
    try:
        _ = fields.need_raw(24)
    except e:
        assert_equal(e, DecodeError.missing(24), "need_raw")
        seen += 1
    try:
        _ = fields.need_i32(21)
    except e:
        assert_equal(e, DecodeError.missing(21), "need_i32")
        seen += 1
    assert_equal(seen, 5, "every needed read of an absent tag raised")


def test_typed_values_round_trip_through_a_row() raises:
    """Every value type written by `Writer` reads back equal through `Fields`,
    and the integers are big-endian of their width, signed ones two's
    complement. Catches a width, byte order or sign mistake in a put or a
    read."""
    var writer = Writer()
    writer.put_u8(1, 200)
    writer.put_u16(2, 0xABCD)
    writer.put_u32(3, 0xDEADBEEF)
    writer.put_u64(4, 0x0102030405060708)
    writer.put_i32(5, Int32(-2))
    writer.put_i64(6, Int64.MIN)
    writer.put_bool(7, True)
    writer.put_bool(8, False)
    writer.put_time(9, StoreTime(1_500_000_000))
    writer.put_text(10, "hello")
    var names = List[String]()
    names.append(String("a"))
    names.append(String(""))
    writer.put_texts(11, names)
    var env = OrderedMap[String, String]()
    _ = env.insert(String("B"), String("2"))
    _ = env.insert(String("A"), String("1"))
    writer.put_map(12, env)
    var files = OrderedMap[String, List[UInt8]]()
    _ = files.insert(String("f"), _b(0, 255))
    writer.put_bytes_map(13, files)
    var ports = List[UInt16]()
    ports.append(UInt16(80))
    ports.append(UInt16(8080))
    writer.put_u16s(14, ports)
    writer.put_opt_u64(15, None)
    writer.put_opt_text(16, None)
    writer.put_opt_time(17, None)
    writer.put_opt_u8(18, None)
    writer.put_opt_u64(19, UInt64(3))
    writer.put_opt_text(20, String("t"))
    writer.put_opt_time(21, StoreTime(7))
    writer.put_opt_u8(22, UInt8(9))
    writer.put_opt(23, None)
    writer.put_opt(24, _b(4))
    writer.put_list(25, List[List[UInt8]]())
    writer.put_raw(26, _b(1, 2))
    var row = writer.finish(Carried())

    var raw = Fields.of(row)
    assert_true(raw.get_raw(2).value() == _b(0xAB, 0xCD), "u16 bytes")
    assert_true(raw.get_raw(3).value() == _b(0xDE, 0xAD, 0xBE, 0xEF), "u32 bytes")
    assert_true(raw.get_raw(5).value() == _b(255, 255, 255, 254), "i32 bytes")
    assert_true(
        raw.get_raw(6).value() == _b(0x80, 0, 0, 0, 0, 0, 0, 0), "i64 bytes"
    )
    assert_true(raw.get_raw(14).value() == _b(0, 80, 0x1F, 0x90), "u16s bytes")
    assert_true(raw.get_raw(25).value() == List[UInt8](), "an empty list is empty")
    assert_true(raw.get_raw(26).value() == _b(1, 2), "raw bytes")
    assert_false(Bool(raw.get_raw(15)), "None is not written")
    assert_false(Bool(raw.get_raw(16)), "None is not written")
    assert_false(Bool(raw.get_raw(17)), "None is not written")
    assert_false(Bool(raw.get_raw(18)), "None is not written")
    assert_false(Bool(raw.get_raw(23)), "None is not written")

    var fields = Fields.of(row)
    assert_equal(Int(fields.need_u8(1)), 200)
    assert_equal(Int(fields.need_u16(2)), 0xABCD)
    assert_equal(Int(fields.need_u32(3)), 0xDEADBEEF)
    assert_equal(fields.need_u64(4), UInt64(0x0102030405060708))
    assert_equal(Int(fields.need_i32(5)), -2)
    assert_true(fields.need_i64(6) == Int64.MIN, "i64 min")
    assert_true(fields.need_bool(7), "true")
    assert_false(fields.need_bool(8), "false")
    assert_equal(fields.need_time(9), StoreTime(1_500_000_000))
    assert_equal(fields.need_text(10), "hello")
    assert_true(fields.opt_texts(11).value() == names, "texts")
    assert_true(map_eq(fields.opt_text_map(12).value(), env), "the map in key order")
    assert_true(map_eq(fields.opt_bytes_map(13).value(), files), "the bytes map")
    assert_true(u16s_of(14, fields.need_raw(14)) == ports, "u16s")
    assert_equal(fields.opt_u64(19).value(), UInt64(3))
    assert_equal(fields.opt_text(20).value(), "t")
    assert_equal(fields.opt_time(21).value(), StoreTime(7))
    assert_equal(Int(fields.opt_u8(22).value()), 9)
    assert_true(fields.need_raw(24) == _b(4), "put_opt of a value")
    assert_equal(len(fields.opt_texts(25).value()), 0, "an empty list")


def test_integers_read_big_endian_and_signed() raises:
    """The integer readers take big-endian bytes, `i32` and `i64` as two's
    complement. Catches a little-endian read or a sign that is lost."""
    assert_equal(Int(u16_of(1, _b(1, 2))), 258)
    assert_equal(Int(u32_of(1, _b(0, 0, 1, 2))), 258)
    assert_equal(u64_of(1, _b(0, 0, 0, 0, 0, 0, 1, 2)), UInt64(258))
    assert_equal(Int(i32_of(1, _b(255, 255, 255, 255))), -1)
    assert_equal(Int(i32_of(1, _b(128, 0, 0, 0))), -2147483648)
    assert_equal(Int(i32_of(1, _b(127, 255, 255, 255))), 2147483647)
    assert_equal(Int(i64_of(1, _b(255, 255, 255, 255, 255, 255, 255, 255))), -1)
    assert_equal(Int(i64_of(1, _b(0, 0, 0, 0, 0, 0, 0, 5))), 5)
    assert_true(i64_of(1, be_i64(Int64.MIN)) == Int64.MIN, "i64 minimum")
    assert_equal(Int(i32_of(1, be_i32(Int32(-5)))), -5)
    assert_equal(Int(i64_of(1, be_i64(Int64(-5)))), -5)


def test_a_fixed_width_value_of_another_width_is_refused_by_tag() raises:
    """A `u8`, `u16`, `u32`, `u64`, `i32`, `i64`, bool or time value of
    another width is `BadLength` with the field's tag. Catches a short value
    read as zero or a long one cut."""
    _expect(_read_u64(_b(1, 2, 3)), DecodeError.bad_length(9), "u64 short")
    _expect(
        _read_u64(_b(0, 0, 0, 0, 0, 0, 0, 0, 0)),
        DecodeError.bad_length(9),
        "u64 long",
    )
    _expect(_read_u64(List[UInt8]()), DecodeError.bad_length(9), "u64 empty")
    var fields = Fields.of(_cat(_b(1), _field(4, _b(1, 2, 3))))
    var caught1 = False
    try:
        _ = fields.opt_i32(4)
    except e:
        caught1 = True
        assert_equal(e, DecodeError.bad_length(4), "i32 of 3 bytes")
    assert_true(caught1, "i32 of 3 bytes")
    var more = Fields.of(
        _cat(_b(1), _cat(_field(1, _b(1, 2)), _cat(_field(2, _b(1)), _field(3, _b(1)))))
    )
    var caught2 = False
    try:
        _ = more.need_u8(1)
    except e:
        caught2 = True
        assert_equal(e, DecodeError.bad_length(1), "u8 of 2 bytes")
    assert_true(caught2, "u8 of 2 bytes")
    var caught3 = False
    try:
        _ = more.opt_u16(2)
    except e:
        caught3 = True
        assert_equal(e, DecodeError.bad_length(2), "u16 of 1 byte")
    assert_true(caught3, "u16 of 1 byte")
    var caught4 = False
    try:
        _ = more.opt_u32(3)
    except e:
        caught4 = True
        assert_equal(e, DecodeError.bad_length(3), "u32 of 1 byte")
    assert_true(caught4, "u32 of 1 byte")
    _expect(_read_bool(_b(0, 0)), DecodeError.bad_length(28), "bool of two bytes")
    _expect(_read_bool(List[UInt8]()), DecodeError.bad_length(28), "bool of none")
    var caught5 = False
    try:
        _ = i64_of(8, _b(1))
    except e:
        caught5 = True
        assert_equal(e, DecodeError.bad_length(8), "i64 of 1 byte")
    assert_true(caught5, "i64 of 1 byte")


def test_a_bool_is_zero_or_one() raises:
    """A bool field of 0 or 1 reads; any other byte is `BadValue`. Catches a
    nonzero byte read as true."""
    assert_false(bool_of(28, _b(0)), "zero")
    assert_true(bool_of(28, _b(1)), "one")
    _expect(_read_bool(_b(2)), DecodeError.bad_value(28), "two")
    _expect(_read_bool(_b(255)), DecodeError.bad_value(28), "255")


def test_text_that_is_not_utf8_is_refused() raises:
    """A text value that is not UTF-8 (a stray byte, a cut sequence, an
    overlong form, a surrogate) is `NotUtf8` with the tag; valid multi-byte
    text reads. Catches text read without the check."""
    var wide = _b(0x68, 0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80)
    assert_equal(text_of(33, wide).byte_length(), 10, "multi-byte text")
    assert_equal(text_of(33, List[UInt8]()), "", "empty text")
    _expect(_read_text(_b(0xFF)), DecodeError.not_utf8(33), "a stray byte")
    _expect(_read_text(_b(0xC3)), DecodeError.not_utf8(33), "a cut sequence")
    _expect(_read_text(_b(0xC0, 0x80)), DecodeError.not_utf8(33), "overlong")
    _expect(
        _read_text(_b(0xED, 0xA0, 0x80)), DecodeError.not_utf8(33), "surrogate"
    )
    _expect(
        _read_text(_b(0xF4, 0x90, 0x80, 0x80)),
        DecodeError.not_utf8(33),
        "past U+10FFFF",
    )
    var fields = Fields.of(_cat(_b(1), _field(10, _b(0xFF))))
    var caught = False
    try:
        _ = fields.opt_text(10)
    except e:
        caught = True
        assert_equal(e, DecodeError.not_utf8(10), "a text field")
    assert_true(caught, "a text field")


def test_a_list_that_ends_inside_an_item_is_refused() raises:
    """A list whose item runs past the end, or that has one to three bytes
    left over, is `BadValue`; an empty value is an empty list; items are read
    in order and may be empty. Catches a list read past its value."""
    assert_equal(len(items_of(3, List[UInt8]())), 0, "empty list")
    var two = _cat(_item(_text("ab")), _item(List[UInt8]()))
    var items = items_of(3, two)
    assert_equal(len(items), 2, "two items")
    assert_true(items[0] == _text("ab"), "the first")
    assert_equal(len(items[1]), 0, "the second is empty")
    _expect(
        _read_texts(_b(0, 0, 0, 5, 97)), DecodeError.bad_value(3), "item too long"
    )
    _expect(
        _read_texts(_cat(_item(_text("a")), _b(0, 0))),
        DecodeError.bad_value(3),
        "bytes left over",
    )
    _expect(_read_texts(_b(0, 0, 0)), DecodeError.bad_value(3), "half a length")
    _expect(
        _read_texts(_cat(_item(_text("a")), _item(_b(0xFF)))),
        DecodeError.not_utf8(3),
        "an item that is not UTF-8",
    )
    var texts = texts_of(3, two)
    assert_equal(len(texts), 2, "two texts")
    assert_equal(texts[0], "ab")
    assert_equal(texts[1], "")


def test_a_map_with_an_odd_item_or_a_key_twice_is_refused() raises:
    """A map of an odd number of items is `BadValue`; so is one that names a
    key twice (the later value would be lost); keys and values that are not
    UTF-8 are `NotUtf8`. Catches a pair dropped or merged silently."""
    var pairs = pairs_of(5, _cat(_item(_text("k")), _item(_text("v"))))
    assert_equal(len(pairs), 1, "one pair")
    assert_true(pairs[0].key == _text("k"), "the key")
    assert_true(pairs[0].value == _text("v"), "the value")
    _expect(
        _read_map(_item(_text("k"))), DecodeError.bad_value(5), "one item alone"
    )
    var twice = _cat(
        _cat(_item(_text("k")), _item(_text("1"))),
        _cat(_item(_text("k")), _item(_text("2"))),
    )
    _expect(_read_map(twice), DecodeError.bad_value(5), "a key twice")
    _expect(
        _read_map(_cat(_item(_b(0xFF)), _item(_text("v")))),
        DecodeError.not_utf8(5),
        "a key that is not UTF-8",
    )
    _expect(
        _read_map(_cat(_item(_text("k")), _item(_b(0xFF)))),
        DecodeError.not_utf8(5),
        "a value that is not UTF-8",
    )
    var sorted = text_map_of(
        5,
        _cat(
            _cat(_item(_text("b")), _item(_text("2"))),
            _cat(_item(_text("a")), _item(_text("1"))),
        ),
    )
    assert_equal(len(sorted), 2, "two keys")
    assert_equal(sorted.key_at(0), "a", "keys come in order")
    var files = bytes_map_of(
        19, _cat(_item(_text("f")), _item(_b(1, 2, 3)))
    )
    assert_true(files.get(String("f")).value() == _b(1, 2, 3), "bytes value")
    var caught = False
    try:
        _ = bytes_map_of(19, twice)
    except e:
        caught = True
        assert_equal(e, DecodeError.bad_value(19), "bytes map key twice")
    assert_true(caught, "bytes map key twice")


def test_a_marker_holds_no_value() raises:
    """A marker field with an empty value reads as present; one that holds
    bytes is `BadValue`. Catches a marker with a value read as set."""
    var ok = _cat(_b(1), _field(6, List[UInt8]()))
    assert_false(Bool(_read_marker(ok, 6)), "an empty marker")
    var full = _cat(_b(1), _field(6, _b(1)))
    _expect(_read_marker(full, 6), DecodeError.bad_value(6), "a marker with a value")
    assert_false(Bool(_read_marker(full, 7)), "another tag is not read")


def test_host_ports_must_ascend_from_above_zero() raises:
    """Host ports read as 2-byte values that each exceed the one before them
    (so none is zero and none repeats); a length that is not a multiple of 2
    is `BadLength`, checked before the order. Catches a zero, a repeated or a
    descending port accepted, or the two checks in the other order."""
    _expect(_read_host_ports(_b(0, 80, 0)), DecodeError.bad_length(13), "odd length")
    _expect(_read_host_ports(_b(0, 0)), DecodeError.bad_value(13), "zero")
    _expect(_read_host_ports(_b(0, 80, 0, 0)), DecodeError.bad_value(13), "zero after")
    _expect(
        _read_host_ports(_b(0x1F, 0x90, 0, 80)),
        DecodeError.bad_value(13),
        "descending",
    )
    _expect(
        _read_host_ports(_b(0, 80, 0, 80)), DecodeError.bad_value(13), "repeated"
    )
    var ports = host_ports_of(13, _b(0, 1, 0x1F, 0x90, 255, 255))
    assert_equal(len(ports), 3, "three ports")
    assert_equal(Int(ports[0]), 1)
    assert_equal(Int(ports[1]), 8080)
    assert_equal(Int(ports[2]), 65535)
    assert_equal(len(host_ports_of(13, List[UInt8]())), 0, "none")


def test_duplicate_tags_are_refused_wherever_they_sit() raises:
    """A tag twice in a row is `DuplicateTag` even when other fields lie
    between, and the error comes before a later truncation. Catches a later
    field silently replacing an earlier one."""
    var row = _cat(
        _b(1),
        _cat(
            _field(4, _b(1)),
            _cat(_field(9, _b(2)), _cat(_field(4, _b(3)), _b(0, 1))),
        ),
    )
    _expect(_parse(row, FORMAT), DecodeError.duplicate_tag(4), "tag 4 twice")


def main() raises:
    test_a_row_whose_framing_is_broken_says_how()
    test_a_row_cut_anywhere_is_refused_unless_it_ends_between_fields()
    test_the_format_byte_is_checked_empty_then_newer_then_bad_format()
    test_a_decode_error_says_what_and_which_field()
    test_a_decode_error_is_equal_by_variant_and_tag()
    test_every_store_time_is_written_as_it_is()
    test_a_field_this_build_does_not_know_is_written_back()
    test_a_written_field_wins_over_a_carried_one_and_fields_are_in_tag_order()
    test_a_typed_read_removes_its_field()
    test_a_field_the_row_lacks_reads_as_none_and_a_required_one_is_missing()
    test_typed_values_round_trip_through_a_row()
    test_integers_read_big_endian_and_signed()
    test_a_fixed_width_value_of_another_width_is_refused_by_tag()
    test_a_bool_is_zero_or_one()
    test_text_that_is_not_utf8_is_refused()
    test_a_list_that_ends_inside_an_item_is_refused()
    test_a_map_with_an_odd_item_or_a_key_twice_is_refused()
    test_a_marker_holds_no_value()
    test_host_ports_must_ascend_from_above_zero()
    test_duplicate_tags_are_refused_wherever_they_sit()
    print("test_codec_frame: PASS")

