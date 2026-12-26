# =============================================================================
# test_memory_spans.mojo: what a class's kept memory runs held after their
# 128th second, span by span (`TailSpans`), and what a `MemoryCurve` read with
# them charges a job in its tail: what the runs that reached each age ahead of
# it held there, not their peak after 128 s at every age.
#
# The ported tests of crates/js-sizing/src/tests/memory_spans.rs:
# the_memory_slots_are_2_s_to_128_s_then_spans_of_32_s,
# a_memory_row_reads_in_curve_slots_as_its_start_then_its_most_from_128_s,
# a_run_is_taken_to_hold_its_most_in_each_span_of_32_s_after_128_s,
# a_job_past_its_runs_peak_is_charged_what_they_held_after_it,
# a_job_is_charged_at_each_span_what_the_runs_that_reached_its_age_held,
# the_spans_are_read_only_in_step_with_the_profiles_runs and
# stored_spans_round_trip_and_decode_only_whole.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    CURVE_SLOTS,
    GIB,
    HALF_LIFE_MS,
    MEMORY_SLOTS,
    MEMORY_UNIT,
    MIB,
    MemoryCurve,
    Profile,
    RunSeries,
    START_SLOTS,
    StoredTailSpans,
    TAIL_SPANS,
    TailSpans,
    in_curve_slots,
    memory_slot,
    memory_slot_ms,
    tail_spans_of,
)

# When the runs of these tests end, and when every profile is read: each run
# weighs the same.
comptime E: UInt64 = 10 * HALF_LIFE_MS

# The flat memory booking of these tests' classes: above every run's peak with
# the margin.
comptime FLAT: UInt64 = 16 * GIB


