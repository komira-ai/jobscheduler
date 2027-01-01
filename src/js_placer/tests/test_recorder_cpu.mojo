# =============================================================================
# test_recorder_cpu.mojo: what the recorder keeps of a curve host's CPU sum and
# what its newest window later shows: hosts of 88 cores walked at `NOW_MS` under
# `--placement-curves on`, read over 5 s windows the tests feed, one second a
# window of the scheduler's. A host's CPU prediction is made only when the walk
# finds its newest window usable, and a window met after it is the reading the
# prediction is compared with, as the memory's is.
#
# Covers js_placer/engine_record.mojo, engine_predict.mojo and record_book.mojo;
# the port of crates/js-sched-placer/src/recorder_cpu_tests.rs.
#
# Needs `walk_jobs` (engine_walk) and the curve walk it begins.
#
# Differences from the Rust tests:
#
#   - The helpers of curve_room_tests.rs they use are in testing_recorder
#     (`cpu_engine`, `cpu_live`, `cpu_reading`, `cpu_walk`, `teach_bursts`).
#   - A pair of figures is read back as `(ended0, survivor)` by `pairs_of`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_placer.curve_table import HostTable
from js_placer.curves import CurveSettings, Errors, RecordResource
from js_placer.engine import Engine
from js_placer.engine_curve import table_of
from js_placer.engine_hosts import curve_view, heard
from js_placer.sizes_base import bounds_of
from js_placer.sizes_class import Curves
from js_placer.sizes_mean_on import set_bounds
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import GRANULARITY, queued_of, run_booking, series_run
from js_placer.testing_recorder import (
    NOW_MS,
    cpu_engine,
    cpu_live,
    cpu_reading,
    cpu_walk,
    names_of,
    no_jobs,
    pairs_of,
    settings_of,
    teach_bursts,
)
from js_placer.sizes_observe_on import observe
from js_jobs import JobRecord
from js_types.sched.usage import NodeLoad

comptime READ: UInt64 = 30_000
"""The cores `a` is read busy over its window at `NOW_MS`, in millicores."""

comptime NOW_SUM: UInt64 = READ + 200
"""The host's sum now: the reading, and what the job started 1 s before the window closed adds to it that the window did not see (its quarter core, 250 m, less the fifth of it the window held, 50 m)."""

comptime AT_60: UInt64 = 849
"""The host's sum 60 s ahead: the host term faded to 20 thousandths (the reading 30 000 m less the 50 m of the job the window saw, 29 950 m, is 599 m) and the job's term at the age of 61 s, which its class holds at the quarter core (250 m) the rest of its 140 s."""


# An engine over host `a` with a job of `early` a second old (a quarter core, bursting to 22 000 m
# from its 20th second for 4 s), whose newest window (the 5 s closing at `NOW_MS`) shows `READ`
# millicores busy if `with_reading`, and that has walked at `NOW_MS`.
def _walked(with_reading: Bool) raises -> Engine:
    var tables = Tables()
    var engine = cpu_engine(settings_of(Curves.On), CurveSettings(), names_of("a"))
    teach_bursts(engine, tables)
    var early = queued_of(tables, "model", "early")
    cpu_live(engine, "a", "running", 1_000, Optional[JobRecord](early^), Optional[UInt64](1_000))
    if with_reading:
        heard(engine, host("a"), Optional[NodeLoad](cpu_reading(1, 0)), at(NOW_MS - 5_000))
        heard(engine, host("a"), Optional[NodeLoad](cpu_reading(2, READ)), at(NOW_MS))
    _ = cpu_walk(engine, no_jobs(), names_of("a"), NOW_MS)
    return engine^


# The table of host `a` as the walk at `NOW_MS` builds it from what the engine holds now.
def _table_of(mut engine: Engine) raises -> HostTable:
    set_bounds(engine.sizes, bounds_of(engine.capacities()))
    engine.book.curves.clear()
    return table_of(engine, host("a"), at(NOW_MS))


# What the records of host `a` hold for CPU at the offset numbered `offset`, as `(ended0, survivor)`.
def _cpu_of(engine: Engine, offset: Int) raises -> Tuple[Errors, Errors]:
    var view = curve_view(engine).value().copy()
    var found = view.predictions.get(host("a"))
    if not found:
        return (Errors(), Errors())
    return pairs_of(found.value(), RecordResource.Cpu, offset)


def _is_none(pair: Tuple[Errors, Errors]) -> Bool:
    return pair[0] == Errors() and pair[1] == Errors()


