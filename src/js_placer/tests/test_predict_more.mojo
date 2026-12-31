# =============================================================================
# test_predict_more.mojo: what a walk predicts of each job it places, continued:
# the host's memory with and without a reading, the bases a class has only while
# the engine keeps profiles and knows the hosts' bounds, the predictions a walk
# hands over, a class whose kind passes, and what the host's table records of the
# live jobs, the readings and the leases.
#
# Covers js_placer/engine_predict.mojo (`predict`, `decided`); the last eight tests
# of crates/js-sched-placer/src/predict_tests.rs. The first eight are in
# test_predict.mojo.
#
# Needs `walk_jobs` (engine_walk) and the curve and memory walks it begins.
#
# Differences from the Rust tests:
#
#   - The helpers are in testing_recorder (`predict_engine`, `walk_flat`,
#     `walk_read`, `predicted`, `named_of`, `ahead`, `curve_slots`, `held_for`,
#     `cpu_live`, `cpu_reading`).
#   - The lines a placement says are read from a capturing `PlaceLog` given to the
#     engine's history; a line carries its target, `js_placer::sizes_profile`.
#   - A list of slots is compared with `same_slots`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobId, JobRecord
from js_placer.engine import Engine
from js_placer.engine_hosts import heard
from js_placer.log import PlaceLog
from js_placer.sizes_base import key_of
from js_placer.sizes_class import Curves
from js_placer.sizes_kind import KindCurves
from js_placer.sizes_mean import MeanKeys, mean_keys_of
from js_placer.sizes_observe_on import observe
from js_placer.sizes_profile_on import cpu_basis, memory_basis
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import (
    queued_falling_back,
    queued_of,
    run_booking,
    teach,
    teach_memory,
    without_series,
)
from js_placer.testing_recorder import (
    GIB,
    MIB,
    NOW_MS,
    ahead,
    busy_until,
    cpu_live,
    cpu_reading,
    curve_slots,
    held_for,
    names_of,
    named_of,
    predict_engine,
    predict_live,
    predicted,
    same_slots,
    teach_steady,
    walk_flat,
    walk_read,
)
from js_sizing import JobCurve
from js_types import CpuBasis, MemoryBasis, Slots
from js_types.sched.usage import NodeLoad


def _engine_in(curves: Curves, named: List[String]) raises -> Engine:
    return predict_engine(curves, named, KindCurves.default())


def _none() -> List[String]:
    return List[String]()


def _one(var job: JobRecord) -> List[JobRecord]:
    var out = List[JobRecord]()
    out.append(job^)
    return out^


def _repeat(value: UInt64, count: Int, total: Int, then: UInt64) -> List[UInt64]:
    """`value` for the first `count` slots and `then` for the rest of `total`."""
    var out = List[UInt64]()
    for i in range(total):
        if i < count:
            out.append(value)
        else:
            out.append(then)
    return out^


# Behaviour: which hosts have host memory in their prediction: a host the room holds to no capacity
# though its reading is fresh places the job with its memory basis and no host memory, while a host
# the room holds to a memory capacity has one, whether it has no reading yet (its sum is its jobs'
# terms, with no host term, so no residual), or a reading exactly 15 s old, or 16 s old (past the 15 s
# a reading is fresh for: the walk judges the host's memory, so its last reading stands), of 1 GiB,
# which the job placed beside it fits. Catches a judged host left out of the sum until its first
# reading, a host term made up for a host with no reading, a judged host's late reading left out, and
# a charge kept for a host with no memory capacity.
def test_a_host_with_no_reading_or_no_memory_capacity_predicts_no_host_memory() raises:
    var held = List[Bool]()
    var ages = List[Optional[UInt64]]()
    var has = List[Bool]()
    held.append(True)
    ages.append(Optional[UInt64]())
    has.append(True)
    held.append(True)
    ages.append(Optional[UInt64](16_000))
    has.append(True)
    held.append(False)
    ages.append(Optional[UInt64](1_000))
    has.append(False)
    held.append(True)
    ages.append(Optional[UInt64](15_000))
    has.append(True)
    for trial in range(len(held)):
        # Each case records its own runs: a job id is recorded once per table.
        var tables = Tables()
        var engine = _engine_in(Curves.On, _none())
        var twenty = List[UInt32]()
        for _ in range(20):
            twenty.append(2048)
        teach_memory(engine.sizes, tables, "short", 24, twenty^)
        predict_live(engine, "old", 3_000, 12 * GIB + 1)
        var next = queued_of(tables, "next", "short")
        var decided = walk_read(engine, _one(next^), held[trial], ages[trial], GIB)
        var got = predicted(decided, "next")
        assert_true(got.memory.basis.is_curve())
        assert_equal(Bool(got.host_memory), has[trial])
        if not ages[trial]:
            assert_true(Bool(got.host_memory))
            assert_equal(got.host_memory.value().residual, 0)


