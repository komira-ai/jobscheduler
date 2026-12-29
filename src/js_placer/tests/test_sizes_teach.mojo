# =============================================================================
# test_sizes_teach.mojo: a teaching of the ended jobs read after the passes began
# (`begin_teaching`, `read_page`, `teach`): what its start reads, the history it
# leaves once taught, and a teaching whose read fails. The job tables on the
# in-memory fake, every clock the test's; the reads are counted at the store,
# never timed.
#
# Ported from crates/js-sched-placer/src/sizes_teach_tests.rs (the first six of
# its thirteen tests; the other seven are in test_sizes_teach_more.mojo, none
# is left out).
#
# Differences from the Rust code:
#   - The Rust tests drive a `SchedPlacer`; here each server is a `JobSizes`.
#     `_placer()` is Rust's `placer()` (the cold size of the module's tests, no
#     bounds known until a pass); `_pass` is Rust's `pass`: the bounds of the host
#     `a` are set, as the walk of a pass sets them, and then `sizes_pass` runs
#     (learn the freed runs, size and place the queued jobs, write the sizes).
#     The placer's own clock stands at 0 in every test, as in Rust.
#   - `history`, `live`, `taught_first`, `read_through` and `held_history` are
#     helpers of `testing_stored` (the Rust helpers of this file, shared by both
#     halves of it); `farm` is this file's own.
#   - `runs` takes the end every run has as a value, where Rust took a closure
#     that made one.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    AllocationRecord,
    Booked,
    EndReason,
    JobEnd,
    Output,
    SizedFrom,
)
from js_placer.testing_store import Read
from js_sizing import Bounds
from js_types import JobId

from js_placer import (
    JobSizes,
    Teaching,
    begin_teaching,
    day_of,
    freed,
    observe,
    set_bounds,
    sized_from,
    teach,
)
from js_placer.sizes_observe_on import freed_run
from js_placer.sizes_teach_on import read_page
from js_placer.testing import Tables, at
from js_placer.testing_sizes import (
    GIB,
    MIB,
    MODULE_COLD,
    allocation,
    bounds,
    booked,
    exited,
    finish_at,
    runs,
    sizes_pass,
    submit,
)
from js_placer.testing_stored import (
    held_history,
    history,
    live,
    read_through,
    summaries,
    taught_first,
)

comptime SECOND_NS: UInt64 = 1_000_000_000


def _placer() -> JobSizes:
    """Sizes of the cold size of this module's tests, with no host known: the
    bounds come with a pass."""
    return JobSizes.with_cold(MODULE_COLD)


def _pass(mut tables: Tables, mut sizes: JobSizes) raises -> List[JobId]:
    """One pass of `sizes` over `tables` with the host `a` open: its bounds are
    set as the walk sets them, and the jobs it placed are answered."""
    set_bounds(sizes, Optional[Bounds](bounds()))
    return sizes_pass(tables, sizes, at(0))


struct _Begun(Movable):
    """What a begin of no page read, and what the next job of `build` booked."""

    var reads: List[Read]
    var sized: Booked

    def __init__(out self, var reads: List[Read], sized: Booked):
        self.reads = reads^
        self.sized = sized


def _begun(fillers: Int) raises -> _Begun:
    """A start over a history of `fillers` cancelled jobs besides the eight
    ended runs, a begin of no page, and a pass that books the next job."""
    var tables = Tables()
    _ = history(tables, fillers)
    live(tables, "live", "build")
    var sizes = _placer()
    _ = tables.store[].take_reads()
    var _teaching = begin_teaching(tables.jobs, sizes, at(0), 0)
    var reads = tables.store[].take_reads()
    submit(tables, "next", "build")
    _ = _pass(tables, sizes)
    return _Begun(reads^, allocation(tables, "next"))


# Asserts that a begin of no page of the newest runs reads the live allocations alone: the same
# reads, key for key, over a store of 8 ended jobs and over one of 1008, and none of a job's
# row or of the job table, and that it teaches nothing (a job sized then books the cold size).
# Catches a start whose reads grow with the history the store keeps, which is what held a
# server's start for the minutes its reads of every ended job took.
def test_a_begun_teaching_reads_the_live_allocations_alone_whatever_the_history() raises:
    var few = _begun(0)
    var many = _begun(1000)
    assert_true(few.reads == many.reads, "the same reads whatever the history")
    var table_free = True
    for i in range(len(few.reads)):
        if few.reads[i].is_get():
            if few.reads[i].key.startswith("job/"):
                table_free = False
        else:
            if few.reads[i].key.startswith("job/") or few.reads[i].key.startswith("alloc/"):
                table_free = False
    assert_true(table_free, "no job row and no table scan")
    assert_true(
        Read.get("alloc/live") in few.reads, "the live allocation is read"
    )
    assert_true(few.sized == booked(2000, 4 * GIB), "nothing taught yet: cold")


