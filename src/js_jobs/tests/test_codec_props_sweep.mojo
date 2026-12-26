# =============================================================================
# test_codec_props_sweep.mojo: a row cut, flipped, spliced or made of arbitrary
# bytes is an error or a record that writes and reads back unchanged.
#
# The port of the generated-input properties of crates/js-jobs/src/codec_props.rs:
# `an_edited_job_row_fails_or_reads_back_unchanged_once_written_again`,
# `an_edited_allocation_row_fails_or_reads_back_unchanged_once_written_again`,
# `arbitrary_bytes_are_a_record_or_an_error_for_a_job`,
# `arbitrary_bytes_are_a_record_or_an_error_for_an_allocation`,
# `well_framed_fields_with_arbitrary_values_are_a_record_or_an_error_for_a_job`
# and `well_framed_fields_with_arbitrary_values_are_a_record_or_an_error_for_an_allocation`.
#
# Differences from the Rust tests: proptest's 256 generated cases per property
# are replaced by fixed cases. The edits are every single-byte edit of fixed
# rows (a full job, a bare job, a full allocation, a whole-host allocation and
# one with host ports): every truncation, three flips of every byte, an
# insertion of two bytes at every place and the removal of 1 and of 7 bytes at
# every place. The arbitrary bytes and the field soups come from a xorshift
# generator with a fixed seed, so every run reads the same rows. Each sweep also
# checks that some of its rows were refused and some were read, so a sweep that
# could not reach the decoder fails.
# =============================================================================

from std.testing import assert_true

from js_jobs.codec.alloc_row import decode_allocation, encode_allocation
from js_jobs.codec.core import Carried, FORMAT, Fields, Writer, be_u16, be_u32, be_u64
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import allocation, bare_job, full_job, shape
from js_jobs.codec.job_row import decode_job, encode_job
from js_jobs.record import Booked
from js_jobs.record_rows import AllocationRecord, JobRecord

# The seed of the generator that the proptest runs used.
comptime _SEED: UInt64 = 0x6A6F_6273_0001

# The newest format a job row may hold (the format of a job with no image).
comptime _NEWEST_JOB: UInt8 = 2
# A format byte no build of this one writes: what a later build's row holds.
comptime _LATER_FORMAT: UInt8 = 3


