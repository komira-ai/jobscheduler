# =============================================================================
# test_codec_lost_fields.mojo: why a job was lost (tag 75 of a job row): its
# round trip, what a job without a cause writes, and a value a later build
# might write, which reads as no cause and is kept.
#
# Port of crates/js-jobs/src/codec/lost_fields_tests.rs.
# =============================================================================

from std.testing import assert_true

from js_jobs.codec.fixtures import (
    bare_job,
    field_of,
    full_job,
    set_field,
    without_field,
)
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.codec.lost_fields import LOST_CAUSE
from js_jobs.record_rows import JobRecord
from js_jobs.states import JobState, LostCause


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


def _silent_job() -> JobRecord:
    """`full_job` ended lost because its host was silent."""
    var job = full_job()
    job.state = JobState.Lost
    job.lost_cause = Optional[LostCause](LostCause.HostSilent)
    return job^


def _byte(code: UInt8) -> List[UInt8]:
    """The one byte `code`."""
    var out = List[UInt8]()
    out.append(code)
    return out^


def test_a_silent_hosts_cause_is_one_byte_under_tag_75_and_reads_back() raises:
    """A silent host's cause is one byte under tag 75 and reads back. Catches a
    cause written under another tag or byte, and one written but not read
    back."""
    var row = _job_row(_silent_job())
    var found = field_of(row, LOST_CAUSE)
    assert_true(Bool(found) and found.value() == _byte(0), "the cause is byte 0")
    assert_true(decode_job(row) == _silent_job(), "the cause reads back")


def test_a_job_without_a_cause_writes_the_row_it_wrote_before() raises:
    """A job without a cause writes no tag 75, and a row without the tag reads
    with no cause. Catches a job without a cause writing the tag, so that its
    row would not be the bytes a build before the tag wrote, and a row without
    the tag read as having a cause."""
    var jobs = List[JobRecord]()
    jobs.append(full_job())
    jobs.append(bare_job())
    for i in range(len(jobs)):
        assert_true(not field_of(_job_row(jobs[i]), LOST_CAUSE), "no cause, no tag")
    var older = _without(_job_row(_silent_job()), LOST_CAUSE)
    var causeless = _silent_job()
    causeless.lost_cause = None
    assert_true(older == _job_row(causeless), "without the tag, the row of no cause")
    assert_true(not decode_job(older).lost_cause, "an older row reads with no cause")


def test_a_cause_this_build_does_not_know_reads_as_none_and_is_written_back() raises:
    """A cause a later build wrote (a code this build does not know, a value of
    another length) reads as none and is written back unchanged. Catches a
    cause a later build wrote refused (hiding the job), read as a cause this
    build knows, or dropped when the row is written again."""
    var values = List[List[UInt8]]()
    values.append(_byte(9))
    var two = _byte(0)
    two.append(0)
    values.append(two^)
    values.append(List[UInt8]())
    for i in range(len(values)):
        var later = _with(_job_row(full_job()), LOST_CAUSE, values[i])
        var read = decode_job(later)
        assert_true(not read.lost_cause, "an unknown cause reads as none")
        assert_true(read.state == full_job().state, "the state is as written")
        assert_true(_job_row(read) == later, "the field was not kept")


def main() raises:
    test_a_silent_hosts_cause_is_one_byte_under_tag_75_and_reads_back()
    test_a_job_without_a_cause_writes_the_row_it_wrote_before()
    test_a_cause_this_build_does_not_know_reads_as_none_and_is_written_back()
    print("test_codec_lost_fields: PASS")
