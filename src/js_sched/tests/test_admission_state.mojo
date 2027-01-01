# =============================================================================
# test_admission_state.mojo: how admission charges a lease over time and
# what it makes of a lease that ended: `Admission.profile_of` (each early
# return and each field of the choice it makes), `shape_runs_left`,
# `run_ended` (each way a run ends, for CPU and memory, by curve and demoted),
# and `LoadView`.
#
# crates/js-sched/src/admission.rs has no test of these; they are tested there
# through the scheduler. The tests of the other half of the module are in
# test_admission.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.admission.counters import LoadCounters, Prediction
from js_sched.admission.`guard` import DEMOTED_RUNS
from js_sched.admission.ledger import WorkerLoad
from js_sched.admission.profile import Choice, Profile
from js_sched.admission.state import Admission, LoadView
from js_sched.admission.totals import Ended
from js_sched.input import Request
from js_types.sched import FarmTime, LeaseId, LeaseKind, OperationId, Resources
from js_types.sched.usage import (
    Curve,
    CurveSource,
    LeaseCost,
    MinutePoint,
    NodeLoad,
    RunEnd,
)
from js_types.sched.work import WorkKey


comptime GIB: UInt64 = 1 << 30
comptime KEY: UInt64 = 42


# ---- helpers ---------------------------------------------------------------


def _key() -> WorkKey:
    return WorkKey.new("load", "k")


def _request(kind: LeaseKind) -> Request:
    """A request of `_key()`, 1000 m and 1 GiB, of `kind`."""
    return Request.new(_key(), kind, Resources.new(1_000, GIB))


def _op(n: UInt64) -> OperationId:
    return OperationId(n)


def _is32(found: Optional[UInt32], want: UInt32) -> Bool:
    return Bool(found) and found.value() == want


def _is64(found: Optional[UInt64], want: UInt64) -> Bool:
    return Bool(found) and found.value() == want


def _eq(got: UInt64, want: UInt64) raises:
    assert_equal(got, want)


struct _Source(CurveSource, Copyable, Movable):
    """A source with a curve and a wall-minutes P90 for one key only."""

    var _curve: Optional[Curve]
    var _hit: WorkKey
    var _p90: Optional[UInt32]

    def __init__(
        out self,
        var curve: Optional[Curve],
        var hit: WorkKey,
        var p90: Optional[UInt32],
    ):
        self._curve = curve^
        self._hit = hit^
        self._p90 = p90^

    def curve(self, key: WorkKey) -> Optional[Curve]:
        if key == self._hit:
            return self._curve.copy()
        return Optional[Curve]()

    def wall_minutes_p90(self, key: WorkKey) -> Optional[UInt32]:
        if key == self._hit:
            return self._p90.copy()
        return Optional[UInt32]()


def _curve_of(runs: UInt16, points: Int) raises -> Curve:
    """A curve of `points` points (the first 100 m and 1 MiB, the second 400 m
    and 2 MiB, the rest the same as the second) fitted from `runs` runs."""
    var list = List[MinutePoint]()
    for i in range(points):
        if i == 0:
            list.append(MinutePoint(cores_milli=100, working_set_bytes=1 << 20))
        else:
            list.append(MinutePoint(cores_milli=400, working_set_bytes=2 << 20))
    return Curve.new(list^, runs)


def _source(curve: Optional[Curve], p90: Optional[UInt32]) -> _Source:
    return _Source(curve.copy(), _key(), p90.copy())


def _standard() raises -> _Source:
    """A curve of five runs and two points, and a P90 of 10 minutes."""
    return _source(Optional[Curve](_curve_of(5, 2)), Optional[UInt32](10))


def _hinted() -> Admission:
    """An admission with a learned prediction for operation 1."""
    var adm = Admission()
    adm.set_prediction(
        _op(1),
        Prediction(cpu_millis=1_000, memory_bytes=2 * GIB, cold=False, life_minutes=5),
    )
    return adm^


def _cost(adm: Admission) -> LeaseCost:
    return adm.cost_of(_op(1), _request(LeaseKind.Action), False)


