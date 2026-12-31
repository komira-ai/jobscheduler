# =============================================================================
# test_recorder_more.mojo: what the recorder keeps of a host's memory sum and what
# its readings later show, continued: the records of a host the engine forgets,
# the modes that keep nothing, the two definitions, the sum handed to `/metrics`,
# the figures of an offset the recorder never predicts at, a silent host and the
# memory a host holds outside its jobs.
#
# Covers js_placer/engine_record.mojo, engine_predict.mojo, record_book.mojo and
# curves.mojo; the last eight tests of
# crates/js-sched-placer/src/recorder_tests.rs. The first nine are in
# test_recorder.mojo.
#
# Needs `walk_jobs` (engine_walk) and the curve and memory walks it begins.
#
# Differences from the Rust tests:
#
#   - A pair of figures is read back as `(ended0, survivor)` by `pairs_of`.
#   - The queues of a host's waiting predictions are read from
#     `engine.records.hosts`, the entry of host `a`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_caps import FLAG_SET, SWAP_BYTES, ZSWAP
from js_jobs import Booked, JobId, JobRecord
from js_placer.curves import (
    Errors,
    HostErrors,
    RecordDefinition,
    RecordResource,
    SumView,
    record_offsets_ms,
)
from js_placer.engine import Engine, Settings
from js_placer.engine_hosts import curve_view, heard, host_gone, host_up, memory_shadow_view
from js_placer.engine_jobs import job_failed, take_job
from js_placer.engine_memory import jobs_memory_heard
from js_placer.engine_walk import walk_jobs
from js_placer.memory_shadow_book import FRESH_MS
from js_placer.record_book import slot
from js_placer.room import OpenHost, Room
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import queued_of
from js_placer.testing_recorder import (
    GIB,
    MIB,
    NOW_MS,
    READ,
    capped_open,
    engine_in,
    found,
    hear,
    is_untouched,
    judged_engine,
    keeper,
    met,
    no_jobs,
    pairs_of,
    recorded,
    teach_one,
    walk,
)
from js_placer.curves import CurveSettings
from js_sched.ordered import OrderedMap
from js_sched.scheduler.view import load_counters
from js_types import HostId, Resources, Shape, TextMap
from js_types.sched.usage import NodeLoad
from js_jobs import AllocationRecord


# What a host holding only a `keeper` and a reading of `READ` is predicted to hold now.
def _walked() raises -> Engine:
    var engine = engine_in(Curves.Shadow)
    keeper(engine)
    hear(engine, READ, NOW_MS - 1_000)
    _ = walk(engine, no_jobs(), NOW_MS)
    return engine^


