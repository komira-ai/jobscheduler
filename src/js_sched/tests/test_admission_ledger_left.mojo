# =============================================================================
# test_admission_ledger_left.mojo: the left side, `left_at`, `admits`, the cold
# cap, the CPU time of a lease that ended, the idle check, and the covered
# leases, the charges and `clamped` of crates/js-sched/src/admission/ledger.rs,
# which the ported tests of test_admission_ledger.mojo leave unrun. The reading
# paths are in test_admission_ledger_paths.mojo.
#
# Catches: the left side charged in the wrong mode (measurement, prediction
# alone, the unmeasured floor), a refusal with the wrong figure or kind, the
# horizon skipped when the ledger holds a lease charged over time, a cold lease
# admitted past its cap or a cap that does not reset with the window, a late CPU
# time counted twice, an idle worker marked with a lease present, and a charge
# not floored or out of order.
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


# ---- left -----------------------------------------------------------------------


def _worker_with_leases() -> WorkerLoad:
    var load = WorkerLoad()
    load.insert(_lease(1), _cost(2_000, 3 * GIB), False, _none())
    return load^


# Catches: a fresh worker's left side not read from the measurement and the sums
# (the seen lease added to the larger of the window before and the covered
# charge, then raised to the measurement), the window before taken as the newest
# where there are two, the working set not bounded to the share of file pages,
# and the figures of the fallback fields set on a worker charged by measurement.
def test_a_fresh_worker_is_charged_by_measurement() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(16_000, 16 * GIB)
    var counters = LoadCounters()
    var one = _worker_with_leases()
    _prime(one, capacity, cfg, counters, _busy1(4_000), _no_ids(), 10 * GIB, 10 * GIB, False)
    # Active file pages count for 250 thousandths of 16 GiB: 4 GiB of the 10.
    var left = one.left(_t(10_000), capacity, cfg)
    assert_true(left == Left(cpu=6_000, mem=7 * GIB, fallback=False, floor_cpu=0, measured=4_000, before=4_000, working_set=4 * GIB))
    var two = _worker_with_leases()
    _prime(two, capacity, cfg, counters, _busy2(1_000, 4_000), _no_ids(), 0, 0, False)
    var newest = two.left(_t(15_000), capacity, cfg)
    assert_true(newest == Left(cpu=4_000, mem=3 * GIB, fallback=False, floor_cpu=0, measured=4_000, before=1_000, working_set=0))


# Catches: a node with no action lease counting its working set (it is all
# residue, and an idle node admits anything that fits it).
def test_a_worker_with_no_action_lease_counts_none_of_its_working_set() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(16_000, 16 * GIB)
    var counters = LoadCounters()
    var load = WorkerLoad()
    _prime(load, capacity, cfg, counters, _busy1(0), _no_ids(), 10 * GIB, 0, False)
    var left = load.left(_t(10_000), capacity, cfg)
    assert_true(left == Left(cpu=0, mem=0, fallback=False, floor_cpu=0, measured=0, before=0, working_set=0))


# Catches: a stale worker that has measured charged the unmeasured floor, charged
# by measurement, or left with a figure of the old reading; the VM left out of
# either sum, or the covered leases.
def test_a_stale_worker_that_has_measured_is_charged_every_prediction_with_no_floor() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(16_000, 16 * GIB)
    var counters = LoadCounters()
    var load = _worker_with_leases()
    load.insert(_lease(2), _cost(1_500, GIB), False, _none())
    load.insert(_lease(3), _cost(700, GIB), True, _none())
    _prime(load, capacity, cfg, counters, _busy1(9_000), _ids(2), 5 * GIB, 0, False)
    var left = load.left(_t(100_000), capacity, cfg)
    assert_true(left == Left(cpu=1_500 + 2_000 + 700, mem=4 * GIB + GIB, fallback=True, floor_cpu=0, measured=0, before=0, working_set=0))


