# =============================================================================
# test_curve_pass.mojo: the curve mode through whole passes over the job tables
# on the in-memory store: what a pass reads of the live jobs, what it commits to
# the store, and what it tells the server's metrics. The store's clock and the
# placer's are the test's, both at `NOW_MS` when a pass runs.
#
# The port of crates/js-sched-placer/src/curve_pass_tests.rs: the eleven tests
# a_pass_commits_a_job_past_the_stores_cpu_on_a_curve_host_and_not_on_another,
# a_job_whose_curve_does_not_fit_is_never_placed_by_its_flat_number_and_is_placed_once_room_frees,
# smaller_jobs_submitted_after_a_waiting_curve_job_take_only_the_room_its_start_leaves,
# a_pass_charges_each_live_job_at_the_age_its_record_shows,
# a_running_job_that_named_its_cpu_is_charged_its_flat_number_for_62_seconds,
# the_live_jobs_follow_the_live_allocations_and_are_read_until_they_start,
# off_reads_no_live_job, shadow_keeps_each_live_jobs_memory_key_and_start,
# a_shadow_pass_commits_as_off_does_and_logs_a_job_its_curve_fits_on_no_host,
# a_live_job_that_cannot_be_read_is_charged_its_flat_number and
# a_pass_commits_the_prediction_with_the_allocation.
#
# Differences from the Rust tests: the job tables' reads are those of the
# in-memory store's wrapper; the engine is taken with `engine()` and let go with
# `release()`; the warning of a job that was not read says the Mojo target
# `js_placer::curve_room`.
# =============================================================================

from js_jobs import AllocationId, AllocationRecord, AllocationStep, Booked, JobId, JobState
from js_placer.curves import CurveSettings
from js_placer.engine_curve import sync_live_curves, table_of
from js_placer.log import PlaceLog
from js_placer.placer_sizes import read_live_curves
from js_placer.sizes_class import Curves
from js_placer.testing import at, host
from js_placer.testing_curve_pass import PassRig, crowded, crowded_in, offering
from js_placer.testing_curve_room import MIB, NOW_MS, assert_texts, busy_until, naming, names_of
from js_placer.testing_curves import burst_at
from js_types import CurveMode
from std.testing import assert_equal, assert_false, assert_true


def _texts(ids: List[JobId]) -> List[String]:
    var out = List[String]()
    for id in ids:
        out.append(String(id.as_str()))
    return out^


def _peak_of_a(rig: PassRig) raises -> UInt64:
    var peaks = rig.placer.curve_view().value().host_peaks.copy()
    assert_equal(len(peaks), 1, "one host has a peak")
    assert_true(peaks.key_at(0) == host("a"), "the host is a")
    return peaks.value_ref(0)


# Behaviour: the commit of a placement on a curve host end to end: 32 running jobs of `steady`, each of 3000 m and 110 s old, fill a
# host whose store offers 96 800 m of CPU to 96 000 m; a job of `steady` whose curve fits every point is placed on it, committed with
# its 3000 m, and the store's allocation shows 99 000 m booked against the 96 800 m it offers (its CPU not held to the store's figure);
# the same pass over a host the settings do not name leaves the job queued. Catches a commit still held to the store's CPU, and a lift
# on a host not named.
def test_a_pass_commits_a_job_past_the_stores_cpu_on_a_curve_host_and_not_on_another() raises:
    _commits_past_the_store("a", True)
    _commits_past_the_store("z", False)


def _commits_past_the_store(named: String, placed: Bool) raises:
    var rig = PassRig(Curves.On, naming(names_of(named)))
    rig.teach("steady", 24, busy_until(100, 64, 140))
    rig.tables.set_ms(NOW_MS - 110_000)
    for n in range(32):
        var id = "old-" + ("0" if n < 10 else "") + String(n)
        _ = rig.running(id, "steady", 3_000, True)
    rig.tables.set_ms(NOW_MS)
    rig.queued("next", "steady")
    var done = rig.pass_(offering(96_800))
    assert_texts(_texts(done), names_of("next") if placed else List[String](), named)
    var state = rig.state_of("next")
    assert_true(state == (JobState.Placed if placed else JobState.Queued), named)
    if placed:
        var booked = rig.tables.jobs.get_allocation(JobId.parse("next")).value().copy().booked
        assert_true(booked.is_shape(), "a share")
        assert_equal(booked.cpu_millis, UInt64(3_000))


