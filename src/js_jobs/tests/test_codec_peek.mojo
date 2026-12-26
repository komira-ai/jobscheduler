# =============================================================================
# test_codec_peek.mojo: the look at a job row's labels and client before it is
# decoded (`peek_job`): it reads what decoding reads from the row's two fields,
# and reads nothing from a row whose framing decoding would not parse the same
# way.
#
# Port of crates/js-jobs/src/codec/peek_tests.rs.
#
# Differences from the Rust code: `peek_job` decodes nothing and keeps no
# counter (the decode count is the store's), so the Rust assertion that the look
# leaves `decodes()` unchanged is not ported; the two pure functions are
# checked by the values they return. The helpers of `codec/tests` are local.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import HostId
from js_jobs.codec.core import (
    Carried,
    FORMAT,
    Fields,
    Writer,
    be_u32,
    list_value,
    time_bytes,
)
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import field_of, full_job, rearranged, set_field
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.codec.peek import peek_job
from js_jobs.codec.rootfs_fields import FORMAT_NO_IMAGE
from js_jobs.codec.tags import JOB_CLIENT, JOB_LABELS, JOB_STATE
from js_jobs.record_rows import JobRecord

def _b(*values: Int) -> List[UInt8]:
    """The bytes of `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _t(value: String) -> List[UInt8]:
    """The bytes of the text `value`."""
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def _fr(*items: List[UInt8]) -> List[UInt8]:
    """A list value of `items`: each as its length (four bytes) and its
    bytes."""
    var all = List[List[UInt8]]()
    for i in range(len(items)):
        all.append(items[i].copy())
    return list_value(all)


def _at(secs: UInt64) -> StoreTime:
    """The time `secs` whole seconds in."""
    return StoreTime(secs * 1_000_000_000)


def _seconds(secs: UInt64) -> List[UInt8]:
    """A time of whole seconds as a row holds it."""
    return time_bytes(_at(secs))


def _host(text: String) raises -> HostId:
    """The host `text`."""
    return HostId.new(text)


def _job_row(job: JobRecord) raises -> List[UInt8]:
    """The row of `job`."""
    return encode_job(job)


def _field_is(
    row: List[UInt8], tag: UInt16, expected: List[UInt8], what: String
) raises:
    """Checks that field `tag` of `row` holds `expected`."""
    var found = field_of(row, tag)
    if not found:
        raise Error(what + ": the row has no field " + String(tag))
    if found.value() != expected:
        raise Error(what + ": field " + String(tag) + " holds other bytes")


def _field_absent(row: List[UInt8], tag: UInt16, what: String) raises:
    """Checks that `row` holds no field `tag`."""
    if field_of(row, tag):
        raise Error(what + ": the row holds field " + String(tag))


def _with(row: List[UInt8], tag: UInt16, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var out = set_field(row, tag, value)
    if not out:
        raise Error("the row parses")
    return out.value().copy()


def _without(row: List[UInt8], tag: UInt16) raises -> List[UInt8]:
    """`row` without its field `tag`."""
    var fields = Fields.parse(row, 2)
    _ = fields.take_raw(tag)
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _job_err(row: List[UInt8]) -> Optional[DecodeError]:
    """What decoding `row` as a job refuses it with, if it does."""
    try:
        _ = decode_job(row)
    except e:
        return e^
    return None


def _expect(why: Optional[DecodeError], expected: DecodeError, what: String) raises:
    """Checks that `why` is `expected`."""
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a row")
    assert_equal(why.value(), expected, what)


def _job_reads_as(row: List[UInt8], expected: JobRecord, what: String) raises:
    """Checks that `row` decodes to `expected`."""
    var got = decode_job(row)
    assert_true(got == expected, what + ": the row did not read as the record")


def _field(tag: UInt16, value: List[UInt8]) -> List[UInt8]:
    """The bytes of a field `tag` holding `value`."""
    var out = List[UInt8]()
    out.append(UInt8(tag >> 8))
    out.append(UInt8(tag & 0xFF))
    out.extend(Span(be_u32(UInt32(len(value)))))
    out.extend(Span(value))
    return out^


def _row(format: UInt8, *fields: List[UInt8]) -> List[UInt8]:
    """A row of the format byte `format` and `fields`, in this order."""
    var out = List[UInt8]()
    out.append(format)
    for i in range(len(fields)):
        out.extend(Span(fields[i]))
    return out^


def _label_map(key: String, value: String) -> List[UInt8]:
    """A map value of one pair, as a row holds one."""
    return _fr(_t(key), _t(value))


def _label_is(row: List[UInt8], key: String, expected: String) raises:
    """Checks that the look at `row` reads the label `key` as `expected`."""
    var peek = peek_job(row)
    if not peek:
        raise Error("the look at the row reads nothing")
    var found = peek.value().label(key)
    if not found:
        raise Error("no label " + key)
    assert_true(found.value() == _t(expected), "the label " + key)


def _label_missing(row: List[UInt8], key: String) raises:
    """Checks that the look at `row` reads no label `key`."""
    var peek = peek_job(row)
    if not peek:
        raise Error("the look at the row reads nothing")
    assert_true(not peek.value().label(key), "no label " + key)


def _client_is(row: List[UInt8], expected: String) raises:
    """Checks that the look at `row` reads the client `expected`."""
    var peek = peek_job(row)
    if not peek:
        raise Error("the look at the row reads nothing")
    var client = peek.value().client()
    if not client:
        raise Error("no client")
    assert_true(client.value() == _t(expected), "the client")


def test_the_look_reads_the_labels_and_client_decoding_reads() raises:
    """The look reads, from a full job's row, each label's value and the client
    as the decoded record holds them, and no value for a label the job does not
    carry; the same from a job with no image (the other format byte of a job
    row) and from a row whose fields are in descending tag order. Catches a
    look that reads another field, matches a key by a prefix, or refuses a job
    row decoding reads."""
    var job = full_job()
    var row = _job_row(job)
    var keys = job.spec.labels.keys()
    for i in range(len(keys)):
        _label_is(row, keys[i], job.spec.labels.get(keys[i]).value())
    _label_is(row, "team", "infra")
    _label_missing(row, "tea")
    _label_missing(row, "teams")
    _label_missing(row, "infra")
    _client_is(row, "ci-1")

    var imageless = full_job()
    imageless.spec.image = None
    var other = _job_row(imageless)
    assert_equal(other[0], FORMAT_NO_IMAGE)
    _label_is(other, "team", "infra")
    _client_is(other, "ci-1")

    var backwards = rearranged(_job_row(job), List[UInt16]())
    if not backwards:
        raise Error("a row")
    _label_is(backwards.value(), "team", "infra")
    _client_is(backwards.value(), "ci-1")


def test_a_missing_label_or_client_field_reads_as_none() raises:
    """A row without the label tag has no labels and one without the client tag
    has no client, as decoding reads them: a job recorded with no client, and a
    row an earlier build wrote without labels. Catches a look that reads a
    missing field as a refusal, which would leave the row to decoding, or as
    some value."""
    var job = full_job()
    job.client = None
    var row = _job_row(job)
    var peek = peek_job(row)
    if not peek:
        raise Error("a job row")
    assert_true(not peek.value().client(), "no client")
    _label_is(row, "team", "infra")

    var gone = List[UInt16]()
    gone.append(JOB_LABELS)
    var bare = rearranged(row, gone)
    if not bare:
        raise Error("a row")
    var decoded = decode_job(bare.value())
    assert_true(len(decoded.spec.labels.keys()) == 0, "no labels decoded")
    _label_missing(bare.value(), "team")
    assert_true(not peek_job(bare.value()).value().client(), "no client")


def test_a_row_whose_framing_does_not_parse_is_not_read() raises:
    """The look reads nothing from a row decoding would not read as it reads
    its framing: an empty row, a format byte below a job row's and one past it
    (a later build's), a field whose length runs past the row, a header cut
    short, a byte after the last field, the label or client tag written twice,
    and a label map of an odd number of items (a key with no value); while a
    tag it does not look at written twice, and a row of the format byte alone,
    are read. Catches a look that rules out a row whose labels it cannot read,
    which would hide a later build's row or a broken one from the listing's
    judgement."""
    var client = _field(JOB_CLIENT, _t("ci"))
    var labels = _field(JOB_LABELS, _label_map("team", "infra"))
    var read = _row(FORMAT, labels, client)
    _label_is(read, "team", "infra")
    _client_is(read, "ci")

    var long = _field(JOB_CLIENT, _t("ci"))
    long[5] = 9
    var odd = _field(JOB_LABELS, List[UInt8](_label_map("team", "infra")[0:8]))
    assert_true(not peek_job(List[UInt8]()), "empty")
    assert_true(not peek_job(_row(0, labels, client)), "format zero")
    assert_true(
        not peek_job(_row(FORMAT_NO_IMAGE + 1, labels, client)), "a later format"
    )
    assert_true(not peek_job(_row(FORMAT, labels, long)), "a length past the row")
    assert_true(
        not peek_job(_row(FORMAT, labels, List[UInt8](client[0:3]))), "a header cut short"
    )
    assert_true(
        not peek_job(_row(FORMAT, labels, client, _b(7))),
        "a byte after the last field",
    )
    assert_true(not peek_job(_row(FORMAT, labels, labels, client)), "labels twice")
    assert_true(not peek_job(_row(FORMAT, labels, client, client)), "client twice")
    assert_true(not peek_job(_row(FORMAT, odd, client)), "an odd label map")

    var state = _field(JOB_STATE, _b(0))
    var twice = _row(FORMAT, state, state, labels)
    _label_is(twice, "team", "infra")
    var alone = peek_job(_row(FORMAT))
    if not alone:
        raise Error("the format byte alone")
    assert_true(not alone.value().label("team"), "no label")
    assert_true(not alone.value().client(), "no client")


def test_a_label_value_decoding_refuses_is_read_as_bytes() raises:
    """A row whose label field holds a value decoding refuses as a label (bytes
    that are not UTF-8) is still read by its bytes: the look compares bytes, and
    a filter's labels are text, so such a value matches no filter. Catches a
    look that panics or reads past a value it does not check."""
    var row = _job_row(full_job())
    var value = _fr(_t("team"), _b(0xFF, 0xFE))
    var bad = set_field(row, JOB_LABELS, value)
    if not bad:
        raise Error("a row")
    assert_true(Bool(_job_err(bad.value())), "decoding refuses it")
    var peek = peek_job(bad.value())
    if not peek:
        raise Error("the framing parses")
    assert_true(peek.value().label("team").value() == _b(0xFF, 0xFE), "the bytes")
    _client_is(bad.value(), "ci-1")


def main() raises:
    test_the_look_reads_the_labels_and_client_decoding_reads()
    test_a_missing_label_or_client_field_reads_as_none()
    test_a_row_whose_framing_does_not_parse_is_not_read()
    test_a_label_value_decoding_refuses_is_read_as_bytes()
    print("test_codec_peek: PASS")
