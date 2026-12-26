# =============================================================================
# test_series.mojo: the memory and CPU series of a job's result, their peak and
# throttle counters (series.mojo): wire form, well-formedness, bounds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.codec import DecodeError, parse_document, text_of
from js_wire.series import (
    CPU_SERIES_MAX_POINTS,
    CPU_SERIES_POINTS_PER_CORE,
    MEMORY_SERIES_BYTES_PER_POINT,
    MEMORY_SERIES_MAX_POINTS,
    CpuPeak,
    CpuSeries,
    CpuThrottle,
    MemorySeries,
)


def _mem(text: String) raises DecodeError -> MemorySeries:
    return MemorySeries.from_json(parse_document(text))


def _cpu(text: String) raises DecodeError -> CpuSeries:
    return CpuSeries.from_json(parse_document(text))


def _mem_refused(text: String) raises -> Bool:
    try:
        _ = _mem(text)
    except e:
        return True
    return False


def _cpu_refused(text: String) raises -> Bool:
    try:
        _ = _cpu(text)
    except e:
        return True
    return False


def _mem_text(s: MemorySeries) -> String:
    var buf = List[UInt8]()
    s.write_json(buf)
    return text_of(buf)


def _cpu_text(s: CpuSeries) -> String:
    var buf = List[UInt8]()
    s.write_json(buf)
    return text_of(buf)


def _mem_series() -> MemorySeries:
    return MemorySeries(1, [UInt32(512), 1024, 768], 2_500_000)


def _cpu_series() -> CpuSeries:
    return CpuSeries(1, [UInt16(32), 24, 16], 2_500_000)


def _points_json(n: Int) -> String:
    var out = String("[")
    for i in range(n):
        if i > 0:
            out += ","
        out += "1"
    return out + "]"


def test_the_caps_are_the_documented_ones() raises:
    """A point of a memory series is a MiB, a CPU point a sixteenth of a core,
    and each series holds at most 128 points."""
    assert_equal(MEMORY_SERIES_MAX_POINTS, 128)
    assert_equal(MEMORY_SERIES_BYTES_PER_POINT, UInt64(1 << 20))
    assert_equal(CPU_SERIES_MAX_POINTS, 128)
    assert_equal(CPU_SERIES_POINTS_PER_CORE, UInt64(16))


def test_a_memory_series_has_the_exact_wire_form() raises:
    """A memory series writes its granularity, points in order and run length,
    `partial` and `counts_swap` only when true, and reads back as itself."""
    var s = _mem_series()
    var text = _mem_text(s)
    assert_equal(text, '{"granularity_secs":1,"points":[512,1024,768],"run_usec":2500000}')
    assert_true(_mem(text) == s)
    var partial = MemorySeries(1, [UInt32(512), 1024, 768], 2_500_000, partial=True)
    assert_equal(
        _mem_text(partial),
        '{"granularity_secs":1,"points":[512,1024,768],"run_usec":2500000,"partial":true}',
    )
    assert_true(_mem(_mem_text(partial)) == partial)


def test_a_series_that_counts_swap_says_so_and_an_older_one_does_not() raises:
    """`counts_swap` is written when true, left out when false, absent reads
    as false, `false` reads as false, and a non-boolean fails the series."""
    var counting = MemorySeries(1, [UInt32(512), 1024, 768], 2_500_000, counts_swap=True)
    var text = _mem_text(counting)
    assert_equal(
        text,
        '{"granularity_secs":1,"points":[512,1024,768],"run_usec":2500000,"counts_swap":true}',
    )
    assert_true(_mem(text) == counting)
    var both = MemorySeries(1, [UInt32(1)], 1, partial=True, counts_swap=True)
    assert_equal(_mem_text(both), '{"granularity_secs":1,"points":[1],"run_usec":1,"partial":true,"counts_swap":true}')
    assert_true(_mem(_mem_text(both)) == both)
    var older = '{"granularity_secs":1,"points":[512,1024,768],"run_usec":2500000}'
    assert_false(_mem(older).counts_swap)
    var unset = '{"granularity_secs":1,"points":[512,1024,768],"run_usec":2500000,"counts_swap":false}'
    assert_true(_mem(unset) == _mem_series())
    assert_true(_mem_refused('{"granularity_secs":1,"points":[1],"run_usec":1,"counts_swap":1}'))


def test_a_series_at_its_widest_adds_its_bytes_to_a_result() raises:
    """A memory series of 128 points of `u32::MAX` at the widest granularity
    writes 1533 - 17 bytes (the figure of the Rust test less the key and the
    comma that its result adds), and a CPU series 871 - 14."""
    var points = List[UInt32]()
    for _ in range(MEMORY_SERIES_MAX_POINTS):
        points.append(UInt32.MAX)
    var widest = MemorySeries(UInt32(1) << 31, points^, UInt64.MAX, partial=True, counts_swap=True)
    assert_equal(_mem_text(widest).byte_length(), 1533 - 17)
    assert_true(_mem(_mem_text(widest)) == widest)
    var cpoints = List[UInt16]()
    for _ in range(CPU_SERIES_MAX_POINTS):
        cpoints.append(UInt16.MAX)
    var cwidest = CpuSeries(UInt32(1) << 31, cpoints^, UInt64.MAX, partial=True)
    assert_equal(_cpu_text(cwidest).byte_length(), 871 - 14)
    assert_true(_cpu(_cpu_text(cwidest)) == cwidest)