def _rep(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _v(*values: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _cat(*parts: List[UInt32]) -> List[UInt32]:
    var out = List[UInt32]()
    for i in range(len(parts)):
        for k in range(len(parts[i])):
            out.append(parts[i][k])
    return out^


def _pts(points: List[UInt32], every: UInt32) -> RunSeries:
    """A series of points of `every` seconds, in MiB, whose run lasts exactly
    its points."""
    return RunSeries(every, points.copy(), UInt64(len(points)) * UInt64(every) * 1000000)


def _margined(mib: UInt64) -> UInt64:
    """`mib` with the margin of the flat memory booking, in bytes: `bytes +
    ceil(bytes / 5) + 128 MiB`."""
    var bytes = mib * MIB
    return bytes + (bytes + 4) // 5 + 128 * MIB


struct _Class(Movable):
    """A memory profile and the spans that learned some runs."""

    var profile: Profile
    var spans: TailSpans

    def __init__(out self):
        self.profile = Profile(MEMORY_UNIT)
        self.spans = TailSpans()

    def learn(mut self, points: List[UInt32], n: Int, with_spans: Bool):
        """`n` clean runs of `points` ending at `E`; the spans learn a run only
        when `with_spans` is set."""
        for _ in range(n):
            var checked = self.profile.check_and_learn(_pts(points, 1), E, True)
            if checked.learned and with_spans:
                self.spans.learn(_pts(points, 1), E)

    def curve(self, flat: UInt64, at_ms: UInt64) -> MemoryCurve:
        var found = MemoryCurve.from_first_run(self.profile, self.spans, flat, at_ms)
        return found.take()


def _series(*parts: Int) -> List[UInt32]:
    """The seconds as the parts `seconds, MiB` in order, flattened."""
    var out = List[UInt32]()
    var i = 0
    while i + 1 < len(parts):
        for _ in range(parts[i]):
            out.append(UInt32(parts[i + 1]))
        i += 2
    return out^


def _early_peak() -> List[UInt32]:
    """A compile that peaks early: 1 GiB to its 200th second, 10 GiB for the
    next 100 s, then 2 GiB to its 700th second."""
    return _series(200, 1024, 100, 10240, 400, 2048)


def _row_is(row: List[UInt64], head: List[UInt64]) -> Bool:
    """Whether `row` starts with `head`'s figures and holds nothing else."""
    if len(row) != MEMORY_SLOTS:
        return False
    for i in range(MEMORY_SLOTS):
        var want = UInt64(0)
        if i < len(head):
            want = head[i]
        if row[i] != want:
            return False
    return True


def _span_is(slot: Int, start: UInt64, end: Optional[UInt64]) -> Bool:
    var found = memory_slot_ms(slot)
    if found.start != start or Bool(found.end) != Bool(end):
        return False
    return (not Bool(end)) or found.end.value() == end.value()


def test_the_memory_slots_are_2_s_to_128_s_then_spans_of_32_s() raises:
    assert_equal(MEMORY_SLOTS, 120)
    assert_equal(memory_slot(0), 0)
    assert_equal(memory_slot(1999), 0)
    assert_equal(memory_slot(2000), 1)
    assert_equal(memory_slot(127999), 63)
    assert_equal(memory_slot(128000), 64)
    assert_equal(memory_slot(159999), 64)
    assert_equal(memory_slot(160000), 65)
    assert_equal(memory_slot(1887999), 118)
    assert_equal(memory_slot(1888000), 119)
    assert_equal(memory_slot(18446744073709551615), 119)
    assert_true(_span_is(0, 0, Optional[UInt64](2000)))
    assert_true(_span_is(63, 126000, Optional[UInt64](128000)))
    assert_true(_span_is(64, 128000, Optional[UInt64](160000)))
    assert_true(_span_is(118, 1856000, Optional[UInt64](1888000)))
    assert_true(_span_is(119, 1888000, None))
    assert_true(_span_is(500, 1888000, None))


def test_a_memory_row_reads_in_curve_slots_as_its_start_then_its_most_from_128_s() raises:
    var row = List[UInt64]()
    for i in range(MEMORY_SLOTS):
        row.append(UInt64(i))
    row[START_SLOTS + 7] = 1000
    var curve = in_curve_slots(row)
    assert_equal(len(curve), CURVE_SLOTS)
    for i in range(START_SLOTS):
        assert_equal(curve[i], row[i])
    assert_equal(curve[START_SLOTS], 1000)
    var start = List[UInt64]()
    for _ in range(START_SLOTS):
        start.append(5)
    var padded = in_curve_slots(start)
    assert_equal(len(padded), START_SLOTS + 1)
    for i in range(START_SLOTS):
        assert_equal(padded[i], 5)
    assert_equal(padded[START_SLOTS], 0)


def test_a_run_is_taken_to_hold_its_most_in_each_span_of_32_s_after_128_s() raises:
    var points = _cat(_rep(100, 5), _v(300, 400, 200, 500))
    var spans = tail_spans_of(_pts(points, 24))
    assert_equal(len(spans), 3)
    assert_equal(spans[0], 400)
    assert_equal(spans[1], 400)
    assert_equal(spans[2], 500)
    assert_equal(len(tail_spans_of(_pts(_rep(700, 64), 2))), 0)
    var long = _series(1888, 100, 100, 900, 12, 50)
    var last = tail_spans_of(_pts(long, 1))
    assert_equal(len(last), TAIL_SPANS)
    assert_equal(last[0], 100)
    assert_equal(last[TAIL_SPANS - 2], 100)
    assert_equal(last[TAIL_SPANS - 1], 900)


def test_a_job_past_its_runs_peak_is_charged_what_they_held_after_it() raises:
    var early = _early_peak()
    var with_spans = _Class()
    with_spans.learn(early, 24, True)
    var curve = with_spans.curve(FLAT, E)
    # The runs reached the span from 672 s (they end at 700 s): the 64 slots of
    # 2 s ahead (ages to 528 s), then the 6 spans of 32 s ahead whose ages reach
    # into it.
    var after = List[UInt64]()
    for _ in range(64 + 6):
        after.append(_margined(2048))
    assert_true(_row_is(curve.ahead(400000), after))
    var young = curve.ahead(150000)
    assert_equal(young[0], _margined(1024))
    # Ages 190 s to 192 s.
    assert_equal(young[20], _margined(1024))
    # Ages 192 s to 194 s, the span from 192 s.
    assert_equal(young[21], _margined(10240))
    var without = _Class()
    without.learn(early, 24, False)
    var unspanned = without.curve(FLAT, E)
    assert_equal(unspanned.charge(400000, 0), _margined(10240))
    assert_equal(unspanned.charge(400000, 69), _margined(10240))
    assert_equal(unspanned.charge(400000, 70), 0)


def test_a_job_is_charged_at_each_span_what_the_runs_that_reached_its_age_held() raises:
    var short = _series(128, 1024, 12, 3072)
    var long = _series(128, 1024, 772, 10240)
    var c = _Class()
    c.learn(long, 2, True)
    c.learn(short, 18, True)
    var curve = c.curve(FLAT, E)
    var expected = List[UInt64]()
    for _ in range(START_SLOTS):
        expected.append(_margined(1024))
    expected.append(_margined(3072))
    assert_true(_row_is(curve.ahead(0), expected))
    var age = UInt64(200000)
    var last = memory_slot(896000)
    var older = List[UInt64]()
    for k in range(MEMORY_SLOTS):
        var from_slot = memory_slot(age + memory_slot_ms(k).start)
        if from_slot <= last:
            older.append(_margined(10240))
        else:
            older.append(0)
    assert_true(_row_is(curve.ahead(age), older))


def test_the_spans_are_read_only_in_step_with_the_profiles_runs() raises:
    var early = _early_peak()
    var profile = Profile(MEMORY_UNIT)
    var spans = TailSpans()
    for n in range(64):
        _ = profile.check_and_learn(_pts(early, 1), E + UInt64(n), True)
        if n > 0:
            spans.learn(_pts(early, 1), E + UInt64(n))
    assert_equal(spans.len(), 63)
    var found = MemoryCurve.from_first_run(profile, spans, FLAT, E + 64)
    var curve = found.take()
    # One run in 64 read at its peak is under the 90th percentile.
    assert_equal(curve.charge(400000, 0), _margined(2048))
    _ = profile.check_and_learn(_pts(early, 1), E + 64, True)
    spans.learn(_pts(early, 1), E + 64)
    assert_equal(spans.len(), 64)
    assert_equal(profile.runs(), 64)
    _ = profile.check_and_learn(_pts(early, 1), E + 65, True)
    spans.learn(_pts(early, 1), E + 65)
    assert_equal(spans.len(), 64)
    assert_equal(profile.runs(), 64)
    var next = MemoryCurve.from_first_run(profile, spans, FLAT, E + 65)
    var later = next.take()
    assert_equal(later.ahead(400000)[69], _margined(2048))
    assert_equal(later.ahead(400000)[70], 0)
    var stale = TailSpans()
    for n in range(64):
        stale.learn(_pts(early, 1), E + 1000 + UInt64(n))
    var out_of_step = MemoryCurve.from_first_run(profile, stale, FLAT, E + 64)
    var read = out_of_step.take()
    assert_equal(read.charge(400000, 0), _margined(10240))
    assert_false(stale.is_empty())
    assert_true(stale.heap_bytes() >= 64 * 18 * 4)


def _b(*values: UInt8) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _rep8(value: UInt8, count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.append(value)
    return out^


def _cat8(*parts: List[UInt8]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(parts)):
        for k in range(len(parts[i])):
            out.append(parts[i][k])
    return out^


def _same8(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _spans_decode(bytes: List[UInt8]) -> Bool:
    return Bool(StoredTailSpans.decode(bytes))


def _record(runs: Int, spans: Int) -> List[UInt8]:
    """A record of `runs` runs of `spans` spans each, each span 1."""
    var out = _b(1, UInt8(runs))
    for _ in range(runs):
        out = _cat8(out, _b(0, UInt8(spans)), _rep8(1, spans))
    return out^


def test_stored_spans_round_trip_and_decode_only_whole() raises:
    var spans = TailSpans()
    spans.learn(_pts(_early_peak(), 1), E)
    spans.learn(_pts(_rep(512, 140), 1), E + 1)
    var stored = StoredTailSpans(spans^)
    var bytes = stored.encode()
    var back = StoredTailSpans.decode(bytes)
    assert_true(Bool(back) and back.value() == stored)
    assert_false(_spans_decode(List[UInt8]()))
    for cut in range(1, len(bytes)):
        var head = List[UInt8]()
        for i in range(cut):
            head.append(bytes[i])
        assert_false(_spans_decode(head))
    assert_false(_spans_decode(_cat8(bytes, _b(0))))
    var later = bytes.copy()
    later[0] = 2
    assert_false(_spans_decode(later))
    assert_true(_spans_decode(_record(64, 56)))
    assert_false(_spans_decode(_record(65, 1)))
    assert_false(_spans_decode(_record(1, 57)))
    var past_u32 = _cat8(_b(1, 1, 0, 1), _b(0x80, 0x80, 0x80, 0x80, 0x10))
    assert_false(_spans_decode(past_u32))
    assert_true(_same8(StoredTailSpans().encode(), _b(1, 0)))


def main() raises:
    test_the_memory_slots_are_2_s_to_128_s_then_spans_of_32_s()
    test_a_memory_row_reads_in_curve_slots_as_its_start_then_its_most_from_128_s()
    test_a_run_is_taken_to_hold_its_most_in_each_span_of_32_s_after_128_s()
    test_a_job_past_its_runs_peak_is_charged_what_they_held_after_it()
    test_a_job_is_charged_at_each_span_what_the_runs_that_reached_its_age_held()
    test_the_spans_are_read_only_in_step_with_the_profiles_runs()
    test_stored_spans_round_trip_and_decode_only_whole()
    print("test_memory_spans: PASS")
