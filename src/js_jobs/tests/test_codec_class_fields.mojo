# =============================================================================
# test_codec_class_fields.mojo: a job's priority class (tag 81 of a job row):
# its round trip, what a job of the default class writes, and values a later
# build might write, which read as the default and are kept.
#
# Port of crates/js-jobs/src/codec/class_fields_tests.rs.
# =============================================================================

from std.testing import assert_true

from js_jobs.class_ import JobClass
from js_jobs.codec.class_fields import CLASS
from js_jobs.codec.fixtures import (
    bare_job,
    field_of,
    full_job,
    set_field,
    without_field,
)
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.record_rows import JobRecord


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


def _job_row(job: JobRecord) raises -> List[UInt8]:
    """The row of `job`."""
    return encode_job(job)


def _classed(class_: JobClass) -> JobRecord:
    """`full_job` of `class_`."""
    var job = full_job()
    job.class_ = class_
    return job^


def _byte(code: UInt8) -> List[UInt8]:
    """The one byte `code`."""
    var out = List[UInt8]()
    out.append(code)
    return out^


def _same(found: Optional[List[UInt8]], expected: List[UInt8]) -> Bool:
    """Whether `found` holds exactly the bytes `expected`."""
    if not found:
        return False
    return found.value() == expected


def test_a_class_is_one_byte_under_tag_81_and_reads_back() raises:
    """Each class above the default is one byte under tag 81 and reads back.
    Catches a class written under another tag or as another byte, and one
    written but not read back."""
    var classes = List[JobClass]()
    classes.append(JobClass.PrCheck)
    classes.append(JobClass.Release)
    classes.append(JobClass.Target)
    classes.append(JobClass.MergeQueue)
    var codes = List[UInt8]()
    codes.append(1)
    codes.append(2)
    codes.append(3)
    codes.append(4)
    for i in range(len(classes)):
        var row = _job_row(_classed(classes[i]))
        assert_true(_same(field_of(row, CLASS), _byte(codes[i])), "the class is its code")
        assert_true(decode_job(row) == _classed(classes[i]), "the class reads back")


def test_a_job_of_the_default_class_writes_the_row_it_wrote_before() raises:
    """A job of the default class writes no tag 81, and a row without the tag
    reads as the default. Catches a job of the default class writing the tag, so
    that its row would not be the bytes a build before the tag wrote, and a row
    without the tag (a build before it) read as of a class."""
    var jobs = List[JobRecord]()
    jobs.append(full_job())
    jobs.append(bare_job())
    for i in range(len(jobs)):
        assert_true(jobs[i].class_ == JobClass.Default, "the fixture is of the default class")
        assert_true(not field_of(_job_row(jobs[i]), CLASS), "no tag for the default")
    var older = _without(_job_row(_classed(JobClass.Release)), CLASS)
    assert_true(older == _job_row(full_job()), "without the tag, the row of the default")
    assert_true(decode_job(older).class_ == JobClass.Default, "an older row reads as the default")


def test_a_target_row_is_byte_3_and_without_it_is_the_row_of_the_default_class() raises:
    """A build-target job is byte 3 under tag 81 and without it is the row of
    the default class. Catches a target job written as another byte or under
    another tag, read back as another class, and a row of one that is not the
    row of the default class once the tag is gone."""
    var row = _job_row(_classed(JobClass.Target))
    assert_true(_same(field_of(row, CLASS), _byte(3)), "a target is byte 3")
    assert_true(decode_job(row) == _classed(JobClass.Target), "a target reads back")
    assert_true(_without(row, CLASS) == _job_row(full_job()), "without the tag, the default's row")


def test_a_merge_queue_row_is_byte_4_and_without_it_is_the_row_of_the_default_class() raises:
    """A merge-queue job is byte 4 under tag 81 and without it is the row of the
    default class (what a build from before the class keeps and orders by its
    submit). Catches a merge-queue job written as another byte or under another
    tag, read back as another class, and a row of one that is not the row of the
    default class once the tag is gone."""
    var row = _job_row(_classed(JobClass.MergeQueue))
    assert_true(_same(field_of(row, CLASS), _byte(4)), "a merge-queue job is byte 4")
    assert_true(decode_job(row) == _classed(JobClass.MergeQueue), "a merge-queue job reads back")
    assert_true(_without(row, CLASS) == _job_row(full_job()), "without the tag, the default's row")


def test_a_value_this_build_does_not_read_is_the_default_and_is_written_back() raises:
    """A value a later build wrote (no byte, a byte no class has, the default's
    own byte, two bytes) reads as the default and is written back unchanged.
    Catches a value a later build wrote refused (hiding the job), read as a
    class, or dropped when the row is written again."""
    var values = List[List[UInt8]]()
    values.append(List[UInt8]())
    values.append(_byte(5))
    values.append(_byte(255))
    values.append(_byte(0))
    var two = _byte(1)
    two.append(2)
    values.append(two^)
    for i in range(len(values)):
        var later = _with(_job_row(full_job()), CLASS, values[i])
        var read = decode_job(later)
        assert_true(read.class_ == JobClass.Default, "a value this build does not read is the default")
        assert_true(_job_row(read) == later, "the field was not kept")


def main() raises:
    test_a_class_is_one_byte_under_tag_81_and_reads_back()
    test_a_job_of_the_default_class_writes_the_row_it_wrote_before()
    test_a_target_row_is_byte_3_and_without_it_is_the_row_of_the_default_class()
    test_a_merge_queue_row_is_byte_4_and_without_it_is_the_row_of_the_default_class()
    test_a_value_this_build_does_not_read_is_the_default_and_is_written_back()
    print("test_codec_class_fields: PASS")
