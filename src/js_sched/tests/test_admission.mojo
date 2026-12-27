# =============================================================================
# test_admission.mojo: admission's counters, predictions and hints: `LoadCounters`,
# `Prediction`, `charge`, `fit_minutes_of`, `Blocked`, and the parts of
# `Admission` that do not read a curve to charge a lease by (the cost, the
# counts and the refusals). Its profile, run-end and `LoadView` tests are in
# test_admission_state.mojo.
#
# Ports the six tests of crates/js-sched/src/admission.rs, under their Rust
# names: `the_fit_reads_the_life_only_where_a_curve_charges`,
# `the_fit_looks_at_the_keys_life_only_for_a_lease_charged_by_a_curve`,
# `predictions_come_from_the_estimator`,
# `a_cost_with_no_key_hash_takes_the_requests`, and the two that read the load
# score, `only_a_scored_choice_counts_how_it_was_decided` and
# `a_config_reports_its_fit_shape`.
#
# Then tests of what those leave unrun: each field of `LoadCounters` in its
# equality (the last one included), `Prediction`, `charge`, the clamps of
# `fit_minutes_of`, `Blocked`, `configure`, `by_load`, the sorted hints (set,
# replace, forget, in any order), `cost_of` for a VM, a hinted, an unhinted and
# a retried lease, `booked_cost` of each kind, `with_key_hash`, `count_admitted`
# for each way a lease is or is not charged by a curve, `note_refusal` for each
# kind, `take_refusals`, `count_blocked` and `wall_minutes_p90`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.admission.counters import (
    Blocked,
    LoadCounters,
    Prediction,
    charge,
    fit_minutes_of,
)
from js_sched.admission.profile import Choice, Profile
from js_sched.admission.state import Admission
from js_sched.input import Request
from js_sched.load import Charge, HORIZON
from js_sched.load import Choice as ScoreChoice
from js_sched.score import FitShape, ScoreConfig
from js_sched.refusal import HostRefusal, Refusal, RefusalKind, Refusals
from js_sizing import COLD_CPU_MILLIS, LIFE_HORIZON, Estimate, Level
from js_types.sched import LeaseKind, OperationId, Resources, WorkerId
from js_types.sched.usage import (
    Curve,
    CurveSource,
    LeaseCost,
    MinutePoint,
    key_hash,
)
from js_types.sched.work import WorkKey


comptime GIB: UInt64 = 1 << 30


# ---- helpers ---------------------------------------------------------------


def _key() -> WorkKey:
    return WorkKey.new("load", "k")


def _request(kind: LeaseKind) -> Request:
    """A request of `_key()`, 1000 m and 1 GiB, of `kind`."""
    return Request.new(_key(), kind, Resources.new(1_000, GIB))


def _op(n: UInt64) -> OperationId:
    return OperationId(n)


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _pred(cpu: UInt64, mem: UInt64, cold: Bool, life: UInt8) -> Prediction:
    return Prediction(
        cpu_millis=cpu, memory_bytes=mem, cold=cold, life_minutes=life
    )


def _is32(found: Optional[UInt32], want: UInt32) -> Bool:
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


def _a_curve() raises -> Curve:
    var points = List[MinutePoint]()
    points.append(MinutePoint(cores_milli=100, working_set_bytes=1 << 20))
    points.append(MinutePoint(cores_milli=400, working_set_bytes=2 << 20))
    return Curve.new(points^, 5)


def _with_curve() raises -> _Source:
    return _Source(Optional[Curve](_a_curve()), _key(), Optional[UInt32]())


def _without_curve() -> _Source:
    return _Source(Optional[Curve](), _key(), Optional[UInt32]())


def _profile(
    by_curve: Bool, cpu: Bool, mem: Bool, life: Optional[UInt32]
) raises -> Profile:
    """A profile whose curve, if any, has one default point."""
    var curve = Optional[Curve]()
    if by_curve:
        var points = List[MinutePoint]()
        points.append(MinutePoint.default())
        curve = Optional[Curve](Curve.new(points^, 5))
    return Profile.new(
        Choice(
            curve=curve^,
            cpu=cpu,
            mem=mem,
            demoted_cpu=False,
            demoted_mem=False,
            life=life.copy(),
            floor_permille=750,
            guard_key=0,
        ),
        LeaseCost.default(),
    )