# Behaviour: a job whose curve does not fit waits for room by its curve, however long: the job of `early` on the crowded host (its
# flat 1000 m fits, its burst of 22 000 m does not) is placed by no pass at once, 29.999 s, 30 s (the old wait bound), 31 s, ten minutes
# or an hour after it was first refused, and stays queued; the pass right after one of the running jobs is freed (56 000 m left, 78 000 m
# at its burst) places it, committed with its flat 1000 m as every stored booking is. Catches a job tested with its flat number after a
# wait, which would place it at 30 s where its burst does not fit, and a job never placed once room frees.
def test_a_job_whose_curve_does_not_fit_is_never_placed_by_its_flat_number_and_is_placed_once_room_frees() raises:
    var rig = crowded()
    var waits = List[UInt64]()
    waits.append(0)
    waits.append(29_999)
    waits.append(30_000)
    waits.append(31_000)
    waits.append(600_000)
    waits.append(3_600_000)
    for waited in waits:
        rig.now_at(NOW_MS + waited)
        var done = rig.pass_(offering(96_800))
        assert_equal(len(done), 0, "after " + String(waited) + " ms")
        assert_true(rig.state_of("next") == JobState.Queued, "after " + String(waited) + " ms")
    rig.free("fill-0")
    var done = rig.pass_(offering(96_800))
    assert_texts(_texts(done), names_of("next"))
    var booked = rig.tables.jobs.get_allocation(JobId.parse("next")).value().copy().booked
    assert_true(booked.is_shape(), "a share")
    assert_equal(booked.cpu_millis, UInt64(1_000))


# Behaviour: smaller jobs submitted after a job waiting for room by its curve take only the room its held start leaves: on the crowded
# host, `next` (of `early`, submitted first) waits and holds the host from 42 s, where its burst of 22 000 m at its 20th second comes as
# the running jobs' 84 000 m (predicted for 62 s from every pass) end. The jobs `small-1` to `small-3`, each naming 1000 m, submitted
# after it, one before each pass, are each placed at their pass: beside the running jobs now and beside `next` from 42 s they take the
# host to 88 000 m at most, its cores, with the third. `small-4`, which would take it to 89 000 m from 42 s, waits, and `next` waits at
# every pass; once two of the running jobs are freed, one pass places `next` and then `small-4`. Catches a walk that lets later small jobs
# take the room a waiting curve job needs at its start, which would keep the host from ever having room for its burst, and one that
# keeps them off the held host whatever room the held start leaves.
def test_smaller_jobs_submitted_after_a_waiting_curve_job_take_only_the_room_its_start_leaves() raises:
    var rig = crowded()
    var passes = List[UInt64]()
    passes.append(60_000)
    passes.append(120_000)
    passes.append(3_600_000)
    passes.append(3_660_000)
    for index in range(len(passes)):
        var label = "after " + String(passes[index]) + " ms"
        rig.now_at(NOW_MS + passes[index])
        rig.queued_named("small-" + String(index + 1), 1_000)
        var done = rig.pass_(offering(96_800))
        var placed = List[String]()
        if index < 3:
            placed.append("small-" + String(index + 1))
        assert_texts(_texts(done), placed, label)
        assert_true(rig.state_of("next") == JobState.Queued, label)
    rig.free("fill-0")
    rig.free("fill-1")
    var done = rig.pass_(offering(96_800))
    assert_texts(_texts(done), names_of("next", "small-4"))


# Behaviour: what a pass reads of the live jobs: a job of `early` that started 30 s ago (past its burst) is charged a quarter core to
# the end of its class's runs and one that is allocated and not started is charged as at age 0 (its burst of 22 000 m from its 20th
# second), so the host's largest total is 22 250 m; and once that job has started and 30 s have passed, a pass reads its start and both
# are past their burst (500 m). Catches live jobs all aged 0, all aged by the start of another, and a start never read.
def test_a_pass_charges_each_live_job_at_the_age_its_record_shows() raises:
    var rig = PassRig(Curves.On, CurveSettings())
    rig.teach("early", 24, burst_at(20, 352, 140))
    rig.tables.set_ms(NOW_MS - 30_000)
    _ = rig.running("past", "early", 1_000, True)
    rig.tables.set_ms(NOW_MS)
    _ = rig.running("fresh", "early", 1_000, False)
    assert_equal(len(rig.pass_(offering(96_800))), 0)
    assert_equal(_peak_of_a(rig), UInt64(22_250))

    _ = rig.tables.jobs.transition(JobId.parse("fresh"), JobState.Starting, JobState.Running)
    rig.now_at(NOW_MS + 30_000)
    _ = rig.pass_(offering(96_800))
    assert_equal(_peak_of_a(rig), UInt64(500), "both past their burst")


