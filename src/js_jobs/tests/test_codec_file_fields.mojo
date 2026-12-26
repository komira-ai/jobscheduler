# =============================================================================
# test_codec_file_fields.mojo: the file fields of a job row: a scrubbed record
# round-trips with its digests, a row from before the digests reads as
# unscrubbed, and every way the digest field can fail to parse.
#
# Port of crates/js-jobs/src/codec/file_fields_tests.rs.
#
# Differences from the Rust code: the frame of a value (`framed`) is
# `list_value`; the error of a row is read through `_job_error`.
# =============================================================================

from std.testing import assert_true

from js_jobs._ordered import OrderedMap
from js_jobs.codec.core import list_value
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import (
    field_of,
    full_job,
    full_spec,
    set_field,
    without_field,
)
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.codec.tags import JOB_FILE_DIGESTS, JOB_FILES
from js_jobs.files import FileDigest, JobFiles
from js_jobs.record_rows import JobRecord
from js_jobs.states import JobState


def _t(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _upload_target_sha256() -> List[UInt8]:
    """The SHA-256 of `upload-target`, the contents of `full_spec`'s file, as
    `sha256sum` gives it."""
    var out = List[UInt8]()
    var hex = String("208b0ca21d7bd3f11ea8e76d5e72b271ef36b11c7e577dc06a149995080a239b")
    var bytes = hex.as_bytes()
    var i = 0
    while i < len(bytes):
        out.append(UInt8((_nibble(bytes[i]) << 4) | _nibble(bytes[i + 1])))
        i += 2
    return out^


def _nibble(c: UInt8) -> UInt8:
    """The value of a lowercase hex digit."""
    if c >= 97:
        return c - 97 + 10
    return c - 48


def _framed(items: List[List[UInt8]]) -> List[UInt8]:
    """A list value of `items`."""
    return list_value(items)


def _pair(name: List[UInt8], value: List[UInt8]) -> List[UInt8]:
    """A map value of one entry."""
    var items = List[List[UInt8]]()
    items.append(name.copy())
    items.append(value.copy())
    return list_value(items)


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


def _job_error(row: List[UInt8]) -> Optional[DecodeError]:
    """Why `row` is not a job, or nothing when it is one."""
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _scrubbed_job() -> JobRecord:
    """`full_job` ended, as the store writes it: succeeded, with its file's
    digest."""
    var job = full_job()
    job.spec = job.spec.digested()
    job.state = JobState.Succeeded
    return job^


def _contains(row: List[UInt8], needle: List[UInt8]) -> Bool:
    """Whether `needle` is among the bytes of `row`."""
    var n = len(needle)
    for start in range(len(row) - n + 1):
        var same = True
        for k in range(n):
            if row[start + k] != needle[k]:
                same = False
                break
        if same:
            return True
    return False


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    """Raises unless `why` is the error `expected`."""
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a record")
    if why.value() != expected:
        raise Error(
            what + ": expected " + String(expected) + ", got " + String(why.value())
        )


def test_scrubbed_record_codec_round_trip() raises:
    """A scrubbed record round-trips with its digests: the digest field is
    pinned by tag and bytes, the contents' field is absent, a row without the
    digests reads as unscrubbed, and a row an older build rewrote (an empty
    contents field beside the digests) still reads as scrubbed. Catches a
    scrubbed record whose digests are read back as contents (or the reverse), a
    digest written beside the contents it replaces, and a row from before the
    digests that no longer reads."""
    var scrubbed = _scrubbed_job()
    var expected = OrderedMap[String, FileDigest]()
    _ = expected.insert("inputs/upload", FileDigest.from_bytes(_upload_target_sha256()))
    assert_true(
        scrubbed.spec.files == JobFiles.of_digests(expected^),
        "the files are the digest of the upload",
    )
    var row = _job_row(scrubbed)
    assert_true(decode_job(row) == scrubbed, "the scrubbed job reads back")
    var found = field_of(row, JOB_FILE_DIGESTS)
    assert_true(
        Bool(found)
        and found.value() == _pair(_t("inputs/upload"), _upload_target_sha256()),
        "the digests are tag 44, a map of name to 32 bytes",
    )
    assert_true(not field_of(row, JOB_FILES), "a scrubbed row has no contents field")
    assert_true(
        not _contains(row, _t("upload-target")),
        "the scrubbed row holds the file's contents",
    )
    # Decoded and written again, the digests stay digests.
    assert_true(_job_row(decode_job(row)) == row, "the digests are written as they were")

    # A row from before the digests: contents and no tag 44, read as unscrubbed
    # even though the job has ended.
    var before = _without(row, JOB_FILE_DIGESTS)
    before = _with(
        before, JOB_FILES, _pair(_t("inputs/upload"), _t("upload-target"))
    )
    assert_true(
        decode_job(before).spec.files == full_spec().files,
        "a row from before the digests reads as live files",
    )

    # A row an older build rewrote: it read no files, wrote an empty tag 19, and
    # carried 44.
    var rewritten = _with(row, JOB_FILES, List[UInt8]())
    assert_true(decode_job(rewritten) == scrubbed, "an empty contents field beside digests")

    # No files at all: scrubbed and unscrubbed stay apart.
    var none_scrubbed = scrubbed.copy()
    none_scrubbed.spec.files = JobFiles.of_digests(OrderedMap[String, FileDigest]())
    var none_live = scrubbed.copy()
    none_live.spec.files = JobFiles()
    assert_true(decode_job(_job_row(none_scrubbed)) == none_scrubbed, "no files, scrubbed")
    assert_true(decode_job(_job_row(none_live)) == none_live, "no files, live")


def test_a_file_digest_field_that_is_not_valid_is_refused_by_tag() raises:
    """A digest field read past its framing or at another width, a name read
    twice, and contents beside digests (which no build writes) are each refused
    by tag. Catches a digest field read at another width, a name read twice,
    and contents beside digests read as either."""
    var row = _job_row(_scrubbed_job())
    var short = List[UInt8](length=31, fill=0)
    var digest = List[UInt8](length=32, fill=0)
    var a = _t("a")
    var tag = JOB_FILE_DIGESTS

    _expect(
        _job_error(_with(row, tag, _pair(a, short))),
        DecodeError.bad_length(tag),
        "a digest of 31 bytes",
    )
    var twice = List[List[UInt8]]()
    twice.append(a.copy())
    twice.append(digest.copy())
    twice.append(a.copy())
    twice.append(digest.copy())
    _expect(
        _job_error(_with(row, tag, _framed(twice))),
        DecodeError.bad_value(tag),
        "a name twice",
    )
    var ff = List[UInt8]()
    ff.append(0xFF)
    _expect(
        _job_error(_with(row, tag, _pair(ff, digest))),
        DecodeError.not_utf8(tag),
        "a name that is not UTF-8",
    )
    var cut = List[UInt8]()
    cut.append(0)
    cut.append(0)
    cut.append(0)
    cut.append(9)
    _expect(
        _job_error(_with(row, tag, cut)),
        DecodeError.bad_value(tag),
        "a map that ends inside an item",
    )
    var both = _with(row, JOB_FILES, _pair(_t("inputs/upload"), _t("upload-target")))
    _expect(
        _job_error(both),
        DecodeError.bad_value(JOB_FILES),
        "contents beside digests",
    )


def main() raises:
    test_scrubbed_record_codec_round_trip()
    test_a_file_digest_field_that_is_not_valid_is_refused_by_tag()
    print("test_codec_file_fields: PASS")