# Catches: a worker that never measured charged less than the floor per action
# lease (a VM has none), the floor not within the worker's cores, and the floor
# on a worker of no cores.
def test_a_worker_that_never_measured_is_charged_the_floor_per_action_lease() raises:
    var cfg = LoadConfig()
    var load = WorkerLoad()
    load.insert(_lease(1), _cost(500, GIB), False, _none())
    load.insert(_lease(2), _cost(2_500, 2 * GIB), False, _none())
    load.insert(_lease(3), _cost(300, GIB), True, _none())
    var roomy = load.left(_t(0), Resources.new(16_000, 16 * GIB), cfg)
    assert_true(roomy == Left(cpu=1_000 + 2_500 + 300, mem=4 * GIB, fallback=True, floor_cpu=1_000, measured=0, before=0, working_set=0))
    var small = load.left(_t(0), Resources.new(600, 16 * GIB), cfg)
    assert_true(small == Left(cpu=600 + 2_500 + 300, mem=4 * GIB, fallback=True, floor_cpu=600, measured=0, before=0, working_set=0))
    var none = load.left(_t(0), Resources.new(0, 16 * GIB), cfg)
    assert_true(none == Left(cpu=500 + 2_500 + 300, mem=4 * GIB, fallback=True, floor_cpu=0, measured=0, before=0, working_set=0))


# ---- left_at --------------------------------------------------------------------


# Catches: a charge at a later slot taken from the sums at slot 0, and a worker
# charged by prediction alone charged differently at different slots.
def test_left_at_reads_the_sums_at_the_slot_unless_charged_by_prediction() raises:
    var cfg = LoadConfig()
    var counters = LoadCounters()
    var load = WorkerLoad()
    load.insert(_lease(1), _cost(20_000, 2 * GIB), False, _curved())
    var never = load.left(_t(0), _roomy(), cfg)
    for slot in range(0, 32, 5):
        var got = load.left_at(slot, _t(0), _roomy(), cfg)
        _eq(got.cpu_millis, never.cpu)
        _eq(got.memory_bytes, never.mem)
    _eq(never.cpu, 20_000)
    _prime(load, _roomy(), cfg, counters, _busy1(0), _no_ids(), 0, 0, False)
    var at0 = load.left_at(0, _t(10_000), _roomy(), cfg)
    _eq(at0.cpu_millis, 60_000)
    _eq(at0.memory_bytes, 4 * GIB)
    var at5 = load.left_at(5, _t(10_000), _roomy(), cfg)
    _eq(at5.cpu_millis, 60_000)
    _eq(at5.memory_bytes, GIB)
    var at31 = load.left_at(31, _t(10_000), _roomy(), cfg)
    _eq(at31.cpu_millis, 60_000)
    _eq(at31.memory_bytes, GIB)


# ---- admits ---------------------------------------------------------------------


def _admits(
    load: WorkerLoad,
    cost: LeaseCost,
    profile: Optional[Profile],
    capacity: Resources,
    now_ms: UInt64,
    cpu_judged: Bool,
    memory_judged: Bool,
    cfg: LoadConfig,
) -> Optional[Refusal]:
    var left = load.left(_t(now_ms), capacity, cfg)
    return load.admits(cost, profile, left, capacity, _t(now_ms), cpu_judged, memory_judged, cfg)


# Catches: a worker charged by prediction judged over the horizon where the new
# lease has a profile, the unmeasured floor missing from the new lease's cores,
# the CPU limit (8.8 cores of 8) on the wrong side of its boundary, and a
# measurement named on a refusal of a worker that has none.
def test_a_worker_charged_by_prediction_judges_cpu_at_the_one_flat_figure() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(8_000, 8 * GIB)
    var fits = WorkerLoad()
    fits.insert(_lease(1), _cost(7_800, 0), False, _none())
    assert_false(Bool(_admits(fits, _cost(100, GIB), _curved(), capacity, 0, False, False, cfg)))
    var over = WorkerLoad()
    over.insert(_lease(1), _cost(7_801, 0), False, _none())
    var refused = _admits(over, _cost(100, GIB), _curved(), capacity, 0, False, False, cfg)
    _refused(refused, RefusalKind.Cpu, 7_801, 1_000, 8_800)
    assert_false(Bool(refused.value().measured_cpu_millis))
    assert_false(Bool(_admits(over, _cost(100, GIB), _curved(), capacity, 0, True, False, cfg)))