def _profile_of[S: CurveSource](adm: Admission, source: S) -> Optional[Profile]:
    return adm.profile_of(source, _op(1), _request(LeaseKind.Action), _cost(adm), KEY)


def _chosen[S: CurveSource](adm: Admission, source: S) raises -> Profile:
    var p = _profile_of(adm, source)
    assert_true(Bool(p))
    return p.take()


def _flags(cpu: Bool, mem: Bool, demoted_cpu: Bool, demoted_mem: Bool, key: UInt64) raises -> Profile:
    """A profile over a curve of two points with the given choice."""
    return Profile.new(
        Choice(
            curve=Optional[Curve](_curve_of(5, 2)),
            cpu=cpu,
            mem=mem,
            demoted_cpu=demoted_cpu,
            demoted_mem=demoted_mem,
            life=Optional[UInt32](),
            floor_permille=750,
            guard_key=key,
        ),
        LeaseCost.default(),
    )


def _ended(p: Profile, cpu_misfit: Bool, mem_misfit: Bool) -> Ended:
    return Ended(
        profile=Optional[Profile](p.copy()),
        cpu_misfit=cpu_misfit,
        mem_misfit=mem_misfit,
    )


def _ends() -> List[RunEnd]:
    var out = List[RunEnd]()
    out.append(RunEnd.Clean)
    out.append(RunEnd.KilledAtLimit)
    out.append(RunEnd.Cancelled)
    out.append(RunEnd.Requeued)
    out.append(RunEnd.BackstopKilled)
    return out^


# ---- profile_of: the early returns -----------------------------------------


# Catches: a profile read for a lease that is not an action, a retry, a
# scheduler that places by the booked rule, an operation with no prediction or
# a cold one.
def test_a_profile_is_made_only_for_a_warm_action_placed_by_load() raises:
    var source = _standard()
    var adm = _hinted()
    assert_true(Bool(_profile_of(adm, source)))
    # Not an action.
    for kind in [LeaseKind.WholeMachine, LeaseKind.Vm]:
        var request = _request(kind)
        var cost = Admission.booked_cost(request)
        assert_false(Bool(adm.profile_of(source, _op(1), request, cost, KEY)))
    # A retry up the memory ladder.
    var retried = adm.cost_of(_op(1), _request(LeaseKind.Action), True)
    assert_false(
        Bool(adm.profile_of(source, _op(1), _request(LeaseKind.Action), retried, KEY))
    )
    # No prediction for this operation.
    assert_false(
        Bool(
            adm.profile_of(
                source, _op(2), _request(LeaseKind.Action), _cost(adm), KEY
            )
        )
    )
    # A cold prediction.
    var cold = Admission()
    cold.set_prediction(
        _op(1),
        Prediction(cpu_millis=2_000, memory_bytes=GIB, cold=True, life_minutes=1),
    )
    assert_false(Bool(_profile_of(cold, source)))
    # The booked rule.
    var cfg = LoadConfig()
    cfg.mode = PlacementLoad.Off
    adm.configure(cfg)
    assert_false(Bool(_profile_of(adm, source)))


# ---- profile_of: a curve, a life, neither ----------------------------------


# Catches: a profile made with no curve and no life, a life made with no delta
# configured, a life made with no P90, or a curve lost when there is no life.
def test_a_profile_needs_a_curve_or_a_life() raises:
    var adm = _hinted()
    var none = Optional[UInt32]()
    var curve = Optional[Curve](_curve_of(5, 2))
    # Neither: no curve, no P90.
    assert_false(Bool(_profile_of(adm, _source(Optional[Curve](), none))))
    # A P90 but no delta configured, and no curve.
    var cfg = LoadConfig()
    cfg.expected_life_delta_minutes = Optional[UInt32]()
    adm.configure(cfg)
    assert_false(Bool(_profile_of(adm, _source(Optional[Curve](), Optional[UInt32](10)))))
    # A curve, no life: charged by the curve alone.
    var by_curve = _chosen(adm, _source(curve, Optional[UInt32](10)))
    assert_true(by_curve.cpu_by_curve() and by_curve.mem_by_curve())
    assert_false(Bool(by_curve.life))
    # A delta but no P90, and a curve: no life.
    adm.configure(LoadConfig())
    var no_p90 = _chosen(adm, _source(curve, none))
    assert_true(no_p90.by_curve())
    assert_false(Bool(no_p90.life))
    # A life alone: the P90 plus the delta, and no curve.
    var life = _chosen(adm, _source(Optional[Curve](), Optional[UInt32](10)))
    assert_true(_is32(life.life, 12))
    assert_false(life.by_curve())
    assert_true(life.timed())
    assert_false(life.demoted_cpu or life.demoted_mem)