struct _Farm(Movable):
    """What a farm left: the history held, the CPU and memory each job placed
    was booked, in order, and the pages the teaching read."""

    var history: String
    var cpu: List[UInt64]
    var memory: List[UInt64]
    var pages: Int

    def __init__(out self, var history: String, pages: Int):
        self.history = history^
        self.cpu = List[UInt64]()
        self.memory = List[UInt64]()
        self.pages = pages


def _placed(tables: Tables, id: String, mut farm: _Farm) raises:
    """Adds what the allocation of `id` booked to `farm`."""
    var booking = allocation(tables, id)
    assert_false(booking.is_whole_host(), "a share is booked as a share")
    farm.cpu.append(booking.cpu_millis)
    farm.memory.append(booking.memory_bytes)


# A start over `history` with 1000 fillers and a job live, then the passes of a farm: a job
# of `build` placed, the live job and it freed, a job of `link` placed and freed with no pass
# between, and a job of each class placed after, one pass each. When `first`, the start
# teaches every ended job before the first pass (`taught_first`); else it begins a teaching and the
# teaching is read and taught after the passes have freed those jobs. Answers the history once
# taught, what each job placed was booked, in order, and the pages the teaching read (0 when
# `first`).
def _farm(first: Bool) raises -> _Farm:
    var tables = Tables()
    var ended = history(tables, 1000)
    live(tables, "live", "build")
    var sizes = _placer()
    var teaching = Optional[Teaching]()
    if first:
        assert_equal(taught_first(sizes, tables, ended), 8)
    else:
        teaching = Optional[Teaching](begin_teaching(tables.jobs, sizes, at(0), 0))
    submit(tables, "next", "build")
    assert_equal(len(_pass(tables, sizes)), 1)
    finish_at(tables, "live", 3 * GIB)
    finish_at(tables, "next", 6 * GIB)
    submit(tables, "late", "link")
    assert_equal(len(_pass(tables, sizes)), 1, "frees live and next")
    finish_at(tables, "late", 7 * GIB)
    var pages = 0
    if teaching:
        pages = read_through(teaching.value(), tables.jobs, sizes)
        assert_false(read_page(teaching.value(), tables.jobs, sizes))
        _ = tables.store[].take_reads()
        assert_false(read_page(teaching.value(), tables.jobs, sizes))
        assert_equal(
            len(tables.store[].take_reads()), 0, "read through: reads none"
        )
    var taught = 8
    if teaching:
        taught = teach(sizes, teaching.take(), at(0))
    assert_equal(taught, 8, "the eight ended runs of the history with a sample")
    submit(tables, "after-build", "build")
    assert_equal(len(_pass(tables, sizes)), 1, "frees late")
    finish_at(tables, "after-build", 2 * GIB)
    submit(tables, "after-link", "link")
    assert_equal(len(_pass(tables, sizes)), 1)
    var farm = _Farm(held_history(sizes), pages)
    _placed(tables, "next", farm)
    _placed(tables, "late", farm)
    _placed(tables, "after-build", farm)
    _placed(tables, "after-link", farm)
    return farm^


# Asserts that a teaching read and taught after the passes leaves the history, in full, that a
# start which taught every ended job before its first pass leaves (the same summaries, the
# same live allocations, nothing held), and books the jobs placed after it the same; that its
# read pages through every job (two pages for 1000 fillers and the rest); and that a job
# placed while it is read, before any run was freed, books its cold size, where the other
# start booked it from the history. The live job at its start, a job placed and freed during
# it, and one freed after the last pass before it is taught are each taught once, after the
# ended jobs. Catches a run taught twice (by the read and by a pass), one lost between the
# read and the passes, and held runs taught before the ended jobs, each of which changes the
# history.
def test_a_teaching_taught_after_the_passes_leaves_the_history_of_one_taught_first() raises:
    var first = _farm(True)
    var later = _farm(False)
    assert_equal(later.history, first.history)
    assert_equal(later.pages, 2)
    for i in range(2, 4):
        assert_equal(later.cpu[i], first.cpu[i], "after it: the same")
        assert_equal(later.memory[i], first.memory[i], "after it: the same")
    assert_equal(first.cpu[0], 3000, "from the history")
    assert_equal(first.memory[0], 11 * 256 * MIB, "from the history")
    assert_equal(later.cpu[0], 2000, "none freed yet: cold")
    assert_equal(later.memory[0], 4 * GIB, "none freed yet: cold")


