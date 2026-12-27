# =============================================================================
# test_codec_key_fields.mojo: the history key of a job row (tag 66): it round
# trips byte for byte, a job that names none writes no tag (the bytes a build
# before the field wrote), a row without it reads as none, and a value that is
# not a history key is refused by its tag.
#
# Port of crates/js-jobs/src/codec/key_fields_tests.rs.
#
# Differences from the Rust code: the error of a row is read through
# `_job_error`; `without` and `with` are the local `_without` and `_with`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_types import HistoryKey
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import field_of, full_job, set_field, without_field
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.codec.key_fields import HISTORY_KEY
from js_jobs.record_rows import JobRecord


def _t(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _with(row: List[UInt8], tag: UInt16, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var out = set_field(row, tag, value)
    if not out:
        raise Error("the row parses")
    return out.take()


def _without(row: List[UInt8], tag: UInt16) raises -> List[UInt8]:
    """`row` without its field `tag`."""
    var out = without_field(row, tag)
    if not out:
        raise Error("the row parses")
    return out.take()


def _target() raises -> String:
    """A full build target's name and the kind of its step, 200 bytes long."""
    var name = String("komira//") + String("src/") * 40 + "json:json mojo_compile build"
    name += String(" x") * ((200 - name.byte_length()) // 2)
    assert_equal(name.byte_length(), 200)
    return name^


def _job_with(class_: Optional[String]) raises -> JobRecord:
    """The full job with the history key `class_`."""
    var job = full_job()
    if class_:
        try:
            job.spec.history_key = Optional[HistoryKey](HistoryKey.parse(class_.value()))
        except:
            raise Error("a class")
    else:
        job.spec.history_key = None
    return job^


def _row_of(job: JobRecord) raises -> List[UInt8]:
    """The row of `job`."""
    return encode_job(job)


def _job_error(row: List[UInt8]) -> Optional[DecodeError]:
    """Why `row` is not a job, or nothing when it is one."""
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _same(found: Optional[List[UInt8]], expected: List[UInt8]) -> Bool:
    """Whether `found` holds exactly the bytes `expected`."""
    if not found:
        return False
    return found.value() == expected


def test_a_history_key_round_trips_byte_for_byte() raises:
    """A 200-byte class with slashes, a colon and spaces is the tag's value
    byte for byte and reads back as itself, and so does the longest one.
    Catches a class lowered, cut or hashed on its way through the row, or read
    into another field."""
    var classes = List[String]()
    classes.append(_target())
    classes.append(String("C") * 512)
    for i in range(len(classes)):
        var job = _job_with(Optional[String](classes[i]))
        var row = _row_of(job)
        assert_true(_same(field_of(row, HISTORY_KEY), _t(classes[i])), "the tag holds the class")
        assert_true(decode_job(row) == job, "the job reads back as written")


def test_no_class_writes_no_tag_and_a_row_without_it_reads_as_none() raises:
    """A job that names no class writes no tag 66, so its row is the row a build
    before the field wrote; and a row without the tag (an older build's) reads
    with none. Catches a none written as an empty value, and a row from before
    the field refused or given a class."""
    var row = _row_of(_job_with(None))
    assert_true(not field_of(row, HISTORY_KEY), "no tag for none")
    assert_true(decode_job(row) == _job_with(None), "none reads back")
    var named = _row_of(_job_with(Optional[String](_target())))
    assert_true(_without(named, HISTORY_KEY) == row, "without the tag, the row of none")
    assert_true(
        decode_job(_without(named, HISTORY_KEY)) == _job_with(None),
        "a row without the tag reads as none",
    )


def test_a_value_that_is_not_a_history_key_is_refused_by_its_tag() raises:
    """An empty value, one of 513 bytes, one holding a line break or a byte
    above ASCII is refused as a bad value of tag 66, and a value that is not
    UTF-8 as such. Catches a row that smuggles a class the submit would refuse
    into the history key and the logs."""
    var row = _row_of(_job_with(Optional[String]("compile")))
    var bad = List[List[UInt8]]()
    bad.append(List[UInt8]())
    bad.append(_t(String("x") * 513))
    bad.append(_t("two\nlines"))
    var accented = _t("caf")
    accented.append(0xC3)
    accented.append(0xA9)
    bad.append(accented^)
    for i in range(len(bad)):
        var why = _job_error(_with(row, HISTORY_KEY, bad[i]))
        assert_true(Bool(why), "a bad value is refused")
        assert_true(why.value() == DecodeError.bad_value(HISTORY_KEY), "a bad value of tag 66")
    var not_utf8 = List[UInt8]()
    not_utf8.append(0xFF)
    not_utf8.append(0xFE)
    var why = _job_error(_with(row, HISTORY_KEY, not_utf8))
    assert_true(Bool(why), "bytes that are not UTF-8 are refused")
    assert_true(why.value() == DecodeError.not_utf8(HISTORY_KEY), "not UTF-8 by tag 66")


def main() raises:
    test_a_history_key_round_trips_byte_for_byte()
    test_no_class_writes_no_tag_and_a_row_without_it_reads_as_none()
    test_a_value_that_is_not_a_history_key_is_refused_by_its_tag()
    print("test_codec_key_fields: PASS")
