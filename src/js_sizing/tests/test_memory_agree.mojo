# =============================================================================
# test_memory_agree.mojo: the per-slot memory shadow and the booking judge one
# rule: a queued job is booked by the row a job of its class is charged at age 0
# (`MemoryCurve.booking` against `MemoryCurve.ahead` at age 0), and a running job
# is projected by its row ahead (`MemoryCurve.charge` against `MemoryCurve.ahead`
# at its age), whatever the class's runs. Each row the tests expect is read from
# the runs here, not from the curve.
#
# The ported tests of crates/js-sizing/src/tests/memory_agree.rs:
# the_age0_row_is_the_booking_wherever_a_kept_run_reached_the_slot,
# a_slot_few_or_no_runs_reached_is_booked_as_a_job_at_age_0_is_charged and
# a_running_job_is_projected_as_its_row_ahead_at_every_slot.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sizing import (
    GIB,
    HALF_LIFE_MS,
    MEMORY_SLOTS,
    MEMORY_UNIT,
    MIB,
    MemoryCurve,
    Profile,
    RunSeries,
    TAIL_SLOT,
    TailSpans,
)

# When the runs of these tests end, and when every profile is read: each run
# weighs the same.
comptime E: UInt64 = 10 * HALF_LIFE_MS

# The flat memory booking of the class of `_seen`: above every run's peak with
# the margin.
comptime FLAT: UInt64 = 16 * GIB


def _pts(points: List[UInt32]) -> RunSeries:
    """A series of one-second points in MiB whose run lasts exactly its
    points."""
    return RunSeries(1, points.copy(), UInt64(len(points)) * 1000000)


def _series(*parts: Int) -> List[UInt32]:
    """The seconds as the parts `seconds, MiB` in order, flattened."""
    var out = List[UInt32]()
    var i = 0
    while i + 1 < len(parts):
        for _ in range(parts[i]):
            out.append(UInt32(parts[i + 1]))
        i += 2
    return out^


def _margined(mib: UInt64) -> UInt64:
    """`mib` with the margin of the flat memory booking, in bytes: `bytes +
    ceil(bytes / 5) + 128 MiB`."""
    var bytes = mib * MIB
    return bytes + (bytes + 4) // 5 + 128 * MIB


def _class(runs: List[List[UInt32]]) -> Profile:
    """A memory profile that learned each series as a clean run ending at `E`,
    in order."""
    var p = Profile(MEMORY_UNIT)
    for i in range(len(runs)):
        _ = p.check_and_learn(_pts(runs[i]), E, True)
    return p^


def _seen() -> List[List[UInt32]]:
    """The 64 runs of one test-execution class, as the memory shadow and the
    booking last disagreed on: two runs hold 1 GiB for a minute and then 10 GiB
    until their 900th second; eighteen hold 1 GiB for a minute and then 3 GiB
    until their 140th second; forty-four short ones hold 1 GiB for 10 s and then
    their peak for 10 to 90 s, five of them peaking from 8 GiB to 10.6 GiB and
    the rest from 2 GiB to 6 GiB. The large peaks are few by run and many by
    load: two in twenty of the runs that last past 128 s, and five of the
    forty-four short ones."""
    var runs = List[List[UInt32]]()
    for _ in range(2):
        runs.append(_series(60, 1024, 840, 10240))
    for _ in range(18):
        runs.append(_series(60, 1024, 80, 3072))
    var peaks = List[Int]()
    for i in range(39):
        peaks.append(2048 + i * 104)
    peaks.append(8192)
    peaks.append(9216)
    peaks.append(10240)
    peaks.append(10854)
    peaks.append(10854)
    for i in range(len(peaks)):
        var secs = 10 + (i % 6) * 16
        runs.append(_series(10, 1024, secs, peaks[i]))
    return runs^