# Catches: a life that wraps at the top of `u32`.
def test_a_life_saturates_at_the_top() raises:
    var adm = _hinted()
    var p = _chosen(adm, _source(Optional[Curve](), Optional[UInt32](UInt32.MAX)))
    assert_true(_is32(p.life, UInt32.MAX))


# Catches: a curve of too few runs or no points used, with the boundary at
# three runs, and a life made beside an unused curve lost.
def test_a_curve_needs_three_runs_and_a_point() raises:
    var adm = _hinted()
    var none = Optional[UInt32]()
    var few = Optional[Curve](_curve_of(2, 2))
    assert_false(Bool(_profile_of(adm, _source(few, none))))
    var three = _chosen(adm, _source(Optional[Curve](_curve_of(3, 2)), none))
    assert_true(three.by_curve())
    var empty = Optional[Curve](_curve_of(5, 0))
    assert_false(Bool(_profile_of(adm, _source(empty, none))))
    # With a life the curve is not used, and the life is.
    var few_life = _chosen(adm, _source(few, Optional[UInt32](10)))
    assert_false(few_life.by_curve())
    assert_true(_is32(few_life.life, 12))
    var empty_life = _chosen(adm, _source(empty, Optional[UInt32](10)))
    assert_false(empty_life.by_curve())
    assert_true(_is32(empty_life.life, 12))


# ---- profile_of: the switches ----------------------------------------------


# Catches: a switch that governs the other resource, a curve read with both
# switches off, and a switch off that leaves a lease charged by curve.
def test_each_switch_governs_its_own_resource() raises:
    var adm = _hinted()
    var source = _standard()
    var cfg = LoadConfig()
    cfg.profile = False
    adm.configure(cfg)
    var mem_only = _chosen(adm, source)
    assert_false(mem_only.cpu_by_curve())
    assert_true(mem_only.mem_by_curve())
    assert_false(mem_only.demoted_cpu)
    _eq(mem_only.new_cpu(0), 1_000)
    _eq(mem_only.new_mem(0), 2 << 20)
    cfg = LoadConfig()
    cfg.profile_memory = False
    adm.configure(cfg)
    var cpu_only = _chosen(adm, source)
    assert_true(cpu_only.cpu_by_curve())
    assert_false(cpu_only.mem_by_curve())
    assert_false(cpu_only.demoted_mem)
    _eq(cpu_only.new_cpu(0), 750)
    _eq(cpu_only.new_mem(0), 2 * GIB)
    # Both off: the curve is not read; the life is.
    cfg.profile = False
    adm.configure(cfg)
    var life = _chosen(adm, source)
    assert_false(life.by_curve())
    assert_true(_is32(life.life, 12))
    # Both off and no life: flat.
    cfg.expected_life_delta_minutes = Optional[UInt32]()
    adm.configure(cfg)
    assert_false(Bool(_profile_of(adm, source)))


# ---- profile_of: the fields of the choice ----------------------------------