def _bump(var c: LoadCounters, field: Int) -> LoadCounters:
    """`c` with field number `field` (in declaration order) set to 1."""
    if field == 0:
        c.admitted = 1
    elif field == 1:
        c.admitted_fallback = 1
    elif field == 2:
        c.admitted_cold = 1
    elif field == 3:
        c.curve_flat = 1
    elif field == 4:
        c.profile_cpu = 1
    elif field == 5:
        c.profile_memory = 1
    elif field == 6:
        c.misfit_cpu_minutes = 1
    elif field == 7:
        c.misfit_memory_minutes = 1
    elif field == 8:
        c.demotions_cpu = 1
    elif field == 9:
        c.demotions_memory = 1
    elif field == 10:
        c.blocked = 1
    elif field == 11:
        c.cold_deferred = 1
    elif field == 12:
        c.refused_cpu = 1
    elif field == 13:
        c.refused_predicted_memory = 1
    elif field == 14:
        c.refused_booked_memory = 1
    elif field == 15:
        c.refused_cold_cap = 1
    elif field == 16:
        c.reservations = 1
    elif field == 17:
        c.readings_accepted = 1
    elif field == 18:
        c.readings_dropped = 1
    elif field == 19:
        c.floor_windows = 1
    elif field == 20:
        c.floor_binds = 1
    elif field == 21:
        c.score_evaluations = 1
    elif field == 22:
        c.scored = 1
    elif field == 23:
        c.chose_slack = 1
    elif field == 24:
        c.chose_distrusted = 1
    elif field == 25:
        c.chose_concentrated = 1
    elif field == 26:
        c.chose_by_tie_break = 1
    elif field == 27:
        c.fallback_cpu_limited = 1
    elif field == 28:
        c.signal_checked_windows = 1
    elif field == 29:
        c.signal_unchecked_windows = 1
    elif field == 30:
        c.signal_unchecked_usec = 1
    elif field == 31:
        c.signal_implausible_lease_cpu = 1
    elif field == 32:
        c.signal_implausible_idle = 1
    elif field == 33:
        c.fallback_implausible = 1
    return c^


# ---- ported tests ----------------------------------------------------------


# Catches: a key's life read by the fit of a lease charged flat (a flat lease
# looks at its first minute only), and a curve-charged life outside
# `1..=HORIZON`.
def test_the_fit_reads_the_life_only_where_a_curve_charges() raises:
    assert_equal(fit_minutes_of(9, False), 1)
    assert_equal(fit_minutes_of(9, True), 9)
    assert_equal(fit_minutes_of(0, True), 1)
    assert_equal(fit_minutes_of(200, True), 30)
    assert_equal(Int(LIFE_HORIZON), HORIZON)


# Catches: the score's fit reading the key's life for a lease charged flat (a
# life in minutes it is not charged over), or reading one minute for a lease
# charged by a curve in CPU alone, in memory alone, or in both.
def test_the_fit_looks_at_the_keys_life_only_for_a_lease_charged_by_a_curve() raises:
    var adm = Admission()
    var op = _op(1)
    adm.set_prediction(op, _pred(1_000, 0, False, 9))
    var none = Optional[UInt32]()
    assert_equal(
        adm.fit_minutes(op, Optional[Profile](_profile(True, True, True, none))),
        9,
    )
    # CPU alone.
    assert_equal(
        adm.fit_minutes(op, Optional[Profile](_profile(True, True, False, none))),
        9,
    )
    # Memory alone.
    assert_equal(
        adm.fit_minutes(op, Optional[Profile](_profile(True, False, True, none))),
        9,
    )
    # Demoted.
    assert_equal(
        adm.fit_minutes(op, Optional[Profile](_profile(True, False, False, none))),
        1,
    )
    # A life only.
    assert_equal(
        adm.fit_minutes(
            op,
            Optional[Profile](
                _profile(False, True, True, Optional[UInt32](3))
            ),
        ),
        1,
    )
    assert_equal(adm.fit_minutes(op, Optional[Profile]()), 1)
    # No prediction.
    assert_equal(adm.fit_minutes(_op(2), Optional[Profile]()), 1)


# Catches: a prediction built from the wrong estimator field, or a cold
# prediction that is not the cold cores and the first rung.
def test_predictions_come_from_the_estimator() raises:
    var estimate = Estimate(
        memory_bytes=3 * GIB,
        cpu_millis=750,
        level=Level.L1,
        life_minutes=4,
    )
    assert_true(
        Prediction.from_estimate(estimate) == _pred(750, 3 * GIB, False, 4)
    )
    assert_true(Prediction.cold_of(4 * GIB) == _pred(2000, 4 * GIB, True, 1))
    assert_equal(COLD_CPU_MILLIS, UInt32(2000))