# Behaviour: the bases of a class that has a profile only while the engine keeps profiles and knows
# the hosts' bounds: before any walk (no bounds) a taught class's CPU is NoProfile, and under `off`
# (no profiles) its memory is NoProfile. Catches a basis read from profiles that are not kept or
# bounds that are not known.
def test_a_class_has_no_basis_without_profiles_or_bounds() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.On, _none())
    teach_steady(engine, tables)
    var job = queued_of(tables, "next", "steady")
    var key = key_of(job)
    assert_true(cpu_basis(engine.sizes, key, Optional[JobCurve]()).is_no_profile())
    var off = _engine_in(Curves.Off, _none())
    assert_true(memory_basis(off.sizes, key, GIB, at(NOW_MS)).is_no_profile())


# Behaviour: the placements of a walk take their predictions: a job placed is predicted at the walk's
# time and the engine holds no prediction once the walk has handed the placements over. Catches a
# prediction left behind for the next walk.
def test_the_placements_of_a_walk_take_their_predictions() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.Shadow, _none())
    var next = queued_of(tables, "next", "steady")
    var decided = walk_flat(engine, _one(next^), False)
    assert_equal(predicted(decided, "next").at_ms, NOW_MS)
    assert_equal(len(engine.book.predictions), 0)


# Behaviour: the prediction of a job of the class `cold`, which has no run, whose kind `steady` passes
# its checks, placed under `on` on a curve host: with `--placement-kind-curves on` its basis is the
# kind's curve slot by slot, it is booked by curve and its kind curve is that curve; with `shadow` its
# basis says its class has no profile, it is booked flat, and its kind curve is still recorded; with
# `off` nothing of the kind is recorded. Each placement with a kind curve logs one line naming its
# class, its kind, the kind mode and whether its host booked it by curve. Catches a thin class that
# books flat though its kind passes, a shadow that books the kind's curve, and a placement that
# records nothing of the curve its kind would book.
def test_a_thin_class_with_a_passing_kind_is_booked_or_recorded_by_the_kind_mode() raises:
    var modes = List[KindCurves]()
    var booked_flags = List[Bool]()
    var recorded_flags = List[Bool]()
    modes.append(KindCurves.On)
    booked_flags.append(True)
    recorded_flags.append(True)
    modes.append(KindCurves.Shadow)
    booked_flags.append(False)
    recorded_flags.append(True)
    modes.append(KindCurves.Off)
    booked_flags.append(False)
    recorded_flags.append(False)
    for trial in range(len(modes)):
        var kinds = modes[trial]
        var booked = booked_flags[trial]
        var recorded = recorded_flags[trial]
        var tables = Tables()
        var cold = queued_falling_back(tables, "next", "cold", "steady")
        var engine = predict_engine(Curves.On, names_of("a"), kinds)
        teach_steady(engine, tables)
        var model = queued_of(tables, "model", "steady")
        var log = PlaceLog.capturing_targets()
        engine.sizes = engine.sizes^.with_log(log.copy())
        var decided = walk_flat(engine, _one(cold^), True)
        var got = predicted(decided, "next")
        var kind = Slots.new(curve_slots(engine, model)).value().copy()
        assert_equal(got.cpu.booked_by_curve, booked)
        assert_equal(Bool(got.cpu.kind_curve), recorded)
        if recorded:
            assert_true(got.cpu.kind_curve.value() == kind)
        if booked:
            assert_true(got.cpu.basis == CpuBasis.Curve(kind.copy()))
        else:
            assert_true(got.cpu.basis.is_no_profile())
        var logged = List[String]()
        for line in log.taken():
            if "has its kind's curve" in line:
                logged.append(line)
        assert_equal(len(logged), 1 if recorded else 0)
        var said_booked = String("false")
        if booked:
            said_booked = String("true")
        for line in logged:
            var fields = (
                "job=next class=cold kind=steady host=a kind_mode="
                + kinds.as_str()
                + " booked_by_curve="
                + said_booked
            )
            assert_true(fields in line, line)