def _from(tables: Tables, sizes: JobSizes, id: String) raises -> Optional[SizedFrom]:
    """What sized the job `id`, as the sizes read it now."""
    var found = tables.jobs.get_job(JobId.parse(id))
    assert_true(Bool(found), "the job is held")
    return sized_from(sizes, found.value(), day_of(at(0)))


# Asserts that a job placed while a teaching is read books from the runs the passes freed since
# it began, not the cold size: a job of `build` books the one 3 GiB run of its class freed
# meanwhile (three cores and 3.75 GiB), a job of `test`, a class with no run, books that run as
# its client's typical run, and a job cancelled before it started, freed meanwhile, teaches
# nothing (the job placed after it alone still books cold). The four 2 GiB runs of `build` the
# store holds are not read yet and size nothing. Once taught, the history is the one a placer
# taught the four ended runs and then that run holds. Catches a start whose jobs book the cold
# size for as long as its read of the ended jobs takes, which on a farm keeping seven days of
# jobs is every job placed in the minutes after each start.
def test_a_job_placed_while_a_teaching_is_read_books_from_the_runs_freed_since_it_began() raises:
    var tables = Tables()
    var build = exited(0, 2 * GIB, 30 * SECOND_NS)
    var built = runs(tables, "build", 4, "build", booked(2000, 4 * GIB), build)
    var sizes = _placer()
    var teaching = begin_teaching(tables.jobs, sizes, at(0), 0)
    submit(tables, "cancelled", "build")
    assert_equal(len(_pass(tables, sizes)), 1)
    var end = JobEnd.cancelled(Optional[Int32](), Output())
    _ = tables.jobs.end_and_free(JobId.parse("cancelled"), end^, EndReason.Cancelled)
    submit(tables, "first", "build")
    assert_equal(len(_pass(tables, sizes)), 1, "frees the cancelled job")
    assert_true(allocation(tables, "first") == booked(2000, 4 * GIB), "cold")
    finish_at(tables, "first", 3 * GIB)
    _ = _pass(tables, sizes)
    submit(tables, "again", "build")
    submit(tables, "other", "test")
    assert_equal(len(_pass(tables, sizes)), 2)
    var learned = booked(3000, 15 * 256 * MIB)
    assert_true(allocation(tables, "again") == learned, "its class's run")
    assert_true(allocation(tables, "other") == learned, "its client's run")
    var again = _from(tables, sizes, "again")
    var other = _from(tables, sizes, "other")
    assert_true(Bool(again) and again.value() == SizedFrom.Class)
    assert_true(Bool(other) and other.value() == SizedFrom.Fallback)
    _ = read_through(teaching, tables.jobs, sizes)
    assert_equal(teach(sizes, teaching^, at(0)), 4)
    var found = tables.jobs.get_job(JobId.parse("first"))
    assert_true(Bool(found), "the first job is held")
    var first = found.take()
    var reference = _placer()
    set_bounds(reference, sizes.bounds.copy())
    for i in range(len(built)):
        _ = observe(reference, built[i], booked(2000, 4 * GIB))
    _ = observe(reference, first, booked(2000, 4 * GIB))
    assert_equal(summaries(sizes), summaries(reference))


# Asserts that the runs freed while a teaching is read and before any host is known teach the
# interim history once the first pass knows one, judged against it: a 20 GiB peak of `build`,
# above the 16 GiB host, teaches no memory (as the history discards it), and a 3 GiB peak of
# `link` teaches its class and its client. The next job of `link` books its run (three cores
# and 3.75 GiB) and the next of `build` books that run as its client's, not the cold size and
# not the whole host. Catches runs freed before the first host that never reach the interim
# history, and a run judged against no host at all.
def test_the_runs_freed_before_any_host_is_known_teach_the_interim_history_once_one_is() raises:
    var tables = Tables()
    var sizes = _placer()
    var _teaching = begin_teaching(tables.jobs, sizes, at(0), 0)
    var ids = List[String]("big", "small")
    var classes = List[String]("build", "link")
    var peaks = List[UInt64](20 * GIB, 3 * GIB)
    for i in range(len(ids)):
        live(tables, ids[i], classes[i])
        finish_at(tables, ids[i], peaks[i])
        var found = tables.jobs.get_job(JobId.parse(ids[i]))
        assert_true(Bool(found), "the job is held")
        assert_false(Bool(sizes.bounds), "no pass yet")
        freed_run(sizes, found.take(), booked(2000, 4 * GIB))
    submit(tables, "next-build", "build")
    submit(tables, "next-link", "link")
    assert_equal(len(_pass(tables, sizes)), 2)
    var learned = booked(3000, 15 * 256 * MIB)
    assert_true(allocation(tables, "next-link") == learned, "its own run")
    assert_true(allocation(tables, "next-build") == learned, "its client's")