# Catches: a worker charged by measurement, with nothing charged over time, not
# judged at the flat figure, the new lease's cores floored where the worker has
# none, the refusal without the measurement, and the CPU judged after all.
def test_a_measured_worker_with_nothing_timed_judges_cpu_at_the_flat_figure() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(8_000, 8 * GIB)
    var counters = LoadCounters()
    var load = WorkerLoad()
    load.insert(_lease(1), _cost(7_000, 0), False, _none())
    _prime(load, capacity, cfg, counters, _busy1(100), _no_ids(), 0, 0, False)
    assert_false(Bool(_admits(load, _cost(1_700, GIB), _none(), capacity, 10_000, False, False, cfg)))
    var refused = _admits(load, _cost(1_701, GIB), _none(), capacity, 10_000, False, False, cfg)
    _refused(refused, RefusalKind.Cpu, 7_100, 1_701, 8_800)
    assert_true(_some64(refused.value().measured_cpu_millis, 100))
    assert_false(Bool(_admits(load, _cost(1_701, GIB), _none(), capacity, 10_000, True, False, cfg)))


# Catches: the memory limit on the wrong side of its boundary on the flat path,
# the refusal carrying a measurement, the guard that follows refusing a lease the
# predicate admits (the slack of memory separates the two), and memory judged
# after all (the guard is not applied either).
def test_the_flat_path_judges_memory_and_then_the_flat_memory_guard() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(100_000, 8 * GIB)
    var load = WorkerLoad()
    load.insert(_lease(1), _cost(1_000, 6 * GIB), False, _none())
    assert_false(Bool(_admits(load, _cost(1_000, 2 * GIB), _none(), capacity, 0, False, False, cfg)))
    var refused = _admits(load, _cost(1_000, 2 * GIB + 1), _none(), capacity, 0, False, False, cfg)
    _refused(refused, RefusalKind.PredictedMemory, 6 * GIB, 2 * GIB + 1, 8 * GIB)
    assert_false(Bool(refused.value().measured_cpu_millis))
    assert_false(Bool(_admits(load, _cost(1_000, 2 * GIB + 1), _none(), capacity, 0, False, True, cfg)))
    var slack = LoadConfig()
    slack.s_mem_permille = 500
    var `guard` = _admits(load, _cost(1_000, 2 * GIB + 1), _none(), capacity, 0, False, False, slack)
    _refused(`guard`, RefusalKind.BookedMemory, 6 * GIB, 2 * GIB + 1, 8 * GIB)
    assert_false(Bool(_admits(load, _cost(1_000, 2 * GIB + 1), _none(), capacity, 0, False, True, slack)))
    slack.flat_memory_slack_permille = Optional[UInt32]()
    assert_false(Bool(_admits(load, _cost(1_000, 2 * GIB + 1), _none(), capacity, 0, False, False, slack)))