# Behaviour: what a live job of the class `cold` whose kind `steady` passes is charged on its curve
# host, as the next placement's prediction of the host shows it: its kind's curve at its age (10 s, so
# 4000 m for the 90 s of the burst left, then 250 m to the 130 s that the kind's runs reach) under
# `--placement-kind-curves on`, its class's flat figure (the kind's mean, 2928 m) for 62 s under
# `shadow`. Catches a table that charges a job booked by its kind's curve its flat number, and a
# shadow that charges by the kind's curve.
def test_a_live_job_of_a_thin_class_is_charged_its_kinds_curve_only_under_on() raises:
    var modes = List[KindCurves]()
    modes.append(KindCurves.On)
    modes.append(KindCurves.Shadow)
    for trial in range(len(modes)):
        var kinds = modes[trial]
        var by_kind = kinds == KindCurves.On
        var tables = Tables()
        var cold = queued_falling_back(tables, "old", "cold", "steady")
        var engine = predict_engine(Curves.On, names_of("a"), kinds)
        teach_steady(engine, tables)
        predict_live(engine, "old", 3_000, GIB)
        var at_old = engine.book.live.index_of(cold.id)
        engine.book.live.value_mut(at_old).cpu_keys = Optional[MeanKeys](mean_keys_of(cold))
        var next = named_of(tables, "next", "x", 1_000, MIB)
        var decided = walk_flat(engine, _one(next^), False)
        var got = predicted(decided, "next")
        var charged = got.host_cpu.value().charged.as_slice()
        var flat = ahead(engine, cold, 10_000)[2]
        var expected = List[UInt64]()
        if by_kind:
            expected = _repeat(4_000, 45, 65, 250)
        else:
            expected = held_for(flat, 31)
        assert_true(same_slots(charged, expected), kinds.as_str())
        if not by_kind:
            assert_equal(flat, 2_928)


# Behaviour: what a live job that left its CPU to its class's history is charged by the table the next
# placement's prediction records, each job 10 s old: a class with a profile that has kept no CPU run
# (`bare`, 8 runs with no series) has no curve, so its job is charged the flat figure its runs' mean
# gives for 62 s (31 windows of 2 s); a class taught 8 runs of 60 s (4 cores for 20 s, then a quarter
# core) charges its curve from the job's age, 4000 m for the 5 windows of the burst left, 250 m for the
# 20 after it to the end of its runs and 0 m from the 25th window, which no run reached; a job whose
# record is not read is charged the 3000 m it books for its life. Catches a job charged by a curve its
# class has no runs for, a class with runs charged flat, and a job that is not read charged by a class.
def test_a_live_job_of_a_class_with_a_profile_is_charged_its_curve_from_its_age() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.On, names_of("a"))
    for at_run in range(8):
        var run = without_series(tables, "bare-" + String(at_run), "bare")
        assert_true(observe(engine.sizes, run, run_booking()))
    teach(engine.sizes, tables, "young", 8, busy_until(20, 64, 60))
    var young = List[UInt64]()
    for i in range(65):
        if i < 5:
            young.append(4_000)
        elif i < 25:
            young.append(250)
        else:
            young.append(0)
    var bare = queued_of(tables, "bare-probe", "bare")
    var probe = ahead(engine, bare, 10_000)
    assert_true(not Bool(probe[0]))
    assert_true(not probe[1])
    var flat = probe[2]
    var classes = List[String]()
    classes.append("bare")
    classes.append("young")
    classes.append("unread")
    for class_ in classes:
        var expected = List[UInt64]()
        if class_ == "bare":
            expected = held_for(flat, 31)
        elif class_ == "young":
            expected = young.copy()
        else:
            expected = held_for(3_000, 65)
        var model = queued_of(tables, class_ + "-model", class_)
        predict_live(engine, "old", 3_000, GIB)
        var at_old = engine.book.live.index_of(JobId.parse("old"))
        if class_ != "unread":
            engine.book.live.value_mut(at_old).cpu_keys = Optional[MeanKeys](mean_keys_of(model))
        else:
            engine.book.live.value_mut(at_old).cpu_keys = Optional[MeanKeys]()
        var next = named_of(tables, class_ + "-next", "x", 1_000, MIB)
        var decided = walk_flat(engine, _one(next^), False)
        var charged = predicted(decided, class_ + "-next").host_cpu.value().charged.as_slice()
        assert_true(same_slots(charged, expected), class_)