# Behaviour: a running job is charged by its class's curve only when it left its CPU to the history, as it was booked: a job of `early`
# that named its 1000 m (and was booked flat) is charged 1000 m for 62 s, so the host's largest total is 1000 m; the same job leaving its
# CPU at 0 is charged its class's burst at age 0 (22 000 m). Catches a running job that named its CPU charged by its class's curve, which
# would let the host take jobs onto the cores the named job uses.
def test_a_running_job_that_named_its_cpu_is_charged_its_flat_number_for_62_seconds() raises:
    _named_cpu(1_000, 1_000)
    _named_cpu(0, 22_000)


def _named_cpu(named: UInt64, peak: UInt64) raises:
    var rig = PassRig(Curves.On, CurveSettings())
    rig.teach("early", 24, burst_at(20, 352, 140))
    rig.tables.set_ms(NOW_MS)
    _ = rig.running_named("held", "early", named, 1_000, True)
    assert_equal(len(rig.pass_(offering(96_800))), 0)
    assert_equal(_peak_of_a(rig), peak, "named " + String(named))


def _ids(*names: String) raises -> List[JobId]:
    var out = List[JobId]()
    for name in names:
        out.append(JobId.parse(name))
    return out^


# Behaviour: how the engine follows the live allocations of the job table under the curve mode: a share is taken up and read until its
# start is known (the started job once, the one only starting at every pass); a whole-host booking and a freed allocation are no live
# job; a job placed again (a new allocation) is taken up again and read again; and one the table no longer holds live is dropped.
# Catches a start read at every pass, a whole host or a freed allocation charged as a share, and a stale allocation kept.
def test_the_live_jobs_follow_the_live_allocations_and_are_read_until_they_start() raises:
    var rig = PassRig(Curves.On, CurveSettings())
    rig.tables.set_ms(NOW_MS - 30_000)
    var started = rig.running("started", "early", 1_000, True)
    var starting = rig.running("starting", "early", 1_000, False)
    var whole = rig.running("whole", "early", 1_000, False)
    whole.booked = Booked.whole_host()
    var freed = rig.running("freed", "early", 1_000, False)
    freed.step = AllocationStep.Freed
    var live = List[AllocationRecord]()
    live.append(started.copy())
    live.append(starting.copy())
    live.append(whole^)
    live.append(freed^)
    var `guard` = rig.placer.engine()
    var unread = sync_live_curves(`guard`.cell[].engine, live)
    `guard`.release()
    assert_texts(_texts(unread), names_of("started", "starting"))
    read_live_curves(rig.placer, rig.tables.jobs, live)
    var again_guard = rig.placer.engine()
    var after = sync_live_curves(again_guard.cell[].engine, live)
    assert_texts(_texts(after), names_of("starting"))
    var held_names = List[String]()
    var held_starts = List[Optional[UInt64]]()
    ref book = again_guard.cell[].engine.book
    for i in range(len(book.live)):
        held_names.append(String(book.live.key_at(i).as_str()))
        held_starts.append(book.live.value_ref(i).started_ms)
    again_guard.release()
    var started_at = rig.tables.jobs.get_job(started.job).value().started_at
    assert_true(Bool(started_at), "the started job has a start")
    var started_ms = started_at.value().ns // 1_000_000
    assert_true(started_ms >= NOW_MS - 30_000, "started in the window")
    assert_texts(held_names, names_of("started", "starting"))
    assert_true(held_starts[0].value() == started_ms, "the start the record shows")
    assert_false(Bool(held_starts[1]), "the starting job has none")

    var again = started.copy()
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(9)
    again.allocation_id = AllocationId.from_bits(bits)
    var live_again = List[AllocationRecord]()
    live_again.append(again^)
    live_again.append(starting.copy())
    var last = rig.placer.engine()
    var reread = sync_live_curves(last.cell[].engine, live_again)
    assert_texts(_texts(reread), names_of("started", "starting"))
    var none = sync_live_curves(last.cell[].engine, List[AllocationRecord]())
    assert_equal(len(none), 0)
    assert_equal(len(last.cell[].engine.book.live), 0)
    last.release()


