# =============================================================================
# test_job_sizes.mojo: the history the server teaches after its start
# (`begin`, `Sizes.teach`): the server's own job tables over a store that can
# fail a read and counts the reads made.
#
# The port of crates/js-lease-server/src/job_sizes_tests.rs: the tests
# a_teaching_counts_the_ended_jobs_and_a_failed_read_teaches_none,
# a_start_reads_the_newest_runs_alone_and_the_teaching_reads_every_page,
# a_start_after_a_read_stopped_before_its_last_page_books_a_class_with_runs_at_once,
# a_stop_ends_the_read_before_its_next_page,
# a_restart_reads_no_ended_job_and_books_a_class_as_the_server_before_it,
# a_start_whose_kept_sizes_are_not_read_teaches_them_from_the_ended_jobs and
# no_teaching_begun_teaches_nothing.
#
# Differences from the Rust tests: a start is given a `NoPause` where Rust
# gives `&|_| {}`, and a `RecordedPause` where Rust's closure pushes the wait
# onto a list; the placer is a `JobSizes` and its clock is
# the farm time each call is given. The two tests that place a job through the
# placer's engine (`place_jobs`) place it through `sizes_pass`
# (testing_sizes.mojo), which books the queued job as `sized` says on host `a`
# and writes the sizes, the part of the pass those tests read; they assert the
# same booking. The lines are those of the `JobSizes`'s `PlaceLog`. The
# expected text of a failed read is the text of the error a failed read of the
# store's clock answers, which is the same injected error.
#
# The tests after the seventh are new: they hold the stop handle (`stopper`)
# and the text of `Taught`.
#
# Catches: a start that forgets the history, one that counts a job that ended
# with no usage as taught, a history taught twice, a failed read that stops the
# server, and a failed read the readiness route would report as taught; a start
# that reads the whole history before it listens, and a read that stops at its
# first page; a start whose jobs book the cold size until a read of every ended
# job ends; a stop that waits for the whole history to be read, and a stopped
# read reported as taught; a restart that rebuilds the sizes from the ended
# jobs again; a store that fails one read stopping the start, or leaving every
# class cold.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, ResourceUsage
from js_jobs_suite.interfere import Read
from js_placer import JobSizes
from js_placer.log import PlaceLog
from js_state import ResumeToken
from js_types.sched import FarmTime

from js_server_passes.sizes import Sizes, Taught, begin
from js_server_passes.testing import Tables, tables
from js_server_passes.testing_sizes import (
    measured,
    NoPause,
    RecordedPause,
    naming_nothing,
    on_host_a,
    ran,
    said,
    sizes_pass,
)


def _at(ms: UInt64) -> FarmTime:
    """The placer's farm time `ms` milliseconds from its origin."""
    return FarmTime.from_millis(ms)


def _fresh() -> JobSizes:
    """Sizes of a placer that knows no host, its log capturing the lines."""
    var sizes = JobSizes()
    sizes.log = PlaceLog.capturing_targets()
    return sizes^


def _unmeasured() -> Optional[ResourceUsage]:
    return Optional[ResourceUsage]()


def _usage() -> Optional[ResourceUsage]:
    return Optional[ResourceUsage](measured())


def _injected(r: Tables) raises -> String:
    """The text of the error a failing store answers a read of its clock
    with."""
    r.store[].fail_clock(True)
    var text = String("")
    try:
        _ = r.jobs.now()
    except e:
        text = String(e)
    r.store[].fail_clock(False)
    assert_true(text.byte_length() > 0)
    return text^


def _scans(reads: List[Read], of: String) -> Int:
    """How many of `reads` scan exactly the prefix `of`."""
    var count = 0
    for i in range(len(reads)):
        if reads[i].is_scan() and reads[i].key == of:
            count += 1
    return count


def _numbered(n: Int) -> String:
    """`n` as four digits."""
    var text = String(n)
    while text.byte_length() < 4:
        var joined = String("0") + text
        text = joined^
    return text^


def _learned() -> Booked:
    """What a class with one measured run books a job that names nothing: 750
    millicores and 1 GiB."""
    return Booked.shape(750, UInt64(1) << 30, 0, 0, 0)