# Catches: a worker charged by measurement whose new lease has a profile charged
# over time not judged over the horizon, the horizon's refusal not returned, and
# the guard not applied after the horizon admits.
def test_a_new_lease_with_a_profile_is_judged_over_the_horizon() raises:
    var cfg = LoadConfig()
    var counters = LoadCounters()
    var capacity = Resources.new(8_000, 8 * GIB)
    var load = WorkerLoad()
    load.insert(_lease(1), _cost(8_000, GIB), False, _none())
    _prime(load, capacity, cfg, counters, _busy1(0), _no_ids(), 0, 0, False)
    var timed = _lived(_cost(900, GIB), 100)
    var refused = _admits(load, _cost(900, GIB), timed, capacity, 10_000, False, False, cfg)
    _refused(refused, RefusalKind.Cpu, 8_000, 900, 8_800)
    assert_true(_some64(refused.value().measured_cpu_millis, 0))
    var roomy = Resources.new(100_000, 8 * GIB)
    var memory = WorkerLoad()
    memory.insert(_lease(1), _cost(1_000, 6 * GIB), False, _none())
    _prime(memory, roomy, cfg, counters, _busy1(0), _no_ids(), 0, 0, False)
    var slack = LoadConfig()
    slack.s_mem_permille = 500
    var lived = _lived(_cost(1_000, 2 * GIB + 1), 100)
    var `guard` = _admits(memory, _cost(1_000, 2 * GIB + 1), lived, roomy, 10_000, False, False, slack)
    _refused(`guard`, RefusalKind.BookedMemory, 6 * GIB, 2 * GIB + 1, 8 * GIB)
    assert_false(Bool(_admits(memory, _cost(1_000, 2 * GIB + 1), lived, roomy, 10_000, False, True, slack)))


# Catches: a ledger that holds a lease charged over time judged at the flat
# figure when the new lease has no profile: the lease on the ledger is charged 15
# cores now and 60 from the next minute, and a new lease of 20 fits now (35 of
# 77) and not then (80).
def test_a_lease_charged_over_time_on_the_ledger_puts_every_new_lease_over_the_horizon() raises:
    var cfg = LoadConfig()
    var counters = LoadCounters()
    var capacity = Resources.new(70_000, 64 * GIB)
    var load = WorkerLoad()
    load.insert(_lease(1), _cost(20_000, 2 * GIB), False, _curved())
    _accept(load, _read(1, 5_000_000), 5_000, capacity, True, cfg, counters)
    var second = _read(2, 10_000_000)
    second.covered.append(_lease(1))
    second.lease_clocks.append(LeaseClock(lease=_lease(1), started_mono_usec=10_000_000))
    _accept(load, second^, 10_000, capacity, True, cfg, counters)
    assert_true(load.totals().has_timed())
    var refused = _admits(load, _cost(20_000, GIB), _none(), capacity, 10_000, False, False, cfg)
    _refused(refused, RefusalKind.Cpu, 60_000, 20_000, 77_000)
    assert_true(_some64(refused.value().measured_cpu_millis, 0))
    assert_false(Bool(_admits(load, _cost(20_000, GIB), _none(), capacity, 10_000, True, False, cfg)))


# Catches: the cold cap not read from the settings, a cold lease admitted at the
# cap, one refused below it, a lease that is not cold refused by it, the figures
# of the refusal wrong (admitted, one, the cap), and the count kept across
# windows: it is per window of 5 s.
def test_a_cold_lease_is_refused_at_the_cap_for_the_window() raises:
    var cfg = LoadConfig()
    cfg.cold_per_window = Optional[UInt32](2)
    var capacity = Resources.new(88_000, 64 * GIB)
    var load = WorkerLoad()
    var cold = _cold(1_000, GIB)
    assert_false(Bool(_admits(load, cold, _none(), capacity, 0, False, False, cfg)))
    load.note_cold(_t(0), cfg)
    assert_false(Bool(_admits(load, cold, _none(), capacity, 0, False, False, cfg)))
    load.note_cold(_t(4_999), cfg)
    var refused = _admits(load, cold, _none(), capacity, 4_999, False, False, cfg)
    _refused(refused, RefusalKind.ColdCap, 2, 1, 2)
    assert_false(Bool(_admits(load, _cost(1_000, GIB), _none(), capacity, 4_999, False, False, cfg)))
    assert_false(Bool(_admits(load, cold, _none(), capacity, 5_000, False, False, cfg)))
    var default_cap = LoadConfig()
    var a = WorkerLoad()
    for _ in range(3):
        a.note_cold(_t(0), default_cap)
    _refused(_admits(a, cold, _none(), capacity, 0, False, False, default_cap), RefusalKind.ColdCap, 3, 1, 3)


