# =============================================================================
# test_codec_vm_fields.mojo: a job's VM in its job row (tag 83): it reads back
# as written, a job without one writes no tag (the bytes a build before the
# field wrote) and a row without it reads as a job of the host's own runtime,
# and each malformed value is refused by its tag.
#
# Port of crates/js-jobs/src/codec/vm_fields_tests.rs.
#
# Differences from the Rust code: the helpers of `codec/tests` are local.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import HostId, VmImage
from js_jobs.codec.core import (
    Carried,
    Fields,
    Writer,
    list_value,
    text_bytes,
    texts_value,
    time_bytes,
)
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import field_of, full_job, set_field
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.codec.vm_fields import VM
from js_jobs.record import VmJob
from js_jobs.record_rows import JobRecord

comptime HEX: StaticString = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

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


def _image() raises -> VmImage:
    """The guest image of the tests."""
    return VmImage.of("blackbox", String(HEX))


def _vm(outputs: List[String]) raises -> VmJob:
    """A VM job of the image with `outputs`."""
    return VmJob(image=_image(), outputs=outputs.copy())


def _job_with(vm: Optional[VmJob]) raises -> JobRecord:
    """`full_job` with `vm` as its VM."""
    var job = full_job()
    job.spec.vm = vm.copy()
    return job^


def test_a_jobs_vm_round_trips() raises:
    """A VM job's field is its image's text and its outputs as a list, in
    order, and the row reads back as the job, with no outputs and with two.
    Catches outputs reordered or dropped, and an image written as something
    other than its reference."""
    for kase in range(2):
        var outputs = List[String]()
        if kase == 1:
            outputs.append("/out/report.xml")
            outputs.append("/var/log/suite.log")
        var job = _job_with(Optional[VmJob](_vm(outputs)))
        var row = _job_row(job)
        var expected = _fr(_t(_image().as_str()), texts_value(outputs))
        _field_is(row, VM, expected, String(kase))
        _job_reads_as(row, job, String(kase))


def test_no_vm_writes_no_tag_and_a_row_without_it_reads_as_none() raises:
    """A job of the host's own runtime writes no tag 83, so its row is the
    bytes a build before the field wrote, and such a row reads as a job with
    no VM. Catches a `None` written as an empty value, which a build before
    the field would carry and a later one refuse."""
    var row = _job_row(_job_with(Optional[VmJob]()))
    _field_absent(row, VM, "no vm")
    var outputs = List[String]()
    outputs.append("/out")
    var asked = _job_row(_job_with(Optional[VmJob](_vm(outputs))))
    assert_true(_without(asked, VM) == row, "the row without the tag")
    _job_reads_as(row, _job_with(Optional[VmJob]()), "no vm")


def test_a_malformed_vm_field_is_refused_by_its_tag() raises:
    """A VM field with one item or three, an image that is not UTF-8 or not a
    guest image reference (no digest, or a tag in its name), and outputs that
    are not a list of texts are each refused by tag 83. Catches a field read
    past its items, and a reference that the job service would refuse read
    back as if it had taken it."""
    var row = _job_row(_job_with(Optional[VmJob]()))
    var image = _t(_image().as_str())
    var no_outputs = _fr()
    var bad = DecodeError.bad_value(VM)
    var not_utf8 = DecodeError.not_utf8(VM)
    _expect(_job_err(_with(row, VM, _fr(image))), bad, "one item")
    _expect(
        _job_err(_with(row, VM, _fr(image, no_outputs, no_outputs))),
        bad,
        "three items",
    )
    _expect(
        _job_err(_with(row, VM, _fr(_b(0xFF), no_outputs))),
        not_utf8,
        "an image that is not text",
    )
    _expect(
        _job_err(_with(row, VM, _fr(_t("blackbox"), no_outputs))),
        bad,
        "no digest",
    )
    _expect(
        _job_err(
            _with(row, VM, _fr(_t("blackbox:1@sha256:" + String(HEX)), no_outputs))
        ),
        bad,
        "a tag in the name",
    )
    _expect(
        _job_err(_with(row, VM, _fr(image, _fr(_b(0xFF))))),
        not_utf8,
        "an output that is not text",
    )
    _expect(_job_err(_with(row, VM, _b(0, 0, 0, 9))), bad, "a cut list")


def main() raises:
    test_a_jobs_vm_round_trips()
    test_no_vm_writes_no_tag_and_a_row_without_it_reads_as_none()
    test_a_malformed_vm_field_is_refused_by_its_tag()
    print("test_codec_vm_fields: PASS")
