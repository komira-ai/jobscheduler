# =============================================================================
# test_sizes_kill.mojo: a run the kernel ended because its host ran short of memory
# (`sizes_kill`): the attempt the job service retried keeps what it used, and its
# class is taught a held sample of its peak plus its swap peak, once, when a pass
# frees the attempt or a start reads the job's history; with the profiles kept it is
# scored in its class's check 3, and a kill above what it was charged keeps the
# class's memory curve away from the memory shadow for its next 16 scored runs. The
# runs go through the job store, so what an attempt used is read back from its stored
# row. The host is 16 GiB.
#
# Ported from crates/js-sched-placer/src/sizes_kill_tests.rs.
#
# Differences from the Rust code:
#   - The Rust test read the lines the global `tracing` subscriber of `capture()`
#     kept; here the history is built with the `PlaceLog.capturing()` the test holds
#     (`shadowed(tables, log)`), and the other tests pass `PlaceLog.silent()`.
#   - `Held { interim: sizes.summaries.clone(), ..Held::default() }` is a `Held` over
#     `summaries_copy(sizes.summaries)` and no runs, names or pending runs.
#   - `a_start_teaches_every_kill_of_an_ended_job_and_a_pass_only_its_result` reads
#     the start's teaching through `observe` (which teaches every kill of the job's
#     attempt history), as the Rust test does, and a pass's through `freed_run`.
# A Rust `Duration` is a `UInt64` of nanoseconds (`SEC` is one second).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    AttemptOutcome,
    AttemptRecord,
    AttemptUsage,
    Booked,
    EndReason,
    JobId,
    JobRecord,
    JobSpec,
    JobState,
    ResultReason,
    StartFailure,
)
from js_jobs.store.freed import FreedRun
from js_state import StoreTime
from js_sizing import Bounds, GIB, MIB
from js_types import MemoryBasis, MemorySeries, RetryPolicy
from js_placer import Curves, JobSizes, KindCurves, PlaceLog, key_of, observe, set_bounds
from js_placer.sizes_base import PendingRun
from js_placer.sizes_kill import Kills, kills_of
from js_placer.sizes_observe_on import freed_run
from js_placer.sizes_profile_on import memory_basis, memory_curve_of
from js_placer.sizes_teach import Held, summaries_copy
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import memory_run, spec_falling_back, teach_memory
from js_placer.testing_sizes import (
    MODULE_COLD,
    booked,
    bounds,
    exited,
    needs,
    of_class,
    queued,
    ran,
    size,
)

comptime SEC: UInt64 = 1_000_000_000

# The class of every job of this module.
comptime CLASS = "link"


def _four() -> Booked:
    """What every attempt of this module books: two cores and 4 GiB."""
    return booked(2000, 4 * GIB)


def _spec() raises -> JobSpec:
    """A job of `CLASS` that books nothing and may run five times."""
    var spec = of_class(CLASS, needs(0, 0))
    spec.retry = Optional[RetryPolicy](
        RetryPolicy(
            max_attempts=5,
            initial_backoff_ns=Optional[UInt64](),
            max_backoff_ns=Optional[UInt64](),
        )
    )
    return spec^


def _ended_as(reason: ResultReason, usage: Optional[AttemptUsage]) -> AttemptRecord:
    """An attempt that failed with exit 137 for `reason`, having used `usage`."""
    return AttemptRecord(
        outcome=AttemptOutcome.Failed,
        exit_code=Optional[Int32](Int32(137)),
        reason=Optional[ResultReason](reason),
        start_failure=Optional[StartFailure](),
        start_failure_detail=Optional[String](),
        usage=usage.copy(),
    )


def _killed(var usage: AttemptUsage) -> AttemptRecord:
    """A kill for the host's memory that used `usage`."""
    return _ended_as(ResultReason.HostMemory, Optional[AttemptUsage](usage^))