# Catches: a recovered action whose cost record has no key hash left at 0
# (every such lease would share one key's 25% share), and a hash written over a
# cost that has one, or onto a lease that is not an action.
def test_a_cost_with_no_key_hash_takes_the_requests() raises:
    var action = _request(LeaseKind.Action)
    var cost = Admission.booked_cost(action)
    var unhashed = cost
    unhashed.key_hash = 0
    assert_true(Admission.with_key_hash(unhashed, action) == cost)
    var other = cost
    other.key_hash = 7
    assert_true(Admission.with_key_hash(other, action) == other)
    var whole = _request(LeaseKind.WholeMachine)
    assert_true(Admission.with_key_hash(unhashed, whole) == unhashed)


# ---- LoadCounters ----------------------------------------------------------


# Catches: a counter that does not start at zero, and a default that differs
# from the constructor.
def test_counters_start_at_zero() raises:
    var c = LoadCounters()
    assert_true(c == LoadCounters.default())
    for field in range(34):
        assert_true(c == c)
        assert_false(_bump(LoadCounters(), field) == c)
    assert_true(c.admitted == 0 and c.fallback_implausible == 0)


# Catches: an equality that skips a field (the last one, `fallback_implausible`,
# included), or an inequality that is not its negation.
def test_counters_are_equal_only_when_every_field_is_equal() raises:
    for i in range(34):
        var a = _bump(LoadCounters(), i)
        assert_true(a == a)
        assert_true(a == _bump(LoadCounters(), i))
        assert_false(a != _bump(LoadCounters(), i))
        assert_true(a != LoadCounters())
        for j in range(34):
            if i != j:
                assert_true(a != _bump(LoadCounters(), j))
    var last = LoadCounters()
    last.fallback_implausible = 1
    assert_false(last == LoadCounters())
    assert_true(last != LoadCounters())


# ---- Prediction, charge, fit_minutes_of, Blocked ---------------------------


# Catches: a prediction equality that skips a field.
def test_predictions_are_equal_only_when_every_field_is_equal() raises:
    var base = _pred(1, 2, False, 3)
    assert_true(base == _pred(1, 2, False, 3))
    assert_false(base != _pred(1, 2, False, 3))
    assert_true(base != _pred(9, 2, False, 3))
    assert_true(base != _pred(1, 9, False, 3))
    assert_true(base != _pred(1, 2, True, 3))
    assert_true(base != _pred(1, 2, False, 9))
    assert_false(base == _pred(1, 2, False, 9))


# Catches: an estimate whose cores are read as memory, or a learned prediction
# marked cold.
def test_a_learned_prediction_is_not_cold_and_keeps_every_figure() raises:
    var estimate = Estimate(
        memory_bytes=7, cpu_millis=1_500, level=Level.L2, life_minutes=30
    )
    var p = Prediction.from_estimate(estimate)
    _eq(p.cpu_millis, 1_500)
    _eq(p.memory_bytes, 7)
    assert_false(p.cold)
    assert_equal(p.life_minutes, 30)
    var cold = Prediction.cold_of(0)
    _eq(cold.memory_bytes, 0)
    assert_true(cold.cold)


# Catches: a charge that swaps CPU and memory or reads the limit for the
# predicted peak.
def test_a_charge_is_the_predicted_cores_and_peak() raises:
    var cost = LeaseCost(
        cpu_millis=750,
        memory_bytes=3 * GIB,
        limit_bytes=GIB,
        cold=True,
        retry=True,
        key_hash=5,
    )
    assert_true(charge(cost) == Charge(cpu_millis=750, memory_bytes=3 * GIB))
    assert_true(charge(LeaseCost.default()) == Charge.default())


# Catches: a clamp that is off by one at either end of `1..=HORIZON`, one that
# wraps at 255, and a flat lease that reads the life.
def test_fit_minutes_clamp_to_one_through_the_horizon() raises:
    assert_equal(fit_minutes_of(0, True), 1)
    assert_equal(fit_minutes_of(1, True), 1)
    assert_equal(fit_minutes_of(30, True), 30)
    assert_equal(fit_minutes_of(31, True), 30)
    assert_equal(fit_minutes_of(255, True), 30)
    assert_equal(fit_minutes_of(0, False), 1)
    assert_equal(fit_minutes_of(30, False), 1)
    assert_equal(fit_minutes_of(255, False), 1)