# Catches: the key of the guard, the floor or the life not passed on, or a
# floor read as another setting.
def test_a_profile_carries_the_guard_key_the_floor_and_the_life() raises:
    var adm = _hinted()
    var source = _standard()
    var p = _chosen(adm, source)
    _eq(p.guard_key, KEY)
    assert_true(_is32(p.life, 12))
    assert_true(p.cpu_by_curve() and p.mem_by_curve())
    assert_false(p.demoted_cpu or p.demoted_mem)
    # The curve's largest cores of the first two minutes (400), below the floor
    # of 750 thousandths of the 1000 m charge.
    _eq(p.new_cpu(0), 750)
    _eq(p.new_mem(0), 2 << 20)
    var other = adm.profile_of(
        source, _op(1), _request(LeaseKind.Action), _cost(adm), 43
    )
    _eq(other.value().guard_key, 43)
    var cfg = LoadConfig()
    cfg.profile_floor_permille = 500
    adm.configure(cfg)
    _eq(_chosen(adm, source).new_cpu(0), 500)
    cfg = LoadConfig()
    cfg.expected_life_delta_minutes = Optional[UInt32](5)
    adm.configure(cfg)
    assert_true(_is32(_chosen(adm, source).life, 15))


# ---- profile_of: the shape guard -------------------------------------------


def _demote(mut adm: Admission, source: _Source, cpu: Bool, mem: Bool) raises:
    """Two clean runs of `KEY` that misfit, in CPU or memory."""
    for _ in range(2):
        adm.run_ended(
            _ended(_chosen(adm, source), cpu, mem), RunEnd.Clean
        )


# Catches: a demotion of one resource that charges the other flat, a key's
# demotion applied to another key, a demotion read where its switch is off or
# where there is no curve, and a demoted resource still charged by curve.
def test_a_demoted_resource_is_charged_flat_and_only_that_one() raises:
    var adm = _hinted()
    var source = _standard()
    var fresh = adm.shape_runs_left(KEY)
    assert_true(fresh.cpu == 0 and fresh.mem == 0)
    _demote(adm, source, True, False)
    var left = adm.shape_runs_left(KEY)
    assert_true(left.cpu == DEMOTED_RUNS and left.mem == 0)
    var p = _chosen(adm, source)
    assert_true(p.demoted_cpu)
    assert_false(p.demoted_mem)
    assert_false(p.cpu_by_curve())
    assert_true(p.mem_by_curve())
    _eq(p.new_cpu(0), 1_000)
    # Another key is not demoted.
    var other = adm.profile_of(source, _op(1), _request(LeaseKind.Action), _cost(adm), 43)
    assert_false(other.value().demoted_cpu)
    assert_true(other.value().cpu_by_curve())
    # Now memory too. The two runs that demote it ran with CPU demoted, so
    # each counts one of CPU's flat runs off.
    _demote(adm, source, False, True)
    left = adm.shape_runs_left(KEY)
    assert_true(left.cpu == DEMOTED_RUNS - 2 and left.mem == DEMOTED_RUNS)
    var both = _chosen(adm, source)
    assert_true(both.demoted_cpu and both.demoted_mem)
    assert_false(both.by_curve())
    assert_true(both.timed())
    # With the CPU switch off, a CPU demotion is not shown.
    var cfg = LoadConfig()
    cfg.profile = False
    adm.configure(cfg)
    var off = _chosen(adm, source)
    assert_false(off.demoted_cpu)
    assert_true(off.demoted_mem)
    # With no curve, nothing is demoted (a life alone).
    adm.configure(LoadConfig())
    var life = _chosen(adm, _source(Optional[Curve](), Optional[UInt32](10)))
    assert_false(life.demoted_cpu or life.demoted_mem)
    assert_false(life.by_curve())


# ---- run_ended -------------------------------------------------------------


# Catches: a lease with no profile judged or counted when it ends.
def test_a_run_with_no_profile_is_not_judged() raises:
    var adm = Admission()
    for end in _ends():
        for _ in range(4):
            adm.run_ended(
                Ended(profile=Optional[Profile](), cpu_misfit=True, mem_misfit=True),
                end,
            )
    assert_true(adm.counters == LoadCounters())
    var left = adm.shape_runs_left(0)
    assert_true(left.cpu == 0 and left.mem == 0)


