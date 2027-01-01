# =============================================================================
# test_job_sizes_placed.mojo: the history the server teaches after its start
# (`begin`) read by the placer's own engine when it places a job: the queued job
# is placed by `place_jobs`, over a `SchedPlacer`, not by the stand-in pass of
# `testing_sizes.sizes_pass`.
#
# The port of the three tests of crates/js-lease-server/src/job_sizes_tests.rs
# that place a job through the placer's engine:
# a_start_after_a_read_stopped_before_its_last_page_books_a_class_with_runs_at_once,
# a_restart_reads_no_ended_job_and_books_a_class_as_the_server_before_it and
# a_start_whose_kept_sizes_are_not_read_teaches_them_from_the_ended_jobs. The
# tests of the same names of test_job_sizes.mojo keep the stand-in pass, whose
# bookings they assert as these assert the placer's.
#
# Differences from the Rust tests: a start is given a `NoPause` where Rust
# gives `&|_| {}`, and a `RecordedPause` where Rust's closure pushes the wait
# onto a list; the engine is reached through its guard
# (`SchedPlacer.engine`, let go with `release`); the lines read are those of the
# log of the engine's sizes (`PlaceLog.capturing_targets`).
#
# Catches: a start whose jobs book the cold size until a read of every ended
# job ends; a restart that rebuilds the sizes from the ended jobs again; a store
# that fails one read stopping the start, or leaving every class cold.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, IdSource, JobStore, ResourceUsage
from js_state import Store
from js_placer.log import PlaceLog
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs
from js_placer.pass_sinks import NoStarts
from clock import ManualClock
from js_state import ResumeToken

from js_server_passes.sizes import Pause, Sizes, Taught, begin
from js_server_passes.testing import tables
from js_server_passes.testing_place import NoMetrics, clock, open, placer_on
from js_server_passes.testing_sizes import NoPause, RecordedPause, measured, naming_nothing, ran, said


def _learned() -> Booked:
    return Booked.shape(750, UInt64(1) << 30, 0, 0, 0)


def _begin[S: Store, I: IdSource, P: Pause](jobs: JobStore[S, I], placer: SchedPlacer[ManualClock], pause: P) raises -> Sizes:
    var `guard` = placer.engine()
    `guard`.cell[].engine.sizes.log = PlaceLog.capturing_targets()
    var sizes = begin(jobs, `guard`.cell[].engine.sizes, placer.now(), pause)
    `guard`.release()
    return sizes^


def _lines(placer: SchedPlacer[ManualClock]) -> List[String]:
    var `guard` = placer.engine()
    var taken = `guard`.cell[].engine.sizes.log.taken()
    `guard`.release()
    return taken^


def _a() -> List[String]:
    var out = List[String]()
    out.append("a")
    return out^


def test_a_start_after_a_read_stopped_before_its_last_page_books_a_class_with_runs_at_once() raises:
    var r = tables()
    for at in range(1001):
        var text = String(at)
        while text.byte_length() < 4:
            var joined = String("0") + text
            text = joined^
        ran(r, "unmeasured-" + text, Optional[ResourceUsage]())
    ran(r, "measured", Optional[ResourceUsage](measured()))
    var first = placer_on(clock(), _a())
    var stopped = _begin(r.jobs, first, NoPause())
    stopped.stop()
    var `guard` = first.engine()
    var taught = stopped.teach(r.jobs, `guard`.cell[].engine.sizes, first.now())
    `guard`.release()
    assert_equal(taught, Taught.Stopped)
    var placer = placer_on(clock(), _a())
    _ = _begin(r.jobs, placer, NoPause())
    var id = naming_nothing(r.jobs, "next")
    var placed = place_jobs(placer, r.jobs, open(_a()), NoStarts(), NoMetrics())
    assert_equal(len(placed), 1)
    assert_true(placed[0] == id)
    assert_true(r.jobs.get_allocation(id).value().booked == _learned())


def test_a_restart_reads_no_ended_job_and_books_a_class_as_the_server_before_it() raises:
    var r = tables()
    for at in range(3):
        ran(r, "measured-" + String(at), Optional[ResourceUsage](measured()))
    var first = placer_on(clock(), _a())
    var taught = _begin(r.jobs, first, NoPause())
    var before = naming_nothing(r.jobs, "before")
    var placed = place_jobs(first, r.jobs, open(_a()), NoStarts(), NoMetrics())
    assert_equal(len(placed), 1)
    assert_true(placed[0] == before)
    var `guard` = first.engine()
    assert_equal(taught.teach(r.jobs, `guard`.cell[].engine.sizes, first.now()), Taught.read(3))
    `guard`.release()
    var rows = len(r.jobs.sizes_rows(Optional[ResumeToken]()).rows)
    r.clock.advance_ns(60_000_000_000)
    var second = placer_on(clock(), _a())
    _ = r.store[].take_reads()
    var sizes = _begin(r.jobs, second, NoPause())
    var reads = r.store[].take_reads()
    for read in reads:
        assert_true(not (read.is_scan() and read.key == "idx/alloc/freed/"), "no ended job read")
    var again = second.engine()
    assert_equal(sizes.teach(r.jobs, again.cell[].engine.sizes, second.now()), Taught.Nothing)
    again.release()
    assert_equal(
        said(_lines(second), "were loaded"),
        " INFO the job sizes were loaded from the store: the first pass sizes"
        " every job as the last server did summaries="
        + String(rows)
        + " classes=0 unread=0 live=1 writes=true",
    )
    var after = naming_nothing(r.jobs, "after")
    var next = place_jobs(second, r.jobs, open(_a()), NoStarts(), NoMetrics())
    assert_equal(len(next), 1)
    assert_true(next[0] == after)
    assert_true(r.jobs.get_allocation(before).value().booked == _learned())
    assert_true(r.jobs.get_allocation(after).value().booked == r.jobs.get_allocation(before).value().booked)


def test_a_start_whose_kept_sizes_are_not_read_teaches_them_from_the_ended_jobs() raises:
    var r = tables()
    ran(r, "measured", Optional[ResourceUsage](measured()))
    var placer = placer_on(clock(), _a())
    r.store[].fail_read_after(0)
    var paused = RecordedPause()
    var sizes = _begin(r.jobs, placer, paused.copy())
    assert_equal(len(paused.waits()), 0, "a failure that is not busy is not read again")
    var lines = _lines(placer)
    r.store[].fail_clock(True)
    var injected = String("")
    try:
        _ = r.jobs.now()
    except e:
        injected = String(e)
    r.store[].fail_clock(False)
    assert_equal(
        said(lines, "were not read"),
        " WARN the job sizes kept in the store were not read: they are taught"
        " from the ended jobs error=" + injected,
    )
    var `guard` = placer.engine()
    assert_equal(sizes.teach(r.jobs, `guard`.cell[].engine.sizes, placer.now()), Taught.read(1))
    `guard`.release()


def main() raises:
    test_a_start_after_a_read_stopped_before_its_last_page_books_a_class_with_runs_at_once()
    test_a_restart_reads_no_ended_job_and_books_a_class_as_the_server_before_it()
    test_a_start_whose_kept_sizes_are_not_read_teaches_them_from_the_ended_jobs()
    print("test_job_sizes_placed: PASS")