# Catches: the two reasons a request is held back comparing equal.
def test_blocked_reasons_differ() raises:
    assert_true(Blocked.Load == Blocked.Load)
    assert_true(Blocked.ColdCap == Blocked.ColdCap)
    assert_false(Blocked.Load == Blocked.ColdCap)
    assert_true(Blocked.Load != Blocked.ColdCap)
    assert_false(Blocked.ColdCap != Blocked.ColdCap)


# ---- configure, by_load ----------------------------------------------------


# Catches: a built admission that is not admitting by load with the default
# settings and no counts.
def test_an_admission_is_built_admitting_by_load() raises:
    var adm = Admission()
    assert_true(adm.cfg == LoadConfig())
    assert_true(adm.counters == LoadCounters())
    assert_true(adm.by_load())
    assert_false(adm.hinted(_op(0)))
    var taken = adm.take_refusals()
    assert_true(taken == Refusals())


# Catches: `configure` keeping the settings as given, out of their bounds.
def test_configure_keeps_the_normalised_settings() raises:
    var adm = Admission()
    var cfg = LoadConfig()
    cfg.cpu_floor_permille = 100
    cfg.profile_floor_permille = 100
    cfg.s_cpu_permille = 5_000
    cfg.key_share_percent = 500
    cfg.window_ns = 0
    cfg.cold_per_window = Optional[UInt32](0)
    adm.configure(cfg)
    assert_true(adm.cfg == cfg.normalised())
    assert_true(adm.cfg != cfg)
    assert_equal(adm.cfg.cpu_floor_permille, 500)
    assert_equal(adm.cfg.profile_floor_permille, 500)
    assert_equal(adm.cfg.s_cpu_permille, 1_000)
    assert_equal(adm.cfg.key_share_percent, 100)
    _eq(adm.cfg.window_ns, 1_000_000)
    assert_true(_is32(adm.cfg.cold_per_window, 1))


# Catches: a placement mode other than `On` still judged by load.
def test_only_mode_on_places_by_load() raises:
    var adm = Admission()
    assert_true(adm.by_load())
    var cfg = LoadConfig()
    cfg.mode = PlacementLoad.Off
    adm.configure(cfg)
    assert_false(adm.by_load())
    cfg.mode = PlacementLoad.On
    adm.configure(cfg)
    assert_true(adm.by_load())


# ---- hints -----------------------------------------------------------------


def _cpu_of(adm: Admission, op: UInt64) -> UInt64:
    return adm.cost_of(_op(op), _request(LeaseKind.Action), False).cpu_millis


# Catches: a hint found under another operation's number when they are set out
# of order, or an operation without one that finds a neighbour's.
def test_hints_are_found_by_operation_whatever_the_order_they_were_set() raises:
    var adm = Admission()
    for n in [5, 1, 9, 3, 7]:
        adm.set_prediction(_op(UInt64(n)), _pred(UInt64(n) * 100, 0, False, 1))
    for n in [1, 3, 5, 7, 9]:
        assert_true(adm.hinted(_op(UInt64(n))))
        _eq(_cpu_of(adm, UInt64(n)), UInt64(n) * 100)
    for n in [0, 2, 4, 6, 8, 10]:
        assert_false(adm.hinted(_op(UInt64(n))))
        _eq(_cpu_of(adm, UInt64(n)), 1_000)


# Catches: a second prediction for an operation added beside the first (the
# first still read, or the operation still hinted after one forget).
def test_a_second_prediction_replaces_the_first() raises:
    var adm = Admission()
    for n in [4, 2, 6]:
        adm.set_prediction(_op(UInt64(n)), _pred(UInt64(n), 0, False, 1))
    adm.set_prediction(_op(2), _pred(77, 0, False, 1))
    _eq(_cpu_of(adm, 2), 77)
    _eq(_cpu_of(adm, 4), 4)
    _eq(_cpu_of(adm, 6), 6)
    adm.forget(_op(2))
    assert_false(adm.hinted(_op(2)))
    assert_true(adm.hinted(_op(4)))
    assert_true(adm.hinted(_op(6)))