# Feeds host `a` the readings numbered `from_` to `to`, the one numbered `n` heard `n - 2` windows
# of 5 s after `NOW_MS`, each showing `busy` millicores busy over its window: the first of them has
# the cumulative figure `used + busy`.
def _feed(mut engine: Engine, from_: UInt64, to: UInt64, used: UInt64, busy: UInt64) raises:
    for seq in range(from_, to + 1):
        var total = used + (seq - from_ + 1) * busy
        var at_ms = NOW_MS + (seq - 2) * 5_000
        heard(engine, host("a"), Optional[NodeLoad](cpu_reading(seq, total)), at(at_ms))


def _pair_of(observed: UInt64, predicted: UInt64) -> Errors:
    var errors = Errors()
    errors.add(observed, predicted)
    return errors


# Behaviour: the figure handed to `/metrics` and the predictions are the corrected sum at its
# start: a host read 30 000 m busy by its newest window, with a job of `early` a second old (a
# quarter core, of which the window held the fifth it ran), has its sum now at 30 200 m (the
# reading and the 200 m of the job the reading did not see), which is also its largest total (at
# 20 s the job's burst of 22 000 m meets a correction faded to 15%, which is less), at offset 0; the
# figure handed is the table's, and the host's peak is its largest total. The prediction kept for
# now is the 30 200 m by both definitions: a window of 50 000 m that closes 5 s after the walk meets
# it (recorded: 19 800 m above, one pair), and the window 60 s after the walk, which the windows of
# 20 000 m each lead up to, meets the prediction for 60 s ahead: `AT_60` (849 m, pinned by hand: the
# faded host term and the job's quarter core) against the 20 000 m, 19 151 m above. Catches a sum
# now that is the flat bookings, a prediction not made from the table of the walk, and a window read
# for the wrong moment.
def test_a_curve_hosts_cpu_prediction_is_its_table_and_the_newest_window_meets_it() raises:
    var engine = _walked(True)
    var view = curve_view(engine).value().copy()
    var sum = view.host_sums.get(host("a")).value()
    assert_equal(sum.now, NOW_SUM)
    assert_equal(sum.max, NOW_SUM)
    assert_equal(sum.max_offset_ms, 0)
    var table = _table_of(engine)
    assert_true(sum == table.view())
    assert_equal(view.host_peaks.get(host("a")).value(), sum.max)
    assert_equal(table.total_at(0), NOW_SUM)
    assert_equal(table.total_at(60_000), AT_60)
    _feed(engine, 3, 3, READ, 50_000)
    var now = _pair_of(50_000, NOW_SUM)
    var first = _cpu_of(engine, 0)
    assert_true(first[0] == now and first[1] == now)
    assert_equal(now.pairs, 1)
    assert_true(now.signed == 19_800)
    _feed(engine, 4, 14, READ + 50_000, 20_000)
    var ahead = _pair_of(20_000, AT_60)
    var second = _cpu_of(engine, 1)
    assert_true(second[0] == ahead and second[1] == ahead)
    assert_true(ahead.signed == 19_151)
    assert_true(_is_none(_cpu_of(engine, 2)))


# Behaviour: a host whose newest window is not read keeps no CPU prediction: a walk over a host with
# no window (the walk only hears it, with no reading) keeps none, so a window heard after meets
# nothing and the host's records of CPU are 0 at every offset. Catches a prediction made for a host
# whose reading is not usable.
def test_a_host_with_no_newest_window_keeps_no_cpu_prediction() raises:
    var engine = _walked(False)
    heard(engine, host("a"), Optional[NodeLoad](cpu_reading(1, 0)), at(NOW_MS + 1_000))
    heard(engine, host("a"), Optional[NodeLoad](cpu_reading(2, 40_000)), at(NOW_MS + 6_000))
    for offset in range(4):
        assert_true(_is_none(_cpu_of(engine, offset)))


# Behaviour: a walk that does not offer the host (cordoned, draining or held) drops the CPU
# predictions it kept: the host of `_walked` has its prediction for now (30 200 m) waiting, and a
# walk 1 s later over no host drops it, so the window of 50 000 m heard 5 s after the first walk
# meets nothing; where the host stays open that window is met, one pair 19 800 m above. Catches a
# window compared with a prediction of a host whose jobs the walks no longer see.
def test_a_walk_that_does_not_offer_the_host_drops_its_cpu_predictions() raises:
    var kept = _walked(True)
    _ = cpu_walk(kept, no_jobs(), names_of("a"), NOW_MS + 1_000)
    _feed(kept, 3, 3, READ, 50_000)
    assert_equal(_cpu_of(kept, 0)[0].pairs, 1)
    var dropped = _walked(True)
    _ = cpu_walk(dropped, no_jobs(), List[String](), NOW_MS + 1_000)
    _feed(dropped, 3, 3, READ, 50_000)
    for offset in range(4):
        assert_true(_is_none(_cpu_of(dropped, offset)))


