# =============================================================================
# test_sizes_cpu_basis.mojo: what a class predicts of a job's CPU (`cpu_basis`)
# in each state the history can be in, and the windows of a host the history
# forgets (`host_forgotten`). Every clock is the test's.
#
# Covers `cpu_basis` of js_placer/sizes_profile_on.mojo and `host_forgotten` of
# js_placer/sizes_profile_demand_on.mojo, which only the engine's passes call in
# Rust (crates/js-sched-placer/src/sizes_profile.rs, sizes_profile_demand.rs).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import JobCurve
from js_types import CpuBasis, CurveChecks, Slots
from js_types.sched import Resources as Capacity
from js_types.sched.usage import NodeLoad

from js_placer import Curves, JobSizes, bounds_of, observe, set_bounds
from js_placer.sizes_base import key_of
from js_placer.sizes_profile_demand_on import host_forgotten, host_read
from js_placer.sizes_profile_on import cpu_basis
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import queued_of, teach, without_series
from js_placer.testing_profile import bk, sizes_with
from js_placer.testing_sizes import GIB


# A history in mode `curves` over one host of 88 cores and 256 GiB.
def _known(curves: Curves) -> JobSizes:
    var sizes = sizes_with(curves)
    var caps = List[Capacity]()
    caps.append(Capacity.new(88_000, 256 * GIB))
    set_bounds(sizes, bounds_of(caps))
    return sizes^


# Eight runs of `class_` that recorded no CPU series, observed by `sizes`.
def _teach_without_series(mut sizes: JobSizes, mut tables: Tables, class_: String) raises:
    for n in range(8):
        var run = without_series(tables, String(class_, "-", n), class_)
        assert_true(observe(sizes, run, bk()))


# A job's term of three points of 2 s: 1,000, 2,000 and 500 millicores.
def _curve() -> JobCurve:
    var values: List[UInt64] = [1_000, 2_000, 500]
    return JobCurve(2_000, 0, values^)


# What a stored prediction keeps of `_curve`: the figure of each of its three
# windows of 2 s, then zeros to the 65th slot (nothing from 128 s on).
def _slots() -> List[UInt64]:
    var out: List[UInt64] = [1_000, 2_000, 500]
    for _ in range(62):
        out.append(0)
    return out^


# The slots of `_slots` as `Slots`.
def _slots_of() -> Slots:
    var made = Slots.new(_slots())
    return made.take()


# Ten points of a core (16 sixteenths).
def _points() -> List[UInt16]:
    var out = List[UInt16]()
    for _ in range(10):
        out.append(16)
    return out^


# The four checks of a class that has scored no run and kept none that shaped
# a curve: the profile holds no window of 16 scored runs, so `scored` and
# `shaped` fail; no run overran a predicted peak, so `calibrated` holds; no
# series was usable, so `usable` fails.
def _unscored() -> CurveChecks:
    return CurveChecks(False, False, True, False)


# The load a host of the test reads after `ms` more milliseconds.
def _load(seq: UInt64, ms: UInt64, busy: UInt64) -> NodeLoad:
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = 1_000_000 + ms * 1_000
    load.cpu_usage_usec = busy * ms
    load.cpu_pressure_some_total_usec = 1_000
    return load^


# The number of windows `sizes` keeps of `name`, or -1 when it keeps no entry of it.
def _windows(sizes: JobSizes, name: String) raises -> Int:
    var kept = sizes.squeezes.hosts.get(host(name))
    if not kept:
        return -1
    return len(kept.value().windows)


# Asserts that a job whose class has a curve is predicted by it, in the slots of a
# prediction, in every curve mode and whatever else the history lacks: under `Off` (no
# profiles kept) and with no host bounds known the three points of 2 s are slots 0 to 2 and
# the rest of the 65 are 0; under `Shadow` and `On`, with bounds and a class that has runs,
# the same curve is the same slots. Catches a curve dropped when profiles are not kept or
# bounds are not known, a curve read in other slots than a prediction's, and a basis read from
# the class's profile when the job's own curve is given.
def test_a_curve_given_is_the_basis_in_every_curve_mode() raises:
    var tables = Tables()
    var key = key_of(queued_of(tables, "next", "steady"))
    var expected = CpuBasis.Curve(_slots_of())
    var off = sizes_with(Curves.Off)
    assert_true(cpu_basis(off, key, Optional[JobCurve](_curve())) == expected)
    var bare = sizes_with(Curves.On)
    assert_true(cpu_basis(bare, key, Optional[JobCurve](_curve())) == expected)
    var modes = List[Curves]()
    modes.append(Curves.Off)
    modes.append(Curves.Shadow)
    modes.append(Curves.On)
    for m in range(len(modes)):
        var own = Tables()
        var sizes = _known(modes[m])
        teach(sizes, own, "steady", 8, _points())
        var basis = cpu_basis(sizes, key, Optional[JobCurve](_curve()))
        assert_true(basis.is_curve(), String(basis))
        assert_true(basis == expected)
        assert_true(basis.curve.as_slice() == _slots())


