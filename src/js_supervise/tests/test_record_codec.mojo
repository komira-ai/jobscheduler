# =============================================================================
# test_record_codec.mojo: the exit record as JSON, version 1: how it is written,
# how it is read, and what is refused.
#
# Ports these tests of crates/js-supervise/src/tests.rs, in their order:
#   members_a_record_adds_later_are_ignored,
#   a_document_that_is_not_a_record_is_refused_and_says_why,
#   a_tail_is_lowercase_hexadecimal and
#   a_tail_longer_than_the_bound_is_recorded_as_its_last_bytes.
# The file round trip (a_record_is_written_whole_and_read_back_as_it_was) is in
# test_exit_file.mojo, the fixture files in test_fixtures.mojo.
#
# Differences from the Rust tests: a refusal is asserted by exact equality of
# its text (Rust asserts a part of it) except `not JSON`, whose text after the
# colon is komira's parse error where Rust has serde_json's; a document is
# written out as text where Rust edits a `serde_json::Value`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_supervise import (
    ExitRecord,
    ExitRecordError,
    LogTail,
    RunEnd,
    StreamTail,
    decode_record,
    encode_record,
    hex_text,
    unhex,
)

# The record `_a_record` is, as a document with spaces and the members in the
# order a writer of the form may use.
comptime _VALID = '{"version":1,"end":{"exited":7},"finished_ms":1234,"stdout":{"tail":"6f75740a","total":4,"file_cut":false},"stderr":{"tail":"6572720a","total":9,"file_cut":true}}'


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _text(bytes: List[UInt8]) -> String:
    """The bytes as text (they are ASCII or UTF-8 here)."""
    return String(unsafe_from_utf8=Span(bytes))


def _stream(text: String, total: UInt64, cut: Bool) -> StreamTail:
    return StreamTail(_bytes(text), total, cut)


def _a_record() -> ExitRecord:
    return ExitRecord(
        RunEnd.Exited(7), LogTail(_stream("out\n", 4, False), _stream("err\n", 9, True)), UInt64(1234)
    )


def _read(text: String) raises ExitRecordError -> ExitRecord:
    return decode_record(_bytes(text))


def _reason(text: String) -> String:
    """The refusal of the document `text`; `accepted` if it is read."""
    try:
        _ = _read(text)
        return "accepted"
    except e:
        return String(e)


def test_members_a_record_adds_later_are_ignored() raises:
    """A document with members the form does not know, at the top and in a
    stream, is read as the record it holds."""
    var text = String(_VALID)
    text = text.replace('"version":1,', '"version":1,"added":{"anything":[1,2]},')
    text = text.replace('"file_cut":false', '"file_cut":false,"added":true')
    assert_true(_read(text) == _a_record())
    print("  test_members_a_record_adds_later_are_ignored: PASS")


def test_a_valid_document_reads_as_the_record() raises:
    """The document the other cases break is the record `_a_record`."""
    assert_true(_read(_VALID) == _a_record())
    print("  test_a_valid_document_reads_as_the_record: PASS")


