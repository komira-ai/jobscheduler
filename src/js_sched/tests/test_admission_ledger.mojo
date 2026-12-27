# =============================================================================
# test_admission_ledger.mojo: one worker's load: the tests of
# crates/js-sched/src/admission/ledger_tests.rs, ported.
#
# Ported, under their Rust names, in Rust order: `a_lease_is_charged_once_and_
# removing_a_stranger_changes_nothing`, `the_lanes_sum_each_kind_of_lease_by_
# slot_and_empty_when_they_are_removed`, `leases_placed_before_a_reading_are_
# added_to_the_window_before_it`, `the_same_key_sum_counts_only_that_key_
# covered_or_not`, `uncovered_leases_are_the_actions_no_reading_lists`,
# `measured_above_predicted_compares_with_the_covered_sum_only`, `the_busy_cores_
# are_those_of_the_window_the_demand_is_read_from`, `the_newest_window_is_read_
# alone`, `the_load_view_reads_the_newest_window_apart_from_the_larger_of_the_
# last_two`, `the_plausibility_check_counts_admitted_action_leases_and_marks_
# the_worker` and `the_horizon_skips_its_memory_inequality_on_a_memory_judged_
# worker`.
#
# Added here: `covered_leases_and_clocks_listed_out_of_order_or_twice` and
# `a_lease_charge_is_equal_when_every_figure_is`.
#
# Departures: Rust sets the covered leases with the private `cover` and the
# windows with the private `Readings`; here a reading that lists the covered
# leases, or a run of readings whose windows demand a given number of
# millicores, is taken in through `accept` (a baseline reading covers the leases
# it lists as well). The tests that read `LoadView` use `js_sched.admission.
# state`.
#
# What the ported tests leave unrun is in test_admission_ledger_paths.mojo (how
# a reading is taken in) and test_admission_ledger_left.mojo (the rest).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched import LoadConfig, LoadCounters
from js_sched.admission.horizon import cpu_left, refusal
from js_sched.admission.ledger import LeaseCharge, WorkerLoad
from js_sched.admission.profile import Choice, Profile
from js_sched.admission.state import LoadView
from js_sched.admission.totals import Totals
from js_sched.refusal import RefusalKind
from js_types.sched import FarmTime, LeaseId, Resources
from js_types.sched.usage import (
    Curve,
    LeaseClock,
    LeaseCost,
    MinutePoint,
    NodeLoad,
)

comptime GIB: UInt64 = 1 << 30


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


def _keyed(cpu: UInt64, hash: UInt64) -> LeaseCost:
    return LeaseCost(
        cpu_millis=cpu,
        memory_bytes=0,
        limit_bytes=0,
        cold=False,
        retry=False,
        key_hash=hash,
    )


def _lease(n: UInt64) -> LeaseId:
    return LeaseId.new(1, n)


def _t(millis: UInt64) -> FarmTime:
    return FarmTime.from_millis(millis)


def _none() -> Optional[Profile]:
    return Optional[Profile]()


def _profile(
    by_curve: Bool, cpu: Bool, mem: Bool, life: Optional[UInt32]
) raises -> Optional[Profile]:
    """A profile of a lease of `_cost(20_000, 2 GiB)`: the curve of cores 10
    then 60 and working set 4 GiB then 1 GiB, by curve in CPU and in memory as
    asked, or none, and a life of three minutes as asked."""
    var curve = Optional[Curve]()
    if by_curve:
        var points = List[MinutePoint]()
        points.append(
            MinutePoint(cores_milli=10_000, working_set_bytes=4 * GIB)
        )
        points.append(MinutePoint(cores_milli=60_000, working_set_bytes=GIB))
        curve = Optional[Curve](Curve.new(points^, 5))
    return Optional[Profile](
        Profile.new(
            Choice(
                curve=curve^,
                cpu=cpu,
                mem=mem,
                demoted_cpu=False,
                demoted_mem=False,
                life=life,
                floor_permille=750,
                guard_key=1,
            ),
            _cost(20_000, 2 * GIB),
        )
    )


def _read(seq: UInt64, mono_usec: UInt64) -> NodeLoad:
    var n = NodeLoad.default()
    n.seq = seq
    n.mono_usec = mono_usec
    return n^


def _one_lease(lease: LeaseId) -> List[LeaseId]:
    var out = List[LeaseId]()
    out.append(lease)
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


