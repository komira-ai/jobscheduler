# =============================================================================
# test_admission_ledger_paths.mojo: how a reading is taken in by
# crates/js-sched/src/admission/ledger.rs, which the ported tests of
# test_admission_ledger.mojo leave unrun.
#
# Every test here is added: a reading taken in as a baseline, as a window, or
# dropped (the sequence, the clock, a counter, the window, the cores and the
# memory each going wrong, at their boundaries); the age a clock gives a lease;
# the closed minutes a reading carries and the working set they hold; a new
# session; the floor counters; and when a reading is fresh, stale or limited.
# The left side, `admits` and the rest are in test_admission_ledger_left.mojo.
#
# Catches: a reading accepted that should be dropped or the reverse (and the
# baseline not forgotten), a clock read in the wrong unit or an age that wraps,
# a minute taken in twice, a working set that outlives a new session, a floor
# counter on the wrong side of its boundary, and a stale or limited reading
# charged by measurement.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched import LoadConfig, LoadCounters
from js_sched.admission.ledger import LeaseCharge, WorkerLoad, clamped
from js_sched.admission.profile import Choice, Profile
from js_sched.admission.totals import Left, Totals
from js_sched.refusal import Refusal, RefusalKind
from js_types.sched import FarmTime, LeaseId, Resources
from js_types.sched.usage import (
    Curve,
    LeaseClock,
    LeaseCost,
    LeaseMinute,
    MinutePoint,
    NodeLoad,
)

comptime GIB: UInt64 = 1 << 30
# The second reading of `_ramp_worker`, on the agent's clock.
comptime _M2: UInt64 = 3_600_010_000


def _eq(got: UInt64, want: UInt64) raises:
    assert_equal(got, want)


def _cost(cpu: UInt64, mem: UInt64) -> LeaseCost:
    return LeaseCost(
        cpu_millis=cpu,
        memory_bytes=mem,
        limit_bytes=mem,
        cold=False,
        retry=False,
        key_hash=0,
    )


def _cold(cpu: UInt64, mem: UInt64) -> LeaseCost:
    return LeaseCost(
        cpu_millis=cpu,
        memory_bytes=mem,
        limit_bytes=mem,
        cold=True,
        retry=False,
        key_hash=0,
    )


def _lease(n: UInt64) -> LeaseId:
    return LeaseId.new(1, n)


def _t(millis: UInt64) -> FarmTime:
    return FarmTime.from_millis(millis)


def _none() -> Optional[Profile]:
    return Optional[Profile]()


def _pt(cores_milli: UInt32, working_set_bytes: UInt64) -> MinutePoint:
    return MinutePoint(
        cores_milli=cores_milli, working_set_bytes=working_set_bytes
    )


def _choice(var curve: Optional[Curve], cpu: Bool, mem: Bool, life: Optional[UInt32]) -> Choice:
    return Choice(
        curve=curve^,
        cpu=cpu,
        mem=mem,
        demoted_cpu=False,
        demoted_mem=False,
        life=life,
        floor_permille=750,
        guard_key=1,
    )


def _curved() raises -> Optional[Profile]:
    """A profile of a lease of `_cost(20_000, 2 GiB)`: the curve of cores 10
    then 60 and working set 4 GiB then 1 GiB, by curve in both resources."""
    var points = List[MinutePoint]()
    points.append(_pt(10_000, 4 * GIB))
    points.append(_pt(60_000, GIB))
    return Optional[Profile](
        Profile.new(
            _choice(Optional[Curve](Curve.new(points^, 5)), True, True, Optional[UInt32]()),
            _cost(20_000, 2 * GIB),
        )
    )


def _ramp() raises -> Optional[Profile]:
    """A profile of a lease of `_cost(4_000, GIB)`: 10, 20, 30 then 40 cores
    at minutes 0 to 3, by curve in CPU alone."""
    var points = List[MinutePoint]()
    for i in range(4):
        points.append(_pt(UInt32(10_000 * (i + 1)), 0))
    return Optional[Profile](
        Profile.new(
            _choice(Optional[Curve](Curve.new(points^, 5)), True, False, Optional[UInt32]()),
            _cost(4_000, GIB),
        )
    )