# Catches: a CPU demotion that needs a third misfit or fires on the first, one
# from a run that did not run to its end cleanly, a misfit-free run counted,
# or a CPU misfit that demotes memory.
def test_two_clean_cpu_misfits_demote_cpu() raises:
    var adm = Admission()
    var p = _flags(True, False, False, False, 7)
    adm.run_ended(_ended(p, True, True), RunEnd.Clean)
    _eq(adm.counters.demotions_cpu, 0)
    adm.run_ended(_ended(p, True, True), RunEnd.Clean)
    _eq(adm.counters.demotions_cpu, 1)
    _eq(adm.counters.demotions_memory, 0)
    var left = adm.shape_runs_left(7)
    assert_true(left.cpu == DEMOTED_RUNS and left.mem == 0)
    # Runs that did not end clean, and clean runs that fit, demote nothing.
    for end in _ends():
        if end == RunEnd.Clean:
            continue
        var other = Admission()
        for _ in range(4):
            other.run_ended(_ended(p, True, True), end)
        assert_true(other.counters == LoadCounters())
        assert_equal(other.shape_runs_left(7).cpu, 0)
    var fits = Admission()
    for _ in range(6):
        fits.run_ended(_ended(p, False, True), RunEnd.Clean)
    assert_true(fits.counters == LoadCounters())


# Catches: a memory demotion that ignores a kill at the lease's own limit, one
# that counts a run that was cancelled, requeued or killed by the node, a fit
# run counted, or a memory misfit that demotes CPU.
def test_memory_misfits_and_kills_at_the_limit_demote_memory() raises:
    var p = _flags(False, True, False, False, 7)
    var adm = Admission()
    adm.run_ended(_ended(p, True, True), RunEnd.Clean)
    _eq(adm.counters.demotions_memory, 0)
    adm.run_ended(_ended(p, True, True), RunEnd.Clean)
    _eq(adm.counters.demotions_memory, 1)
    _eq(adm.counters.demotions_cpu, 0)
    var left = adm.shape_runs_left(7)
    assert_true(left.cpu == 0 and left.mem == DEMOTED_RUNS)
    # A kill at the limit is a misfit by itself.
    var killed = Admission()
    killed.run_ended(_ended(p, False, False), RunEnd.KilledAtLimit)
    _eq(killed.counters.demotions_memory, 0)
    killed.run_ended(_ended(p, False, False), RunEnd.KilledAtLimit)
    _eq(killed.counters.demotions_memory, 1)
    # Other ends say nothing.
    for end in _ends():
        if end == RunEnd.Clean or end == RunEnd.KilledAtLimit:
            continue
        var other = Admission()
        for _ in range(4):
            other.run_ended(_ended(p, True, True), end)
        assert_true(other.counters == LoadCounters())
        assert_equal(other.shape_runs_left(7).mem, 0)
    var fits = Admission()
    for _ in range(6):
        fits.run_ended(_ended(p, True, False), RunEnd.Clean)
    assert_true(fits.counters == LoadCounters())


# Catches: a demoted CPU run counted off when it did not run to its end, one
# that does not count down when it did (a clean run or a kill at the limit),
# a demoted run judged again, or a demoted CPU run that moves memory's count.
def test_a_demoted_cpu_run_counts_down_the_flat_runs_it_ran() raises:
    var adm = Admission()
    var by_curve = _flags(True, False, False, False, 7)
    adm.run_ended(_ended(by_curve, True, False), RunEnd.Clean)
    adm.run_ended(_ended(by_curve, True, False), RunEnd.Clean)
    var demoted = _flags(False, False, True, False, 7)
    adm.run_ended(_ended(demoted, True, True), RunEnd.Clean)
    assert_equal(adm.shape_runs_left(7).cpu, DEMOTED_RUNS - 1)
    adm.run_ended(_ended(demoted, True, True), RunEnd.KilledAtLimit)
    assert_equal(adm.shape_runs_left(7).cpu, DEMOTED_RUNS - 2)
    for end in _ends():
        if end == RunEnd.Clean or end == RunEnd.KilledAtLimit:
            continue
        adm.run_ended(_ended(demoted, True, True), end)
    assert_equal(adm.shape_runs_left(7).cpu, DEMOTED_RUNS - 2)
    assert_equal(adm.shape_runs_left(7).mem, 0)
    # A profile that is demoted and still by curve is counted down, not judged.
    var both = _flags(True, False, True, False, 7)
    adm.run_ended(_ended(both, True, True), RunEnd.Clean)
    assert_equal(adm.shape_runs_left(7).cpu, DEMOTED_RUNS - 3)
    _eq(adm.counters.demotions_cpu, 1)