# Behaviour: nothing is read or kept of the live jobs under `off`: the pass reads no job record (the store sees no read) and the engine
# keeps no live job. Catches a store read added to the mode that learns nothing.
def test_off_reads_no_live_job() raises:
    var rig = PassRig(Curves.Off, CurveSettings())
    var row = rig.running("started", "early", 1_000, True)
    _ = rig.tables.store[].take_reads()
    var live = List[AllocationRecord]()
    live.append(row^)
    read_live_curves(rig.placer, rig.tables.jobs, live)
    assert_equal(len(rig.tables.store[].take_reads()), 0)
    var `guard` = rig.placer.engine()
    assert_equal(len(`guard`.cell[].engine.book.live), 0)
    `guard`.release()
    assert_false(Bool(rig.placer.memory_shadow_view()))


# Behaviour: what `shadow` keeps of a live job, for the memory shadow to project: its record is read once, and the engine holds its flat
# CPU and memory, its class for its CPU (it left its CPU at 0) and no key for its memory (it named 64 MiB, so it is projected at that),
# and its start. Catches a shadow that projects no live job, one that keeps a job's memory as anything but what its allocation booked, and
# one that projects a named memory by its class.
def test_shadow_keeps_each_live_jobs_memory_key_and_start() raises:
    var rig = PassRig(Curves.Shadow, CurveSettings())
    var row = rig.running("started", "early", 1_000, True)
    _ = rig.tables.store[].take_reads()
    var live = List[AllocationRecord]()
    live.append(row^)
    read_live_curves(rig.placer, rig.tables.jobs, live)
    assert_equal(len(rig.tables.store[].take_reads()), 1)
    var `guard` = rig.placer.engine()
    var held = `guard`.cell[].engine.book.live.get(JobId.parse("started")).value().copy()
    `guard`.release()
    assert_equal(held.flat_millis, UInt64(1_000))
    assert_equal(held.memory_bytes, 64 * MIB)
    assert_false(Bool(held.memory_key), "no memory key")
    assert_true(Bool(held.cpu_keys), "a class for its CPU")
    assert_true(Bool(held.started_ms), "a start")
    assert_true(Bool(rig.placer.memory_shadow_view()))


def _shadow_pass(curves: Curves) raises -> Tuple[List[String], List[String]]:
    var rig = crowded_in(curves)
    var `guard` = rig.placer.engine()
    var log = PlaceLog.capturing_targets()
    `guard`.cell[].engine.sizes.log = log.copy()
    `guard`.release()
    var done = rig.pass_(offering(96_800))
    var said = List[String]()
    for line in log.taken():
        if "would place it differently" in line:
            said.append(line.copy())
    return (_texts(done), said^)


# Behaviour: the decide-in-shadow line through whole passes over the job tables: a host `a` whose three running jobs of 28 000 m (84 000 m,
# read from the store) leave a job of `early` room by its flat 1000 m but not by its burst of 22 000 m at 20 s; under `off` and `shadow`
# the pass commits the job on `a` alike, and only `shadow` logs that its curve would place it on no host, naming `a` as its flat host and
# the offset 20 000 ms. Catches a shadow pass that places or commits otherwise than `off`, and one whose tables miss the live jobs the
# store holds.
def test_a_shadow_pass_commits_as_off_does_and_logs_a_job_its_curve_fits_on_no_host() raises:
    var off = _shadow_pass(Curves.Off)
    assert_texts(off[0], names_of("next"))
    assert_equal(len(off[1]), 0)
    var shadow = _shadow_pass(Curves.Shadow)
    assert_texts(shadow[0], names_of("next"))
    assert_texts(
        shadow[1],
        names_of(
            " INFO js_sched_placer::sizes::profile: a job's curve booking would place it differently job=next class=early flat_host=a offset_ms=20000"
        ),
    )