def _p90_by_run(var values: List[UInt64]) -> UInt64:
    """The 90th percentile, by nearest rank, of `values`, each one run."""
    for i in range(1, len(values)):
        var item = values[i]
        var j = i
        while j > 0 and values[j - 1] > item:
            values[j] = values[j - 1]
            j -= 1
        values[j] = item
    var rank = (len(values) * 9 + 9) // 10
    return values[rank - 1]


def _slot_start(slot: Int) -> Int:
    """The second of age memory slot `slot` starts at, by the layout the charge
    is judged at: 2 s each for the 64 start slots, then 32 s each."""
    if slot < 64:
        return 2 * slot
    return 128 + 32 * (slot - 64)


def _slot_end(slot: Int) -> Optional[Int]:
    """The second it ends at; None for the last slot, which has no end."""
    if slot < 64:
        return Optional[Int](2 * slot + 2)
    if slot + 1 < MEMORY_SLOTS:
        return Optional[Int](_slot_start(slot) + 32)
    return None


def _slot_of(ms: UInt64) -> Int:
    """The memory slot of an age of `ms` milliseconds, by the same layout."""
    var secs = Int(ms // 1000)
    if secs < 128:
        return secs // 2
    var slot = 64 + (secs - 128) // 32
    if slot > MEMORY_SLOTS - 1:
        return MEMORY_SLOTS - 1
    return slot


def _held_at(run: List[UInt32], slot: Int) -> Optional[UInt64]:
    """What `run` held at memory slot `slot` of its age, in MiB: the largest of
    the slot's seconds that it lasted; None when it had ended by then."""
    var start = _slot_start(slot)
    var end = len(run)
    var slot_end = _slot_end(slot)
    if slot_end and slot_end.value() < end:
        end = slot_end.value()
    if start >= end:
        return None
    var most = UInt32(0)
    for i in range(start, end):
        if run[i] > most:
            most = run[i]
    return Optional[UInt64](UInt64(most))


def _row_of(runs: List[List[UInt32]], age_ms: UInt64, flat: UInt64) -> List[UInt64]:
    """What a job of the class of `runs` booked `flat`, `age_ms` old, is charged
    at each memory slot ahead: at each, the most over the slots of its age that
    slot ahead covers of the 90th percentile by run of what the runs that
    reached its own age held there, a run that had ended holding nothing, with
    the margin and at most `flat` (0 where the percentile is 0); `flat` at
    every slot when no run lasted to its own age."""
    var own = _slot_of(age_ms)
    var reached = List[Int]()
    for i in range(len(runs)):
        if Bool(_held_at(runs[i], own)):
            reached.append(i)
    var row = List[UInt64]()
    if len(reached) == 0:
        for _ in range(MEMORY_SLOTS):
            row.append(flat)
        return row^
    var figures = List[UInt64]()
    for slot in range(MEMORY_SLOTS):
        var held = List[UInt64]()
        for r in range(len(reached)):
            var at = _held_at(runs[reached[r]], slot)
            if at:
                held.append(at.value())
            else:
                held.append(0)
        var p90 = _p90_by_run(held^)
        if p90 == 0:
            figures.append(0)
        else:
            figures.append(min(_margined(p90), flat))
    for k in range(MEMORY_SLOTS):
        var from_slot = _slot_of(age_ms + 1000 * UInt64(_slot_start(k)))
        var to_slot = MEMORY_SLOTS - 1
        var end = _slot_end(k)
        if end:
            to_slot = _slot_of(age_ms + 1000 * UInt64(end.value()) - 1)
        var best = UInt64(0)
        for slot in range(from_slot, to_slot + 1):
            if figures[slot] > best:
                best = figures[slot]
        row.append(best)
    return row^


def _same(a: List[UInt64], b: List[UInt64]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _check_age0(curve: MemoryCurve, expected: List[UInt64], tail_p90: UInt64) raises:
    var booking = List[UInt64]()
    for slot in range(MEMORY_SLOTS):
        booking.append(curve.booking(slot))
    for slot in range(TAIL_SLOT + 1):
        assert_true(curve.reach(slot) > 0)
    for slot in range(MEMORY_SLOTS):
        assert_equal(booking[slot], expected[slot])
    assert_true(_same(curve.ahead(0), expected))
    assert_equal(curve.reach(TAIL_SLOT), 20)
    assert_true(booking[TAIL_SLOT] >= tail_p90 * MIB)


def test_the_age0_row_is_the_booking_wherever_a_kept_run_reached_the_slot() raises:
    var runs = _seen()
    var p = _class(runs)
    var expected = _row_of(runs, 0, FLAT)
    var tail_peaks = List[UInt64]()
    for _ in range(2):
        tail_peaks.append(10240)
    for _ in range(18):
        tail_peaks.append(3072)
    var tail_p90 = _p90_by_run(tail_peaks^)
    assert_equal(tail_p90, 3072)
    assert_equal(expected[TAIL_SLOT], _margined(tail_p90))
    var shadow = MemoryCurve.of(p, TailSpans(), FLAT, E)
    var booked = MemoryCurve.from_first_run(p, TailSpans(), FLAT, E)
    assert_true(Bool(shadow) and Bool(booked))
    _check_age0(shadow.value(), expected, tail_p90)
    _check_age0(booked.value(), expected, tail_p90)


def test_a_slot_few_or_no_runs_reached_is_booked_as_a_job_at_age_0_is_charged() raises:
    var base = _series(10, 1000, 10, 3000)
    var long = _series(10, 1000, 10, 3000, 10, 1500)
    var runs = List[List[UInt32]]()
    for _ in range(24):
        runs.append(base.copy())
    for _ in range(2):
        runs.append(long.copy())
    var found = MemoryCurve.from_first_run(_class(runs), TailSpans(), 4 * GIB, E)
    var curve = found.take()
    assert_equal(curve.reach(12), 2)
    assert_equal(curve.reach(15), 0)
    assert_equal(curve.booking(12), 0)
    assert_equal(curve.booking(15), 0)
    assert_equal(curve.booking(TAIL_SLOT), 0)
    var booking = List[UInt64]()
    for slot in range(MEMORY_SLOTS):
        booking.append(curve.booking(slot))
    assert_true(_same(booking, _row_of(runs, 0, 4 * GIB)))
    assert_true(_same(curve.ahead(0), booking))


def test_a_running_job_is_projected_as_its_row_ahead_at_every_slot() raises:
    var runs = _seen()
    var found = MemoryCurve.of(_class(runs), TailSpans(), FLAT, E)
    var curve = found.take()
    var ages = List[UInt64]()
    for step in range(41):
        ages.append(UInt64(step) * 500)
    ages.append(100000)
    ages.append(130000)
    ages.append(950000)
    for a in range(len(ages)):
        var expected = _row_of(runs, ages[a], FLAT)
        var projected = List[UInt64]()
        for k in range(MEMORY_SLOTS):
            projected.append(curve.charge(ages[a], k))
        assert_true(_same(projected, expected))
        assert_true(_same(curve.ahead(ages[a]), expected))
    assert_true(_same(_row_of(runs, 950000, FLAT), _flat_row()))
    assert_equal(curve.remaining_max(130000), _margined(3072))
    assert_equal(curve.remaining_max(950000), _margined(3072))


def _flat_row() -> List[UInt64]:
    var out = List[UInt64]()
    for _ in range(MEMORY_SLOTS):
        out.append(FLAT)
    return out^


def main() raises:
    test_the_age0_row_is_the_booking_wherever_a_kept_run_reached_the_slot()
    test_a_slot_few_or_no_runs_reached_is_booked_as_a_job_at_age_0_is_charged()
    test_a_running_job_is_projected_as_its_row_ahead_at_every_slot()
    print("test_memory_agree: PASS")