# Catches: the same for memory: a demoted memory run counted off when it did
# not run to its end, one that does not count down when it did, one judged
# again, or one that moves CPU's count.
def test_a_demoted_memory_run_counts_down_the_flat_runs_it_ran() raises:
    var adm = Admission()
    var by_curve = _flags(False, True, False, False, 7)
    adm.run_ended(_ended(by_curve, False, True), RunEnd.Clean)
    adm.run_ended(_ended(by_curve, False, True), RunEnd.Clean)
    var demoted = _flags(False, False, False, True, 7)
    adm.run_ended(_ended(demoted, True, True), RunEnd.Clean)
    assert_equal(adm.shape_runs_left(7).mem, DEMOTED_RUNS - 1)
    adm.run_ended(_ended(demoted, True, True), RunEnd.KilledAtLimit)
    assert_equal(adm.shape_runs_left(7).mem, DEMOTED_RUNS - 2)
    for end in _ends():
        if end == RunEnd.Clean or end == RunEnd.KilledAtLimit:
            continue
        adm.run_ended(_ended(demoted, True, True), end)
    assert_equal(adm.shape_runs_left(7).mem, DEMOTED_RUNS - 2)
    assert_equal(adm.shape_runs_left(7).cpu, 0)
    var both = _flags(False, True, False, True, 7)
    adm.run_ended(_ended(both, True, True), RunEnd.Clean)
    assert_equal(adm.shape_runs_left(7).mem, DEMOTED_RUNS - 3)
    _eq(adm.counters.demotions_memory, 1)


# Catches: one resource's judgment skipped because the other is demoted.
def test_one_resource_demoted_does_not_stop_the_other_being_judged() raises:
    var adm = Admission()
    var demoted_cpu = _flags(False, True, True, False, 7)
    adm.run_ended(_ended(demoted_cpu, False, True), RunEnd.Clean)
    adm.run_ended(_ended(demoted_cpu, False, True), RunEnd.Clean)
    _eq(adm.counters.demotions_memory, 1)
    _eq(adm.counters.demotions_cpu, 0)
    var demoted_mem = _flags(True, False, False, True, 8)
    adm.run_ended(_ended(demoted_mem, True, False), RunEnd.Clean)
    adm.run_ended(_ended(demoted_mem, True, False), RunEnd.Clean)
    _eq(adm.counters.demotions_cpu, 1)


# ---- LoadView --------------------------------------------------------------


def _capacity() -> Resources:
    return Resources.new(8_000, 64 * GIB)


def _now() -> FarmTime:
    return FarmTime.from_millis(10_000)


def _worker() -> WorkerLoad:
    """A worker with an action lease (500 m, 2000 bytes) and a VM (4000 m,
    8e9 bytes)."""
    var load = WorkerLoad()
    load.insert(
        LeaseId.new(1, 1),
        LeaseCost(
            cpu_millis=500,
            memory_bytes=2_000,
            limit_bytes=GIB,
            cold=False,
            retry=False,
            key_hash=9,
        ),
        False,
        Optional[Profile](),
    )
    load.insert(
        LeaseId.new(1, 2),
        LeaseCost(
            cpu_millis=4_000,
            memory_bytes=8_000_000_000,
            limit_bytes=8_000_000_000,
            cold=False,
            retry=False,
            key_hash=0,
        ),
        True,
        Optional[Profile](),
    )
    return load^


def _reading(seq: UInt64, mono: UInt64, cpu: UInt64) -> NodeLoad:
    var n = NodeLoad.default()
    n.seq = seq
    n.mono_usec = mono
    n.cpu_usage_usec = cpu
    n.memory_working_set_bytes = 5_000
    return n^