def _b(*values: Int) -> List[UInt8]:
    """The bytes `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _text(value: String) -> List[UInt8]:
    """The UTF-8 bytes of `value`."""
    var out = List[UInt8]()
    out.extend(Span(value.as_bytes()))
    return out^


def _cat(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    """`a` followed by `b`."""
    var out = a.copy()
    out.extend(Span(b))
    return out^


def _framed(items: List[List[UInt8]]) -> List[UInt8]:
    """A list value framed here, apart from the codec's own `list_value`: each
    item behind its length as 4 bytes."""
    var out = List[UInt8]()
    for i in range(len(items)):
        out.extend(Span(be_u32(UInt32(len(items[i])))))
        out.extend(Span(items[i]))
    return out^


def _f1(a: List[UInt8]) -> List[UInt8]:
    """A list value of one item."""
    var items = List[List[UInt8]]()
    items.append(a.copy())
    return _framed(items)


def _f2(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    """A list value of two items."""
    var items = List[List[UInt8]]()
    items.append(a.copy())
    items.append(b.copy())
    return _framed(items)


def _f3(a: List[UInt8], b: List[UInt8], c: List[UInt8]) -> List[UInt8]:
    """A list value of three items."""
    var items = List[List[UInt8]]()
    items.append(a.copy())
    items.append(b.copy())
    items.append(c.copy())
    return _framed(items)


def _f4(
    a: List[UInt8], b: List[UInt8], c: List[UInt8], d: List[UInt8]
) -> List[UInt8]:
    """A list value of four items."""
    var items = List[List[UInt8]]()
    items.append(a.copy())
    items.append(b.copy())
    items.append(c.copy())
    items.append(d.copy())
    return _framed(items)


def _seconds(secs: UInt64) -> List[UInt8]:
    """A time of whole seconds as a row holds it."""
    return _cat(be_u64(secs), be_u32(0))


@fieldwise_init
struct _Fld(Copyable, Movable):
    """One field of a literal row."""

    var tag: Int
    var value: List[UInt8]


def _literal_row(fields: List[_Fld]) -> List[UInt8]:
    """A row of format 1 holding `fields` in the order given."""
    var out = List[UInt8]()
    out.append(1)
    for i in range(len(fields)):
        out.extend(Span(be_u16(UInt16(fields[i].tag))))
        out.extend(Span(be_u32(UInt32(len(fields[i].value)))))
        out.extend(Span(fields[i].value))
    return out^


def _write(fields: Fields) raises -> List[UInt8]:
    """The row of `fields`, in tag order, in the format they were read in."""
    var writer = Writer()
    writer.fields = fields.fields.copy()
    return writer.finish_as(fields.format, Carried())


def _field_of(row: List[UInt8], tag: Int) -> Optional[List[UInt8]]:
    """The value of field `tag` in `row`, if the row parses and holds it."""
    try:
        var fields = Fields.parse(row, _NEWEST_JOB)
        return fields.take_raw(UInt16(tag))
    except:
        return None


def _with(row: List[UInt8], tag: Int, value: List[UInt8]) raises -> List[UInt8]:
    """`row` with its field `tag` set to `value`."""
    var fields = Fields.parse(row, _NEWEST_JOB)
    fields.insert_raw(UInt16(tag), value.copy())
    return _write(fields)


def _without(row: List[UInt8], tag: Int) raises -> List[UInt8]:
    """`row` without its field `tag`."""
    var fields = Fields.parse(row, _NEWEST_JOB)
    _ = fields.take_raw(UInt16(tag))
    return _write(fields)


def _is(found: Optional[List[UInt8]], expected: List[UInt8]) -> Bool:
    """Whether `found` holds exactly the bytes `expected`."""
    if not found:
        return False
    return found.value() == expected


def _job_row(job: JobRecord) raises -> List[UInt8]:
    """The row of `job`."""
    return encode_job(job)


def _allocation_row(allocation: AllocationRecord) raises -> List[UInt8]:
    """The row of `allocation`."""
    return encode_allocation(allocation)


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


def _expect(
    why: Optional[DecodeError], expected: DecodeError, what: String
) raises:
    """Raises unless `why` is the error `expected`."""
    if not why:
        raise Error(what + ": expected " + String(expected) + ", got a record")
    if why.value() != expected:
        raise Error(
            what + ": expected " + String(expected) + ", got " + String(why.value())
        )


struct _Rng(Copyable, Movable):
    """A xorshift64 generator: the same numbers on every run."""

    var state: UInt64

    def __init__(out self, seed: UInt64):
        self.state = seed

    def next(mut self) -> UInt64:
        """The next number."""
        var x = self.state
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        self.state = x
        return x

    def below(mut self, bound: Int) -> Int:
        """A number from 0 up to but not including `bound`."""
        return Int(self.next() % UInt64(bound))

    def bytes(mut self, count: Int) -> List[UInt8]:
        """`count` bytes."""
        var out = List[UInt8]()
        for _ in range(count):
            out.append(UInt8(self.next() & 0xFF))
        return out^


struct _Tally(Copyable, Movable):
    """How many rows of a sweep were read as records and how many refused."""

    var read: Int
    var refused: Int

    def __init__(out self):
        self.read = 0
        self.refused = 0


def _try_job(row: List[UInt8]) -> Optional[JobRecord]:
    """The job `row` holds, or nothing when it is refused."""
    try:
        return decode_job(row)
    except:
        return None


def _try_allocation(row: List[UInt8]) -> Optional[AllocationRecord]:
    """The allocation `row` holds, or nothing when it is refused."""
    try:
        return decode_allocation(row)
    except:
        return None


def _check_job(row: List[UInt8], mut tally: _Tally) raises:
    """Raises unless `row` is refused or reads as a job that writes and reads
    back unchanged."""
    var read = _try_job(row)
    if not read:
        tally.refused += 1
        return
    tally.read += 1
    var again = encode_job(read.value())
    if not (decode_job(again) == read.value()):
        raise Error(
            "a row that read as a job did not read back unchanged once written"
            " again"
        )


def _check_allocation(row: List[UInt8], mut tally: _Tally) raises:
    """Raises unless `row` is refused or reads as an allocation that writes and
    reads back unchanged."""
    var read = _try_allocation(row)
    if not read:
        tally.refused += 1
        return
    tally.read += 1
    var again = encode_allocation(read.value())
    if not (decode_allocation(again) == read.value()):
        raise Error(
            "a row that read as an allocation did not read back unchanged once"
            " written again"
        )


def _edits(row: List[UInt8]) -> List[List[UInt8]]:
    """Every single-byte edit of `row`: each truncation, three flips of each
    byte, two inserted bytes at each place, and 1 and 7 bytes removed at each
    place."""
    var out = List[List[UInt8]]()
    var n = len(row)
    for cut in range(n + 1):
        out.append(List[UInt8](row[0:cut]))
    for i in range(n):
        for mask in [1, 128, 255]:
            var flipped = row.copy()
            flipped[i] = flipped[i] ^ UInt8(mask)
            out.append(flipped^)
    for i in range(n + 1):
        for byte in [0, 255]:
            var grown = row.copy()
            grown.insert(i, UInt8(byte))
            out.append(grown^)
    for i in range(n):
        for length in [1, 7]:
            var shrunk = List[UInt8]()
            var head = List[UInt8](row[0:i])
            shrunk.extend(Span(head))
            var stop = i + length
            if stop > n:
                stop = n
            var tail = List[UInt8](row[stop:n])
            shrunk.extend(Span(tail))
            out.append(shrunk^)
    return out^


def _sweep_job(row: List[UInt8], mut tally: _Tally) raises:
    """Checks every edit of the job row `row`."""
    var edits = _edits(row)
    for i in range(len(edits)):
        _check_job(edits[i], tally)


def _sweep_allocation(row: List[UInt8], mut tally: _Tally) raises:
    """Checks every edit of the allocation row `row`."""
    var edits = _edits(row)
    for i in range(len(edits)):
        _check_allocation(edits[i], tally)


def test_an_edited_job_row_fails_or_reads_back_unchanged_once_written_again() raises:
    """Every truncation, flip, insertion and removal of the row of a full job
    and of a bare job is refused with an error or reads as a job that writes and
    reads back unchanged. Catches a decoder that fails on a row cut or spliced
    anywhere (a crash), or reads a damaged row as a record that does not
    survive a rewrite."""
    var tally = _Tally()
    _sweep_job(_job_row(full_job()), tally)
    _sweep_job(_job_row(bare_job()), tally)
    assert_true(tally.refused > 0, "some edited rows are refused")
    assert_true(tally.read > 0, "some edited rows still read")


def test_an_edited_allocation_row_fails_or_reads_back_unchanged_once_written_again() raises:
    """Every truncation, flip, insertion and removal of the rows of an
    allocation of a shape, of the whole host and of one with host ports is
    refused with an error or reads as an allocation that writes and reads back
    unchanged. Catches a decoder that fails on a row cut or spliced anywhere (a
    crash), or reads a damaged row as a record that does not survive a
    rewrite."""
    var tally = _Tally()
    _sweep_allocation(_allocation_row(allocation(shape())), tally)
    _sweep_allocation(_allocation_row(allocation(Booked.whole_host())), tally)
    var ported = allocation(shape())
    ported.host_ports = List[UInt16]()
    ported.host_ports.append(80)
    ported.host_ports.append(8080)
    _sweep_allocation(_allocation_row(ported), tally)
    assert_true(tally.refused > 0, "some edited rows are refused")
    assert_true(tally.read > 0, "some edited rows still read")


def test_arbitrary_bytes_are_a_record_or_an_error_for_a_job() raises:
    """Bytes of any length up to 63 are refused as a job or read as a job that
    writes and reads back unchanged. Catches a decoder that fails on bytes no
    writer produced."""
    var rng = _Rng(_SEED)
    var tally = _Tally()
    for _ in range(400):
        var n = rng.below(64)
        _check_job(rng.bytes(n), tally)
    assert_true(tally.refused > 0, "some bytes are refused")


def test_arbitrary_bytes_are_a_record_or_an_error_for_an_allocation() raises:
    """Bytes of any length up to 63 are refused as an allocation or read as an
    allocation that writes and reads back unchanged. Catches a decoder that
    fails on bytes no writer produced."""
    var rng = _Rng(_SEED)
    var tally = _Tally()
    for _ in range(400):
        var n = rng.below(64)
        _check_allocation(rng.bytes(n), tally)
    assert_true(tally.refused > 0, "some bytes are refused")


def _soup(mut rng: _Rng) -> List[UInt8]:
    """A row whose framing is sound and whose fields have a tag from 1 to 58 and
    up to 13 arbitrary bytes, up to 9 of them, a tag possibly twice."""
    var fields = List[_Fld]()
    for _ in range(rng.below(10)):
        var tag = 1 + rng.below(58)
        var length = rng.below(14)
        fields.append(_Fld(tag, rng.bytes(length)))
    return _literal_row(fields)


def _soup_of(row: List[UInt8], mut rng: _Rng) raises -> List[List[UInt8]]:
    """Rows of the fields of `row` with one field at a time left as it is,
    emptied, given one zero byte, and given arbitrary bytes six times."""
    var out = List[List[UInt8]]()
    var fields = Fields.parse(row, _NEWEST_JOB)
    var tags = fields.tags()
    for i in range(len(tags)):
        var tag = Int(tags[i])
        # The field as it is, an empty one and one zero byte, then six random
        # values.
        out.append(_with(row, tag, fields.get_raw(tags[i]).value()))
        out.append(_with(row, tag, List[UInt8]()))
        out.append(_with(row, tag, _b(0)))
        for _ in range(6):
            var length = rng.below(20)
            out.append(_with(row, tag, rng.bytes(length)))
    return out^


def test_well_framed_fields_with_arbitrary_values_are_a_record_or_an_error_for_a_job() raises:
    """A row of well-framed fields with arbitrary values, and a real row with
    one field at a time given arbitrary bytes, are refused as a job or read as a
    job that writes and reads back unchanged. Catches a field reader that fails
    on a value no writer produced, once the framing is sound."""
    var rng = _Rng(_SEED)
    var tally = _Tally()
    for _ in range(400):
        _check_job(_soup(rng), tally)
    assert_true(tally.refused > 0, "some soups are refused")
    var real = _Tally()
    var rows = _soup_of(_job_row(full_job()), rng)
    for i in range(len(rows)):
        _check_job(rows[i], real)
    assert_true(real.refused > 0, "some changed fields are refused")
    assert_true(real.read > 0, "some changed fields still read")


def test_well_framed_fields_with_arbitrary_values_are_a_record_or_an_error_for_an_allocation() raises:
    """A row of well-framed fields with arbitrary values, and a real row with
    one field at a time given arbitrary bytes, are refused as an allocation or
    read as an allocation that writes and reads back unchanged. Catches a field
    reader that fails on a value no writer produced, once the framing is
    sound."""
    var rng = _Rng(_SEED)
    var tally = _Tally()
    for _ in range(400):
        _check_allocation(_soup(rng), tally)
    assert_true(tally.refused > 0, "some soups are refused")
    var real = _Tally()
    var rows = _soup_of(_allocation_row(allocation(shape())), rng)
    for i in range(len(rows)):
        _check_allocation(rows[i], real)
    assert_true(real.refused > 0, "some changed fields are refused")
    assert_true(real.read > 0, "some changed fields still read")


def main() raises:
    test_an_edited_job_row_fails_or_reads_back_unchanged_once_written_again()
    test_an_edited_allocation_row_fails_or_reads_back_unchanged_once_written_again()
    test_arbitrary_bytes_are_a_record_or_an_error_for_a_job()
    test_arbitrary_bytes_are_a_record_or_an_error_for_an_allocation()
    test_well_framed_fields_with_arbitrary_values_are_a_record_or_an_error_for_a_job()
    test_well_framed_fields_with_arbitrary_values_are_a_record_or_an_error_for_an_allocation()
    print("test_codec_props_sweep: PASS")
