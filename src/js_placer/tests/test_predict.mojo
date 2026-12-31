# =============================================================================
# test_predict.mojo: what a walk predicts of each job it places
# (`js_types.Prediction`), read from the placements it decides over host `a` of
# 88 cores (88 000 m, the limit of a curve host) at `NOW_MS`. The class `steady`
# is taught 24 runs of a burst of 64 sixteenths for the first 100 s, which is what
# a class needs to pass its four checks (a curve it has from its first run);
# `short` is taught a memory series.
#
# Covers js_placer/engine_predict.mojo (`predict`, `decided`); the first eight
# tests of crates/js-sched-placer/src/predict_tests.rs. The others are in
# test_predict_more.mojo.
#
# Needs `walk_jobs` (engine_walk) and the curve and memory walks it begins.
#
# Differences from the Rust tests:
#
#   - The helpers are in testing_recorder (`predict_engine`, `walk_flat`,
#     `walk_read`, `predicted`, `named_of`, `ahead`, `curve_slots`, `held_for`).
#   - A list of slots is compared with `same_slots`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobId, JobRecord
from js_placer.engine import Engine
from js_placer.sizes_class import Curves
from js_placer.sizes_kind import KindCurves
from js_placer.testing import Tables
from js_placer.testing_curves import queued_of, run_booking, teach, teach_memory, without_series
from js_placer.testing_recorder import (
    GIB,
    MIB,
    NOW_MS,
    curve_slots,
    held_for,
    names_of,
    named_of,
    predict_engine,
    predict_live,
    predicted,
    same_slots,
    teach_steady,
    busy_until,
    walk_flat,
    walk_read,
)
from js_sizing import faded
from js_placer.sizes_observe_on import observe
from js_types import CurveMode


def _engine_in(curves: Curves, named: List[String]) raises -> Engine:
    return predict_engine(curves, named, KindCurves.default())


def _slots(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for value in values:
        out.append(value)
    return out^


def _none() -> List[String]:
    return List[String]()


# Behaviour: nothing is predicted under `off`: a job placed is committed with no prediction. Catches
# a prediction made by a mode that learns nothing.
def test_off_predicts_nothing() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.Off, _none())
    var next = queued_of(tables, "next", "steady")
    var queued = List[JobRecord]()
    queued.append(next^)
    var decided = walk_flat(engine, queued, True)
    assert_equal(len(decided), 1)
    assert_true(not Bool(decided.get(JobId.parse("next")).value().prediction))


# Behaviour: the prediction of a job of a class that passes its checks, placed under `on` on a curve
# host that holds one live job of 3000 m flat and 12 GiB (and 1 byte): the walk's time, the mode, the
# job's flat CPU as it books it, its CPU basis the class's curve slot by slot, booked by curve, and
# the host's CPU as the table had it before the job was added (the live job's 3000 m, whose record is
# unread, for its life: all 65 windows of 2 s, no leases beyond it, 88 000 m of limit). The class's
# slots are 4000 m for the 50 windows of its first 100 s and 250 m for the 15 that follow. Catches a
# prediction that misses the curve, the host's table or the mode, and one made after the job was
# added to the table.
def test_on_predicts_the_curve_and_the_host_table_before_the_job_is_added() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.On, names_of("a"))
    teach_steady(engine, tables)
    predict_live(engine, "old", 3_000, 12 * GIB + 1)
    var next = queued_of(tables, "next", "steady")
    var queued = List[JobRecord]()
    queued.append(next.copy())
    var decided = walk_flat(engine, queued, True)
    var got = predicted(decided, "next")
    var flat = decided.get(next.id).value().cpu_millis
    assert_equal(got.at_ms, NOW_MS)
    assert_true(got.mode == CurveMode.On)
    assert_equal(got.cpu.flat_millis, flat)
    var slots = curve_slots(engine, next)
    var steady = List[UInt64]()
    for i in range(65):
        if i < 50:
            steady.append(4_000)
        else:
            steady.append(250)
    assert_true(same_slots(slots, steady))
    assert_true(got.cpu.basis.is_curve())
    assert_true(same_slots(got.cpu.basis.curve.as_slice(), slots))
    assert_true(got.cpu.booked_by_curve)
    var table = got.host_cpu.value().copy()
    assert_true(same_slots(table.charged.as_slice(), held_for(3_000, 65)))
    assert_equal(table.residual, 0)
    assert_equal(table.limit, 88_000)
    assert_equal(got.cpu_at(3), 4_000)