def test_a_teaching_counts_the_ended_jobs_and_a_failed_read_teaches_none() raises:
    var r = tables()
    ran(r, "unmeasured", _unmeasured())
    var first = _fresh()
    var sizes = begin(r.jobs, first, _at(0), NoPause())
    assert_equal(sizes.teach(r.jobs, first, _at(0)), Taught.read(0))
    ran(r, "measured", _usage())
    var placer = _fresh()
    var sizes2 = begin(r.jobs, placer, _at(0), NoPause())
    _ = placer.log.taken()
    assert_equal(sizes2.teach(r.jobs, placer, _at(7000)), Taught.read(1))
    assert_equal(
        said(placer.log.taken(), "were taught"),
        " INFO the job sizes were taught the runs of the ended jobs taught=1"
        " pages=1 bridged=2 took_secs=7",
    )
    assert_equal(sizes2.teach(r.jobs, placer, _at(7000)), Taught.Nothing)
    # A begin reads the newest runs and then the live allocations: fail the
    # first read of these.
    _ = r.store[].take_reads()
    var probe_sizes = _fresh()
    _ = begin(r.jobs, probe_sizes, _at(0), NoPause())
    var reads = r.store[].take_reads()
    var newest = -1
    for i in range(len(reads)):
        if reads[i].is_scan() and reads[i].key.startswith("idx/alloc/host/"):
            newest = i
            break
    assert_true(newest >= 0)
    r.store[].fail_read_after(newest)
    var unread = _fresh()
    var none_begun = begin(r.jobs, unread, _at(0), NoPause())
    assert_equal(none_begun.teach(r.jobs, unread, _at(0)), Taught.AllocationsUnread)
    assert_equal(none_begun.teach(r.jobs, unread, _at(0)), Taught.AllocationsUnread)
    var again = _fresh()
    var last = begin(r.jobs, again, _at(0), NoPause())
    r.store[].fail_read_after(1)
    _ = again.log.taken()
    assert_equal(last.teach(r.jobs, again, _at(0)), Taught.EndedUnread)
    assert_equal(Taught.EndedUnread.classes(), 0)
    assert_equal(
        said(again.log.taken(), "were not read"),
        " WARN the ended jobs were not read: the job sizes learn from the jobs"
        " that end from now on error=" + _injected(r) + " pages=0",
    )


def test_a_start_reads_the_newest_runs_alone_and_the_teaching_reads_every_page() raises:
    var r = tables()
    for at in range(1001):
        ran(r, "unmeasured-" + _numbered(at), _unmeasured())
    ran(r, "measured", _usage())
    _ = r.store[].take_reads()
    var placer = _fresh()
    var sizes = begin(r.jobs, placer, _at(0), NoPause())
    var begun = r.store[].take_reads()
    assert_equal(_scans(begun, "job/"), 0)
    assert_equal(_scans(begun, "idx/alloc/freed/"), 2)
    assert_equal(sizes.teach(r.jobs, placer, _at(0)), Taught.read(1))
    var read = r.store[].take_reads()
    assert_equal(_scans(read, "job/"), 0)
    assert_equal(_scans(read, "idx/alloc/freed/"), 2)


def test_a_start_after_a_read_stopped_before_its_last_page_books_a_class_with_runs_at_once() raises:
    var r = tables()
    for at in range(1001):
        ran(r, "unmeasured-" + _numbered(at), _unmeasured())
    ran(r, "measured", _usage())
    var first = _fresh()
    var stopped = begin(r.jobs, first, _at(0), NoPause())
    stopped.stop()
    assert_equal(stopped.teach(r.jobs, first, _at(0)), Taught.Stopped)
    var placer = on_host_a()
    var _sizes = begin(r.jobs, placer, _at(0), NoPause())
    var id = naming_nothing(r.jobs, "next")
    var placed = sizes_pass(r.jobs, placer, _at(0))
    assert_equal(len(placed), 1)
    assert_true(placed[0] == id)
    var booked = r.jobs.get_allocation(id).value().booked
    assert_true(booked == _learned())


def test_a_stop_ends_the_read_before_its_next_page() raises:
    var r = tables()
    ran(r, "measured", _usage())
    var placer = _fresh()
    var sizes = begin(r.jobs, placer, _at(0), NoPause())
    sizes.stop()
    _ = r.store[].take_reads()
    _ = placer.log.taken()
    assert_equal(sizes.teach(r.jobs, placer, _at(0)), Taught.Stopped)
    assert_equal(Taught.Stopped.classes(), 0)
    assert_equal(len(r.store[].take_reads()), 0)
    assert_equal(
        said(placer.log.taken(), "stopped"),
        " INFO the server stopped before the ended jobs were read: their runs"
        " were not taught pages=0",
    )
    assert_equal(sizes.teach(r.jobs, placer, _at(0)), Taught.Nothing)