@fieldwise_init
struct Win(Copyable, Movable):
    """A window of readings 5 s apart: `busy` millicores run and a task waited
    for a CPU for `waited_usec` of it, so it demands `busy` plus `busy` times
    that share of the window."""

    var busy: UInt64
    var waited_usec: UInt64


def _wins(var a: Win) -> List[Win]:
    var out = List[Win]()
    out.append(a^)
    return out^


def _wins2(var older: Win, var newest: Win) -> List[Win]:
    var out = List[Win]()
    out.append(older^)
    out.append(newest^)
    return out^


def _feed(
    mut load: WorkerLoad,
    windows: List[Win],
    covered: List[LeaseId],
    capacity: Resources,
    cfg: LoadConfig,
    mut counters: LoadCounters,
):
    """Takes in a baseline reading that lists `covered`, then a reading for
    each window, oldest first, 5 s apart, as the worker holding a lease."""
    var cpu = UInt64(0)
    var pressure = UInt64(1_000)
    var first = _read(1, 5_000_000)
    first.cpu_pressure_some_total_usec = pressure
    first.covered = covered.copy()
    _accept(load, first^, 5_000, capacity, True, cfg, counters)
    for i in range(len(windows)):
        cpu += windows[i].busy * 5_000
        pressure += windows[i].waited_usec
        var seq = UInt64(i + 2)
        var next = _read(seq, seq * 5_000_000)
        next.cpu_usage_usec = cpu
        next.cpu_pressure_some_total_usec = pressure
        next.covered = covered.copy()
        _accept(load, next^, seq * 5_000, capacity, True, cfg, counters)


def _some(o: Optional[UInt32], v: UInt32) -> Bool:
    return Bool(o) and o.value() == v


# Catches: a lease booked twice charged twice (a recovered lease adopted again
# would double the worker's sums for good), and removing a lease that is not
# charged changing the sums.
def test_a_lease_is_charged_once_and_removing_a_stranger_changes_nothing() raises:
    var load = WorkerLoad()
    load.insert(_lease(1), _cost(500, GIB), False, _none())
    load.insert(_lease(1), _cost(700, 2 * GIB), False, _none())
    _eq(load.totals().cpu_uncovered, 700)
    _eq(load.totals().mem_uncovered, 2 * GIB)
    assert_equal(load.totals().actions, 1)
    _ = load.remove(_lease(9))
    _eq(load.totals().cpu_uncovered, 700)
    _ = load.remove(_lease(1))
    assert_true(load.totals() == Totals())