# Behaviour: what a job whose record cannot be read is charged: a read of the store that fails is logged at warn with the job and the job
# is charged its flat number for its life (the class and the start stay unknown); a job the store does not hold is charged the same
# without a line. Catches a failed read that stops the pass or leaves the job uncharged.
def test_a_live_job_that_cannot_be_read_is_charged_its_flat_number() raises:
    var rig = PassRig(Curves.On, CurveSettings())
    var other = PassRig(Curves.On, CurveSettings())
    rig.teach("early", 24, burst_at(20, 352, 140))
    var unread = rig.running("bad", "early", 1_000, True)
    var elsewhere = other.running("elsewhere", "early", 2_000, True)
    var `guard` = rig.placer.engine()
    var log = PlaceLog.capturing_targets()
    `guard`.cell[].engine.sizes.log = log.copy()
    `guard`.release()
    rig.tables.store[].fail_read_after(0)
    var live = List[AllocationRecord]()
    live.append(unread^)
    live.append(elsewhere^)
    read_live_curves(rig.placer, rig.tables.jobs, live)
    var lines = log.taken()
    assert_equal(len(lines), 1, String(" | ").join(lines))
    assert_true(
        lines[0].startswith(" WARN js_placer::curve_room: a live job was not read; it is charged its flat number job=bad"),
        lines[0],
    )
    var engine = rig.placer.engine()
    var table = table_of(engine.cell[].engine, host("a"), at(NOW_MS))
    assert_equal(table.total_at(0), UInt64(3_000))
    assert_equal(table.total_at(61_999), UInt64(3_000))
    assert_equal(table.total_at(62_000), UInt64(3_000))
    ref book = engine.cell[].engine.book
    for i in range(len(book.live)):
        var held = book.live.value_ref(i).copy()
        assert_false(Bool(held.cpu_keys), "no class")
        assert_false(Bool(held.started_ms), "no start")
    engine.release()


# Behaviour: a pass commits the prediction with the allocation: under `on`, a job of a class that passes its checks placed on a curve host
# that holds a live job is stored with a prediction made at the pass's time, in mode `on`, with the class's curve as its CPU basis, booked
# by curve, and the host's CPU table; under `off` the stored allocation has none. Catches a prediction dropped between the walk and the
# commit, and one made under `off`.
def test_a_pass_commits_the_prediction_with_the_allocation() raises:
    _prediction(Curves.Off)
    _prediction(Curves.On)


def _prediction(curves: Curves) raises:
    var rig = PassRig(curves, naming(names_of("a")))
    rig.teach("steady", 24, busy_until(100, 64, 140))
    rig.tables.set_ms(NOW_MS - 110_000)
    _ = rig.running("old", "steady", 3_000, True)
    rig.tables.set_ms(NOW_MS)
    rig.queued("next", "steady")
    var done = rig.pass_(offering(96_800))
    assert_texts(_texts(done), names_of("next"))
    var row = rig.tables.jobs.get_allocation(JobId.parse("next")).value().copy()
    if not row.prediction:
        assert_true(curves == Curves.Off, "a prediction under on")
        return
    assert_true(curves == Curves.On, "no prediction under off")
    var prediction = row.prediction.value().copy()
    assert_equal(prediction.at_ms, NOW_MS)
    assert_true(prediction.mode == CurveMode.On, "mode on")
    assert_true(prediction.cpu.basis.is_curve(), "the class's curve")
    assert_true(prediction.cpu.booked_by_curve, "booked by curve")
    assert_true(Bool(prediction.host_cpu), "the host's CPU table")


def main() raises:
    test_a_pass_commits_a_job_past_the_stores_cpu_on_a_curve_host_and_not_on_another()
    test_a_job_whose_curve_does_not_fit_is_never_placed_by_its_flat_number_and_is_placed_once_room_frees()
    test_smaller_jobs_submitted_after_a_waiting_curve_job_take_only_the_room_its_start_leaves()
    test_a_pass_charges_each_live_job_at_the_age_its_record_shows()
    test_a_running_job_that_named_its_cpu_is_charged_its_flat_number_for_62_seconds()
    test_the_live_jobs_follow_the_live_allocations_and_are_read_until_they_start()
    test_off_reads_no_live_job()
    test_shadow_keeps_each_live_jobs_memory_key_and_start()
    test_a_shadow_pass_commits_as_off_does_and_logs_a_job_its_curve_fits_on_no_host()
    test_a_live_job_that_cannot_be_read_is_charged_its_flat_number()
    test_a_pass_commits_the_prediction_with_the_allocation()
    print("test_curve_pass: PASS")