# Asserts that a class with no curve is NoProfile while no profile can say anything: a history
# that keeps no profiles (`Off`), one that keeps them but knows no host's bounds (even for a
# class it holds runs of), and one that knows the bounds but has no profile of the job's
# class. Catches a Gated answer for a class nothing is known of, and a profile read before
# bounds are known.
def test_a_class_nothing_is_known_of_has_no_profile() raises:
    var tables = Tables()
    var key = key_of(queued_of(tables, "next", "never"))
    var off = _known(Curves.Off)
    var off_tables = Tables()
    _teach_without_series(off, off_tables, "never")
    assert_true(cpu_basis(off, key, Optional[JobCurve]()) == CpuBasis.NoProfile())
    var no_bounds = sizes_with(Curves.On)
    assert_true(cpu_basis(no_bounds, key, Optional[JobCurve]()) == CpuBasis.NoProfile())
    var bare_tables = Tables()
    _teach_without_series(no_bounds, bare_tables, "never")
    assert_true(cpu_basis(no_bounds, key, Optional[JobCurve]()) == CpuBasis.NoProfile())
    var known = _known(Curves.On)
    var known_tables = Tables()
    _teach_without_series(known, known_tables, "other")
    var basis = cpu_basis(known, key, Optional[JobCurve]())
    assert_true(basis.is_no_profile(), String(basis))
    assert_false(basis.is_gated())
    assert_false(basis.is_curve())


# Asserts that a class whose runs recorded no CPU series is Gated with the four checks as
# they measure it, under `Shadow` and `On` alike: 8 runs score none (`scored` false), no
# curve is shaped (`shaped` false), none overran (`calibrated` true) and none had a usable
# series (`usable` false). A class of another name that was never taught is still NoProfile
# beside it. Catches checks reported all true or all false, a Gated answer for a curve a
# class holds, and checks read from another class.
def test_a_class_with_no_cpu_series_is_gated_with_its_checks() raises:
    var modes = List[Curves]()
    modes.append(Curves.Shadow)
    modes.append(Curves.On)
    for m in range(len(modes)):
        var tables = Tables()
        var sizes = _known(modes[m])
        _teach_without_series(sizes, tables, "gated")
        var gated = key_of(queued_of(tables, "gated-next", "gated"))
        var basis = cpu_basis(sizes, gated, Optional[JobCurve]())
        assert_true(basis.is_gated(), String(basis))
        assert_false(basis.checks.scored)
        assert_false(basis.checks.shaped)
        assert_true(basis.checks.calibrated)
        assert_false(basis.checks.usable)
        assert_true(basis == CpuBasis.Gated(_unscored()))
        var unknown = key_of(queued_of(tables, "unknown-next", "unknown"))
        assert_true(cpu_basis(sizes, unknown, Optional[JobCurve]()) == CpuBasis.NoProfile())


# Asserts that a class that has kept CPU runs but whose caller gives no curve (the job's term
# was not read) is Gated, with its `scored` check false (8 runs score none), and that giving
# the curve turns the same class's answer into Curve. Catches a curve built from the class's
# profile inside `cpu_basis`, and a Gated answer given beside a curve.
def test_a_class_with_runs_is_gated_without_a_curve_and_curved_with_one() raises:
    var tables = Tables()
    var sizes = _known(Curves.On)
    teach(sizes, tables, "steady", 8, _points())
    var key = key_of(queued_of(tables, "next", "steady"))
    var without = cpu_basis(sizes, key, Optional[JobCurve]())
    assert_true(without.is_gated(), String(without))
    assert_false(without.checks.scored)
    var with_curve = cpu_basis(sizes, key, Optional[JobCurve](_curve()))
    assert_true(with_curve.is_curve(), String(with_curve))
    assert_false(with_curve.is_gated())
    assert_true(with_curve.curve.as_slice() == _slots())


# Asserts that a host is forgotten with its windows and no other host's: two hosts read twice
# each keep one window; forgetting `a` leaves no entry of it and the one window of `b`;
# forgetting a host never read, or `a` again, changes nothing; a host read again after it was
# forgotten starts over (its first reading makes no window). Catches a forgotten host whose
# windows stay (the next run it ran on is learned by them), a forget that clears every host,
# and a reading kept across the forgetting.
def test_a_forgotten_host_keeps_no_windows_and_the_others_keep_theirs() raises:
    var sizes = sizes_with(Curves.On)
    var names: List[String] = [String("a"), String("b")]
    for n in range(len(names)):
        host_read(sizes, host(names[n]), _load(1, 0, 0), 88_000, at(0))
        host_read(sizes, host(names[n]), _load(2, 5_000, 80_000), 88_000, at(5_000))
    assert_equal(_windows(sizes, "a"), 1)
    assert_equal(_windows(sizes, "b"), 1)
    host_forgotten(sizes, host("a"))
    assert_equal(_windows(sizes, "a"), -1)
    assert_equal(_windows(sizes, "b"), 1)
    host_forgotten(sizes, host("never"))
    host_forgotten(sizes, host("a"))
    assert_equal(_windows(sizes, "a"), -1)
    assert_equal(_windows(sizes, "b"), 1)
    host_read(sizes, host("a"), _load(3, 10_000, 80_000), 88_000, at(10_000))
    assert_equal(_windows(sizes, "a"), 0)
    assert_equal(_windows(sizes, "b"), 1)


def main() raises:
    test_a_curve_given_is_the_basis_in_every_curve_mode()
    test_a_class_nothing_is_known_of_has_no_profile()
    test_a_class_with_no_cpu_series_is_gated_with_its_checks()
    test_a_class_with_runs_is_gated_without_a_curve_and_curved_with_one()
    test_a_forgotten_host_keeps_no_windows_and_the_others_keep_theirs()
    print("test_sizes_cpu_basis: PASS")