# Catches: the per-slot lanes missing a kind of lease, or counting a lease in
# the wrong lane or twice, or not giving it back: six leases (charged by curve
# in both resources, covered and not; flat to a life; by curve in CPU only; by
# curve in memory only; covered with no clock, which is flat) are summed slot by
# slot and taken off to nothing.
def test_the_lanes_sum_each_kind_of_lease_by_slot_and_empty_when_they_are_removed() raises:
    var load = WorkerLoad()
    var kinds = List[Optional[Profile]]()
    kinds.append(_profile(True, True, True, Optional[UInt32]()))
    kinds.append(_profile(True, True, True, Optional[UInt32]()))
    kinds.append(_profile(False, True, True, Optional[UInt32](3)))
    kinds.append(_profile(True, True, False, Optional[UInt32]()))
    kinds.append(_profile(True, True, True, Optional[UInt32]()))
    kinds.append(_profile(True, False, True, Optional[UInt32]()))
    for i in range(len(kinds)):
        load.insert(_lease(UInt64(i)), _cost(20_000, 2 * GIB), False, kinds[i].copy())
    # A floor below 1, so that the sum of the flat covered leases shows the floor.
    var cfg = LoadConfig()
    cfg.cpu_floor_permille = 750
    var capacity = Resources.new(100_000, 64 * GIB)
    var counters = LoadCounters()
    var first = _read(1, 3_600_000_000 + 5_000_000)
    _accept(load, first^, 0, capacity, True, cfg, counters)
    # Leases 1, 2 and 4 are covered; 1 is a minute old, 2 is new, 4 has no clock.
    var second = _read(2, 3_600_000_000 + 2 * 5_000_000)
    second.covered.append(_lease(1))
    second.covered.append(_lease(2))
    second.covered.append(_lease(4))
    second.lease_clocks.append(
        LeaseClock(lease=_lease(1), started_mono_usec=second.mono_usec - 60_000_000)
    )
    second.lease_clocks.append(
        LeaseClock(lease=_lease(2), started_mono_usec=second.mono_usec)
    )
    _accept(load, second^, 0, capacity, True, cfg, counters)
    var t = load.totals()
    assert_true(t.has_timed())
    # Covered by curve (lease 1: 60 cores from its minute 1); covered flat to a
    # life (lease 2: 20 cores for three minutes, a floor of 0.75 on the sum);
    # the flat lease 4 stays in the scalar sum (20 cores).
    _eq(t.cpu_covered_at(0, cfg), 60_000 + (20_000 + 20_000) * 3 // 4)
    _eq(t.cpu_covered_at(5, cfg), 60_000 + 20_000 * 3 // 4)
    # Uncovered: leases 0 and 3 by curve (60 cores, the larger of minutes 0 and
    # 1 and then the tail), lease 5 flat in CPU (20).
    _eq(t.cpu_uncovered_at(0), 60_000 + 60_000 + 20_000)
    _eq(t.cpu_uncovered_at(31), 60_000 + 60_000 + 20_000)
    # Memory: lease 0 and 5 hold 4 GiB then 1; lease 1 holds 1 (from its minute
    # 1); lease 2 holds 2 for three minutes; leases 3 and 4 flat (2 each).
    _eq(t.mem_all_at(0), (4 + 1 + 2 + 2 + 2 + 4) * GIB)
    _eq(t.mem_all_at(1), (1 + 1 + 2 + 2 + 2 + 1) * GIB)
    # Lease 2 has ended its life by minute 3.
    _eq(t.mem_all_at(3), (1 + 1 + 2 + 2 + 1) * GIB)
    _eq(t.mem_uncovered_at(0), (4 + 2 + 4) * GIB)
    _eq(t.mem_uncovered_at(1), (1 + 2 + 1) * GIB)
    for i in range(6):
        _ = load.remove(_lease(UInt64(i)))
    assert_true(load.totals() == Totals())


def _at(t: Totals, measured: UInt64, before: UInt64, cfg: LoadConfig) -> UInt64:
    return cpu_left(t, 0, measured, before, cfg)


# Catches: a lease placed before a reading counted again beside the
# measurement, which holds some of what it used; such a lease hidden in the
# measurement, which may be other work, instead of added to the window before it
# was placed; and a lease placed after the reading taken into the measurement's
# maximum. A covered lease (30 cores) and two uncovered ones (one by curve, one
# flat) are on the ledger when a reading is taken in. Two more are placed after
# it, and a VM, which no reading sees. At minute 0 the seen leases are added to
# the larger of the window before and the covered charge, that is raised to the
# measurement, and the unseen leases and the VM are added on top; later minutes
# have no measurement. A new session leaves no lease seen, and the sums are
# empty when the leases go.
def test_leases_placed_before_a_reading_are_added_to_the_window_before_it() raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var capacity = Resources.new(400_000, 64 * GIB)
    var counters = LoadCounters()
    load.insert(_lease(4), _cost(30_000, GIB), False, _none())
    load.insert(_lease(0), _cost(20_000, GIB), False, _profile(True, True, False, Optional[UInt32]()))
    load.insert(_lease(1), _cost(20_000, GIB), False, _none())
    _accept(load, _read(1, 5_000_000), 0, capacity, True, cfg, counters)
    var second = _read(2, 10_000_000)
    second.covered = _one_lease(_lease(4))
    _accept(load, second^, 0, capacity, True, cfg, counters)
    load.insert(_lease(2), _cost(20_000, GIB), False, _profile(True, True, False, Optional[UInt32]()))
    load.insert(_lease(3), _cost(20_000, GIB), False, _none())
    load.insert(_lease(5), _cost(10_000, GIB), True, _none())
    var t = load.totals()
    # Seen: lease 0 by curve (60 cores, the larger of minutes 0 and 1), lease 1
    # flat (20). Unseen: the same again. The VM is in neither.
    _eq(t.cpu_uncovered_at(0), 2 * (60_000 + 20_000))
    _eq(t.cpu_unseen_at(0), 60_000 + 20_000)
    _eq(t.cpu_unseen, 40_000)
    var seen = UInt64(80_000)
    var unseen = UInt64(80_000)
    var vm = UInt64(10_000)
    # The covered charge above the window before; then the window before above it.
    _eq(_at(t, 30_000, 0, cfg), 30_000 + seen + unseen + vm)
    _eq(_at(t, 60_000, 50_000, cfg), 50_000 + seen + unseen + vm)
    # The measurement above both sums: it holds the seen leases' use.
    _eq(_at(t, 150_000, 10_000, cfg), 150_000 + unseen + vm)
    _eq(cpu_left(t, 5, 150_000, 10_000, cfg), 30_000 + seen + unseen + vm)
    load.new_session()
    var after = load.totals()
    _eq(after.cpu_unseen, after.cpu_uncovered)
    _eq(after.cpu_unseen_at(0), after.cpu_uncovered_at(0))
    for i in range(6):
        _ = load.remove(_lease(UInt64(i)))
    assert_true(load.totals() == Totals())


# Catches: the same-key sum counting a lease of another key, a VM, or leases
# with no key known (hash 0 matches nothing, not each other), or not counting
# covered and uncovered leases alike.
def test_the_same_key_sum_counts_only_that_key_covered_or_not() raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var capacity = Resources.new(400_000, 64 * GIB)
    var counters = LoadCounters()
    load.insert(_lease(1), _keyed(1_000, 7), False, _none())
    load.insert(_lease(2), _keyed(2_000, 7), False, _none())
    load.insert(_lease(3), _keyed(4_000, 8), False, _none())
    load.insert(_lease(4), _keyed(8_000, 7), True, _none())
    load.insert(_lease(5), _keyed(16_000, 0), False, _none())
    var reading = _read(1, 5_000_000)
    reading.covered = _one_lease(_lease(1))
    _accept(load, reading^, 0, capacity, True, cfg, counters)
    _eq(load.same_key_millis(7), 3_000)
    _eq(load.same_key_millis(8), 4_000)
    _eq(load.same_key_millis(9), 0)
    _eq(load.same_key_millis(0), 0)


# Catches: the uncovered count taking covered leases or VMs in, or not following
# a reading that covers a lease.
def test_uncovered_leases_are_the_actions_no_reading_lists() raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var capacity = Resources.new(400_000, 64 * GIB)
    var counters = LoadCounters()
    load.insert(_lease(1), _cost(1_000, 0), False, _none())
    load.insert(_lease(2), _cost(1_000, 0), False, _none())
    load.insert(_lease(3), _cost(1_000, 0), True, _none())
    assert_equal(load.uncovered_leases(), 2)
    var reading = _read(1, 5_000_000)
    reading.covered.append(_lease(2))
    reading.covered.append(_lease(3))
    _accept(load, reading^, 0, capacity, True, cfg, counters)
    assert_equal(load.uncovered_leases(), 1)


def _fresh_load() -> WorkerLoad:
    """A worker holding lease 1 (1 core) and lease 2 (5 cores), both uncovered."""
    var load = WorkerLoad()
    load.insert(_lease(1), _cost(1_000, 0), False, _none())
    load.insert(_lease(2), _cost(5_000, 0), False, _none())
    return load^


# Catches: `M > P_c` compared with the floor or with all leases instead of the
# covered ones, and true before any window: the measurement must be strictly
# above the sum of the covered leases' predictions.
def test_measured_above_predicted_compares_with_the_covered_sum_only() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(400_000, 64 * GIB)
    var covered = _one_lease(_lease(1))
    var empty = _fresh_load()
    assert_false(empty.measured_above_covered(), "no reading yet")
    var counters = LoadCounters()
    var baseline = _fresh_load()
    _feed(baseline, List[Win](), covered, capacity, cfg, counters)
    assert_false(baseline.measured_above_covered(), "no window yet")
    var equal = _fresh_load()
    _feed(equal, _wins(Win(1_000, 0)), covered, capacity, cfg, counters)
    assert_false(equal.measured_above_covered(), "equal is not above")
    var above = _fresh_load()
    _feed(above, _wins(Win(1_001, 0)), covered, capacity, cfg, counters)
    assert_true(above.measured_above_covered())
    var larger = _fresh_load()
    _feed(larger, _wins2(Win(1_001, 0), Win(900, 0)), covered, capacity, cfg, counters)
    assert_true(larger.measured_above_covered(), "the larger of two windows")


# Asserts the busy cores said beside the measured demand are those of the
# window the demand is read from: none before a window; with one window, its
# own; of two, the one that demanded more, older or newer; of two that demanded
# the same, the newest's. Two readings 5 s apart with 70 cores busy and some
# task waiting a fifth of the window demand 84 cores, 70 of them busy, and the
# load view says both. Catches busy cores taken from the other window than the
# demand, the larger busy figure taken instead of the larger demand's, and the
# busy cores lost on the way to the view.
def test_the_busy_cores_are_those_of_the_window_the_demand_is_read_from() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(400_000, 64 * GIB)
    var counters = LoadCounters()
    var nothing = List[LeaseId]()
    var load = WorkerLoad()
    assert_false(Bool(load.measured_busy()))
    _feed(load, List[Win](), nothing, capacity, cfg, counters)
    assert_false(Bool(load.measured_busy()))
    var one = WorkerLoad()
    _feed(one, _wins(Win(70_000, 1_000_000)), nothing, capacity, cfg, counters)
    assert_true(_some(one.measured_busy(), 70_000))
    # Demands 60 and 84 cores, the newer larger.
    var newer = WorkerLoad()
    _feed(newer, _wins2(Win(50_000, 1_000_000), Win(70_000, 1_000_000)), nothing, capacity, cfg, counters)
    assert_true(_some(newer.measured(), 84_000))
    assert_true(_some(newer.measured_busy(), 70_000))
    # Demands 84 and 60 cores, the older larger.
    var older = WorkerLoad()
    _feed(older, _wins2(Win(70_000, 1_000_000), Win(50_000, 1_000_000)), nothing, capacity, cfg, counters)
    assert_true(_some(older.measured(), 84_000))
    assert_true(_some(older.measured_busy(), 70_000))
    # Demands 84 and 84 cores: the newest's busy cores, 84.
    var tie = WorkerLoad()
    _feed(tie, _wins2(Win(70_000, 1_000_000), Win(84_000, 0)), nothing, capacity, cfg, counters)
    assert_true(_some(tie.measured_busy(), 84_000))

    var seen = WorkerLoad()
    var small = Resources.new(88_000, 64 * GIB)
    var first = _read(1, 5_000_000)
    first.cpu_pressure_some_total_usec = 1_000
    _accept(seen, first^, 5_000, small, True, cfg, counters)
    var second = _read(2, 10_000_000)
    second.cpu_usage_usec = 350_000_000
    second.cpu_pressure_some_total_usec = 1_001_000
    _accept(seen, second^, 10_000, small, True, cfg, counters)
    var view = LoadView.of(seen, small, _t(10_000), cfg)
    assert_true(_some(view.measured_cpu_millis, 84_000))
    assert_true(_some(view.measured_busy_cpu_millis, 70_000))


# Behaviour: the newest window's demand is read alone, so a fall shows at once,
# where the demand the load view reports as measured is the larger of the last
# two windows; before any window there is none. Catches the newest figure read
# as the larger of the last two windows, and a figure given before any window.
def test_the_newest_window_is_read_alone() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(400_000, 64 * GIB)
    var counters = LoadCounters()
    var nothing = List[LeaseId]()
    var load = WorkerLoad()
    assert_false(Bool(load.measured_newest()))
    _feed(load, List[Win](), nothing, capacity, cfg, counters)
    assert_false(Bool(load.measured_newest()))
    var fall = WorkerLoad()
    _feed(fall, _wins2(Win(84_000, 0), Win(20_000, 0)), nothing, capacity, cfg, counters)
    assert_true(_some(fall.measured(), 84_000))
    assert_true(_some(fall.measured_newest(), 20_000))
    var rise = WorkerLoad()
    _feed(rise, _wins2(Win(20_000, 0), Win(84_000, 0)), nothing, capacity, cfg, counters)
    assert_true(_some(rise.measured(), 84_000))
    assert_true(_some(rise.measured_newest(), 84_000))


# Behaviour: the load view the placer reads a host by gives the newest window's
# demand apart from the measured one. Three readings five seconds apart: the
# first window runs 70 cores and waits a fifth of it (84 000 m demanded), the
# second runs 10 cores with no waiting (10 000 m); the view's measured demand is
# the larger of the two windows (84 000 m, a fall is believed after two windows)
# and its newest is the second alone (10 000 m, so a fall lowers the placer's
# sum at once). Catches a view whose newest figure is the measured one.
def test_the_load_view_reads_the_newest_window_apart_from_the_larger_of_the_last_two() raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var capacity = Resources.new(88_000, 64 * GIB)
    var counters = LoadCounters()
    var first = _read(1, 5_000_000)
    first.cpu_pressure_some_total_usec = 1_000
    _accept(load, first^, 5_000, capacity, True, cfg, counters)
    var second = _read(2, 10_000_000)
    second.cpu_usage_usec = 350_000_000
    second.cpu_pressure_some_total_usec = 1_001_000
    _accept(load, second^, 10_000, capacity, True, cfg, counters)
    var view = LoadView.of(load, capacity, _t(10_000), cfg)
    assert_true(_some(view.measured_cpu_millis, 84_000))
    assert_true(_some(view.measured_newest_cpu_millis, 84_000))
    var third = _read(3, 15_000_000)
    third.cpu_usage_usec = 400_000_000
    third.cpu_pressure_some_total_usec = 1_001_000
    _accept(load, third^, 15_000, capacity, True, cfg, counters)
    var later = LoadView.of(load, capacity, _t(15_000), cfg)
    assert_true(_some(later.measured_cpu_millis, 84_000))
    assert_true(_some(later.measured_newest_cpu_millis, 10_000))


# Catches: a VM lease's CPU time counted by the plausibility check (a VM runs
# outside the actions group, and no lease result measures it), a recovered lease
# counted (its run may have begun before any reading the check keeps), CPU time
# reported before the lease's end lost, and a marked signal still charged by
# measurement. An action lease admitted after the first reading reports 60
# core-seconds while the counter does not move: the worker is charged by
# prediction from the reading after its end.
def test_the_plausibility_check_counts_admitted_action_leases_and_marks_the_worker() raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var capacity = Resources.new(16_000, 64 * GIB)
    var counters = LoadCounters()
    _accept(load, _read(1, 5_000_000), 5_000, capacity, False, cfg, counters)
    load.admit(_lease(1), _cost(4_000, 0), _none(), _t(6_000))
    load.insert(_lease(2), _cost(4_000, 0), True, _none())
    load.insert(_lease(3), _cost(4_000, 0), False, _none())
    for l in range(1, 4):
        assert_true(
            load.lease_cpu(_lease(UInt64(l)), 60_000_000, _t(7_000)),
            "lease held",
        )
    assert_false(load.lease_cpu(_lease(9), 60_000_000, _t(7_000)))
    assert_false(Bool(load.end(_lease(9), _t(8_000))))
    for l in range(2, 4):
        assert_true(Bool(load.end(_lease(UInt64(l)), _t(8_000))))
    _accept(load, _read(2, 10_000_000), 10_000, capacity, True, cfg, counters)
    assert_false(
        load.check().implausible(),
        "neither the VM nor the recovered lease counts",
    )
    assert_false(load.left(_t(10_000), capacity, cfg).fallback)
    assert_true(Bool(load.end(_lease(1), _t(11_000))))
    _accept(load, _read(3, 15_000_000), 15_000, capacity, False, cfg, counters)
    assert_true(load.check().lease_cpu_implausible())
    assert_false(load.fresh(_t(15_000), cfg))
    assert_true(load.left(_t(15_000), capacity, cfg).fallback)
    _eq(counters.signal_implausible_lease_cpu, 1)


# Catches: a memory-judged worker still refused by the horizon's memory
# inequality. A worker of 8 GiB charged 6 GiB refuses a lease of 4 GiB at minute
# 0 for predicted memory (limit 8 GiB) while its memory is not judged, and admits
# it at every slot when it is; the CPU, judged or not, fits either way.
def test_the_horizon_skips_its_memory_inequality_on_a_memory_judged_worker() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(100_000, 8 * GIB)
    var load = WorkerLoad()
    load.insert(_lease(1), _cost(1_000, 6 * GIB), False, _none())
    var left = load.left(_t(0), capacity, cfg)
    var new = _cost(1_000, 4 * GIB)
    var refused = refusal(load.totals(), new, _none(), left, capacity, cfg, False, False)
    assert_true(Bool(refused))
    var got = refused.value()
    assert_true(got.kind == RefusalKind.PredictedMemory)
    _eq(got.new, 4 * GIB)
    _eq(got.limit, 8 * GIB)
    var cpu_unjudged = refusal(load.totals(), new, _none(), left, capacity, cfg, False, True)
    assert_false(Bool(cpu_unjudged), "cpu judged: False")
    var cpu_judged = refusal(load.totals(), new, _none(), left, capacity, cfg, True, True)
    assert_false(Bool(cpu_judged), "cpu judged: True")


# Catches: a lease listed twice in the covered leases counted twice or not
# found when the list is out of order, and, of two clocks listed for one lease,
# the first taken where the last wins (as a map of the clocks has it). Lease 3
# is listed first with a clock of two minutes and last with a clock of none: it
# is charged by its memory curve from minute 0, 4 GiB, not from minute 2, 1 GiB.
def test_covered_leases_and_clocks_listed_out_of_order_or_twice() raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var capacity = Resources.new(400_000, 64 * GIB)
    var counters = LoadCounters()
    load.insert(_lease(1), _cost(1_000, 0), False, _none())
    load.insert(_lease(2), _cost(1_000, 0), False, _none())
    load.insert(_lease(3), _cost(1_000, 2 * GIB), False, _profile(True, False, True, Optional[UInt32]()))
    var base = UInt64(3_610_000_000)
    _accept(load, _read(1, 3_605_000_000), 0, capacity, True, cfg, counters)
    var second = _read(2, base)
    second.covered.append(_lease(3))
    second.covered.append(_lease(1))
    second.covered.append(_lease(3))
    second.covered.append(_lease(1))
    second.lease_clocks.append(
        LeaseClock(lease=_lease(3), started_mono_usec=base - 120_000_000)
    )
    second.lease_clocks.append(
        LeaseClock(lease=_lease(1), started_mono_usec=base - 60_000_000)
    )
    second.lease_clocks.append(
        LeaseClock(lease=_lease(3), started_mono_usec=base)
    )
    _accept(load, second^, 0, capacity, True, cfg, counters)
    var covered = load.covered()
    assert_equal(len(covered), 2)
    assert_true(covered[0] == _lease(1))
    assert_true(covered[1] == _lease(3))
    _eq(load.totals().mem_all_at(0), 4 * GIB)


# Catches: an equality of a lease's charge that ignores a field, and an
# inequality that does not follow it.
def test_a_lease_charge_is_equal_when_every_figure_is() raises:
    var a = LeaseCharge(lease=_lease(1), cpu_millis=2, memory_bytes=3)
    assert_true(a == LeaseCharge(lease=_lease(1), cpu_millis=2, memory_bytes=3))
    assert_false(a != LeaseCharge(lease=_lease(1), cpu_millis=2, memory_bytes=3))
    assert_true(a != LeaseCharge(lease=_lease(2), cpu_millis=2, memory_bytes=3))
    assert_true(a != LeaseCharge(lease=_lease(1), cpu_millis=0, memory_bytes=3))
    assert_true(a != LeaseCharge(lease=_lease(1), cpu_millis=2, memory_bytes=0))


def main() raises:
    test_a_lease_is_charged_once_and_removing_a_stranger_changes_nothing()
    test_the_lanes_sum_each_kind_of_lease_by_slot_and_empty_when_they_are_removed()
    test_leases_placed_before_a_reading_are_added_to_the_window_before_it()
    test_the_same_key_sum_counts_only_that_key_covered_or_not()
    test_uncovered_leases_are_the_actions_no_reading_lists()
    test_measured_above_predicted_compares_with_the_covered_sum_only()
    test_the_busy_cores_are_those_of_the_window_the_demand_is_read_from()
    test_the_newest_window_is_read_alone()
    test_the_load_view_reads_the_newest_window_apart_from_the_larger_of_the_last_two()
    test_the_plausibility_check_counts_admitted_action_leases_and_marks_the_worker()
    test_the_horizon_skips_its_memory_inequality_on_a_memory_judged_worker()
    test_covered_leases_and_clocks_listed_out_of_order_or_twice()
    test_a_lease_charge_is_equal_when_every_figure_is()
    print("test_admission_ledger: PASS")
