# =============================================================================
# test_codec_host_fields.mojo: the host-isolation fields: the job row's
# isolation tag, the taint row, the cordon row and the scale-down mark row.
#
# The port of crates/js-jobs/src/codec/host_fields_tests.rs, test for test.
# Differences from the Rust code: the helpers that read, set and remove a row's
# field are written here on `Fields` and `Writer`; `host_spec` is the full spec
# with host isolation, built here.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_types import CordonHolder, JobId
from js_jobs.codec.core import Carried, FORMAT, Fields, Writer
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT, full_job, full_spec
from js_jobs.codec.host_fields import (
    CORDON_HOLDER,
    HOSTMARK_MARK,
    JOB_HOST_ISOLATION,
    TAINT_JOB,
    decode_cordon,
    decode_hostmark,
    decode_taint,
    encode_cordon,
    encode_hostmark,
    encode_taint,
)
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.record import HostTaint
from js_jobs.record_rows import JobRecord
from js_jobs.states import Isolation, ScaleMark


def _b(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _text(value: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def _field_of(row: List[UInt8], tag: UInt16) -> Optional[List[UInt8]]:
    """The value of field `tag` in `row`, if the row parses and holds it."""
    try:
        var fields = Fields.parse(row, 3)
        return fields.take_raw(tag)
    except:
        return None


def _with(row: List[UInt8], tag: UInt16, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var fields = Fields.parse(row, 3)
    fields.insert_raw(tag, value.copy())
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _without(row: List[UInt8], tag: UInt16) raises -> List[UInt8]:
    """`row` without its field `tag`."""
    var fields = Fields.parse(row, 3)
    _ = fields.take_raw(tag)
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _job_error(row: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _taint_error(row: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = decode_taint(row)
    except e:
        return e^
    return None


def _cordon_error(row: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = decode_cordon(row)
    except e:
        return e^
    return None


def _hostmark_error(row: List[UInt8]) -> Optional[DecodeError]:
    try:
        _ = decode_hostmark(row)
    except e:
        return e^
    return None


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a row")
    assert_equal(why.value(), expected, what)


def _taint() raises -> HostTaint:
    return HostTaint(job=JobId.parse("host-job-1"))


def _host_job() raises -> JobRecord:
    var spec = full_spec()
    spec.constraints.isolation = Isolation.Host
    var job = full_job()
    job.spec = spec^
    return job^


def _holder() raises -> CordonHolder:
    return CordonHolder.new("req-1.a_b")


def test_isolation_reads_back_as_written() raises:
    """A host job and a contained one read back as written, and a host job's row
    differs from the contained row only by tag 47. Catches isolation written and
    not read back."""
    var host = _host_job()
    var row = encode_job(host)
    assert_true(decode_job(row) == host, "host job")
    var contained = full_job()
    assert_true(
        decode_job(encode_job(contained)).spec.constraints.isolation
        == Isolation.Contained,
        "contained",
    )
    assert_equal(_without(row, JOB_HOST_ISOLATION), encode_job(contained))


def test_only_a_host_job_writes_the_isolation_tag() raises:
    """A contained job's row holds no tag 47 and a host job's holds the byte 1.
    Catches a contained job whose row gains a field (an older build then reads
    a changed row) and a host job written with another value than 1."""
    assert_true(
        not _field_of(encode_job(full_job()), JOB_HOST_ISOLATION), "contained"
    )
    var written = _field_of(encode_job(_host_job()), JOB_HOST_ISOLATION)
    assert_true(Bool(written), "host job writes it")
    assert_equal(written.value(), _b(1))


def test_a_row_without_the_isolation_tag_reads_contained() raises:
    """A row an earlier build wrote (no isolation tag) reads as contained, and an
    explicit zero is accepted as contained. Catches a row without the tag read as
    anything but contained, and an explicit zero refused."""
    var row = _without(encode_job(_host_job()), JOB_HOST_ISOLATION)
    assert_true(
        decode_job(row).spec.constraints.isolation == Isolation.Contained,
        "no tag",
    )
    var zero = _with(row, JOB_HOST_ISOLATION, _b(0))
    assert_true(
        decode_job(zero).spec.constraints.isolation == Isolation.Contained,
        "zero",
    )


def test_an_isolation_value_this_build_does_not_know_is_newer() raises:
    """A value of a later build is `Newer` and one of the wrong width is
    `BadLength`. Catches an isolation value of a later build taken for one this
    build knows, and a value of the wrong width taken for a byte."""
    var row = encode_job(full_job())
    _expect(_job_error(_with(row, JOB_HOST_ISOLATION, _b(2))), DecodeError.newer(), "2")
    _expect(
        _job_error(_with(row, JOB_HOST_ISOLATION, _b(1, 1))),
        DecodeError.bad_length(JOB_HOST_ISOLATION),
        "two bytes",
    )


def test_the_taint_layout_is_pinned() raises:
    """The taint row is the format byte, then tag 1 holding the job id as text.
    Catches a changed taint layout."""
    var row = encode_taint(_taint())
    assert_equal(row[0], FORMAT)
    assert_equal(_field_of(row, TAINT_JOB).value(), _text("host-job-1"))
    assert_equal(len(row), 1 + 2 + 4 + 10)
    assert_true(decode_taint(row) == _taint(), "reads back")


def test_a_taint_row_skips_a_tag_it_does_not_know() raises:
    """A taint row with a tag this build does not know reads as the taint.
    Catches a taint row with an unknown tag refused or misread."""
    var row = _with(encode_taint(_taint()), 77, _b(1, 2, 3))
    assert_true(decode_taint(row) == _taint(), "skipped")


def test_every_malformed_taint_row_is_an_error() raises:
    """Empty, a later format, a missing job and a job that is not an id are each
    the error that says so. Catches a taint row that does not parse taken for a
    taint."""
    var row = encode_taint(_taint())
    _expect(_taint_error(List[UInt8]()), DecodeError.empty(), "empty")
    _expect(_taint_error(_b(Int(LATER_FORMAT))), DecodeError.newer(), "later")
    _expect(
        _taint_error(_without(row, TAINT_JOB)),
        DecodeError.missing(TAINT_JOB),
        "missing",
    )
    _expect(
        _taint_error(_with(row, TAINT_JOB, _text("job id"))),
        DecodeError.bad_value(TAINT_JOB),
        "bad job",
    )


def test_a_cordon_row_round_trips_and_its_layout_is_pinned() raises:
    """A cordon row round-trips with and without a holder; its layout is the
    format byte and, for a holder, tag 1 holding its text, so a cordon no holder
    named is the format byte alone. Catches a holder lost or invented on the way
    through the row."""
    var named = encode_cordon(Optional[CordonHolder](_holder()))
    assert_equal(named[0], FORMAT)
    assert_equal(_field_of(named, CORDON_HOLDER).value(), _text("req-1.a_b"))
    assert_equal(len(named), 1 + 2 + 4 + 9)
    var read = decode_cordon(named)
    assert_true(Bool(read), "a holder")
    assert_true(read.value() == _holder(), "the holder")
    var unnamed = encode_cordon(Optional[CordonHolder]())
    assert_equal(unnamed, _b(Int(FORMAT)))
    assert_true(not decode_cordon(unnamed), "no holder")


def test_a_cordon_row_skips_a_tag_it_does_not_know() raises:
    """A cordon row with a tag this build does not know reads as the row without
    it. Catches a later build's additive field refused as corrupt."""
    var row = _with(encode_cordon(Optional[CordonHolder](_holder())), 77, _b(1, 2))
    var read = decode_cordon(row)
    assert_true(Bool(read), "a holder")
    assert_true(read.value() == _holder(), "the holder")


def test_every_malformed_cordon_row_is_an_error() raises:
    """Empty, a later format, format 0, a holder that is not UTF-8 and a holder
    that is not a valid id are each the error that says so. Catches a bad row
    read as no holder."""
    _expect(_cordon_error(List[UInt8]()), DecodeError.empty(), "empty")
    _expect(_cordon_error(_b(Int(LATER_FORMAT))), DecodeError.newer(), "later")
    _expect(_cordon_error(_b(0)), DecodeError.bad_format(), "format 0")
    var row = encode_cordon(Optional[CordonHolder](_holder()))
    _expect(
        _cordon_error(_with(row, CORDON_HOLDER, _b(0xFF))),
        DecodeError.not_utf8(CORDON_HOLDER),
        "not UTF-8",
    )
    _expect(
        _cordon_error(_with(row, CORDON_HOLDER, _text("Not A Holder"))),
        DecodeError.bad_value(CORDON_HOLDER),
        "not a holder",
    )


def test_a_hostmark_reads_back_as_written() raises:
    """Each scale-down mark reads back as written, in a row of the one field and
    the mark's byte (1 draining, 2 releasing). Catches a mark written under
    another byte, and two marks that read back as one."""
    var marks = List[ScaleMark]()
    marks.append(ScaleMark.Draining)
    marks.append(ScaleMark.Releasing)
    for i in range(2):
        var row = encode_hostmark(marks[i])
        assert_equal(_field_of(row, HOSTMARK_MARK).value(), _b(i + 1))
        assert_true(decode_hostmark(row) == marks[i], "read back")


def test_every_malformed_hostmark_row_is_an_error() raises:
    """A mark byte this build does not know is `Newer`, as is a row of a later
    format; an empty row, a bad format byte, a missing mark and a mark of the
    wrong length are refused. Catches a mark byte of a later build read as a
    known mark, and a bad row read as no mark."""
    var row = encode_hostmark(ScaleMark.Draining)
    _expect(
        _hostmark_error(_with(row, HOSTMARK_MARK, _b(3))), DecodeError.newer(), "3"
    )
    _expect(
        _hostmark_error(_b(Int(LATER_FORMAT))), DecodeError.newer(), "later format"
    )
    _expect(_hostmark_error(List[UInt8]()), DecodeError.empty(), "empty")
    _expect(_hostmark_error(_b(0)), DecodeError.bad_format(), "format 0")
    assert_true(Bool(_hostmark_error(_b(Int(FORMAT)))), "no mark is an error")
    _expect(
        _hostmark_error(_with(row, HOSTMARK_MARK, _b(1, 2))),
        DecodeError.bad_length(HOSTMARK_MARK),
        "two bytes",
    )


def main() raises:
    test_isolation_reads_back_as_written()
    test_only_a_host_job_writes_the_isolation_tag()
    test_a_row_without_the_isolation_tag_reads_contained()
    test_an_isolation_value_this_build_does_not_know_is_newer()
    test_the_taint_layout_is_pinned()
    test_a_taint_row_skips_a_tag_it_does_not_know()
    test_every_malformed_taint_row_is_an_error()
    test_a_cordon_row_round_trips_and_its_layout_is_pinned()
    test_a_cordon_row_skips_a_tag_it_does_not_know()
    test_every_malformed_cordon_row_is_an_error()
    test_a_hostmark_reads_back_as_written()
    test_every_malformed_hostmark_row_is_an_error()
    print("test_codec_host_fields: PASS")