# Behaviour: under `shadow` the same class and host are predicted as under `on` but judged flat: the
# mode is shadow, the curve is still the basis, the host's table is still kept, and the job is not
# booked by curve. Catches a shadow prediction that claims a curve booking.
def test_shadow_predicts_the_curve_but_books_flat() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.Shadow, _none())
    teach_steady(engine, tables)
    predict_live(engine, "old", 3_000, GIB)
    var queued = List[JobRecord]()
    queued.append(queued_of(tables, "next", "steady"))
    var decided = walk_flat(engine, queued, True)
    var got = predicted(decided, "next")
    assert_true(got.mode == CurveMode.Shadow)
    assert_true(got.cpu.basis.is_curve())
    assert_true(not got.cpu.booked_by_curve)
    assert_true(Bool(got.host_cpu))


# Behaviour: a job that named its CPU and its memory is predicted at what it named: its CPU basis
# and its memory basis are Named, its flat numbers are 2000 m and 64 MiB, and it is not booked by
# curve though its class passes its checks. Catches a named job predicted by its class's curve.
def test_a_job_that_named_its_cpu_and_memory_is_predicted_at_what_it_named() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.On, _none())
    teach_steady(engine, tables)
    var queued = List[JobRecord]()
    queued.append(named_of(tables, "named", "steady", 2_000, 64 * MIB))
    var decided = walk_flat(engine, queued, False)
    var got = predicted(decided, "named")
    assert_true(got.cpu.basis.is_named())
    assert_equal(got.cpu.flat_millis, 2_000)
    assert_true(not got.cpu.booked_by_curve)
    assert_true(got.memory.basis.is_named())
    assert_equal(got.memory.flat_mib, 64)
    assert_equal(got.cpu_at(9), 2_000)
    assert_equal(got.memory_at(9), 64)


# Behaviour: the basis of a class with a profile but no curve, of a young class, and of one with no
# profile: a class whose 8 runs recorded no CPU series is Gated, with its `scored` check false, and
# booked flat; a class taught 8 runs with a series (it scores none and fails its `scored` check) has
# its curve as its basis and is booked by it; a class never taught is NoProfile for its CPU and its
# memory. Catches a class with no CPU run predicted by a curve, a curve the checks still gate, and an
# unknown class reported as gated.
def test_a_gated_class_names_the_checks_it_failed_and_an_unknown_class_has_no_profile() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.On, _none())
    for at_run in range(8):
        var run = without_series(tables, "gated-" + String(at_run), "gated")
        assert_true(observe(engine.sizes, run, run_booking()))
    teach(engine.sizes, tables, "young", 8, busy_until(100, 64, 140))
    var queued = List[JobRecord]()
    queued.append(queued_of(tables, "gated-next", "gated"))
    queued.append(queued_of(tables, "young-next", "young"))
    queued.append(queued_of(tables, "unknown-next", "unknown"))
    var decided = walk_flat(engine, queued, False)
    var got = predicted(decided, "young-next")
    assert_true(got.cpu.basis.is_curve())
    assert_true(got.cpu.booked_by_curve)
    got = predicted(decided, "gated-next")
    assert_true(got.cpu.basis.is_gated())
    assert_true(not got.cpu.basis.checks.scored)
    var failed = got.cpu.basis.checks.failed()
    var said = False
    for name in failed:
        if name == "scored":
            said = True
    assert_true(said)
    assert_true(not got.cpu.booked_by_curve)
    assert_true(not got.memory.basis.is_no_profile())
    got = predicted(decided, "unknown-next")
    assert_true(got.cpu.basis.is_no_profile())
    assert_true(got.memory.basis.is_no_profile())


# Behaviour: a host the settings do not book by curve: with the settings naming host `z`, a job of a
# class that passes its checks placed on `a` has its curve as its basis but no host CPU table and is
# not booked by curve. Catches a table invented for a host that has none, and a job claimed booked by
# curve on a plain host.
def test_a_host_the_settings_do_not_name_has_no_cpu_table_and_books_flat() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.On, names_of("z"))
    teach_steady(engine, tables)
    var queued = List[JobRecord]()
    queued.append(queued_of(tables, "next", "steady"))
    var decided = walk_flat(engine, queued, False)
    var got = predicted(decided, "next")
    assert_true(got.cpu.basis.is_curve())
    assert_true(not Bool(got.host_cpu))
    assert_true(not got.cpu.booked_by_curve)


# Behaviour: a job placed after another on the same host in the same walk sees the first's charges:
# two jobs naming 2000 m, placed on `a` that holds one live job of 3000 m, are predicted a host table
# of 3000 m for its life for the first and 5000 m for the second (a job that names its CPU is charged
# it for its life). Catches a table read after the walk, or one that does not follow the walk's own
# placements.
def test_a_second_job_of_a_walk_sees_the_first_ones_charges() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.Shadow, _none())
    predict_live(engine, "old", 3_000, GIB)
    var queued = List[JobRecord]()
    queued.append(named_of(tables, "first", "any", 2_000, 64 * MIB))
    queued.append(named_of(tables, "second", "any", 2_000, 64 * MIB))
    var decided = walk_flat(engine, queued, False)
    var first = predicted(decided, "first").host_cpu.value().copy()
    assert_true(same_slots(first.charged.as_slice(), held_for(3_000, 65)))
    var second = predicted(decided, "second").host_cpu.value().copy()
    assert_true(same_slots(second.charged.as_slice(), held_for(5_000, 65)))