def _used(peak: UInt64, swap: Optional[UInt64]) -> AttemptUsage:
    """What a run that held `peak` bytes (its exact peak, and the largest point of a whole
    series of two seconds) and `swap` bytes of swap used."""
    var mib = UInt32(peak // MIB)
    var points = List[UInt32]()
    points.append(mib // 4)
    points.append(mib)
    var series = MemorySeries.new(1, points^, 2_000_000, False)
    return AttemptUsage(
        peak_memory_bytes=Optional[UInt64](peak),
        peak_swap_bytes=swap,
        memory_series=series^,
    )


def _is_used(found: Optional[AttemptUsage], want: AttemptUsage) -> Bool:
    """Whether `found` is `Some(want)`."""
    return Bool(found) and found.value() == want


def _record(mut tables: Tables, id: String) raises:
    """Records the job `id` of `_spec()` in `tables`."""
    _ = tables.submit_with(id, _spec())


def _place(mut tables: Tables, id: JobId, at_booked: Booked, runs: Bool) raises:
    """Places the queued job `id` on host a booked as `at_booked` and, when `runs`, starts it
    and lets ten seconds pass."""
    _ = tables.jobs.place(id, host("a"), at_booked)
    if runs:
        _ = tables.jobs.transition(id, JobState.Placed, JobState.Starting)
        _ = tables.jobs.transition(id, JobState.Starting, JobState.Running)
        var now = tables.clock.now_ns() // 1_000_000
        tables.set_ms(now + 10_000)


def _retried(
    mut tables: Tables, id: String, end: AttemptRecord, runs: Bool
) raises -> JobRecord:
    """Places the job `id` (recorded first when it is new), runs it when `runs`, retries its
    attempt as `end` and frees its allocation: the job as stored, waiting for its next
    attempt."""
    var job_id = JobId.parse(id)
    if not Bool(tables.jobs.get_job(job_id)):
        _record(tables, id)
    _place(tables, job_id, _four(), runs)
    var now = StoreTime(tables.clock.now_ns())
    _ = tables.jobs.retry_txn(job_id, end.copy(), now)
    _ = tables.jobs.free(job_id, EndReason.Memory)
    var stored = tables.jobs.get_job(job_id)
    assert_true(Bool(stored), "the job is stored")
    return stored.value().copy()


def _light(curves: Curves) raises -> JobSizes:
    """A history under `bounds` taught five runs of `CLASS` that peaked at 1 GiB, profiled by
    `curves`; the runs are recorded in tables of their own."""
    var tables = Tables()
    var sizes = JobSizes.with_cold(MODULE_COLD).with_curves(curves)
    set_bounds(sizes, Optional[Bounds](bounds()))
    for n in range(5):
        var id = "light-" + String(n)
        var job = ran(
            tables,
            id,
            Optional[String](),
            of_class(CLASS, needs(0, 0)),
            _four(),
            exited(0, GIB, 10 * SEC),
        )
        assert_true(observe(sizes, job, _four()), id)
    return sizes^


def _ramp() -> List[UInt32]:
    """The memory series of a run that rose to 2 GiB in three seconds."""
    var points = List[UInt32]()
    points.append(512)
    points.append(1024)
    points.append(2048)
    return points^


def _shadowed(mut tables: Tables, var log: PlaceLog) raises -> JobSizes:
    """A history in shadow under `bounds` taught 24 runs of `CLASS` (recorded in `tables`) whose
    memory series rose to 2 GiB in three seconds: 16 scored, so the class has a memory curve;
    its lines go to `log`."""
    var sizes = JobSizes.with_cold(MODULE_COLD).with_curves(Curves.Shadow).with_log(log^)
    set_bounds(sizes, Optional[Bounds](bounds()))
    teach_memory(sizes, tables, CLASS, 24, _ramp())
    return sizes^


def _has_curve(sizes: JobSizes) raises -> Bool:
    """Whether the memory shadow reads a memory curve for `CLASS` at a flat booking of 4 GiB."""
    var key = key_of(queued("probe", of_class(CLASS, needs(0, 0))))
    return Bool(memory_curve_of(sizes, key, 4 * GIB, at(0)))


def _samples(sizes: JobSizes) raises -> UInt64:
    """The memory samples the history holds of `CLASS`."""
    var key = key_of(queued("probe", of_class(CLASS, needs(0, 0))))
    var found = sizes.summaries.get(key)
    if found:
        return UInt64(found.value().samples())
    return 0


def _next(sizes: JobSizes) raises -> UInt64:
    """The memory the next job of `CLASS` books."""
    var got = size(sizes, queued("next", of_class(CLASS, needs(0, 0))))
    return got[1]


def _next_cpu(sizes: JobSizes) raises -> UInt64:
    """The CPU the next job of `CLASS` books."""
    var got = size(sizes, queued("n", of_class(CLASS, needs(0, 0))))
    return got[0]


# Asserts that a pass that frees the attempt a host's memory ended (6 GiB, 1 GiB of swap)
# teaches its class a held sample of 7 GiB, so the next job books `1.2 x 7 GiB + 128 MiB`
# (8960 MiB) where the class's runs of 1 GiB booked 1536 MiB, and its CPU booking stays; and
# that once the job's next attempt is placed, a reading of it as freed teaches the kill no
# second time. Catches a kill that teaches nothing (its class books again what its host could
# not hold), its swap left out, and one taught twice.
def test_a_freed_attempt_its_hosts_memory_ended_books_its_class_at_least_its_peak() raises:
    var tables = Tables()
    var sizes = _light(Curves.Off)
    var cpu = _next_cpu(sizes)
    assert_equal(_next(sizes), 1536 * MIB, "before (memory)")
    assert_equal(_samples(sizes), UInt64(5), "before (samples)")
    var job = _retried(
        tables, "big", _killed(_used(6 * GIB, Optional[UInt64](GIB))), True
    )
    var history = job.attempt.history()
    var kept = history[0].end.usage.copy()
    assert_true(
        _is_used(kept, _used(6 * GIB, Optional[UInt64](GIB))), "the stored attempt"
    )
    freed_run(sizes, job^, _four())
    assert_equal(_next(sizes), 8960 * MIB, "after (memory)")
    assert_equal(_samples(sizes), UInt64(6), "after (samples)")
    assert_equal(_next_cpu(sizes), cpu)
    var id = JobId.parse("big")
    _place(tables, id, _four(), False)
    var stored = tables.jobs.get_job(id)
    assert_true(Bool(stored))
    var placed = stored.value().copy()
    assert_equal(placed.attempt.number(), UInt32(2), "the next attempt")
    freed_run(sizes, placed^, _four())
    assert_equal(_samples(sizes), UInt64(6), "taught once")


# Asserts that a pass that frees an attempt its host's memory ended, whose whole memory series
# counts its pages in swap (6 GiB at most in memory and in swap together) beside a swap peak
# of 1 GiB, teaches its class a held sample of 6 GiB, its series' peak, so the next job books
# 7680 MiB (`1.2 x 6 GiB + 128 MiB`, rounded up to 256 MiB), not the 8960 MiB of the 7 GiB that
# adding its swap peak to it gives. The attempt is read back from the stored row, so the flag
# goes through the job store. Catches a kill's swap counted twice, in its series and as its
# swap peak.
def test_a_kill_whose_series_counts_swap_teaches_its_series_peak_alone() raises:
    var tables = Tables()
    var sizes = _light(Curves.Off)
    var usage = _used(6 * GIB, Optional[UInt64](GIB))
    var series = usage.memory_series.value().copy()
    series.counts_swap = True
    usage.memory_series = Optional[MemorySeries](series^)
    var job = _retried(tables, "big", _killed(usage.copy()), True)
    var history = job.attempt.history()
    var kept = history[0].end.usage.copy()
    assert_true(_is_used(kept, usage), "the stored attempt")
    freed_run(sizes, job^, _four())
    assert_equal(_next(sizes), 7680 * MIB, "after (memory)")
    assert_equal(_samples(sizes), UInt64(6), "after (samples)")


# Asserts that while a start's teaching is begun and not taught, a pass that frees the attempt
# a host's memory ended (6 GiB, 1 GiB of swap) teaches the interim history the passes size from,
# so the next job books 8960 MiB at once, and holds the run for the teaching; the history that
# is kept is not taught it until the teaching is. Catches a kill freed during a start's teaching
# that the interim history never learns, so its class books what its host could not hold until
# the teaching ends.
def test_a_kill_freed_while_a_start_teaches_sizes_its_class_from_the_interim_history() raises:
    var tables = Tables()
    var sizes = _light(Curves.Off)
    var interim = summaries_copy(sizes.summaries)
    sizes.held = Optional[Held](
        Held(
            runs=List[FreedRun](),
            named=List[JobId](),
            interim=interim^,
            pending=List[PendingRun](),
        )
    )
    var job = _retried(
        tables, "big", _killed(_used(6 * GIB, Optional[UInt64](GIB))), True
    )
    freed_run(sizes, job^, _four())
    assert_equal(_next(sizes), 8960 * MIB, "sized from the interim history")
    assert_true(Bool(sizes.held))
    assert_equal(len(sizes.held.value().runs), 1, "the run is held for the teaching")
    assert_equal(_samples(sizes), UInt64(5), "the kept history waits for the teaching")


# Asserts that a start's reading of a job that ended after two attempts its host's memory ended
# (4 GiB and 6 GiB) and a success of 1 GiB teaches its class all three, oldest first, and the
# next job books from the larger kill (7680 MiB); and that a pass that frees that ended job
# teaches its result alone. Catches a start that forgets the kills of the jobs it reads, and a
# pass that teaches every kill of a job again at its end.
def test_a_start_teaches_every_kill_of_an_ended_job_and_a_pass_only_its_result() raises:
    var tables = Tables()
    _ = _retried(tables, "twice", _killed(_used(4 * GIB, Optional[UInt64]())), True)
    _ = _retried(tables, "twice", _killed(_used(6 * GIB, Optional[UInt64]())), True)
    var id = JobId.parse("twice")
    _place(tables, id, _four(), True)
    var end = exited(0, GIB, 10 * SEC)
    var pair = tables.jobs.end_and_free(id, end^, EndReason.Exited)
    var ended = pair[0].copy()
    var read = _light(Curves.Off)
    assert_true(observe(read, ended, _four()), "the result teaches")
    assert_equal(_next(read), 7680 * MIB, "read (memory)")
    assert_equal(_samples(read), UInt64(8), "read (samples)")
    var freed = _light(Curves.Off)
    freed_run(freed, ended^, _four())
    assert_equal(_next(freed), 1536 * MIB, "freed (memory)")
    assert_equal(_samples(freed), UInt64(6), "freed (samples)")


# Asserts which retried attempts are no kill to teach: one that ended for another reason with
# what it used, a kill whose host reported nothing of it, a kill of an attempt that never ran,
# and any attempt of a job that booked the whole host; and that a kill whose series misses the
# run's start is taught its exact peak, not the series'. Catches a retried attempt of any kind
# taught as a kill, a kill taught without a measure, and a partial series read as whole.
def test_only_a_kill_of_an_attempt_that_ran_with_what_it_used_is_taught() raises:
    var tables = Tables()
    var other = _retried(
        tables,
        "other",
        _ended_as(ResultReason.Exit, Optional[AttemptUsage](_used(GIB, Optional[UInt64]()))),
        True,
    )
    var silent = _retried(
        tables,
        "silent",
        _ended_as(ResultReason.HostMemory, Optional[AttemptUsage]()),
        True,
    )
    var never = _retried(
        tables, "never", _killed(_used(GIB, Optional[UInt64]())), False
    )
    var none_taught = List[JobRecord]()
    none_taught.append(other^)
    none_taught.append(silent^)
    none_taught.append(never^)
    for job in none_taught:
        assert_equal(
            len(kills_of(job, _four(), Kills.Every)), 0, String(job.id.as_str())
        )
    var whole = _retried(
        tables, "whole", _killed(_used(GIB, Optional[UInt64]())), True
    )
    assert_equal(len(kills_of(whole, _four(), Kills.Every)), 1)
    assert_equal(len(kills_of(whole, Booked.whole_host(), Kills.Every)), 0)
    var partial = _used(2 * GIB, Optional[UInt64]())
    var points = List[UInt32]()
    points.append(8192)
    partial.memory_series = MemorySeries.new(1, points^, 1_000_000, True)
    var job = _retried(tables, "partial", _killed(partial^), True)
    var kills = kills_of(job, _four(), Kills.Freed)
    assert_equal(len(kills), 1, "exact peak taught, series held")
    var peak = kills[0].run.peak_memory_bytes
    assert_true(Bool(peak) and peak.value() == 2 * GIB, "exact peak taught")
    var held = kills[0].held()
    assert_true(Bool(held) and held.value() == 8 * GIB, "series held")


# Asserts check 3 in shadow: a class with a memory curve keeps it after a kill that held no
# more than its 4 GiB booking, and after one with neither a series nor a peak to score it by;
# loses it at a kill that held more, and gets it back only after 16 more scored runs; and that
# each kill scored while serving is logged with what it held, its charge and the misses.
# Catches a kill above its charge that leaves the class on its curve, one at its charge counted
# as a miss, a miss forgotten early, and a kill scored with nothing to score it by.
def test_a_kill_above_what_its_class_charged_it_keeps_the_class_flat_for_sixteen_runs() raises:
    var log = PlaceLog.capturing()
    var tables = Tables()
    var sizes = _shadowed(tables, log.copy())
    assert_true(_has_curve(sizes), "a curve")
    var at_charge = _retried(
        tables, "at-charge", _killed(_used(4 * GIB, Optional[UInt64]())), True
    )
    freed_run(sizes, at_charge^, _four())
    assert_true(_has_curve(sizes), "a kill at its charge")
    var nothing = AttemptUsage.empty()
    nothing.peak_swap_bytes = Optional[UInt64](GIB)
    var unscored = _retried(tables, "unscored", _killed(nothing^), True)
    freed_run(sizes, unscored^, _four())
    assert_true(_has_curve(sizes), "a kill with nothing to score")
    var above = _retried(
        tables, "above", _killed(_used(5 * GIB, Optional[UInt64]())), True
    )
    freed_run(sizes, above^, _four())
    var key = key_of(queued("probe", of_class(CLASS, needs(0, 0))))
    assert_true(
        memory_basis(sizes, key, 4 * GIB, at(0)) == MemoryBasis.HeldOut(),
        "the prediction says why the class has no curve",
    )
    for n in range(16):
        assert_false(_has_curve(sizes), String(n) + " runs after the kill")
        var id = "after-" + ("0" + String(n) if n < 10 else String(n))
        var job = memory_run(tables, id, CLASS, _ramp())
        assert_true(observe(sizes, job, _four()))
    assert_true(_has_curve(sizes), "16 runs after the kill")
    var logged = List[String]()
    var taken = log.taken()
    for line in taken:
        if "a run its host's memory ended was scored" in line:
            logged.append(line.copy())
    var held_four = "held_bytes=" + String(4 * GIB) + " charge_bytes=" + String(4 * GIB)
    var held_five = "held_bytes=" + String(5 * GIB) + " charge_bytes=" + String(4 * GIB)
    assert_equal(len(logged), 2, String(len(logged)) + " lines")
    assert_true(held_four in logged[0] and "missed=false misses=0" in logged[0], logged[0])
    assert_true("class=link" in logged[0], logged[0])
    assert_true(held_five in logged[1] and "missed=true misses=1" in logged[1], logged[1])
    assert_true("class=link" in logged[1], logged[1])


def _miss_case(var usage: AttemptUsage, label: String) raises:
    """Asserts that a kill that held 1 MiB more than its 4 GiB booking, as `usage` reports it,
    takes the class off its curve."""
    var tables = Tables()
    var sizes = _shadowed(tables, PlaceLog.silent())
    var job = _retried(tables, "over", _killed(usage^), True)
    freed_run(sizes, job^, _four())
    assert_false(_has_curve(sizes), label)


# Asserts that a kill that held 1 MiB more than its 4 GiB booking is a miss whether its series
# or its exact peak alone shows it. Catches a check that reads only one of the two: the series
# misses a spike shorter than its second, and the exact peak is all a host without
# `--memory-series` reports.
def test_a_kill_a_mebibyte_over_its_charge_by_its_series_or_its_peak_is_a_miss() raises:
    var exact_only = AttemptUsage.empty()
    exact_only.peak_memory_bytes = Optional[UInt64](4 * GIB + MIB)
    var series_only = _used(4 * GIB + MIB, Optional[UInt64]())
    series_only.peak_memory_bytes = Optional[UInt64]()
    _miss_case(series_only^, "its series")
    _miss_case(exact_only^, "its exact peak")


# Asserts that a job whose result says its host's memory ended it (its last attempt) teaches its
# class a held sample of its peak and is scored in check 3 by its result's series, as a retried
# kill is. Catches the result of a job a host's memory ended for the last time taught as a plain
# failure, which teaches nothing.
def test_a_result_its_hosts_memory_ended_teaches_as_a_retried_kill_does() raises:
    var tables = Tables()
    var sizes = _shadowed(tables, PlaceLog.silent())
    var points = List[UInt32]()
    points.append(1024)
    points.append(6144)
    var job = memory_run(tables, "last", CLASS, points)
    job.result.value().reason = ResultReason.HostMemory
    job.result.value().exit_code = Optional[Int32](Int32(137))
    assert_true(observe(sizes, job, _four()), "a held sample")
    assert_equal(_next(sizes), 7680 * MIB)
    assert_false(_has_curve(sizes), "a miss in check 3")


def _kind_case(kinds: KindCurves, kept: Bool) raises:
    """Asserts whether the class `CLASS` keeps its memory curve after a run of a thin class of
    it that its host's memory ended above its charge, under the kind mode `kinds`."""
    var tables = Tables()
    var sizes = _shadowed(tables, PlaceLog.silent()).with_kind_curves(kinds)
    var end = exited(0, 6 * GIB, 10 * SEC)
    var spec = spec_falling_back("thin", CLASS)
    var job = ran(tables, "thin-last", Optional[String](), spec^, _four(), end^)
    job.result.value().reason = ResultReason.HostMemory
    job.result.value().exit_code = Optional[Int32](Int32(137))
    assert_true(observe(sizes, job, _four()), kinds.as_str())
    assert_equal(_has_curve(sizes), kept, kinds.as_str())


# Asserts that a run of a thin class its host's memory ended above its charge is scored in its
# kind's check 3 as well as its class's while kinds are taught: the kind (the class `CLASS`,
# which has a memory curve) loses its curve, and keeps it when the kind mode is off. Catches a
# kill taught to the class alone, which would leave its kind on a curve its own targets
# outgrew.
def test_a_kill_above_its_charge_is_scored_in_its_kinds_check_3_too() raises:
    _kind_case(KindCurves.Shadow, False)
    _kind_case(KindCurves.Off, True)


def main() raises:
    test_a_freed_attempt_its_hosts_memory_ended_books_its_class_at_least_its_peak()
    test_a_kill_whose_series_counts_swap_teaches_its_series_peak_alone()
    test_a_kill_freed_while_a_start_teaches_sizes_its_class_from_the_interim_history()
    test_a_start_teaches_every_kill_of_an_ended_job_and_a_pass_only_its_result()
    test_only_a_kill_of_an_attempt_that_ran_with_what_it_used_is_taught()
    test_a_kill_above_what_its_class_charged_it_keeps_the_class_flat_for_sixteen_runs()
    test_a_kill_a_mebibyte_over_its_charge_by_its_series_or_its_peak_is_a_miss()
    test_a_result_its_hosts_memory_ended_teaches_as_a_retried_kill_does()
    test_a_kill_above_its_charge_is_scored_in_its_kinds_check_3_too()
    print("test_sizes_kill: PASS")