# Behaviour: a walk keeps a CPU prediction at an offset only once the last it kept there is its
# spacing old: a second walk 10 s after the first, over a host whose window is read, keeps none (the
# spacing is 15 s at every offset but the farthest two), so the prediction for 60 s ahead of it,
# whose moment 70 s a window then meets, is not there: the offset has the one pair of the first
# walk's prediction, and so has the offset for now. Catches a walk that keeps a prediction however
# soon after the last.
def test_a_second_cpu_walk_within_the_spacing_keeps_no_prediction() raises:
    var engine = _walked(True)
    _feed(engine, 3, 3, READ, 50_000)
    _ = cpu_walk(engine, no_jobs(), names_of("a"), NOW_MS + 10_000)
    _feed(engine, 4, 16, READ + 50_000, 20_000)
    assert_equal(_cpu_of(engine, 0)[0].pairs, 1)
    assert_equal(_cpu_of(engine, 1)[0].pairs, 1)
    assert_equal(_cpu_of(engine, 1)[1].pairs, 1)


# Teaches `class_` a run `id` of `points` sixteenths of a core, `GRANULARITY` seconds a point,
# ending at `end_ms` on the clock of the history (the run is made in a store of its own, so that its
# end is exactly `end_ms`).
def _teach_run(mut engine: Engine, id: String, class_: String, points: List[UInt16], end_ms: UInt64) raises:
    var secs = UInt64(len(points) * GRANULARITY)
    var own = Tables()
    own.set_ms(end_ms - secs * 1_000)
    var job = series_run(own, id, class_, points, UInt32(GRANULARITY))
    assert_true(observe(engine.sizes, job, run_booking()), "the run " + id + " was not observed")


def _filled(value: UInt16, count: Int) -> List[UInt16]:
    var out = List[UInt16]()
    for _ in range(count):
        out.append(value)
    return out^


# Behaviour: the two definitions differ for CPU where a class's runs end at different points:
# `mixed` was run 12 times for 60 s at a core and 12 times for 120 s at two cores, all ending within
# a step of the weight's decay (so they weigh the same). A job of it 10 s old, whose window read
# 1500 m (what the mean of the two kinds of run holds at that age, so the host term is 0), is
# predicted by `ended0` at 1500 m now and 1000 m 60 s ahead (the age of 70 s, which only the long
# runs reached: 12 of 24 at 2000 m) and by `survivor` at 1500 m now and 2000 m 60 s ahead (the mean
# of the runs that reached it). Windows of 1500 m now and 1800 m at 60 s give the pairs: at 60 s
# `ended0` reads 800 m above and `survivor` 200 m below. Catches a survivor definition that is the
# other's for CPU, and a run that ended counted by its last point.
def test_the_cpu_definitions_differ_where_the_runs_of_a_class_end_at_different_times() raises:
    var tables = Tables()
    var engine = cpu_engine(settings_of(Curves.On), CurveSettings(), names_of("a"))
    for n in range(12):
        var end = NOW_MS - 1_000 - UInt64(n) * 1_000
        _teach_run(engine, "short-" + String(n), "mixed", _filled(16, 30), end)
        _teach_run(engine, "long-" + String(n), "mixed", _filled(32, 60), end - 500)
    var class_ = queued_of(tables, "model", "mixed")
    cpu_live(engine, "a", "running", 1_000, Optional[JobRecord](class_^), Optional[UInt64](10_000))
    heard(engine, host("a"), Optional[NodeLoad](cpu_reading(1, 0)), at(NOW_MS - 5_000))
    heard(engine, host("a"), Optional[NodeLoad](cpu_reading(2, 1_500)), at(NOW_MS))
    _ = cpu_walk(engine, no_jobs(), names_of("a"), NOW_MS)
    assert_equal(curve_view(engine).value().copy().host_sums.get(host("a")).value().now, 1_500)
    _feed(engine, 3, 3, 1_500, 1_500)
    _feed(engine, 4, 14, 3_000, 1_800)
    var now = _cpu_of(engine, 0)
    assert_true(now[0].signed == 0 and now[1].signed == 0)
    assert_equal(now[0].pairs, 1)
    assert_equal(now[1].pairs, 1)
    var ahead = _cpu_of(engine, 1)
    assert_true(ahead[0].signed == 800 and ahead[1].signed == -200)
    assert_equal(ahead[0].pairs, 1)
    assert_equal(ahead[1].pairs, 1)


def main() raises:
    test_a_curve_hosts_cpu_prediction_is_its_table_and_the_newest_window_meets_it()
    test_a_host_with_no_newest_window_keeps_no_cpu_prediction()
    test_a_walk_that_does_not_offer_the_host_drops_its_cpu_predictions()
    test_a_second_cpu_walk_within_the_spacing_keeps_no_prediction()
    test_the_cpu_definitions_differ_where_the_runs_of_a_class_end_at_different_times()
    print("test_recorder_cpu: PASS")