# Catches: a count that is not reset when the window moves, one that is kept for
# the old window after, or not counted per window.
def test_cold_leases_are_counted_per_window() raises:
    var cfg = LoadConfig()
    var load = WorkerLoad()
    assert_equal(load.cold_admitted(_t(0), cfg), 0)
    load.note_cold(_t(0), cfg)
    load.note_cold(_t(4_999), cfg)
    assert_equal(load.cold_admitted(_t(100), cfg), 2)
    assert_equal(load.cold_admitted(_t(5_000), cfg), 0)
    load.note_cold(_t(5_000), cfg)
    assert_equal(load.cold_admitted(_t(5_000), cfg), 1)
    assert_equal(load.cold_admitted(_t(0), cfg), 0)
    load.note_cold(_t(5_001), cfg)
    assert_equal(load.cold_admitted(_t(9_999), cfg), 2)


# Catches: the worker's flat-memory guard not the horizon's (the figures, the
# off switch).
def test_the_workers_flat_memory_refusal_is_the_horizons_over_its_sums() raises:
    var cfg = LoadConfig()
    var capacity = Resources.new(100_000, 8 * GIB)
    var load = WorkerLoad()
    load.insert(_lease(1), _cost(1_000, 6 * GIB), False, _none())
    assert_false(Bool(load.flat_memory_refusal(_cost(1, 2 * GIB), capacity, cfg)))
    _refused(load.flat_memory_refusal(_cost(1, 2 * GIB + 1), capacity, cfg), RefusalKind.BookedMemory, 6 * GIB, 2 * GIB + 1, 8 * GIB)
    cfg.flat_memory_slack_permille = Optional[UInt32]()
    assert_false(Bool(load.flat_memory_refusal(_cost(1, 100 * GIB), capacity, cfg)))


# ---- end, lease_cpu, note_lease ---------------------------------------------------


# Catches: CPU time reported after the lease left counted twice or not at all: an
# admitted action lease ends with no CPU time, the result reports 60 core-seconds
# afterwards (taken once), and the counter does not move.
def test_cpu_time_reported_after_a_lease_ended_is_counted_once() raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var capacity = Resources.new(16_000, 64 * GIB)
    var counters = LoadCounters()
    _accept(load, _read(1, 5_000_000), 5_000, capacity, False, cfg, counters)
    load.admit(_lease(1), _cost(4_000, 0), _none(), _t(6_000))
    _accept(load, _read(2, 10_000_000), 10_000, capacity, True, cfg, counters)
    assert_true(Bool(load.end(_lease(1), _t(11_000))))
    assert_true(load.lease_cpu(_lease(1), 60_000_000, _t(12_000)))
    assert_false(load.lease_cpu(_lease(1), 60_000_000, _t(12_000)))
    _accept(load, _read(3, 15_000_000), 15_000, capacity, False, cfg, counters)
    assert_true(load.check().lease_cpu_implausible())
    _eq(counters.signal_implausible_lease_cpu, 1)


# Catches: a lease that ended before the check kept any reading awaited: its CPU
# time is not a late figure of a run the check could place, so it is not taken.
def test_a_lease_that_ended_before_any_reading_leaves_no_late_cpu_to_count() raises:
    var load = WorkerLoad()
    load.admit(_lease(1), _cost(4_000, 0), _none(), _t(6_000))
    assert_true(Bool(load.end(_lease(1), _t(8_000))))
    assert_false(load.lease_cpu(_lease(1), 60_000_000, _t(9_000)))
    assert_false(Bool(load.end(_lease(1), _t(10_000))))


