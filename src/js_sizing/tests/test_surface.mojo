# =============================================================================
# test_surface.mojo: the parts of the package's surface that the ported tests
# reach only in passing: the names its values write, the UTF-8 check of the
# record text, the equality of run results and summaries, and a summary with no
# memory sample.
#
# These tests have no Rust counterpart; they are added for the lines and
# branches the ported tests leave unrun.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    CpuSample,
    Day,
    Discard,
    Fallback,
    GIB,
    Level,
    Observed,
    Outcome,
    Run,
    Shape,
    Summary,
    CPU_MIN_MILLIS,
    RecordReader,
    RecordWriter,
    is_utf8,
)


comptime DAY = Day(100)


def _success(peak: UInt64) -> Run:
    """A success that used `peak`, booked high enough never to have touched its
    limit."""
    var booked = peak
    if booked < 4 * GIB:
        booked = 4 * GIB
    return Run(Outcome.Success, 2000000, peak, booked, None, 0, 0, 0, None, None, False)


def _kill(booked: UInt64, used: UInt64, raised: Optional[UInt64]) -> Run:
    """An own-limit kill of an attempt booked at `booked` that had used
    `used`."""
    var run = _success(0)
    run.outcome = Outcome.OwnLimitKill
    run.peak_memory_bytes = used
    run.booked_memory_bytes = booked
    run.raised_memory_bytes = raised
    return run^