# Catches: a worker that never sent a reading charged by anything but the
# floor on each action lease and the booked VM, a field read from the wrong
# sum, or a measurement invented.
def test_a_load_view_of_a_worker_that_never_measured() raises:
    var load = _worker()
    var v = LoadView.of(load, _capacity(), _now(), LoadConfig())
    assert_true(v.fallback)
    assert_false(Bool(v.measured_cpu_millis))
    assert_false(Bool(v.measured_newest_cpu_millis))
    assert_false(Bool(v.measured_busy_cpu_millis))
    assert_false(Bool(v.working_set_bytes))
    # The action lease at the unmeasured floor of 1000 m, plus the VM.
    _eq(v.left_cpu_millis, 5_000)
    _eq(v.left_memory_bytes, 8_000_002_000)
    _eq(v.predicted_cpu_millis, 500)
    _eq(v.uncovered_cpu_millis, 500)
    _eq(v.predicted_memory_bytes, 2_000)
    _eq(v.uncovered_memory_bytes, 2_000)
    _eq(v.vm_cpu_millis, 4_000)
    _eq(v.vm_memory_bytes, 8_000_000_000)
    assert_equal(v.cold_this_window, 0)
    assert_false(v.implausible_lease_cpu)
    assert_false(v.implausible_idle)
    _eq(v.unchecked_usec, 0)
    # A cold lease admitted in this window shows.
    var cfg = LoadConfig()
    load.note_cold(_now(), cfg)
    load.note_cold(_now(), cfg)
    assert_equal(LoadView.of(load, _capacity(), _now(), cfg).cold_this_window, 2)
    # In a later window it does not.
    var later = FarmTime.from_millis(60_000)
    assert_equal(LoadView.of(load, _capacity(), later, cfg).cold_this_window, 0)


# Catches: a worker that has measured but has no window yet charged by
# measurement, its working set not shown, or the sums read wrong.
def test_a_load_view_of_a_worker_charged_by_prediction_after_a_reading() raises:
    var load = _worker()
    var counters = LoadCounters()
    var cfg = LoadConfig()
    load.accept(_reading(1, 1_000_000, 0), _now(), _capacity(), 0, True, cfg, counters)
    _eq(counters.readings_accepted, 1)
    var v = LoadView.of(load, _capacity(), _now(), cfg)
    assert_true(v.fallback)
    assert_false(Bool(v.measured_cpu_millis))
    assert_false(Bool(v.measured_newest_cpu_millis))
    assert_false(Bool(v.measured_busy_cpu_millis))
    assert_true(_is64(v.working_set_bytes, 5_000))
    _eq(v.left_cpu_millis, 4_500)
    _eq(v.left_memory_bytes, 8_000_002_000)
    _eq(v.predicted_cpu_millis, 500)
    _eq(v.uncovered_cpu_millis, 500)
    _eq(v.predicted_memory_bytes, 2_000)
    _eq(v.uncovered_memory_bytes, 2_000)
    _eq(v.vm_cpu_millis, 4_000)
    _eq(v.vm_memory_bytes, 8_000_000_000)
    assert_equal(v.cold_this_window, 0)
    assert_false(v.implausible_lease_cpu)
    assert_false(v.implausible_idle)