def test_a_restart_reads_no_ended_job_and_books_a_class_as_the_server_before_it() raises:
    var r = tables()
    for at in range(3):
        ran(r, "measured-" + String(at), _usage())
    var first = on_host_a()
    var taught = begin(r.jobs, first, _at(0), NoPause())
    var before = naming_nothing(r.jobs, "before")
    var placed = sizes_pass(r.jobs, first, _at(0))
    assert_equal(len(placed), 1)
    assert_true(placed[0] == before)
    assert_equal(taught.teach(r.jobs, first, _at(0)), Taught.read(3))
    var rows = len(r.jobs.sizes_rows(Optional[ResumeToken]()).rows)
    r.clock.advance_ns(60_000_000_000)
    var second = on_host_a()
    _ = r.store[].take_reads()
    var sizes = begin(r.jobs, second, _at(0), NoPause())
    var reads = r.store[].take_reads()
    assert_equal(_scans(reads, "idx/alloc/freed/"), 0)
    assert_equal(sizes.teach(r.jobs, second, _at(0)), Taught.Nothing)
    assert_equal(
        said(second.log.taken(), "were loaded"),
        " INFO the job sizes were loaded from the store: the first pass sizes"
        " every job as the last server did summaries="
        + String(rows)
        + " classes=0 unread=0 live=1 writes=true",
    )
    var after = naming_nothing(r.jobs, "after")
    var next = sizes_pass(r.jobs, second, _at(0))
    assert_equal(len(next), 1)
    assert_true(next[0] == after)
    assert_true(r.jobs.get_allocation(before).value().booked == _learned())
    assert_true(
        r.jobs.get_allocation(after).value().booked
        == r.jobs.get_allocation(before).value().booked
    )


def test_a_start_whose_kept_sizes_are_not_read_teaches_them_from_the_ended_jobs() raises:
    var r = tables()
    ran(r, "measured", _usage())
    var placer = _fresh()
    _ = placer.log.taken()
    r.store[].fail_read_after(0)
    var paused = RecordedPause()
    var sizes = begin(r.jobs, placer, _at(0), paused.copy())
    assert_equal(
        len(paused.waits()), 0, "a failure that is not busy is not read again"
    )
    assert_equal(
        said(placer.log.taken(), "were not read"),
        " WARN the job sizes kept in the store were not read: they are taught"
        " from the ended jobs error=" + _injected(r),
    )
    assert_equal(sizes.teach(r.jobs, placer, _at(0)), Taught.read(1))


def test_no_teaching_begun_teaches_nothing() raises:
    var r = tables()
    var placer = _fresh()
    var none = Sizes()
    assert_equal(none.teach(r.jobs, placer, _at(0)), Taught.Nothing)
    assert_equal(Taught.Nothing.classes(), 0)
    assert_equal(Taught.AllocationsUnread.classes(), 0)
    assert_equal(Taught.read(3).classes(), 3)


def test_a_stop_handle_ends_the_read_as_the_sizes_stop_does() raises:
    var r = tables()
    ran(r, "measured", _usage())
    var placer = _fresh()
    var sizes = begin(r.jobs, placer, _at(0), NoPause())
    var stopper = sizes.stopper()
    var copy = stopper.copy()
    copy.stop()
    assert_equal(sizes.teach(r.jobs, placer, _at(0)), Taught.Stopped)


def test_a_taught_writes_its_variant() raises:
    assert_equal(String(Taught.Nothing), "Nothing")
    assert_equal(String(Taught.AllocationsUnread), "AllocationsUnread")
    assert_equal(String(Taught.EndedUnread), "EndedUnread")
    assert_equal(String(Taught.Stopped), "Stopped")
    assert_equal(String(Taught.read(2)), "Read { classes: 2 }")
    assert_true(Taught.read(2) != Taught.read(3))
    assert_false(Taught.read(2) != Taught.read(2))


def main() raises:
    test_a_teaching_counts_the_ended_jobs_and_a_failed_read_teaches_none()
    test_a_start_reads_the_newest_runs_alone_and_the_teaching_reads_every_page()
    test_a_start_after_a_read_stopped_before_its_last_page_books_a_class_with_runs_at_once()
    test_a_stop_ends_the_read_before_its_next_page()
    test_a_restart_reads_no_ended_job_and_books_a_class_as_the_server_before_it()
    test_a_start_whose_kept_sizes_are_not_read_teaches_them_from_the_ended_jobs()
    test_no_teaching_begun_teaches_nothing()
    test_a_stop_handle_ends_the_read_as_the_sizes_stop_does()
    test_a_taught_writes_its_variant()
    print("test_job_sizes: PASS")