def _heavy_kill() -> Run:
    """The kill that sets a 16 GiB floor (booked 4 GiB, ladder retries at 16
    GiB)."""
    return _kill(4 * GIB, 6 * GIB + GIB // 2, 16 * GIB)


def _b(*values: UInt8) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(v)
    return out^


def test_values_write_their_names() raises:
    assert_equal(String(Basis.Cgroup), "Cgroup")
    assert_equal(String(Basis.MacFootprint), "MacFootprint")
    assert_equal(String(Shape(12)), "12")
    assert_equal(String(Cfg(34)), "34")
    assert_equal(String(Level.L1), "L1")
    assert_equal(String(Level.L2), "L2")
    assert_equal(String(CpuSample.Kept), "Kept")
    assert_equal(String(CpuSample.Raised), "Raised")
    assert_equal(String(CpuSample.Dropped), "Dropped")
    assert_equal(String(CpuSample.Skipped), "Skipped")
    assert_equal(String(Fallback.Missing), "Missing")
    assert_equal(String(Fallback.Stale), "Stale")
    assert_equal(String(Fallback.Cold), "Cold")
    assert_equal(String(Fallback.Corrupt), "Corrupt")
    assert_equal(String(Fallback.OverCap), "OverCap")


def test_text_must_be_strict_utf8() raises:
    assert_true(is_utf8(_b(0x61, 0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80)))
    assert_true(is_utf8(_b(0xE0, 0xA0, 0x80)))
    assert_true(is_utf8(_b(0xED, 0x9F, 0xBF)))
    assert_true(is_utf8(_b(0xF0, 0x90, 0x80, 0x80)))
    assert_true(is_utf8(_b(0xF4, 0x8F, 0xBF, 0xBF)))
    # A three-byte form that could be two bytes.
    assert_false(is_utf8(_b(0xE0, 0x80, 0x80)))
    # A surrogate.
    assert_false(is_utf8(_b(0xED, 0xA0, 0x80)))
    # A four-byte form that could be three bytes.
    assert_false(is_utf8(_b(0xF0, 0x80, 0x80, 0x80)))
    # Past the last code point.
    assert_false(is_utf8(_b(0xF4, 0x90, 0x80, 0x80)))
    assert_false(is_utf8(_b(0xF5, 0x80, 0x80, 0x80)))
    # A byte that starts nothing.
    assert_false(is_utf8(_b(0x80)))
    assert_false(is_utf8(_b(0xFF)))
    # A form cut short.
    assert_false(is_utf8(_b(0xE2, 0x82)))
    assert_false(is_utf8(_b(0xC3)))
    # A continuation byte that is not one.
    assert_false(is_utf8(_b(0xC3, 0x28)))
    assert_false(is_utf8(_b(0xE2, 0x82, 0x41)))
    assert_false(is_utf8(_b(0xF0, 0x9F, 0x98, 0x41)))


def test_a_reader_refuses_what_a_record_cannot_hold() raises:
    var short = RecordReader(_b(1, 0xFF), 0)
    _ = short.byte()
    _ = short.u32()
    assert_false(short.ok())
    var wide = RecordWriter(1)
    wide.varint(UInt64(4294967296))
    var reader = RecordReader(wide.bytes.copy(), 1)
    _ = reader.u32()
    assert_false(reader.ok())
    var tall = RecordWriter(1)
    tall.varint(256)
    var narrow = RecordReader(tall.bytes.copy(), 1)
    _ = narrow.u8()
    assert_false(narrow.ok())
    var good = RecordWriter(1)
    good.varint(255)
    good.varint(4294967295)
    var both = RecordReader(good.bytes.copy(), 1)
    assert_equal(both.u8(), UInt8(255))
    assert_equal(both.u32(), UInt32(4294967295))
    assert_true(both.ok())


def test_results_of_a_run_compare_by_value() raises:
    var kept = Observed(None, CpuSample.Kept)
    assert_true(kept == Observed(None, CpuSample.Kept))
    assert_true(kept != Observed(None, CpuSample.Raised))
    assert_true(kept != Observed(Discard.Untrusted, CpuSample.Kept))
    assert_true(Observed(Discard.Untrusted, CpuSample.Kept) != kept)
    assert_true(
        Observed(Discard.Untrusted, CpuSample.Kept) != Observed(Discard.OverCap, CpuSample.Kept)
    )
    assert_true(
        Observed(Discard.OverCap, CpuSample.Kept) == Observed(Discard.OverCap, CpuSample.Kept)
    )
    assert_true(Bool(Observed(Discard.OverCap, CpuSample.Kept).memory))
    assert_false(Bool(kept.memory))


def test_summaries_that_differ_in_their_last_kill_are_not_equal() raises:
    var b = Bounds.default()
    var killed_cold = Summary(Basis.Cgroup, DAY)
    _ = killed_cold.observe(_heavy_kill(), DAY, b)
    var killed_late = Summary(Basis.Cgroup, DAY)
    _ = killed_late.observe(_success(GIB), DAY, b)
    _ = killed_late.observe(_heavy_kill(), DAY, b)
    var never = Summary(Basis.Cgroup, DAY)
    assert_true(killed_cold == killed_cold.copy())
    assert_true(killed_cold != never)
    assert_true(never != killed_cold)
    assert_true(killed_cold != killed_late)
    assert_true(killed_late == killed_late.copy())


def test_a_summary_with_no_sample_has_no_memory_figure() raises:
    var b = Bounds.default()
    var empty = Summary(Basis.Cgroup, DAY)
    assert_false(Bool(empty.peak_memory(b)))
    assert_false(Bool(empty.median_memory(b, DAY)))
    assert_false(Bool(empty.mean_memory()))
    assert_equal(Summary.booking(0, b), CPU_MIN_MILLIS)
    var tiny = Bounds.default()
    tiny.node_cpu_millis = 100
    assert_equal(Summary.booking(0, tiny), UInt32(100))
    assert_equal(Summary.booking(5000000, b), b.node_cpu_millis)


def main() raises:
    test_values_write_their_names()
    test_text_must_be_strict_utf8()
    test_a_reader_refuses_what_a_record_cannot_hold()
    test_results_of_a_run_compare_by_value()
    test_summaries_that_differ_in_their_last_kill_are_not_equal()
    test_a_summary_with_no_sample_has_no_memory_figure()
    print("test_surface: PASS")