# Catches: a worker with a window charged by prediction, the measured figures
# read from the wrong window, or its working set and sums not shown.
def test_a_load_view_of_a_worker_charged_by_measurement() raises:
    var load = _worker()
    var counters = LoadCounters()
    var cfg = LoadConfig()
    load.accept(_reading(1, 1_000_000, 0), _now(), _capacity(), 0, True, cfg, counters)
    # Ten core-seconds over five seconds: two cores.
    load.accept(
        _reading(2, 6_000_000, 10_000_000), _now(), _capacity(), 0, True, cfg, counters
    )
    var v = LoadView.of(load, _capacity(), _now(), cfg)
    assert_false(v.fallback)
    assert_true(_is32(v.measured_cpu_millis, 2_000))
    assert_true(_is32(v.measured_newest_cpu_millis, 2_000))
    assert_true(_is32(v.measured_busy_cpu_millis, 2_000))
    assert_true(_is64(v.working_set_bytes, 5_000))
    # max(2000, max(2000, 0) + 500 seen) + 0 unseen + 4000 VM.
    _eq(v.left_cpu_millis, 6_500)
    # max(2000, 5000 + 2000 uncovered) + 8e9 VM.
    _eq(v.left_memory_bytes, 8_000_007_000)
    _eq(v.predicted_cpu_millis, 500)
    _eq(v.uncovered_cpu_millis, 500)
    _eq(v.predicted_memory_bytes, 2_000)
    _eq(v.uncovered_memory_bytes, 2_000)
    _eq(v.vm_cpu_millis, 4_000)
    _eq(v.vm_memory_bytes, 8_000_000_000)
    assert_false(v.implausible_lease_cpu)
    assert_false(v.implausible_idle)
    _eq(v.unchecked_usec, load.check().unchecked_usec())


def _bump_view(var v: LoadView, field: Int) -> LoadView:
    """`v` with field number `field` (in declaration order) changed."""
    if field == 0:
        v.fallback = not v.fallback
    elif field == 1:
        v.measured_cpu_millis = Optional[UInt32](1)
    elif field == 2:
        v.measured_newest_cpu_millis = Optional[UInt32](1)
    elif field == 3:
        v.measured_busy_cpu_millis = Optional[UInt32](1)
    elif field == 4:
        v.working_set_bytes = Optional[UInt64](1)
    elif field == 5:
        v.left_cpu_millis += 1
    elif field == 6:
        v.left_memory_bytes += 1
    elif field == 7:
        v.predicted_cpu_millis += 1
    elif field == 8:
        v.uncovered_cpu_millis += 1
    elif field == 9:
        v.predicted_memory_bytes += 1
    elif field == 10:
        v.uncovered_memory_bytes += 1
    elif field == 11:
        v.vm_cpu_millis += 1
    elif field == 12:
        v.vm_memory_bytes += 1
    elif field == 13:
        v.cold_this_window += 1
    elif field == 14:
        v.implausible_lease_cpu = not v.implausible_lease_cpu
    elif field == 15:
        v.implausible_idle = not v.implausible_idle
    else:
        v.unchecked_usec += 1
    return v^


# Catches: a view equality that skips a field, the last one included.
def test_load_views_are_equal_only_when_every_field_is_equal() raises:
    var load = _worker()
    var base = LoadView.of(load, _capacity(), _now(), LoadConfig())
    assert_true(base == LoadView.of(load, _capacity(), _now(), LoadConfig()))
    for field in range(17):
        var changed = _bump_view(base.copy(), field)
        assert_false(changed == base)
        assert_true(changed != base)
        assert_true(changed == _bump_view(base.copy(), field))
        assert_false(changed != _bump_view(base.copy(), field))


def main() raises:
    test_a_profile_is_made_only_for_a_warm_action_placed_by_load()
    test_a_profile_needs_a_curve_or_a_life()
    test_a_life_saturates_at_the_top()
    test_a_curve_needs_three_runs_and_a_point()
    test_each_switch_governs_its_own_resource()
    test_a_profile_carries_the_guard_key_the_floor_and_the_life()
    test_a_demoted_resource_is_charged_flat_and_only_that_one()
    test_a_run_with_no_profile_is_not_judged()
    test_two_clean_cpu_misfits_demote_cpu()
    test_memory_misfits_and_kills_at_the_limit_demote_memory()
    test_a_demoted_cpu_run_counts_down_the_flat_runs_it_ran()
    test_a_demoted_memory_run_counts_down_the_flat_runs_it_ran()
    test_one_resource_demoted_does_not_stop_the_other_being_judged()
    test_a_load_view_of_a_worker_that_never_measured()
    test_a_load_view_of_a_worker_charged_by_prediction_after_a_reading()
    test_a_load_view_of_a_worker_charged_by_measurement()
    test_load_views_are_equal_only_when_every_field_is_equal()
    print("test_admission_state: PASS")
