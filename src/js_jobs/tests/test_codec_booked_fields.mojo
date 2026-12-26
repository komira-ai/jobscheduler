# =============================================================================
# test_codec_booked_fields.mojo: the open files of a job row (tag 84) and of an
# allocation row (tag 18): each reads back as written, a zero writes no tag (the
# bytes a build before the field wrote), a row without the tag reads as zero,
# and a value that is not eight bytes is refused by its tag.
#
# Port of crates/js-jobs/src/codec/booked_fields_tests.rs.
#
# Differences from the Rust code: the error of a row is read through
# `_job_error` and `_allocation_error`.
# =============================================================================

from std.testing import assert_true

from js_jobs.codec.alloc_row import decode_allocation, encode_allocation
from js_jobs.codec.booked_fields import ALLOC_OPEN_FILES, JOB_OPEN_FILES
from js_jobs.codec.core import be_u64
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import (
    allocation,
    field_of,
    full_job,
    set_field,
    without_field,
)
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.record import Booked, Needs
from js_jobs.record_rows import AllocationRecord, JobRecord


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


def _asking(open_files: UInt64) raises -> JobRecord:
    """The full job, asking for `open_files` open files."""
    var job = full_job()
    if not job.spec.needs.is_shape():
        raise Error("the full job books a share")
    job.spec.needs = Needs.shape(
        job.spec.needs.resources().with_open_files(open_files)
    )
    return job^


def _charged(open_files: UInt64) -> AllocationRecord:
    """An allocation of a share charged `open_files` open files."""
    return allocation(Booked.shape(1, 2, 3, 4, open_files))


def _same(found: Optional[List[UInt8]], expected: List[UInt8]) -> Bool:
    """Whether `found` holds exactly the bytes `expected`."""
    if not found:
        return False
    return found.value() == expected


def _job_error(row: List[UInt8]) -> Optional[DecodeError]:
    """Why `row` is not a job, or nothing when it is one."""
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _allocation_error(row: List[UInt8]) -> Optional[DecodeError]:
    """Why `row` is not an allocation, or nothing when it is one."""
    try:
        _ = decode_allocation(row)
    except e:
        return e^
    return None


def test_an_ask_and_a_charge_round_trip() raises:
    """A job's ask of 16384 open files is tag 84, eight bytes big-endian, and
    reads back as the job; an allocation's charge of 16384 is tag 18 the same
    way; and both read back. Catches an ask or a charge lost on the way through
    the store, which would book a job its host's default after a restart of the
    server."""
    var job = _asking(16_384)
    var row = encode_job(job)
    assert_true(_same(field_of(row, JOB_OPEN_FILES), be_u64(16_384)), "the ask is tag 84")
    assert_true(decode_job(row) == job, "the ask reads back")
    var booked = _charged(16_384)
    var alloc = encode_allocation(booked)
    assert_true(_same(field_of(alloc, ALLOC_OPEN_FILES), be_u64(16_384)), "the charge is tag 18")
    assert_true(decode_allocation(alloc) == booked, "the charge reads back")


def test_zero_writes_no_tag_and_a_row_without_it_reads_as_zero() raises:
    """A job that asks for no open files and an allocation charged none write no
    tag, so their rows are the bytes a build before the fields wrote, and a row
    without the tag reads as zero. Catches a zero written as a value, which a
    build before the field would carry and a reader would take for an ask."""
    var row = encode_job(_asking(0))
    assert_true(not field_of(row, JOB_OPEN_FILES), "no ask, no tag")
    var asked = encode_job(_asking(4_096))
    assert_true(_without(asked, JOB_OPEN_FILES) == row, "without the tag, the row of none")
    assert_true(decode_job(row) == _asking(0), "a row without the tag reads as zero")
    var alloc = encode_allocation(_charged(0))
    assert_true(not field_of(alloc, ALLOC_OPEN_FILES), "no charge, no tag")
    var booked = encode_allocation(_charged(4_096))
    assert_true(
        decode_allocation(_without(booked, ALLOC_OPEN_FILES)) == _charged(0),
        "an allocation row without the tag reads as zero",
    )
    assert_true(decode_allocation(alloc) == _charged(0), "a zero charge reads back")


def test_a_whole_host_books_no_open_files() raises:
    """An allocation of the whole host writes no charge and reads back as the
    whole host. Catches a whole host written or read as a share."""
    var whole = allocation(Booked.whole_host())
    var row = encode_allocation(whole)
    assert_true(not field_of(row, ALLOC_OPEN_FILES), "a whole host has no charge")
    assert_true(decode_allocation(row) == whole, "the whole host reads back")


def test_an_ask_or_a_charge_not_eight_bytes_is_refused_by_its_tag() raises:
    """An ask or a charge of other than eight bytes is refused by its tag.
    Catches a value read past its end, or read short as a smaller number."""
    var job = encode_job(_asking(0))
    var booked = encode_allocation(_charged(0))
    var bad = List[List[UInt8]]()
    bad.append(List[UInt8]())
    bad.append(List[UInt8](length=3, fill=1))
    bad.append(List[UInt8](length=9, fill=0))
    for i in range(len(bad)):
        var why = _job_error(_with(job, JOB_OPEN_FILES, bad[i]))
        assert_true(Bool(why), "a bad ask is refused")
        assert_true(why.value() == DecodeError.bad_length(JOB_OPEN_FILES), "a bad ask is refused by tag 84")
        var charge = _allocation_error(_with(booked, ALLOC_OPEN_FILES, bad[i]))
        assert_true(Bool(charge), "a bad charge is refused")
        assert_true(charge.value() == DecodeError.bad_length(ALLOC_OPEN_FILES), "a bad charge is refused by tag 18")


def main() raises:
    test_an_ask_and_a_charge_round_trip()
    test_zero_writes_no_tag_and_a_row_without_it_reads_as_zero()
    test_a_whole_host_books_no_open_files()
    test_an_ask_or_a_charge_not_eight_bytes_is_refused_by_its_tag()
    print("test_codec_booked_fields: PASS")