# Behaviour: the host table a prediction records when a reading shows the host above its jobs: a host
# with a job booked 1000 m that started a minute ago and one of 30 000 m placed and not started, read
# at 40 000 m, has 39 000 m beyond its started job (the placed one is in no reading) and nothing booked
# beyond its jobs (the scheduler books their 31 000 m). The projection records, in each window of 2 s,
# the largest total less what the scheduler books beyond the jobs, which it keeps as its residual (0 m
# here): the 31 000 m of the jobs for 62 s plus the reading's 39 000 m faded to the window, 70 000 m in
# window 0, 60 640 m in window 1 (39 000 x 760 / 1000), 31 780 m in window 30 and 31 000 m from window
# 31 on, where the reading is gone and the jobs, whose records are unread, are held for their life.
# Catches a projection that carries the reading to every window, one that takes the reading in the
# scheduler's charge for what it books beyond the jobs, and a residual that is not the booked excess.
def test_the_host_table_of_a_prediction_follows_the_reading_as_it_fades() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.On, names_of("a"))
    cpu_live(engine, "a", "hot", 1_000, Optional[JobRecord](), Optional[UInt64](60_000))
    cpu_live(engine, "a", "fresh", 30_000, Optional[JobRecord](), Optional[UInt64]())
    heard(engine, host("a"), Optional[NodeLoad](cpu_reading(1, 0)), at(NOW_MS - 5_000))
    heard(engine, host("a"), Optional[NodeLoad](cpu_reading(2, 40_000)), at(NOW_MS))
    var next = named_of(tables, "next", "any", 1_000, MIB)
    var decided = walk_flat(engine, _one(next^), False)
    var table = predicted(decided, "next").host_cpu.value().copy()
    assert_equal(table.residual, 0)
    var charged = table.charged.as_slice()
    assert_equal(charged[0], 70_000)
    assert_equal(charged[1], 60_640)
    assert_equal(charged[30], 31_780)
    assert_equal(charged[31], 31_000)
    assert_equal(charged[64], 31_000)


# Behaviour: the prediction keeps what the scheduler books beyond the jobs as its residual, and the
# load beyond it as its charges: a host with a job of 1000 m that started a minute ago and a lease of
# 20 000 m that no live job accounts for, read at 40 000 m, has 20 000 m booked beyond its job and
# 19 000 m above what the job and the lease account for. The sum is the job's 1000 m for 62 s, the
# 20 000 m booked and the reading's 19 000 m faded to the window (40 000 m, 35 440 m, 32 210 m and
# 30 120 m in windows 0 to 3), so the projection records a residual of 20 000 m and charges of
# 20 000 m, 15 440 m, 12 210 m and 10 120 m in windows 0 to 3, 1380 m in window 30 and 1000 m from
# window 31 on, where the fade is gone and the job, whose record is unread, is held for its life.
# Catches a residual that is the reading and not the scheduler's booking, and a projection that counts
# the booked excess in the charges as well as in the residual.
def test_the_host_table_of_a_prediction_keeps_what_the_scheduler_books_beyond_the_jobs_as_its_residual() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.On, names_of("a"))
    cpu_live(engine, "a", "hot", 1_000, Optional[JobRecord](), Optional[UInt64](60_000))
    cpu_live(engine, "a", "lease", 20_000, Optional[JobRecord](), Optional[UInt64]())
    _ = engine.book.live.remove(JobId.parse("lease"))
    heard(engine, host("a"), Optional[NodeLoad](cpu_reading(1, 0)), at(NOW_MS - 5_000))
    heard(engine, host("a"), Optional[NodeLoad](cpu_reading(2, 40_000)), at(NOW_MS))
    var next = named_of(tables, "next", "any", 1_000, MIB)
    var decided = walk_flat(engine, _one(next^), False)
    var table = predicted(decided, "next").host_cpu.value().copy()
    assert_equal(table.residual, 20_000)
    var charged = table.charged.as_slice()
    assert_equal(charged[0], 20_000)
    assert_equal(charged[1], 15_440)
    assert_equal(charged[2], 12_210)
    assert_equal(charged[3], 10_120)
    assert_equal(charged[30], 1_380)
    assert_equal(charged[31], 1_000)
    assert_equal(charged[64], 1_000)


def main() raises:
    test_a_host_with_no_reading_or_no_memory_capacity_predicts_no_host_memory()
    test_a_class_has_no_basis_without_profiles_or_bounds()
    test_the_placements_of_a_walk_take_their_predictions()
    test_a_thin_class_with_a_passing_kind_is_booked_or_recorded_by_the_kind_mode()
    test_a_live_job_of_a_thin_class_is_charged_its_kinds_curve_only_under_on()
    test_a_live_job_of_a_class_with_a_profile_is_charged_its_curve_from_its_age()
    test_the_host_table_of_a_prediction_follows_the_reading_as_it_fades()
    test_the_host_table_of_a_prediction_keeps_what_the_scheduler_books_beyond_the_jobs_as_its_residual()
    print("test_predict_more: PASS")