# Behaviour: the memory of a prediction: a class with a memory curve is predicted by it in MiB rounded
# up slot by slot (its runs' 2 GiB with the margin for the ten slots they reached, and its flat
# booking at every slot after, which no run reached), and one whose memory profile scored too few
# runs is Unscored with its flat booking in MiB rounded up. The host's memory is the walk's memory sum
# before the job was added, in MiB rounded up, the largest total over each slot: a live job of 12 GiB
# and 1 byte (named, so charged that for its life) read by a fresh reading of 14 GiB leaves 2 GiB less
# 1 byte beyond it, the host term, which fades over 62 s, so the first job reads 14 336 MiB at the
# first slot, falling through the fade to 12 289 MiB from the slot at 62 s, with no residual (the
# scheduler's leases are 0) and the 20 480 MiB the room holds; the second job, walked after the first
# was placed, reads the first's 2 GiB (its class's runs held that for ten slots) added to the ten
# first slots. Catches a memory curve in bytes, a rounding down, a slot no run reached predicted at 0,
# a host term left out of the host's memory or not faded, and a placement not added to the sum the
# next job's prediction reads.
def test_the_memory_is_predicted_by_curve_or_flat_and_the_host_memory_in_mib_rounded_up() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.On, _none())
    var twenty = List[UInt32]()
    for _ in range(20):
        twenty.append(2048)
    teach_memory(engine.sizes, tables, "short", 24, twenty.copy())
    teach_memory(engine.sizes, tables, "few", 8, twenty.copy())
    predict_live(engine, "old", 3_000, 12 * GIB + 1)
    var short = queued_of(tables, "short-next", "short")
    var few = queued_of(tables, "few-next", "few")
    var queued = List[JobRecord]()
    queued.append(short.copy())
    queued.append(few^)
    var decided = walk_read(engine, queued, True, Optional[UInt64](1_000), 14 * GIB)
    var got = predicted(decided, "short-next")
    var flat = decided.get(short.id).value().memory_bytes
    assert_equal(got.memory.flat_mib, (flat + MIB - 1) // MIB)
    var held = 2_048 * MIB
    var margined = held + (held + 4) // 5 + 128 * MIB
    if flat < margined:
        margined = flat
    var margined_mib = (margined + MIB - 1) // MIB
    var flat_mib = (flat + MIB - 1) // MIB
    var mib = List[UInt64]()
    for i in range(65):
        if i < 10:
            mib.append(margined_mib)
        else:
            mib.append(flat_mib)
    assert_true(got.memory.basis.is_curve())
    assert_true(same_slots(got.memory.basis.curve.as_slice(), mib))
    assert_true(mib[0] > 0)
    var host_memory = got.host_memory.value().copy()
    var beyond = Int64(2 * GIB - 1)
    var sum = List[UInt64]()
    for slot in range(65):
        var host_term = UInt64(faded(beyond, UInt64(slot) * 2_000))
        sum.append((12 * GIB + 1 + host_term + MIB - 1) // MIB)
    assert_equal(sum[0], 14_336)
    assert_equal(sum[1], 13_845)
    assert_equal(sum[31], 12_289)
    assert_equal(sum[64], 12_289)
    assert_true(same_slots(host_memory.charged.as_slice(), sum))
    assert_equal(host_memory.residual, 0)
    assert_equal(host_memory.limit, 20_480)
    var after_few = predicted(decided, "few-next")
    assert_true(after_few.memory.basis.is_unscored())
    var after = after_few.host_memory.value().copy()
    var two = List[UInt64]()
    for slot in range(65):
        if slot < 10:
            two.append(sum[slot] + 2_048)
        else:
            two.append(sum[slot])
    assert_true(same_slots(after.charged.as_slice(), two))
    assert_equal(after.residual, 0)
    assert_equal(after.limit, 20_480)


def main() raises:
    test_off_predicts_nothing()
    test_on_predicts_the_curve_and_the_host_table_before_the_job_is_added()
    test_shadow_predicts_the_curve_but_books_flat()
    test_a_job_that_named_its_cpu_and_memory_is_predicted_at_what_it_named()
    test_a_gated_class_names_the_checks_it_failed_and_an_unknown_class_has_no_profile()
    test_a_host_the_settings_do_not_name_has_no_cpu_table_and_books_flat()
    test_a_second_job_of_a_walk_sees_the_first_ones_charges()
    test_the_memory_is_predicted_by_curve_or_flat_and_the_host_memory_in_mib_rounded_up()
    print("test_predict: PASS")