def test_a_document_that_is_not_a_record_is_refused_and_says_why() raises:
    """Each damage to the form is its own refusal, in these words, naming the
    member."""
    var valid = String(_VALID)
    assert_true(_reason("not json").startswith("not JSON: JsonError:"))
    assert_equal(_reason("{}"), "the form version is None, not 1")
    assert_equal(_reason("[]"), "the form version is None, not 1")
    assert_equal(
        _reason(valid.replace('"version":1', '"version":2')), "the form version is Some(2), not 1"
    )
    assert_equal(
        _reason(valid.replace('"version":1', '"version":"1"')), "the form version is None, not 1"
    )
    assert_equal(
        _reason(valid.replace('"version":1', '"version":1.0')), "the form version is None, not 1"
    )
    assert_equal(
        _reason(valid.replace('"version":1', '"version":-1')), "the form version is None, not 1"
    )
    assert_equal(_reason(valid.replace('"end":{"exited":7},', "")), "end is missing")
    assert_equal(
        _reason(valid.replace('"end":{"exited":7}', '"end":{}')), "end is neither exited nor failed"
    )
    assert_equal(
        _reason(valid.replace('"end":{"exited":7}', '"end":5')), "end is neither exited nor failed"
    )
    assert_equal(
        _reason(valid.replace('"exited":7', '"exited":"3"')), "end.exited is not an exit status"
    )
    assert_equal(
        _reason(valid.replace('"exited":7', '"exited":4294967296')), "end.exited is not an exit status"
    )
    assert_equal(
        _reason(valid.replace('"exited":7', '"exited":2147483648')), "end.exited is not an exit status"
    )
    assert_equal(
        _reason(valid.replace('"exited":7', '"exited":3.0')), "end.exited is not an exit status"
    )
    assert_equal(
        _reason(valid.replace('"exited":7', '"exited":99999999999999999999')),
        "end.exited is not an exit status",
    )
    assert_equal(_reason(valid.replace('"exited":7', '"failed":3')), "end.failed is not text")
    assert_equal(
        _reason(valid.replace('"finished_ms":1234', '"finished_ms":"soon"')), "finished_ms is not a number"
    )
    assert_equal(_reason(valid.replace('"finished_ms":1234,', "")), "finished_ms is missing")
    assert_equal(
        _reason(valid.replace('"finished_ms":1234', '"finished_ms":-1')), "finished_ms is not a number"
    )
    assert_equal(
        _reason(valid.replace('"finished_ms":1234', '"finished_ms":18446744073709551616')),
        "finished_ms is not a number",
    )
    assert_equal(
        _reason(valid.replace('"finished_ms":1234', '"finished_ms":1e3')), "finished_ms is not a number"
    )
    assert_equal(
        _reason(valid.replace(',"stderr":{"tail":"6572720a","total":9,"file_cut":true}', "")),
        "stderr is missing",
    )
    assert_equal(
        _reason(valid.replace('"stdout":{"tail":"6f75740a","total":4,"file_cut":false},', "")),
        "stdout is missing",
    )
    assert_equal(
        _reason(valid.replace('"tail":"6f75740a"', '"tail":5')), "stdout.tail is not text"
    )
    assert_equal(
        _reason(valid.replace('"tail":"6f75740a"', '"tail":"zz"')),
        "the tail is not lowercase hexadecimal",
    )
    assert_equal(
        _reason(valid.replace('"tail":"6f75740a"', '"tail":"AB"')),
        "the tail is not lowercase hexadecimal",
    )
    assert_equal(
        _reason(valid.replace('"tail":"6f75740a"', '"tail":"abc"')),
        "the tail has an odd number of digits",
    )
    assert_equal(_reason(valid.replace('"total":4', '"total":-1')), "total is not a number")
    assert_equal(_reason(valid.replace('"total":4', '"total":"4"')), "total is not a number")
    assert_equal(_reason(valid.replace('"total":4,', "")), "total is missing")
    assert_equal(
        _reason(valid.replace('"file_cut":true', '"file_cut":"yes"')),
        "stderr.file_cut is not true or false",
    )
    assert_equal(
        _reason(valid.replace('"file_cut":false', '"file_cut":0')), "stdout.file_cut is not true or false"
    )
    assert_equal(_reason(valid.replace('"tail":"6572720a",', "")), "tail is missing")
    assert_equal(_reason(valid.replace(',"file_cut":true', "")), "file_cut is missing")
    assert_equal(_reason(valid.replace('"stderr":{', '"stderr":[],"x":{')), "tail is missing")
    print("  test_a_document_that_is_not_a_record_is_refused_and_says_why: PASS")


def test_the_first_damage_in_the_order_of_the_form_is_the_one_told() raises:
    """A document broken in several members is refused for the first of them in
    the order the reader checks: the version, the end, stdout, stderr, then the
    time."""
    var valid = String(_VALID)
    var both = valid.replace('"finished_ms":1234', '"finished_ms":"x"').replace('"total":9', '"total":"x"')
    assert_equal(_reason(both), "total is not a number")
    var end_first = valid.replace('"exited":7', '"exited":"3"').replace('"tail":"6f75740a"', '"tail":5')
    assert_equal(_reason(end_first), "end.exited is not an exit status")
    var stdout_first = valid.replace('"tail":"6f75740a"', '"tail":5').replace('"tail":"6572720a"', '"tail":6')
    assert_equal(_reason(stdout_first), "stdout.tail is not text")
    var tails = valid.replace('"tail":"6572720a"', '"tail":5').replace('"tail":"6f75740a"', '"tail":"zz"')
    assert_equal(_reason(tails), "the tail is not lowercase hexadecimal")
    var ends = valid.replace('"exited":7', '"exited":"3"').replace('"version":1', '"version":3')
    assert_equal(_reason(ends), "the form version is Some(3), not 1")
    print("  test_the_first_damage_in_the_order_of_the_form_is_the_one_told: PASS")


def test_the_range_of_each_number_is_the_range_of_its_type() raises:
    """An exit status is any `i32`, a count and a time any `u64`; one past
    either end is refused."""
    var valid = String(_VALID)
    var low = _read(valid.replace('"exited":7', '"exited":-2147483648'))
    assert_true(low.end == RunEnd.Exited(Int32.MIN))
    var high = _read(valid.replace('"exited":7', '"exited":2147483647'))
    assert_true(high.end == RunEnd.Exited(Int32.MAX))
    var times = _read(valid.replace('"finished_ms":1234', '"finished_ms":18446744073709551615'))
    assert_equal(times.finished_ms, UInt64.MAX)
    var counted = _read(valid.replace('"total":4', '"total":18446744073709551615'))
    assert_equal(counted.tail.stdout.total, UInt64.MAX)
    assert_equal(_reason(valid.replace('"exited":7', '"exited":-2147483649')), "end.exited is not an exit status")
    print("  test_the_range_of_each_number_is_the_range_of_its_type: PASS")