# Catches: a forget that removes a neighbour, fails at either end of the list
# or on an operation with no hint, or leaves the hint behind.
def test_forget_removes_only_its_operation() raises:
    var adm = Admission()
    adm.forget(_op(1))
    for n in [3, 1, 2, 5, 4]:
        adm.set_prediction(_op(UInt64(n)), _pred(UInt64(n), 0, False, 1))
    adm.forget(_op(3))
    adm.forget(_op(1))
    adm.forget(_op(5))
    adm.forget(_op(9))
    assert_false(adm.hinted(_op(1)))
    assert_false(adm.hinted(_op(3)))
    assert_false(adm.hinted(_op(5)))
    assert_true(adm.hinted(_op(2)))
    assert_true(adm.hinted(_op(4)))
    adm.forget(_op(2))
    adm.forget(_op(4))
    assert_false(adm.hinted(_op(2)))
    assert_false(adm.hinted(_op(4)))


# ---- cost_of, booked_cost --------------------------------------------------


# Catches: a VM charged its prediction, or by a retry, instead of what it books.
def test_a_vm_is_charged_what_it_books_whatever_is_hinted() raises:
    var adm = Admission()
    adm.set_prediction(_op(1), _pred(750, 3 * GIB, True, 4))
    var vm = _request(LeaseKind.Vm)
    var want = LeaseCost(
        cpu_millis=1_000,
        memory_bytes=GIB,
        limit_bytes=GIB,
        cold=False,
        retry=False,
        key_hash=key_hash(_key()),
    )
    assert_true(adm.cost_of(_op(1), vm, False) == want)
    assert_true(adm.cost_of(_op(1), vm, True) == want)
    assert_true(adm.cost_of(_op(2), vm, True) == want)
    assert_true(Admission.booked_cost(vm) == want)


# Catches: a hinted action charged the request's figures, a hint's cold flag
# lost, or the limit, the retry flag or the key hash left out.
def test_a_hinted_action_is_charged_its_prediction_under_the_requests_limit() raises:
    var adm = Admission()
    adm.set_prediction(_op(1), _pred(750, 3 * GIB, True, 4))
    var got = adm.cost_of(_op(1), _request(LeaseKind.Action), False)
    var want = LeaseCost(
        cpu_millis=750,
        memory_bytes=3 * GIB,
        limit_bytes=GIB,
        cold=True,
        retry=False,
        key_hash=key_hash(_key()),
    )
    assert_true(got == want)
    # A whole-machine lease is charged the same way.
    assert_true(adm.cost_of(_op(1), _request(LeaseKind.WholeMachine), False) == want)
    # A learned prediction is not cold.
    adm.set_prediction(_op(1), _pred(750, 3 * GIB, False, 4))
    assert_false(adm.cost_of(_op(1), _request(LeaseKind.Action), False).cold)


# Catches: an action with no prediction charged any memory, or not the
# request's cores, in a hint's place.
def test_an_unhinted_action_is_charged_its_cores_and_no_memory() raises:
    var adm = Admission()
    adm.set_prediction(_op(1), _pred(750, 3 * GIB, True, 4))
    var got = adm.cost_of(_op(2), _request(LeaseKind.Action), False)
    var want = LeaseCost(
        cpu_millis=1_000,
        memory_bytes=0,
        limit_bytes=GIB,
        cold=False,
        retry=False,
        key_hash=key_hash(_key()),
    )
    assert_true(got == want)