# Catches: a lease taken off with its profile and flags lost, and one that is
# not charged ending as if it were.
def test_removing_a_lease_gives_back_its_profile_and_its_flags() raises:
    var load = WorkerLoad()
    load.insert(_lease(1), _cost(20_000, 2 * GIB), False, _curved())
    var ended = load.remove(_lease(1))
    assert_true(Bool(ended))
    assert_true(Bool(ended.value().profile))
    assert_false(ended.value().cpu_misfit)
    assert_false(ended.value().mem_misfit)
    assert_false(Bool(load.remove(_lease(1))))
    load.insert(_lease(2), _cost(1_000, 0), False, _none())
    var plain = load.remove(_lease(2))
    assert_true(Bool(plain))
    assert_false(Bool(plain.value().profile))


def _idle_worker(note_lease: Bool, mut counters: LoadCounters) -> WorkerLoad:
    """A worker of 10 cores read for three windows at 6 cores busy, with no
    lease charged on the ledger and none held."""
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var capacity = Resources.new(10_000, 64 * GIB)
    _accept(load, _read(1, 5_000_000), 5_000, capacity, False, cfg, counters)
    for i in range(3):
        if note_lease:
            load.note_lease()
        var seq = UInt64(i + 2)
        var n = _read(seq, seq * 5_000_000)
        n.cpu_usage_usec = UInt64(i + 1) * 30_000_000
        _accept(load, n^, seq * 5_000, capacity, False, cfg, counters)
    return load^


# Catches: a worker that is busy with no lease on it (three windows over half of
# its cores) not marked, one with a lease the ledger does not charge marked all
# the same, and a marked signal charged by measurement.
def test_a_busy_worker_with_no_lease_is_marked_unless_a_lease_is_noted() raises:
    var idle = LoadCounters()
    var marked = _idle_worker(False, idle)
    assert_true(marked.check().idle_implausible())
    _eq(idle.signal_implausible_idle, 1)
    assert_false(marked.fresh(_t(20_000), LoadConfig()))
    var held = LoadCounters()
    var noted = _idle_worker(True, held)
    assert_false(noted.check().idle_implausible())
    _eq(held.signal_implausible_idle, 0)
    assert_true(noted.fresh(_t(20_000), LoadConfig()))


# ---- covered, charges, clamped ------------------------------------------------------


# Catches: the covered leases out of order, a lease no reading covers or a VM in
# them.
def test_the_covered_leases_are_those_a_reading_lists_in_order() raises:
    var load = WorkerLoad()
    var cfg = LoadConfig()
    var counters = LoadCounters()
    assert_equal(len(load.covered()), 0)
    load.insert(_lease(5), _cost(1_000, 0), False, _none())
    load.insert(_lease(1), _cost(1_000, 0), False, _none())
    load.insert(_lease(3), _cost(1_000, 0), False, _none())
    load.insert(_lease(2), _cost(1_000, 0), True, _none())
    var reading = _read(1, 5_000_000)
    reading.covered.append(_lease(3))
    reading.covered.append(_lease(1))
    reading.covered.append(_lease(2))
    reading.covered.append(_lease(77))
    _accept(load, reading^, 0, _roomy(), True, cfg, counters)
    var covered = load.covered()
    assert_equal(len(covered), 2)
    assert_true(covered[0] == _lease(1))
    assert_true(covered[1] == _lease(3))


# Catches: the charges out of order of lease, the floor not applied to an action
# lease or applied to a VM, and the memory not the lease's.
def test_the_charges_are_by_lease_with_the_floor_on_action_leases_only() raises:
    var load = WorkerLoad()
    load.insert(_lease(7), _cost(500, 10), False, _none())
    load.insert(_lease(2), _cost(300, 20), True, _none())
    load.insert(_lease(4), _cost(2_000, 30), False, _none())
    var left = load.left(_t(0), _roomy(), LoadConfig())
    _eq(left.floor_cpu, 1_000)
    var floored = load.charges(left)
    assert_equal(len(floored), 3)
    assert_true(floored[0] == LeaseCharge(lease=_lease(2), cpu_millis=300, memory_bytes=20))
    assert_true(floored[1] == LeaseCharge(lease=_lease(4), cpu_millis=2_000, memory_bytes=30))
    assert_true(floored[2] == LeaseCharge(lease=_lease(7), cpu_millis=1_000, memory_bytes=10))
    var bare = load.charges(Left(cpu=0, mem=0, fallback=False, floor_cpu=0, measured=0, before=0, working_set=0))
    assert_true(bare[2] == LeaseCharge(lease=_lease(7), cpu_millis=500, memory_bytes=10))