def test_a_malformed_memory_series_does_not_decode() raises:
    """A memory series that is not an object, has a granularity that is not a
    power of two, more than 128 points, a point past 32 bits, or no
    `run_usec`, fails to decode."""
    assert_true(_mem_refused('"1,2,3"'))
    assert_true(_mem_refused('{"granularity_secs":3,"points":[1],"run_usec":1}'))
    assert_true(_mem_refused('{"granularity_secs":0,"points":[1],"run_usec":1}'))
    assert_true(
        _mem_refused('{"granularity_secs":2,"points":' + _points_json(MEMORY_SERIES_MAX_POINTS + 1) + ',"run_usec":1}')
    )
    assert_true(_mem_refused('{"granularity_secs":1,"points":[4294967296],"run_usec":1}'))
    assert_true(_mem_refused('{"granularity_secs":1,"points":[1]}'))
    assert_true(_mem_refused('{"points":[1],"run_usec":1}'))
    assert_true(_mem_refused('{"granularity_secs":1,"run_usec":1}'))
    assert_true(_mem_refused('{"granularity_secs":1,"points":1,"run_usec":1}'))


def test_the_refusal_names_the_rule_broken() raises:
    """The text of a refused series names the granularity, or the number of
    points and the cap, and never the points themselves."""
    var message = String()
    try:
        _ = _mem('{"granularity_secs":3,"points":[1],"run_usec":1}')
    except e:
        message = String(e)
    assert_equal(message, "granularity_secs 3 is not a power of two")
    try:
        _ = _cpu('{"granularity_secs":1,"points":' + _points_json(129) + ',"run_usec":1}')
    except e:
        message = String(e)
    assert_equal(message, "129 points, more than 128")


def test_a_memory_series_at_its_bounds_decodes() raises:
    """No points, exactly 128 points of `u32::MAX`, a granularity of one second
    and one of 2^31 seconds decode."""
    var empty = MemorySeries(1, List[UInt32](), 2_500_000)
    assert_equal(_mem_text(empty), '{"granularity_secs":1,"points":[],"run_usec":2500000}')
    assert_true(_mem(_mem_text(empty)) == empty)
    var points = List[UInt32]()
    for _ in range(MEMORY_SERIES_MAX_POINTS):
        points.append(UInt32.MAX)
    var full = MemorySeries(UInt32(1) << 31, points^, 2_500_000)
    assert_true(_mem(_mem_text(full)) == full)
    assert_equal(len(_mem(_mem_text(full)).points), 128)


def test_equality_of_memory_series_looks_at_every_field() raises:
    """Two memory series are equal only when granularity, points, run,
    `partial` and `counts_swap` all are."""
    var a = _mem_series()
    assert_true(a == _mem_series())
    assert_true(a != MemorySeries(2, [UInt32(512), 1024, 768], 2_500_000))
    assert_true(a != MemorySeries(1, [UInt32(512), 1024], 2_500_000))
    assert_true(a != MemorySeries(1, [UInt32(512), 1024, 768], 2_500_001))
    assert_true(a != MemorySeries(1, [UInt32(512), 1024, 768], 2_500_000, partial=True))
    assert_true(a != MemorySeries(1, [UInt32(512), 1024, 768], 2_500_000, counts_swap=True))


def test_a_cpu_series_has_the_exact_wire_form() raises:
    """A CPU series writes its granularity, points in order and run length,
    `partial` only when true, and reads back as itself."""
    var s = _cpu_series()
    var text = _cpu_text(s)
    assert_equal(text, '{"granularity_secs":1,"points":[32,24,16],"run_usec":2500000}')
    assert_true(_cpu(text) == s)
    var partial = CpuSeries(1, [UInt16(32), 24, 16], 2_500_000, partial=True)
    assert_equal(
        _cpu_text(partial),
        '{"granularity_secs":1,"points":[32,24,16],"run_usec":2500000,"partial":true}',
    )
    assert_true(_cpu(_cpu_text(partial)) == partial)
    assert_true(_cpu('{"granularity_secs":1,"points":[32,24,16],"run_usec":2500000,"partial":false}') == s)


def test_a_malformed_cpu_series_does_not_decode() raises:
    """A CPU series that is not an object, has a granularity that is not a
    power of two, more than 128 points, a point past 16 bits, or no
    `run_usec`, fails to decode."""
    assert_true(_cpu_refused('"1,2,3"'))
    assert_true(_cpu_refused('{"granularity_secs":3,"points":[1],"run_usec":1}'))
    assert_true(_cpu_refused('{"granularity_secs":0,"points":[1],"run_usec":1}'))
    assert_true(
        _cpu_refused('{"granularity_secs":2,"points":' + _points_json(CPU_SERIES_MAX_POINTS + 1) + ',"run_usec":1}')
    )
    assert_true(_cpu_refused('{"granularity_secs":1,"points":[65536],"run_usec":1}'))
    assert_true(_cpu_refused('{"granularity_secs":1,"points":[1]}'))
    assert_true(_cpu_refused('{"granularity_secs":1,"run_usec":1}'))
    assert_true(_cpu_refused('{"granularity_secs":1,"points":{},"run_usec":1}'))
    assert_true(_cpu_refused('{"granularity_secs":1,"points":[1],"run_usec":1,"partial":"yes"}'))