# Catches: a retry charged the learned peak below the limit it reruns at, or
# a peak above the limit cut down to it, or a retry flag not set.
def test_a_retry_is_charged_at_least_its_limit_as_memory() raises:
    var adm = Admission()
    adm.set_prediction(_op(1), _pred(750, 3 * GIB, False, 4))
    adm.set_prediction(_op(2), _pred(750, GIB // 2, False, 4))
    var above = adm.cost_of(_op(1), _request(LeaseKind.Action), True)
    _eq(above.memory_bytes, 3 * GIB)
    assert_true(above.retry)
    var below = adm.cost_of(_op(2), _request(LeaseKind.Action), True)
    _eq(below.memory_bytes, GIB)
    assert_true(below.retry)
    _eq(below.cpu_millis, 750)
    # Not retried: the prediction as it is.
    var plain = adm.cost_of(_op(2), _request(LeaseKind.Action), False)
    _eq(plain.memory_bytes, GIB // 2)
    assert_false(plain.retry)
    # Retried with no prediction: the limit.
    var none = adm.cost_of(_op(3), _request(LeaseKind.Action), True)
    _eq(none.memory_bytes, GIB)
    _eq(none.cpu_millis, 1_000)
    assert_true(none.retry)


# Catches: a booked cost that takes the memory of a lease that is not a VM, or
# drops the limit, or the key hash.
def test_a_booked_cost_charges_memory_only_for_a_vm() raises:
    var hash = key_hash(_key())
    var action = Admission.booked_cost(_request(LeaseKind.Action))
    assert_true(
        action
        == LeaseCost(
            cpu_millis=1_000,
            memory_bytes=0,
            limit_bytes=GIB,
            cold=False,
            retry=False,
            key_hash=hash,
        )
    )
    var whole = Admission.booked_cost(_request(LeaseKind.WholeMachine))
    assert_true(whole == action)
    var vm = Admission.booked_cost(_request(LeaseKind.Vm))
    _eq(vm.memory_bytes, GIB)
    _eq(vm.limit_bytes, GIB)
    _eq(vm.cpu_millis, 1_000)
    _eq(vm.key_hash, hash)


# Catches: a key hash written onto a VM cost record that has none.
def test_a_vm_cost_with_no_key_hash_is_left_alone() raises:
    var vm = _request(LeaseKind.Vm)
    var unhashed = Admission.booked_cost(vm)
    unhashed.key_hash = 0
    assert_true(Admission.with_key_hash(unhashed, vm) == unhashed)
    var action = _request(LeaseKind.Action)
    var hashed = Admission.with_key_hash(unhashed, action)
    _eq(hashed.key_hash, key_hash(_key()))
    _eq(hashed.cpu_millis, unhashed.cpu_millis)
    _eq(hashed.memory_bytes, unhashed.memory_bytes)
    _eq(hashed.limit_bytes, unhashed.limit_bytes)


# ---- wall_minutes_p90 ------------------------------------------------------


# Catches: the raw P90 read through the settings (the delta added, or empty
# when the mode is off), or a key's life read for another key.
def test_the_wall_minutes_p90_is_the_sources_whatever_the_settings() raises:
    var adm = Admission()
    var source = _Source(Optional[Curve](), _key(), Optional[UInt32](10))
    assert_true(_is32(adm.wall_minutes_p90(source, _key()), 10))
    assert_false(Bool(adm.wall_minutes_p90(source, WorkKey.new("load", "other"))))
    var cfg = LoadConfig()
    cfg.mode = PlacementLoad.Off
    cfg.expected_life_delta_minutes = Optional[UInt32]()
    adm.configure(cfg)
    assert_true(_is32(adm.wall_minutes_p90(source, _key()), 10))
    assert_false(Bool(adm.wall_minutes_p90(_without_curve(), _key())))


# ---- count_admitted --------------------------------------------------------


# Catches: an admission not counted, a fallback or cold flag counted for the
# other, or a curve count for a flat lease whose key has no curve.
def test_an_admitted_lease_is_counted_with_its_flags() raises:
    var adm = Admission()
    var cost = LeaseCost.default()
    adm.count_admitted(_without_curve(), _key(), cost, False, Optional[Profile]())
    var c = adm.counters
    _eq(c.admitted, 1)
    _eq(c.admitted_fallback, 0)
    _eq(c.admitted_cold, 0)
    _eq(c.curve_flat, 0)
    _eq(c.profile_cpu, 0)
    _eq(c.profile_memory, 0)
    cost.cold = True
    adm.count_admitted(_without_curve(), _key(), cost, True, Optional[Profile]())
    c = adm.counters
    _eq(c.admitted, 2)
    _eq(c.admitted_fallback, 1)
    _eq(c.admitted_cold, 1)
    adm.count_admitted(_without_curve(), _key(), cost, False, Optional[Profile]())
    c = adm.counters
    _eq(c.admitted, 3)
    _eq(c.admitted_fallback, 1)
    _eq(c.admitted_cold, 2)
    _eq(c.curve_flat, 0)


# Catches: a profile counted by the wrong resource, a lease charged by curve
# in one resource also counted flat, or a profile counted on a worker charged
# by prediction alone.
def test_a_lease_charged_by_curve_is_counted_by_the_resource_it_is_charged_in() raises:
    var source = _with_curve()
    var none = Optional[UInt32]()
    var adm = Admission()
    adm.count_admitted(
        source, _key(), LeaseCost.default(), False,
        Optional[Profile](_profile(True, True, False, none)),
    )
    _eq(adm.counters.profile_cpu, 1)
    _eq(adm.counters.profile_memory, 0)
    _eq(adm.counters.curve_flat, 0)
    adm.count_admitted(
        source, _key(), LeaseCost.default(), False,
        Optional[Profile](_profile(True, False, True, none)),
    )
    _eq(adm.counters.profile_cpu, 1)
    _eq(adm.counters.profile_memory, 1)
    _eq(adm.counters.curve_flat, 0)
    adm.count_admitted(
        source, _key(), LeaseCost.default(), False,
        Optional[Profile](_profile(True, True, True, none)),
    )
    _eq(adm.counters.profile_cpu, 2)
    _eq(adm.counters.profile_memory, 2)
    _eq(adm.counters.curve_flat, 0)
    _eq(adm.counters.admitted, 3)
    # On a worker charged by prediction alone the curve is not used: flat.
    adm.count_admitted(
        source, _key(), LeaseCost.default(), True,
        Optional[Profile](_profile(True, True, True, none)),
    )
    _eq(adm.counters.profile_cpu, 2)
    _eq(adm.counters.profile_memory, 2)
    _eq(adm.counters.curve_flat, 1)
    _eq(adm.counters.admitted_fallback, 1)


# Catches: a key with a curve charged flat that is not counted (demoted, a
# life only, no profile), or one counted whose key has no curve.
def test_a_lease_charged_flat_whose_key_has_a_curve_is_counted() raises:
    var source = _with_curve()
    var adm = Admission()
    adm.count_admitted(source, _key(), LeaseCost.default(), False, Optional[Profile]())
    _eq(adm.counters.curve_flat, 1)
    # A profile that charges nothing by curve (demoted, or a life only).
    adm.count_admitted(
        source, _key(), LeaseCost.default(), False,
        Optional[Profile](_profile(True, False, False, Optional[UInt32]())),
    )
    _eq(adm.counters.curve_flat, 2)
    adm.count_admitted(
        source, _key(), LeaseCost.default(), False,
        Optional[Profile](_profile(False, True, True, Optional[UInt32](3))),
    )
    _eq(adm.counters.curve_flat, 3)
    # Another key has no curve.
    adm.count_admitted(
        source, WorkKey.new("load", "other"), LeaseCost.default(), False,
        Optional[Profile](),
    )
    _eq(adm.counters.curve_flat, 3)
    _eq(adm.counters.admitted, 4)


# ---- refusals --------------------------------------------------------------


def _refused(c: LoadCounters) -> List[UInt64]:
    var out = List[UInt64]()
    out.append(c.refused_cpu)
    out.append(c.refused_predicted_memory)
    out.append(c.refused_booked_memory)
    out.append(c.refused_cold_cap)
    return out^


def _note_one(kind: RefusalKind, slot: Int) raises:
    """A refusal of `kind` counted in counter `slot` of `_refused` and no
    other."""
    var adm = Admission()
    adm.note_refusal(_w("a"), Refusal.of(kind, 1, 2, 3))
    var got = _refused(adm.counters)
    for i in range(4):
        _eq(got[i], UInt64(1) if i == slot else UInt64(0))
    assert_true(adm.counters.admitted == 0 and adm.counters.blocked == 0)


# Catches: a refusal counted under another kind's counter, for each of the
# seven kinds.
def test_a_refusal_is_counted_by_its_kind() raises:
    _note_one(RefusalKind.Cpu, 0)
    _note_one(RefusalKind.CpuCurve, 0)
    _note_one(RefusalKind.PredictedMemory, 1)
    _note_one(RefusalKind.MemoryCurve, 1)
    _note_one(RefusalKind.BookedMemory, 2)
    _note_one(RefusalKind.BookedOpenFiles, 2)
    _note_one(RefusalKind.ColdCap, 3)


# Catches: refusals not kept in the order they were noted, kept with the wrong
# worker, a take that leaves them behind, or a take that clears the counts.
def test_the_refusals_noted_are_taken_once_in_order() raises:
    var adm = Admission()
    var first = Refusal.of(RefusalKind.Cpu, 1, 2, 3)
    var second = Refusal.of(RefusalKind.ColdCap, 4, 5, 6)
    adm.note_refusal(_w("a"), first)
    adm.note_refusal(_w("b"), second)
    var taken = adm.take_refusals()
    assert_equal(len(taken.kept), 2)
    assert_true(taken.kept[0] == HostRefusal(worker=_w("a"), refusal=first))
    assert_true(taken.kept[1] == HostRefusal(worker=_w("b"), refusal=second))
    _eq(taken.dropped, 0)
    assert_true(adm.take_refusals() == Refusals())
    _eq(adm.counters.refused_cpu, 1)
    _eq(adm.counters.refused_cold_cap, 1)


# ---- count_blocked ---------------------------------------------------------


# Catches: a block counted as cold-deferred when the load held it back, or a
# cold-cap block not counted in both.
def test_a_blocked_request_is_counted_and_a_cold_cap_block_is_counted_again() raises:
    var adm = Admission()
    adm.count_blocked(Blocked.Load)
    _eq(adm.counters.blocked, 1)
    _eq(adm.counters.cold_deferred, 0)
    adm.count_blocked(Blocked.ColdCap)
    _eq(adm.counters.blocked, 2)
    _eq(adm.counters.cold_deferred, 1)
    adm.count_blocked(Blocked.Load)
    _eq(adm.counters.blocked, 3)
    _eq(adm.counters.cold_deferred, 1)


# Catches: a choice the score did not make (one candidate, taken unscored)
# counted as scored or by its flags, the evaluations not added, or a flag of a
# scored choice counted under another counter.
def test_only_a_scored_choice_counts_how_it_was_decided() raises:
    var choice = ScoreChoice(
        worker=_w("a"),
        scored=False,
        slack_used=True,
        distrusted=True,
        concentrated=True,
        tie_break=True,
    )
    var adm = Admission()
    adm.count_scored(0, choice)
    assert_true(adm.counters == LoadCounters())
    var scored = choice.copy()
    scored.scored = True
    adm.count_scored(128, scored)
    _eq(adm.counters.score_evaluations, 128)
    _eq(adm.counters.scored, 1)
    _eq(adm.counters.chose_slack, 1)
    _eq(adm.counters.chose_distrusted, 1)
    _eq(adm.counters.chose_concentrated, 1)
    _eq(adm.counters.chose_by_tie_break, 1)


# Catches: the fit shape a config is built with not being the one it reports.
def test_a_config_reports_its_fit_shape() raises:
    assert_true(ScoreConfig.default().fit() == FitShape.Squared)
    var shapes = List[FitShape]()
    shapes.append(FitShape.Squared)
    shapes.append(FitShape.Linear)
    shapes.append(FitShape.Flat)
    for i in range(len(shapes)):
        assert_true(ScoreConfig.default().with_fit(shapes[i]).fit() == shapes[i])


def main() raises:
    test_the_fit_reads_the_life_only_where_a_curve_charges()
    test_the_fit_looks_at_the_keys_life_only_for_a_lease_charged_by_a_curve()
    test_predictions_come_from_the_estimator()
    test_a_cost_with_no_key_hash_takes_the_requests()
    test_only_a_scored_choice_counts_how_it_was_decided()
    test_a_config_reports_its_fit_shape()
    test_counters_start_at_zero()
    test_counters_are_equal_only_when_every_field_is_equal()
    test_predictions_are_equal_only_when_every_field_is_equal()
    test_a_learned_prediction_is_not_cold_and_keeps_every_figure()
    test_a_charge_is_the_predicted_cores_and_peak()
    test_fit_minutes_clamp_to_one_through_the_horizon()
    test_blocked_reasons_differ()
    test_an_admission_is_built_admitting_by_load()
    test_configure_keeps_the_normalised_settings()
    test_only_mode_on_places_by_load()
    test_hints_are_found_by_operation_whatever_the_order_they_were_set()
    test_a_second_prediction_replaces_the_first()
    test_forget_removes_only_its_operation()
    test_a_vm_is_charged_what_it_books_whatever_is_hinted()
    test_a_hinted_action_is_charged_its_prediction_under_the_requests_limit()
    test_an_unhinted_action_is_charged_its_cores_and_no_memory()
    test_a_retry_is_charged_at_least_its_limit_as_memory()
    test_a_booked_cost_charges_memory_only_for_a_vm()
    test_a_vm_cost_with_no_key_hash_is_left_alone()
    test_the_wall_minutes_p90_is_the_sources_whatever_the_settings()
    test_an_admitted_lease_is_counted_with_its_flags()
    test_a_lease_charged_by_curve_is_counted_by_the_resource_it_is_charged_in()
    test_a_lease_charged_flat_whose_key_has_a_curve_is_counted()
    test_a_refusal_is_counted_by_its_kind()
    test_the_refusals_noted_are_taken_once_in_order()
    test_a_blocked_request_is_counted_and_a_cold_cap_block_is_counted_again()
    print("test_admission: PASS")