# Catches: an equality that ignores a field.
def test_a_lease_charge_is_equal_when_all_three_figures_are() raises:
    var a = LeaseCharge(lease=_lease(1), cpu_millis=2, memory_bytes=3)
    assert_true(a == LeaseCharge(lease=_lease(1), cpu_millis=2, memory_bytes=3))
    assert_false(a == LeaseCharge(lease=_lease(2), cpu_millis=2, memory_bytes=3))
    assert_false(a == LeaseCharge(lease=_lease(1), cpu_millis=9, memory_bytes=3))
    assert_false(a == LeaseCharge(lease=_lease(1), cpu_millis=2, memory_bytes=9))


# Catches: a cost not clamped to the worker in either resource (a cost at the
# worker's size is kept), or another field changed by the clamp.
def test_a_cost_is_clamped_to_the_worker_and_keeps_its_other_fields() raises:
    var big = LeaseCost(
        cpu_millis=5_000,
        memory_bytes=9 * GIB,
        limit_bytes=9 * GIB,
        cold=True,
        retry=True,
        key_hash=7,
    )
    var cut = clamped(big, Resources.new(4_000, 8 * GIB))
    _eq(cut.cpu_millis, 4_000)
    _eq(cut.memory_bytes, 8 * GIB)
    _eq(cut.limit_bytes, 9 * GIB)
    assert_true(cut.cold)
    assert_true(cut.retry)
    _eq(cut.key_hash, 7)
    var exact = clamped(big, Resources.new(5_000, 9 * GIB))
    assert_true(exact == big)
    var roomy = clamped(big, Resources.new(50_000, 90 * GIB))
    assert_true(roomy == big)


def main() raises:
    test_a_fresh_worker_is_charged_by_measurement()
    test_a_worker_with_no_action_lease_counts_none_of_its_working_set()
    test_a_stale_worker_that_has_measured_is_charged_every_prediction_with_no_floor()
    test_a_worker_that_never_measured_is_charged_the_floor_per_action_lease()
    test_left_at_reads_the_sums_at_the_slot_unless_charged_by_prediction()
    test_a_worker_charged_by_prediction_judges_cpu_at_the_one_flat_figure()
    test_a_measured_worker_with_nothing_timed_judges_cpu_at_the_flat_figure()
    test_the_flat_path_judges_memory_and_then_the_flat_memory_guard()
    test_a_new_lease_with_a_profile_is_judged_over_the_horizon()
    test_a_lease_charged_over_time_on_the_ledger_puts_every_new_lease_over_the_horizon()
    test_a_cold_lease_is_refused_at_the_cap_for_the_window()
    test_cold_leases_are_counted_per_window()
    test_the_workers_flat_memory_refusal_is_the_horizons_over_its_sums()
    test_cpu_time_reported_after_a_lease_ended_is_counted_once()
    test_a_lease_that_ended_before_any_reading_leaves_no_late_cpu_to_count()
    test_removing_a_lease_gives_back_its_profile_and_its_flags()
    test_a_busy_worker_with_no_lease_is_marked_unless_a_lease_is_noted()
    test_the_covered_leases_are_those_a_reading_lists_in_order()
    test_the_charges_are_by_lease_with_the_floor_on_action_leases_only()
    test_a_lease_charge_is_equal_when_all_three_figures_are()
    test_a_cost_is_clamped_to_the_worker_and_keeps_its_other_fields()
    print("test_admission_ledger_left: PASS")