def test_a_cpu_series_at_its_bounds_decodes() raises:
    """No points, exactly 128 points of `u16::MAX`, a granularity of one
    second and one of 2^31 seconds decode."""
    var empty = CpuSeries(1, List[UInt16](), 2_500_000)
    assert_true(_cpu(_cpu_text(empty)) == empty)
    var points = List[UInt16]()
    for _ in range(CPU_SERIES_MAX_POINTS):
        points.append(UInt16.MAX)
    var full = CpuSeries(UInt32(1) << 31, points^, 2_500_000)
    assert_true(_cpu(_cpu_text(full)) == full)


def test_equality_of_cpu_series_looks_at_every_field() raises:
    """Two CPU series are equal only when granularity, points, run and
    `partial` all are."""
    var a = _cpu_series()
    assert_true(a == _cpu_series())
    assert_true(a != CpuSeries(2, [UInt16(32), 24, 16], 2_500_000))
    assert_true(a != CpuSeries(1, [UInt16(32), 24], 2_500_000))
    assert_true(a != CpuSeries(1, [UInt16(32), 24, 16], 2_500_001))
    assert_true(a != CpuSeries(1, [UInt16(32), 24, 16], 2_500_000, partial=True))


def test_a_cpu_peak_reads_and_writes_both_members() raises:
    """A peak writes `millicores` then `window_usec`, reads back as itself,
    and refuses a missing member or a non-object."""
    var peak = CpuPeak(3500, 2_000_000)
    var buf = List[UInt8]()
    peak.write_json(buf)
    assert_equal(text_of(buf), '{"millicores":3500,"window_usec":2000000}')
    assert_true(CpuPeak.from_json(parse_document(text_of(buf))) == peak)
    assert_true(peak != CpuPeak(3500, 1))
    assert_true(peak != CpuPeak(1, 2_000_000))
    var refused = 0
    for bad in ['{"millicores":1}', '{"window_usec":1}', "[]"]:
        try:
            _ = CpuPeak.from_json(parse_document(bad))
        except e:
            refused += 1
    assert_equal(refused, 3)


def test_a_cpu_throttle_reads_and_writes_both_members() raises:
    """The counters write `periods` then `throttled_periods`, read back as
    themselves, and refuse a missing member or a non-object."""
    var t = CpuThrottle(5597, 5585)
    var buf = List[UInt8]()
    t.write_json(buf)
    assert_equal(text_of(buf), '{"periods":5597,"throttled_periods":5585}')
    assert_true(CpuThrottle.from_json(parse_document(text_of(buf))) == t)
    assert_true(t != CpuThrottle(5597, 1))
    assert_true(t != CpuThrottle(1, 5585))
    var refused = 0
    for bad in ['{"periods":1}', '{"throttled_periods":1}', "1"]:
        try:
            _ = CpuThrottle.from_json(parse_document(bad))
        except e:
            refused += 1
    assert_equal(refused, 3)


def test_the_throttled_share_is_thousandths_of_the_periods_and_zero_without_any() raises:
    """The share is thousandths of the periods; a group with no periods has
    none, and the largest counters do not overflow."""
    assert_equal(CpuThrottle(0, 0).throttled_permille(), UInt64(0))
    assert_equal(CpuThrottle(5597, 5585).throttled_permille(), UInt64(997))
    assert_equal(CpuThrottle(4, 1).throttled_permille(), UInt64(250))
    assert_equal(CpuThrottle(4, 4).throttled_permille(), UInt64(1000))
    assert_equal(CpuThrottle(UInt64.MAX, UInt64.MAX).throttled_permille(), UInt64(1000))
    assert_equal(CpuThrottle(0, UInt64.MAX).throttled_permille(), UInt64.MAX)


def main() raises:
    test_the_caps_are_the_documented_ones()
    test_a_memory_series_has_the_exact_wire_form()
    test_a_series_that_counts_swap_says_so_and_an_older_one_does_not()
    test_a_series_at_its_widest_adds_its_bytes_to_a_result()
    test_a_malformed_memory_series_does_not_decode()
    test_the_refusal_names_the_rule_broken()
    test_a_memory_series_at_its_bounds_decodes()
    test_equality_of_memory_series_looks_at_every_field()
    test_a_cpu_series_has_the_exact_wire_form()
    test_a_malformed_cpu_series_does_not_decode()
    test_a_cpu_series_at_its_bounds_decodes()
    test_equality_of_cpu_series_looks_at_every_field()
    test_a_cpu_peak_reads_and_writes_both_members()
    test_a_cpu_throttle_reads_and_writes_both_members()
    test_the_throttled_share_is_thousandths_of_the_periods_and_zero_without_any()
    print("test_series: PASS")