# Asserts that a teaching whose read fails teaches none of the ended jobs it read and still
# teaches the run a pass freed while it was begun: the next job of the class books from that
# run alone (three cores and 7.5 GiB for a 6 GiB peak), not from the four 2 GiB runs of the
# history; and that a pass frees and teaches at once from then on. Catches a failed read that
# teaches a part of the history, one that drops the held runs, and passes that keep holding
# runs once the teaching is given up.
def test_a_teaching_whose_read_fails_teaches_the_held_runs_alone() raises:
    var tables = Tables()
    var build = exited(0, 2 * GIB, 30 * SECOND_NS)
    _ = runs(tables, "build", 4, "build", booked(2000, 4 * GIB), build)
    var sizes = _placer()
    var teaching = begin_teaching(tables.jobs, sizes, at(0), 0)
    submit(tables, "next", "build")
    _ = _pass(tables, sizes)
    finish_at(tables, "next", 6 * GIB)
    _ = _pass(tables, sizes)
    tables.store[].fail_read_after(1)
    var failed = False
    try:
        _ = read_page(teaching, tables.jobs, sizes)
    except:
        failed = True
    assert_true(failed, "the read fails")
    assert_equal(teaching.pages(), 0)
    assert_equal(teach(sizes, teaching^, at(0)), 0)
    submit(tables, "after", "build")
    _ = _pass(tables, sizes)
    assert_true(allocation(tables, "after") == booked(3000, 30 * 256 * MIB))
    finish_at(tables, "after", 10 * GIB)
    submit(tables, "then", "build")
    _ = _pass(tables, sizes)
    assert_true(
        allocation(tables, "then") == booked(3000, 49 * 256 * MIB),
        "a 10 GiB peak taught by the pass that freed it",
    )


# Asserts that a job a pass named freed while the teaching was begun, whose run the pass had
# not yet handed over when its page was read (the pass reads the job between the two,
# outside the engine's lock), is taught once: by the pass, after the ended jobs, as a server
# that taught first teaches it; the read, which found it freed, leaves it out. Catches the run
# taught by the read and again by the pass.
def test_a_job_named_freed_as_the_teaching_is_taught_is_taught_once() raises:
    var tables = Tables()
    var ended = history(tables, 0)
    live(tables, "live", "build")
    var reference = _placer()
    _ = taught_first(reference, tables, ended)
    var sizes = _placer()
    var teaching = begin_teaching(tables.jobs, sizes, at(0), 0)
    finish_at(tables, "live", 3 * GIB)
    var live_id = JobId.parse("live")
    var found = tables.jobs.get_job(live_id)
    assert_true(Bool(found), "the live job is held")
    var record = found.take()
    var named = freed(reference, List[AllocationRecord]())
    assert_equal(len(named), 1)
    assert_true(named[0].job == live_id and named[0].booked == booked(2000, 4 * GIB))
    named = freed(sizes, List[AllocationRecord]())
    assert_equal(len(named), 1)
    assert_true(named[0].job == live_id and named[0].booked == booked(2000, 4 * GIB))
    assert_equal(read_through(teaching, tables.jobs, sizes), 1)
    assert_equal(teach(sizes, teaching^, at(0)), 8)
    freed_run(reference, record.copy(), booked(2000, 4 * GIB))
    freed_run(sizes, record^, booked(2000, 4 * GIB))
    assert_equal(held_history(sizes), held_history(reference))


def main() raises:
    test_a_begun_teaching_reads_the_live_allocations_alone_whatever_the_history()
    test_a_teaching_taught_after_the_passes_leaves_the_history_of_one_taught_first()
    test_a_job_placed_while_a_teaching_is_read_books_from_the_runs_freed_since_it_began()
    test_the_runs_freed_before_any_host_is_known_teach_the_interim_history_once_one_is()
    test_a_teaching_whose_read_fails_teaches_the_held_runs_alone()
    test_a_job_named_freed_as_the_teaching_is_taught_is_taught_once()
    print("test_sizes_teach: PASS")