def test_the_end_is_exited_when_it_has_both_members() raises:
    """A record whose end holds `exited` and `failed` is an exit, as Rust reads
    it; one with `failed` alone is a failure, and its text keeps its escapes."""
    var valid = String(_VALID)
    var both = _read(valid.replace('"exited":7', '"exited":7,"failed":"why"'))
    assert_true(both.end == RunEnd.Exited(7))
    var failed = _read(valid.replace('"exited":7', '"failed":"a\\"b\\\\c\\n\\u00e9\\ud83d\\ude00"'))
    assert_true(failed.end == RunEnd.Failed('a"b\\c\n' + chr(0xE9) + chr(0x1F600)))
    print("  test_the_end_is_exited_when_it_has_both_members: PASS")


def test_a_member_named_twice_counts_as_its_last() raises:
    """As serde_json reads an object, the last of two members of one name is
    the one that counts, in the record and in a stream."""
    var valid = String(_VALID)
    var twice = valid.replace('"finished_ms":1234', '"finished_ms":1,"finished_ms":1234')
    twice = twice.replace('"total":4', '"total":1,"total":4')
    assert_true(_read(twice) == _a_record())
    var late = valid.replace('"version":1', '"version":1,"version":2')
    assert_equal(_reason(late), "the form version is Some(2), not 1")
    print("  test_a_member_named_twice_counts_as_its_last: PASS")


def test_a_tail_is_lowercase_hexadecimal() raises:
    """The digits and letters of both halves of a byte come back, and nothing
    outside `0-9a-f` is a digit."""
    var bytes = List[UInt8]()
    bytes.append(0x00)
    bytes.append(0x0F)
    bytes.append(0xA5)
    bytes.append(0xFF)
    assert_equal(hex_text(Span(bytes)), "000fa5ff")
    assert_true(unhex("000fa5ff") == bytes)
    assert_equal(len(unhex("")), 0)
    var bad = List[String]()
    bad.append("g0")
    bad.append("0G")
    bad.append("+f")
    bad.append(" f")
    bad.append("0x")
    bad.append("A0")
    for text in bad:
        var why = String()
        try:
            _ = unhex(text)
        except e:
            why = String(e)
        assert_equal(why, "the tail is not lowercase hexadecimal")
    var odd = String()
    try:
        _ = unhex("abc")
    except e:
        odd = String(e)
    assert_equal(odd, "the tail has an odd number of digits")
    print("  test_a_tail_is_lowercase_hexadecimal: PASS")


def test_a_tail_longer_than_the_bound_is_recorded_as_its_last_bytes() raises:
    """The record keeps the last bytes of each stream, and a tail within the
    bound is recorded as it is."""
    var record = _a_record()
    record.tail.stdout = _stream("abcdef", 6, False)
    record.tail.stderr = _stream("xyz", 3, True)
    assert_equal(
        _text(encode_record(record, 4)),
        '{"end":{"exited":7},"finished_ms":1234,"stderr":{"file_cut":true,"tail":"78797a","total":3},"stdout":{"file_cut":false,"tail":"63646566","total":6},"version":1}',
    )
    assert_equal(
        _text(encode_record(record, 6)),
        '{"end":{"exited":7},"finished_ms":1234,"stderr":{"file_cut":true,"tail":"78797a","total":3},"stdout":{"file_cut":false,"tail":"616263646566","total":6},"version":1}',
    )
    assert_equal(
        _text(encode_record(record, 0)),
        '{"end":{"exited":7},"finished_ms":1234,"stderr":{"file_cut":true,"tail":"","total":3},"stdout":{"file_cut":false,"tail":"","total":6},"version":1}',
    )
    print("  test_a_tail_longer_than_the_bound_is_recorded_as_its_last_bytes: PASS")


def test_the_default_bound_is_the_four_mebibytes_the_reader_allows() raises:
    """A tail past the default bound is cut to its last 4 MiB, so the record is
    one the reader accepts."""
    var long = List[UInt8]()
    for i in range(4 * 1024 * 1024 + 3):
        long.append(UInt8(i % 251))
    var record = _a_record()
    record.tail.stdout = StreamTail(long.copy(), UInt64(len(long)), True)
    var again = decode_record(encode_record(record))
    assert_equal(len(again.tail.stdout.bytes), 4 * 1024 * 1024)
    var last = List[UInt8]()
    last.extend(Span(long)[3:])
    assert_true(again.tail.stdout.bytes == last)
    assert_equal(again.tail.stdout.total, UInt64(4 * 1024 * 1024 + 3))
    print("  test_the_default_bound_is_the_four_mebibytes_the_reader_allows: PASS")