def _filled(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _reads(*reads: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for read in reads:
        out.append(read)
    return out^


def _sum(now: UInt64, max: UInt64, max_offset_ms: UInt64) -> SumView:
    return SumView(now, max, max_offset_ms)


# Behaviour: the records are only of a host the engine knows: after the host is gone and a walk,
# the view holds nothing of it, and what it recorded before is not kept for a host that comes back
# under its name. The `keeper` is let go before the host, as a host the engine still holds a job on
# is not forgotten. Catches records of a host that no longer exists in `/metrics`.
def test_a_host_the_engine_forgets_leaves_the_records() raises:
    var engine = _walked()
    hear(engine, 6_000_000_000, NOW_MS + 2_000)
    var view = curve_view(engine).value().copy()
    assert_equal(len(view.predictions), 1)
    assert_true(view.predictions.key_at(0) == host("a"))
    var keeper_id = JobId.parse("keeper")
    job_failed(engine, keeper_id)
    _ = engine.book.live.remove(keeper_id)
    host_gone(engine, host("a"))
    _ = walk_jobs(engine, no_jobs(), OrderedMap[HostId, OpenHost](), at(NOW_MS + 20_000))
    var after = curve_view(engine).value().copy()
    assert_equal(len(after.predictions), 0)


# Behaviour: nothing is kept with the curves off: a walk and readings leave no view. Catches a
# recorder that runs under `off`.
def test_off_keeps_no_predictions() raises:
    var engine = engine_in(Curves.Off)
    hear(engine, 5 * GIB, NOW_MS - 1_000)
    _ = walk(engine, no_jobs(), NOW_MS)
    hear(engine, 6 * GIB, NOW_MS + 2_000)
    assert_true(load_counters(engine.sched).readings_accepted > 0)
    assert_true(not Bool(curve_view(engine)))


# Behaviour: the two definitions differ where a class's runs end at different points: `mixed` was
# run 12 times for 50 s at 1 GiB and 12 times for 120 s at 3 GiB, all ending within a step of the
# weight's decay (so they weigh the same). A job of it 10 s old, on a host whose reading is 2 GiB,
# is predicted by `ended0` (a run that has ended counts 0) at 2 GiB now (the mean of the two kinds
# of run at that age), 1.5 GiB at 60 s ahead (the age of 70 s, which only the long runs reached:
# 12 of 24 at 3 GiB) and 0 beyond the runs; by `survivor` at 3 GiB now (a young job is charged
# the runs that go on: the largest of the mean of all 24 runs, 2 GiB, and of the 12 long ones,
# 3 GiB), 3 GiB at 60 s ahead and 0 beyond. The host's reading of 2 GiB is 1 GiB below the
# survivor curve now, and that term fades to 2% by 60 s, so `survivor` is predicted 3 GiB less
# 2% of 1 GiB (21 474 836 bytes) at 60 s. Readings of 2 GiB at each moment give the pairs: now
# `ended0` and `survivor` are both met (the host term brings the sum to the reading), at 60 s
# `ended0` reads 0.5 GiB above and `survivor` 1 GiB less 21 474 836 bytes below.
def test_the_definitions_differ_where_the_runs_of_a_class_end_at_different_times() raises:
    var tables = Tables()
    var engine = engine_in(Curves.Shadow)
    for at_run in range(12):
        var end = NOW_MS - 1_000 - UInt64(at_run) * 1_000
        teach_one(engine, "short-" + String(at_run), "mixed", 1, _filled(1024, 50), end)
        teach_one(engine, "long-" + String(at_run), "mixed", 1, _filled(3072, 120), end - 500)
    var class_ = queued_of(tables, "model", "mixed")
    found(engine, "running", Optional[JobRecord](class_^), 10_000)
    hear(engine, 2 * GIB, NOW_MS - 1_000)
    _ = walk(engine, no_jobs(), NOW_MS)
    var delays = List[UInt64]()
    delays.append(0)
    delays.append(60_000)
    delays.append(300_000)
    delays.append(900_000)
    for delay in delays:
        var at_ms = NOW_MS + delay + 1_000
        var reading = NodeLoad.default()
        reading.seq = at_ms
        reading.mono_usec = at_ms * 1_000
        reading.memory_working_set_bytes = 2 * GIB
        reading.jobs_memory_bytes = Optional[UInt64](2 * GIB)
        heard(engine, host("a"), Optional[NodeLoad](reading^), at(at_ms))
    var errors = recorded(engine)
    var gib = Int128(GIB)
    var zero = pairs_of(errors, RecordResource.Memory, 0)
    assert_true(zero[0].signed == 0 and zero[1].signed == 0)
    assert_equal(zero[0].pairs, 1)
    assert_equal(zero[1].pairs, 1)
    var one = pairs_of(errors, RecordResource.Memory, 1)
    assert_true(one[0].signed == gib // 2)
    assert_true(one[1].signed == -gib + gib // 50)
    assert_equal(one[0].pairs, 1)
    assert_equal(one[1].pairs, 1)
    var two = pairs_of(errors, RecordResource.Memory, 2)
    assert_true(two[0].signed == 2 * gib and two[1].signed == 2 * gib)
    assert_equal(two[0].pairs, 1)
    assert_equal(two[1].pairs, 1)
    var three = pairs_of(errors, RecordResource.Memory, 3)
    assert_true(three[0].signed == 2 * gib and three[1].signed == 2 * gib)
    assert_equal(three[0].pairs, 1)
    assert_equal(three[1].pairs, 1)


# Behaviour: what `/metrics` is handed of a host's memory is the sum the walk judged it by, and
# only when the walk judged it: a host whose only job is a `keeper` and a reading of 5 000 000 000
# bytes, named for memory under `on`, is handed the sum 5 000 000 000 now, which is also its
# largest total, at the offset 0; under `shadow`, which books nothing by curve, none is handed.
def test_the_sum_handed_to_metrics_is_the_one_the_walk_judged_the_host_by() raises:
    var modes = List[Curves]()
    modes.append(Curves.On)
    modes.append(Curves.Shadow)
    for curves in modes:
        var engine = judged_engine(curves)
        keeper(engine)
        hear(engine, READ, NOW_MS - 1_000)
        _ = walk(engine, no_jobs(), NOW_MS)
        var seen = memory_shadow_view(engine).value().copy().hosts.get(host("a")).value().copy()
        if curves == Curves.On:
            assert_true(Bool(seen.judged))
            assert_true(seen.judged.value() == _sum(READ, READ, 0))
        else:
            assert_true(not Bool(seen.judged))


# Behaviour: the memory sum handed to `/metrics` charges a job at least its report, not the reading
# or the flat bookings: host `a`, judged by curve, holds a job of `flat` (one run of 1000 MiB for
# 60 s) 10 s old whose agent reports 800 MiB, 200 MiB below its curve, beside a lease that is no
# job of 2 GiB (`L`), and a reading of 2.5 GiB that saw the job. The host term is 2560 less 800
# less 2048 MiB, minus 288 MiB. The report is below the curve, so the job's term is its curve,
# 1000 MiB, for the 50 s it has left: the sum now is 1000 MiB, `L` and the host term, 2760 MiB
# (2 894 069 760 bytes), where the flat bookings say 3 GiB. The host term fades ahead, so the sum
# rises to 1000 MiB, `L` and 2048 MiB less 68 thousandths of 288 MiB, 3 175 524 336 bytes, at 48 s,
# the last two seconds the curve holds the job; at 50 s the job's curve ends and the total falls.
# The view says 2 894 069 760 now, 3 175 524 336 at most and 48 000 ms the first offset of it.
def test_the_memory_sum_handed_to_metrics_charges_a_job_its_curve_when_its_report_is_below_it() raises:
    var tables = Tables()
    var engine = judged_engine(Curves.On)
    teach_one(engine, "run", "flat", 1, _filled(1000, 60), NOW_MS - 1_000)
    var class_ = queued_of(tables, "model", "flat")
    found(engine, "running", Optional[JobRecord](class_^), 10_000)
    var other = JobId.parse("another-lease")
    take_job(engine, other, host("a"), Booked.shape(1_000, 2 * GIB, 0, 0, 0), List[UInt16](), False)
    var reported = OrderedMap[String, UInt64]()
    reported.insert("running", 800 * MIB)
    jobs_memory_heard(engine, host("a"), reported, at(NOW_MS - 1_000))
    var reading = NodeLoad.default()
    reading.seq = 1
    reading.mono_usec = 1_000
    reading.memory_working_set_bytes = 2560 * MIB
    heard(engine, host("a"), Optional[NodeLoad](reading^), at(NOW_MS - 1_000))
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), capped_open())
    engine.set_room(Room.of(open, List[AllocationRecord]()))
    _ = walk_jobs(engine, no_jobs(), open, at(NOW_MS))
    var seen = memory_shadow_view(engine).value().copy().hosts.get(host("a")).value().copy()
    var expected = _sum(2_894_069_760, 3_175_524_336, 48_000)
    assert_true(Bool(seen.judged))
    assert_true(seen.judged.value() == expected)
    assert_true(Bool(seen.remaining_bytes))
    assert_equal(seen.remaining_bytes.value(), 3_175_524_336)
    assert_true(expected.now != 3 * GIB)


# Behaviour: the figures of a host are kept for the four offsets of `record_offsets_ms()` only: a
# pair counted at the offset numbered 4, or one far beyond, changes nothing, and what is asked of
# them is nothing, while a pair at the last offset (3) is kept and read back, and the other
# resource and definition at it are untouched. Catches a pair counted into another offset's
# figures, and a read of an offset the recorder never predicts at that is anything but nothing.
def test_the_figures_of_an_offset_the_recorder_does_not_predict_at_hold_nothing() raises:
    var errors = HostErrors()
    var last = len(record_offsets_ms()) - 1
    errors.add(RecordResource.Memory, last, RecordDefinition.Survivor, 9, 4)
    var kept = errors.copy()
    var beyond = List[Int]()
    beyond.append(len(record_offsets_ms()))
    beyond.append(Int.MAX)
    for offset in beyond:
        for resource in RecordResource.all():
            for definition in RecordDefinition.all():
                errors.add(resource, offset, definition, 9, 4)
                assert_true(errors.of(resource, offset, definition) == Errors())
    for resource in RecordResource.all():
        for offset in range(len(record_offsets_ms())):
            for definition in RecordDefinition.all():
                assert_true(errors.of(resource, offset, definition) == kept.of(resource, offset, definition))
    var seen = errors.of(RecordResource.Memory, last, RecordDefinition.Survivor)
    assert_true(seen.signed == 5 and seen.absolute == 5)
    assert_equal(seen.pairs, 1)
    assert_true(errors.of(RecordResource.Memory, last, RecordDefinition.Ended0) == Errors())
    assert_true(errors.of(RecordResource.Cpu, last, RecordDefinition.Survivor) == Errors())


# Behaviour: a host whose agent has gone silent does not keep a prediction for every walk: host `a`,
# judged by curve (charged by its last reading however old), heard once, is walked every 20 s for
# 2000 s with no reading after, and keeps only the predictions a reading could still meet in time
# (at most `FRESH_MS` past their moment): of memory, 1 for now (the last walk's), 4 for 60 s ahead
# (walks from 1940 s), 16 for 300 s ahead (walks from 1700 s) and 15 for 900 s ahead (every third
# walk, 56.25 s spaced, from 1140 s). Catches predictions kept for ever by a host nothing is heard
# from.
def test_a_silent_host_keeps_only_the_predictions_a_reading_could_still_meet() raises:
    var engine = judged_engine(Curves.On)
    hear(engine, READ, NOW_MS - 1_000)
    _ = walk(engine, no_jobs(), NOW_MS)
    for step in range(1, 101):
        _ = walk(engine, no_jobs(), NOW_MS + UInt64(step) * 20_000)
    var known = engine.records.hosts.get(host("a")).value().copy()
    var kept = List[Int]()
    for offset in range(len(record_offsets_ms())):
        kept.append(len(known.waiting.queues[slot(RecordResource.Memory, offset)]))
    assert_equal(len(kept), 4)
    assert_equal(kept[0], 1)
    assert_equal(kept[1], 4)
    assert_equal(kept[2], 16)
    assert_equal(kept[3], 15)


# Behaviour: a memory prediction is what the jobs' readings would show, without what the host holds
# outside its jobs, which those readings do not hold: on host `a` with no cap on its jobs and a swap
# behind them, holding only a `keeper`, read to have held `READ` in its jobs and 66 GB outside them,
# the walk's sum is the two together now, and a reading of `READ` in the jobs with the same 66 GB
# outside them 1 s later meets the prediction for now exactly, by both definitions. Catches the
# figure outside the jobs left in the predictions, which recorded every such host as holding 66 GB
# less than predicted.
def test_a_prediction_leaves_out_what_the_host_holds_outside_its_jobs() raises:
    comptime OUTSIDE: UInt64 = 66_000_000_000
    var settings = Settings()
    settings.curves = Curves.Shadow
    var engine = Engine.build(settings^, at(0)).with_curve_settings(CurveSettings())
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    _ = caps.insert(String(SWAP_BYTES), String(64 * GIB))
    _ = caps.insert(String(ZSWAP), String(FLAG_SET))
    var resources = Resources.new(88_000, 256 * GIB, 0, Optional[String]())
    host_up(engine, host("a"), Shape.new(resources^, caps^), at(0))
    keeper(engine)
    for step in range(2):
        var at_ms = NOW_MS - 1_000 + UInt64(step) * 2_000
        var reading = NodeLoad.default()
        reading.seq = at_ms
        reading.mono_usec = at_ms * 1_000
        reading.memory_working_set_bytes = READ + OUTSIDE
        reading.jobs_memory_bytes = Optional[UInt64](READ)
        reading.nonjob_memory_bytes = Optional[UInt64](OUTSIDE)
        heard(engine, host("a"), Optional[NodeLoad](reading^), at(at_ms))
        if step == 0:
            _ = walk(engine, no_jobs(), NOW_MS)
            assert_equal(engine.remaining.charges.get(host("a")).value().total_at(0), READ + OUTSIDE)
    var pairs = pairs_of(recorded(engine), RecordResource.Memory, 0)
    var expected = met(_reads(READ), READ)
    assert_true(pairs[0] == expected)
    assert_true(pairs[1] == expected)


def main() raises:
    test_a_host_the_engine_forgets_leaves_the_records()
    test_off_keeps_no_predictions()
    test_the_definitions_differ_where_the_runs_of_a_class_end_at_different_times()
    test_the_sum_handed_to_metrics_is_the_one_the_walk_judged_the_host_by()
    test_the_memory_sum_handed_to_metrics_charges_a_job_its_curve_when_its_report_is_below_it()
    test_the_figures_of_an_offset_the_recorder_does_not_predict_at_hold_nothing()
    test_a_silent_host_keeps_only_the_predictions_a_reading_could_still_meet()
    test_a_prediction_leaves_out_what_the_host_holds_outside_its_jobs()
    print("test_recorder_more: PASS")