def _lived(cost: LeaseCost, life: UInt32) -> Optional[Profile]:
    """A flat profile of a lease of `cost` charged for `life` minutes."""
    return Optional[Profile](
        Profile.new(
            _choice(Optional[Curve](), True, True, Optional[UInt32](life)),
            cost,
        )
    )


def _read(seq: UInt64, mono_usec: UInt64) -> NodeLoad:
    var n = NodeLoad.default()
    n.seq = seq
    n.mono_usec = mono_usec
    return n^


def _ids(a: UInt64) -> List[LeaseId]:
    var out = List[LeaseId]()
    out.append(_lease(a))
    return out^


def _no_ids() -> List[LeaseId]:
    return List[LeaseId]()


def _busy1(a: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    out.append(a)
    return out^


def _busy2(a: UInt64, b: UInt64) -> List[UInt64]:
    var out = _busy1(a)
    out.append(b)
    return out^


def _accept(
    mut load: WorkerLoad,
    var reading: NodeLoad,
    now_ms: UInt64,
    capacity: Resources,
    held: Bool,
    cfg: LoadConfig,
    mut counters: LoadCounters,
):
    load.accept(
        reading^,
        FarmTime.from_millis(now_ms),
        capacity,
        capacity.memory_bytes,
        held,
        cfg,
        counters,
    )


def _prime(
    mut load: WorkerLoad,
    capacity: Resources,
    cfg: LoadConfig,
    mut counters: LoadCounters,
    busies: List[UInt64],
    covered: List[LeaseId],
    ws: UInt64,
    active: UInt64,
    limited: Bool,
):
    """A baseline reading at 5 s, then a reading 5 s on for each of `busies`
    (the millicores busy over its window), listing `covered`; the last carries
    the working set `ws`, of which `active` bytes are active file pages, and
    whether the actions cgroup is `limited`."""
    _accept(load, _read(1, 5_000_000), 5_000, capacity, True, cfg, counters)
    var cpu = UInt64(0)
    for i in range(len(busies)):
        cpu += busies[i] * 5_000
        var seq = UInt64(i + 2)
        var n = _read(seq, seq * 5_000_000)
        n.cpu_usage_usec = cpu
        n.covered = covered.copy()
        if i == len(busies) - 1:
            n.memory_working_set_bytes = ws
            n.memory_active_file_bytes = active
            n.actions_cpu_limited = limited
        _accept(load, n^, seq * 5_000, capacity, True, cfg, counters)


def _some32(o: Optional[UInt32], v: UInt32) -> Bool:
    return Bool(o) and o.value() == v


def _some64(o: Optional[UInt64], v: UInt64) -> Bool:
    return Bool(o) and o.value() == v


def _refused(
    r: Optional[Refusal],
    kind: RefusalKind,
    counted: UInt64,
    new: UInt64,
    limit: UInt64,
) raises:
    assert_true(Bool(r))
    var got = r.value()
    assert_true(got.kind == kind)
    _eq(got.counted, counted)
    _eq(got.new, new)
    _eq(got.limit, limit)


def _roomy() -> Resources:
    return Resources.new(100_000, 64 * GIB)


# ---- accept: baseline, window, drops -----------------------------------------


# Catches: the first reading read as a window, a baseline that is not counted as
# accepted, a window that gives no measurement, the newest and the one before it
# mixed up, the larger of two windows not kept, the working set not the newest
# reading's, and the floor counted before there is a measurement.
def test_the_first_reading_is_a_baseline_and_each_later_one_gives_a_window() raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var counters = LoadCounters()
    assert_false(Bool(load.measured()))
    assert_false(Bool(load.measured_before()))
    assert_false(Bool(load.working_set()))
    assert_false(load.cpu_limited())
    var first = _read(1, 5_000_000)
    first.memory_working_set_bytes = 3 * GIB
    _accept(load, first^, 5_000, _roomy(), True, cfg, counters)
    _eq(counters.readings_accepted, 1)
    _eq(counters.floor_windows, 0)
    assert_false(Bool(load.measured()))
    assert_false(Bool(load.measured_newest()))
    assert_false(Bool(load.measured_before()))
    var ws = load.working_set()
    assert_true(Bool(ws) and ws.value() == 3 * GIB)
    # A window of 10 000 000 usec of CPU over 5 s: 2 cores.
    var second = _read(2, 10_000_000)
    second.cpu_usage_usec = 10_000_000
    _accept(load, second^, 10_000, _roomy(), True, cfg, counters)
    _eq(counters.readings_accepted, 2)
    _eq(counters.floor_windows, 1)
    assert_true(_some32(load.measured(), 2_000))
    assert_true(_some32(load.measured_newest(), 2_000))
    assert_true(_some32(load.measured_before(), 2_000))
    # A quieter window: 0.5 cores; the larger of the two is measured.
    var third = _read(3, 15_000_000)
    third.cpu_usage_usec = 12_500_000
    _accept(load, third^, 15_000, _roomy(), True, cfg, counters)
    assert_true(_some32(load.measured(), 2_000))
    assert_true(_some32(load.measured_newest(), 500))
    assert_true(_some32(load.measured_before(), 2_000))
    _eq(counters.floor_windows, 2)
    _eq(counters.readings_dropped, 0)


def _bad(seq: UInt64, mono_usec: UInt64, cpu_usec: UInt64) -> NodeLoad:
    var n = _read(seq, mono_usec)
    n.cpu_usage_usec = cpu_usec
    return n^


def _dropped_after_a_baseline(var bad: NodeLoad) raises:
    """A baseline at sequence 5, 50 s, 100 s of CPU, then `bad`: the worker
    forgets its readings and the baseline, and the next reading is a baseline
    again."""
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var counters = LoadCounters()
    var base = _read(5, 50_000_000)
    base.cpu_usage_usec = 100_000_000
    base.memory_working_set_bytes = GIB
    _accept(load, base^, 5_000, _roomy(), True, cfg, counters)
    assert_true(Bool(load.working_set()))
    _accept(load, bad^, 10_000, _roomy(), True, cfg, counters)
    _eq(counters.readings_dropped, 1)
    _eq(counters.readings_accepted, 1)
    assert_false(Bool(load.working_set()))
    assert_false(Bool(load.measured()))
    # Even a sequence below the forgotten baseline's is a baseline now.
    _accept(load, _read(1, 1_000_000), 15_000, _roomy(), True, cfg, counters)
    _eq(counters.readings_accepted, 2)
    _eq(counters.readings_dropped, 1)
    assert_false(Bool(load.measured()))
    # The worker has measured: charged by prediction, with no unmeasured floor.
    var left = load.left(_t(15_000), _roomy(), cfg)
    assert_true(left.fallback)
    _eq(left.floor_cpu, 0)


# Catches: a reading whose sequence does not rise (equal, or below) taken in as a
# window.
def test_a_reading_whose_sequence_does_not_rise_is_dropped() raises:
    _dropped_after_a_baseline(_bad(5, 55_000_000, 105_000_000))
    _dropped_after_a_baseline(_bad(4, 55_000_000, 105_000_000))


# Catches: a clock that went back, or stood still (an empty window), taken in.
def test_a_reading_whose_clock_goes_back_or_stands_still_is_dropped() raises:
    _dropped_after_a_baseline(_bad(6, 49_999_999, 105_000_000))
    _dropped_after_a_baseline(_bad(6, 50_000_000, 105_000_000))


# Catches: a CPU counter that went back by one taken in.
def test_a_reading_whose_cpu_counter_goes_back_is_dropped() raises:
    _dropped_after_a_baseline(_bad(6, 55_000_000, 99_999_999))


# Catches: the control of the four drops above dropped too: a sequence one up, a
# clock one tick on, a counter that has not moved.
def test_a_reading_that_moves_every_counter_forward_is_taken_in() raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var counters = LoadCounters()
    var base = _read(5, 50_000_000)
    base.cpu_usage_usec = 100_000_000
    _accept(load, base^, 5_000, _roomy(), True, cfg, counters)
    _accept(load, _bad(6, 50_000_001, 100_000_000), 10_000, _roomy(), True, cfg, counters)
    _eq(counters.readings_accepted, 2)
    _eq(counters.readings_dropped, 0)
    assert_true(_some32(load.measured(), 0))


# Catches: the cores limit at the wrong factor or the wrong side (four times the
# worker's cores are plausible, one millicore more is not), a worker of no cores
# judged, and a baseline (which has no window to judge) dropped for its cores.
def test_a_window_above_four_times_the_workers_cores_is_dropped() raises:
    var cfg = LoadConfig()
    var small = Resources.new(1_000, 64 * GIB)
    var at_limit = WorkerLoad()
    var counters = LoadCounters()
    _accept(at_limit, _read(1, 5_000_000), 5_000, small, True, cfg, counters)
    _accept(at_limit, _bad(2, 10_000_000, 4_000 * 5_000), 10_000, small, True, cfg, counters)
    _eq(counters.readings_dropped, 0)
    assert_true(_some32(at_limit.measured(), 4_000))
    var over = WorkerLoad()
    var over_counters = LoadCounters()
    _accept(over, _read(1, 5_000_000), 5_000, small, True, cfg, over_counters)
    _accept(over, _bad(2, 10_000_000, 4_001 * 5_000), 10_000, small, True, cfg, over_counters)
    _eq(over_counters.readings_dropped, 1)
    _eq(over_counters.readings_accepted, 1)
    assert_false(Bool(over.measured()))
    var none = Resources.new(0, 64 * GIB)
    var unjudged = WorkerLoad()
    var none_counters = LoadCounters()
    _accept(unjudged, _read(1, 5_000_000), 5_000, none, True, cfg, none_counters)
    _accept(unjudged, _bad(2, 10_000_000, 1_000_000_000_000), 10_000, none, True, cfg, none_counters)
    _eq(none_counters.readings_dropped, 0)
    assert_true(Bool(unjudged.measured()))


# Catches: the memory limit at the wrong factor or the wrong side (four times
# the memory the worker reported is plausible, one byte more is not), measured
# against the booked share and not the raw memory, a baseline not judged, a raw
# memory of 0 judged, and the product wrapping.
def test_a_working_set_above_four_times_the_raw_memory_is_dropped() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(100_000, GIB)
    var raw = 2 * GIB
    var counters = LoadCounters()
    var load = WorkerLoad()
    var at_limit = _read(1, 5_000_000)
    at_limit.memory_working_set_bytes = 8 * GIB
    load.accept(at_limit^, _t(5_000), capacity, raw, True, cfg, counters)
    _eq(counters.readings_accepted, 1)
    var over = _read(2, 10_000_000)
    over.memory_working_set_bytes = 8 * GIB + 1
    load.accept(over^, _t(10_000), capacity, raw, True, cfg, counters)
    _eq(counters.readings_dropped, 1)
    assert_false(Bool(load.working_set()))
    var baseline = _read(1, 5_000_000)
    baseline.memory_working_set_bytes = 8 * GIB + 1
    load.accept(baseline^, _t(15_000), capacity, raw, True, cfg, counters)
    _eq(counters.readings_dropped, 2)
    _eq(counters.readings_accepted, 1)
    var unraw = _read(1, 5_000_000)
    unraw.memory_working_set_bytes = UInt64.MAX
    load.accept(unraw^, _t(20_000), capacity, 0, True, cfg, counters)
    _eq(counters.readings_dropped, 2)
    _eq(counters.readings_accepted, 2)
    var huge = _read(2, 10_000_000)
    huge.memory_working_set_bytes = UInt64.MAX
    load.accept(huge^, _t(25_000), capacity, UInt64.MAX, True, cfg, counters)
    _eq(counters.readings_dropped, 2)
    _eq(counters.readings_accepted, 3)


# Catches: a worker whose first reading was dropped charged as one that has
# measured: it has never sent an accepted reading, so it carries the floor.
def test_a_worker_whose_every_reading_was_dropped_has_never_measured() raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var counters = LoadCounters()
    var bad = _read(1, 5_000_000)
    bad.memory_working_set_bytes = 100 * GIB
    load.accept(bad^, _t(5_000), _roomy(), GIB, True, cfg, counters)
    _eq(counters.readings_dropped, 1)
    var left = load.left(_t(5_000), _roomy(), cfg)
    _eq(left.floor_cpu, 1_000)


# ---- take_clocks: ages and minutes ----------------------------------------------


def _ramp_worker(started: Optional[UInt64]) raises -> WorkerLoad:
    """A worker holding a lease charged by the ramp curve, that a second
    reading lists as covered, with a clock that says it started at `started`
    (none: no clock)."""
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var counters = LoadCounters()
    load.insert(_lease(1), _cost(4_000, GIB), False, _ramp())
    _accept(load, _read(1, 3_600_005_000), 0, _roomy(), True, cfg, counters)
    var second = _read(2, _M2)
    second.covered.append(_lease(1))
    if started:
        second.lease_clocks.append(
            LeaseClock(lease=_lease(1), started_mono_usec=started.value())
        )
    _accept(load, second^, 0, _roomy(), True, cfg, counters)
    return load^


def _ramp_cores(started: Optional[UInt64]) raises -> UInt64:
    return _ramp_worker(started).totals().cpu_covered_at(0, LoadConfig())


# Catches: an age counted in seconds or in microseconds instead of whole
# minutes, rounded up, taken from the wrong end of the clock (the age is the
# newest reading's time less the start), a start in the future wrapping, and a
# covered lease with no clock charged by its curve (it is charged flat, so its
# 4 cores show at the floor of 1.0).
def test_a_lease_clock_gives_its_age_in_whole_minutes() raises:
    _eq(_ramp_cores(Optional[UInt64](_M2 - 120_000_000 - 59_999_999)), 30_000)
    _eq(_ramp_cores(Optional[UInt64](_M2 - 179_999_999)), 30_000)
    _eq(_ramp_cores(Optional[UInt64](_M2 - 180_000_000)), 40_000)
    _eq(_ramp_cores(Optional[UInt64](_M2)), 10_000)
    _eq(_ramp_cores(Optional[UInt64](_M2 + 1)), 10_000)
    _eq(_ramp_cores(Optional[UInt64]()), 4_000)
    assert_false(_ramp_worker(Optional[UInt64]()).totals().has_timed())
    assert_true(_ramp_worker(Optional[UInt64](_M2)).totals().has_timed())


# Catches: an age that wraps when it is above the largest 32-bit figure (a lease
# a whole 2^32 minutes old would read as new) instead of staying at it, and the
# lease's life not counted from it: a flat lease with a life of three minutes is
# charged at slot 0 alone.
def test_an_age_too_large_for_32_bits_is_the_largest() raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var counters = LoadCounters()
    load.insert(_lease(1), _cost(4_000, GIB), False, _lived(_cost(4_000, GIB), 3))
    _accept(load, _read(1, 5_000_000), 0, _roomy(), True, cfg, counters)
    var years = UInt64(4_294_967_296) * 60_000_000
    var second = _read(2, years + 10_000_000)
    second.covered.append(_lease(1))
    second.lease_clocks.append(LeaseClock(lease=_lease(1), started_mono_usec=10_000_000))
    _accept(load, second^, 0, _roomy(), True, cfg, counters)
    var t = load.totals()
    _eq(t.cpu_covered_at(0, cfg), 4_000)
    _eq(t.cpu_covered_at(1, cfg), 0)


# Catches: a clock kept after the reading that gave it: a later reading with no
# clock must leave the lease charged flat again.
def test_a_later_reading_with_no_clock_charges_the_covered_lease_flat_again() raises:
    var load = _ramp_worker(Optional[UInt64](_M2))
    var cfg = LoadConfig()
    var counters = LoadCounters()
    assert_true(load.totals().has_timed())
    var third = _read(3, _M2 + 5_000_000)
    third.covered.append(_lease(1))
    _accept(load, third^, 0, _roomy(), True, cfg, counters)
    assert_false(load.totals().has_timed())
    _eq(load.totals().cpu_covered_at(0, cfg), 4_000)


def _minute_reading(
    seq: UInt64, minute: UInt32, cpu: UInt32, ws: UInt64, stranger: Bool
) -> NodeLoad:
    """A reading that lists lease 1 as covered and a minute old, with a closed
    minute record of it, and of lease 99 (not on the ledger) when `stranger`."""
    var n = _read(seq, 3_600_000_000 + seq * 5_000_000)
    n.covered.append(_lease(1))
    n.lease_clocks.append(
        LeaseClock(lease=_lease(1), started_mono_usec=n.mono_usec - 60_000_000)
    )
    n.minutes.append(
        LeaseMinute(
            lease=_lease(1),
            minute=minute,
            cpu_mean_millis=cpu,
            cpu_peak_window_millis=cpu,
            ws_max_bytes=ws,
        )
    )
    if stranger:
        n.minutes.append(
            LeaseMinute(
                lease=_lease(99),
                minute=minute,
                cpu_mean_millis=cpu,
                cpu_peak_window_millis=cpu,
                ws_max_bytes=ws,
            )
        )
    return n^


def _misfit_worker(mut counters: LoadCounters) raises -> WorkerLoad:
    """A worker holding lease 1 (the curved profile), after a baseline and a
    reading with a closed minute 1 that misfits both curves, and a minute of a
    lease not on the ledger."""
    var load = WorkerLoad()
    var cfg = LoadConfig()
    load.insert(_lease(1), _cost(20_000, 2 * GIB), False, _curved())
    _accept(load, _read(1, 3_600_005_000), 0, _roomy(), True, cfg, counters)
    _accept(load, _minute_reading(2, 1, 150_000, 5 * GIB, True), 0, _roomy(), True, cfg, counters)
    return load^


# Catches: a minute of a lease not on the ledger taken in, a misfit not counted
# once per resource, a working set above the curve not held for the lease's
# charge (the lease is charged what it uses), and a minute taken in again by a
# later reading counted twice.
def test_a_closed_minute_that_misfits_is_counted_once_and_holds_the_working_set() raises:
    var counters = LoadCounters()
    var load = _misfit_worker(counters)
    _eq(counters.misfit_cpu_minutes, 1)
    _eq(counters.misfit_memory_minutes, 1)
    _eq(load.totals().mem_all_at(1), 5 * GIB)
    var cfg = LoadConfig()
    _accept(load, _minute_reading(3, 1, 1, 1, False), 0, _roomy(), True, cfg, counters)
    _eq(counters.misfit_cpu_minutes, 1)
    _eq(counters.misfit_memory_minutes, 1)
    _eq(load.totals().mem_all_at(1), 5 * GIB)


# Catches: a working set held after a minute that fits, and a misfit flag lost
# with it: the ended lease still says both of its curves misfit.
def test_a_later_minute_that_fits_lets_the_working_set_go() raises:
    var counters = LoadCounters()
    var load = _misfit_worker(counters)
    var cfg = LoadConfig()
    _accept(load, _minute_reading(3, 2, 60_000, GIB, False), 0, _roomy(), True, cfg, counters)
    _eq(counters.misfit_cpu_minutes, 1)
    _eq(counters.misfit_memory_minutes, 1)
    _eq(load.totals().mem_all_at(1), GIB)
    var ended = load.remove(_lease(1))
    assert_true(Bool(ended))
    assert_true(ended.value().cpu_misfit)
    assert_true(ended.value().mem_misfit)
    assert_true(Bool(ended.value().profile))


# Catches: a new session that keeps what the old one said of a working set, or
# the readings, or the covered leases; and one that forgets the misfit flags of
# a lease.
def test_a_new_session_forgets_the_readings_the_covers_and_the_held_working_sets() raises:
    var counters = LoadCounters()
    var load = _misfit_worker(counters)
    assert_equal(len(load.covered()), 1)
    load.new_session()
    assert_equal(len(load.covered()), 0)
    assert_false(Bool(load.measured()))
    assert_false(Bool(load.working_set()))
    _eq(load.totals().mem_all_at(1), GIB)
    _eq(load.totals().cpu_covered, 0)
    _eq(load.totals().cpu_unseen, load.totals().cpu_uncovered)
    var ended = load.remove(_lease(1))
    assert_true(ended.value().cpu_misfit)
    assert_true(ended.value().mem_misfit)


# ---- floor counters -------------------------------------------------------------


def _floor_worker(windows: List[UInt64], mut counters: LoadCounters) raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    load.insert(_lease(1), _cost(5_000, 0), False, _none())
    _prime(load, _roomy(), cfg, counters, windows, _ids(1), 0, 0, False)


# Catches: a window counted when there is no measurement, a bind counted when the
# measurement is at or above the covered sum (5 cores), or not counted one
# below, and the measurement taken as the newest window where it is the larger
# of two. Windows of 1, 5, 4.999 and then 0.1 cores.
def test_the_floor_counters_count_each_window_and_each_time_the_floor_binds() raises:
    var first = LoadCounters()
    _floor_worker(_busy1(1_000), first)
    _eq(first.floor_windows, 1)
    _eq(first.floor_binds, 1)
    var two = LoadCounters()
    _floor_worker(_busy2(1_000, 5_000), two)
    _eq(two.floor_windows, 2)
    _eq(two.floor_binds, 1)
    var four = LoadCounters()
    var windows = _busy2(1_000, 5_000)
    windows.append(4_999)
    windows.append(100)
    _floor_worker(windows, four)
    _eq(four.floor_windows, 4)
    _eq(four.floor_binds, 2)
    var three = LoadCounters()
    var some = _busy2(1_000, 5_000)
    some.append(4_999)
    _floor_worker(some, three)
    _eq(three.floor_windows, 3)
    _eq(three.floor_binds, 1)


# ---- fresh, stale, limited --------------------------------------------------------


# Catches: a reading fresh before it has a window, a worker with no reading
# fresh, and the staleness limit off by one either way or read in the wrong unit:
# three windows of 5 s, so 15 000 ms after it arrived is fresh and 15 001 is not;
# before it arrived is fresh.
def test_a_reading_is_fresh_until_three_windows_after_it_arrived() raises:
    var cfg = LoadConfig()
    var counters = LoadCounters()
    var load = WorkerLoad()
    assert_false(load.fresh(_t(0), cfg))
    _accept(load, _read(1, 5_000_000), 5_000, _roomy(), True, cfg, counters)
    assert_false(load.fresh(_t(5_000), cfg), "a baseline has no window")
    var second = _read(2, 10_000_000)
    _accept(load, second^, 10_000, _roomy(), True, cfg, counters)
    assert_true(load.fresh(_t(10_000), cfg))
    assert_true(load.fresh(_t(25_000), cfg))
    assert_false(load.fresh(_t(25_001), cfg))
    assert_true(load.fresh(_t(5_000), cfg), "before it arrived")
    assert_false(load.fresh(_t(UInt64.MAX), cfg))


# Catches: the staleness read on a fixed window instead of the configured one.
def test_the_staleness_limit_follows_the_configured_window() raises:
    var cfg = LoadConfig()
    cfg.window_ns = 1_000_000_000
    var counters = LoadCounters()
    var load = WorkerLoad()
    _prime(load, _roomy(), cfg, counters, _busy1(0), _no_ids(), 0, 0, False)
    assert_true(load.fresh(_t(13_000), cfg))
    assert_false(load.fresh(_t(13_001), cfg))


# Catches: a reading from a worker whose actions cgroup has a CPU limit charged
# by measurement, the limit not reported, or kept after a later reading lifts it.
def test_a_cpu_limited_worker_is_not_charged_by_measurement() raises:
    var cfg = LoadConfig()
    var counters = LoadCounters()
    var load = WorkerLoad()
    _prime(load, _roomy(), cfg, counters, _busy1(0), _no_ids(), 0, 0, True)
    assert_true(load.cpu_limited())
    assert_false(load.fresh(_t(10_000), cfg))
    assert_true(load.left(_t(10_000), _roomy(), cfg).fallback)
    var later = _read(3, 15_000_000)
    _accept(load, later^, 15_000, _roomy(), True, cfg, counters)
    assert_false(load.cpu_limited())
    assert_true(load.fresh(_t(15_000), cfg))


def main() raises:
    test_the_first_reading_is_a_baseline_and_each_later_one_gives_a_window()
    test_a_reading_whose_sequence_does_not_rise_is_dropped()
    test_a_reading_whose_clock_goes_back_or_stands_still_is_dropped()
    test_a_reading_whose_cpu_counter_goes_back_is_dropped()
    test_a_reading_that_moves_every_counter_forward_is_taken_in()
    test_a_window_above_four_times_the_workers_cores_is_dropped()
    test_a_working_set_above_four_times_the_raw_memory_is_dropped()
    test_a_worker_whose_every_reading_was_dropped_has_never_measured()
    test_a_lease_clock_gives_its_age_in_whole_minutes()
    test_an_age_too_large_for_32_bits_is_the_largest()
    test_a_later_reading_with_no_clock_charges_the_covered_lease_flat_again()
    test_a_closed_minute_that_misfits_is_counted_once_and_holds_the_working_set()
    test_a_later_minute_that_fits_lets_the_working_set_go()
    test_a_new_session_forgets_the_readings_the_covers_and_the_held_working_sets()
    test_the_floor_counters_count_each_window_and_each_time_the_floor_binds()
    test_a_reading_is_fresh_until_three_windows_after_it_arrived()
    test_the_staleness_limit_follows_the_configured_window()
    test_a_cpu_limited_worker_is_not_charged_by_measurement()
    print("test_admission_ledger_paths: PASS")