def test_a_failure_is_written_with_the_escapes_serde_json_makes() raises:
    """Quote, backslash and the named controls get their short escapes, other
    controls `\\u00xx` in lowercase, DEL and text outside ASCII stay as they
    are, and a negative status keeps its sign."""
    var why = String('q"b\\') + chr(10) + chr(13) + chr(9) + chr(1) + chr(8) + chr(12) + chr(31) + chr(127) + chr(0xE9)
    var record = ExitRecord(RunEnd.Failed(why), LogTail(), UInt64(0))
    assert_equal(
        _text(encode_record(record)),
        '{"end":{"failed":"q\\"b\\\\\\n\\r\\t\\u0001\\b\\f\\u001f'
        + chr(127)
        + chr(0xE9)
        + '"},"finished_ms":0,"stderr":{"file_cut":false,"tail":"","total":0},"stdout":{"file_cut":false,"tail":"","total":0},"version":1}',
    )
    assert_true(decode_record(encode_record(record)).end == RunEnd.Failed(why))
    var negative = ExitRecord(RunEnd.Exited(-1), LogTail(), UInt64(0))
    assert_true(String("{\"exited\":-1}") in _text(encode_record(negative)))
    print("  test_a_failure_is_written_with_the_escapes_serde_json_makes: PASS")


def test_the_values_compare_and_write_by_their_parts() raises:
    """Two ends, tails and records are equal when every part is, and each
    writes its parts."""
    assert_true(RunEnd.Exited(1) == RunEnd.Exited(1))
    assert_false(RunEnd.Exited(1) == RunEnd.Exited(2))
    assert_false(RunEnd.Exited(0) == RunEnd.Failed(""))
    assert_true(RunEnd.Failed("a") == RunEnd.Failed("a"))
    assert_false(RunEnd.Failed("a") == RunEnd.Failed("b"))
    assert_true(RunEnd.Exited(0).is_exited())
    assert_true(RunEnd.Failed("a").is_failed())
    assert_equal(String(RunEnd.Exited(-3)), "Exited(-3)")
    assert_equal(String(RunEnd.Failed("why")), "Failed(why)")
    assert_false(_stream("a", 1, False) == _stream("b", 1, False))
    assert_false(_stream("a", 1, False) == _stream("a", 2, False))
    assert_false(_stream("a", 1, False) == _stream("a", 1, True))
    assert_equal(String(_stream("ab", 5, True)), "StreamTail(2 bytes of 5, file_cut: True)")
    var other = _a_record()
    other.tail.stderr = _stream("err\n", 9, False)
    assert_false(other == _a_record())
    other = _a_record()
    other.finished_ms = 1
    assert_false(other == _a_record())
    other = _a_record()
    other.end = RunEnd.Exited(8)
    assert_false(other == _a_record())
    other = _a_record()
    other.tail.stdout = _stream("", 4, False)
    assert_false(other == _a_record())
    assert_equal(
        String(_a_record()),
        "ExitRecord(Exited(7), LogTail(stdout: StreamTail(4 bytes of 4, file_cut: False), stderr: StreamTail(4 bytes of 9, file_cut: True)), finished_ms: 1234)",
    )
    assert_equal(String(ExitRecordError("p", "why")), "p: why")
    assert_equal(String(ExitRecordError("", "why")), "why")
    assert_false(ExitRecordError("p", "why") == ExitRecordError("q", "why"))
    assert_false(ExitRecordError("p", "why") == ExitRecordError("p", "other"))
    print("  test_the_values_compare_and_write_by_their_parts: PASS")


def main() raises:
    test_members_a_record_adds_later_are_ignored()
    test_a_valid_document_reads_as_the_record()
    test_a_document_that_is_not_a_record_is_refused_and_says_why()
    test_the_first_damage_in_the_order_of_the_form_is_the_one_told()
    test_the_range_of_each_number_is_the_range_of_its_type()
    test_the_end_is_exited_when_it_has_both_members()
    test_a_member_named_twice_counts_as_its_last()
    test_a_tail_is_lowercase_hexadecimal()
    test_a_tail_longer_than_the_bound_is_recorded_as_its_last_bytes()
    test_the_default_bound_is_the_four_mebibytes_the_reader_allows()
    test_a_failure_is_written_with_the_escapes_serde_json_makes()
    test_the_values_compare_and_write_by_their_parts()
    print("test_record_codec: PASS")
