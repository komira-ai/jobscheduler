# =============================================================================
# live_list.mojo: the list of the jobs that have not ended
# (`JobStore.list_live_jobs`): the pages a walk of the table filtered to those
# jobs gives, read through the index without a read of an ended row, the row
# judged and not its entry, and tokens of either list read by the other.
#
# The port of crates/js-jobs/src/suite/live_list.rs.
#
# Differences from the Rust code:
# - A failed assertion raises `Error("<name>: <what>")`; a refused store call
#   raises `Error("<name>: <what>: <error>")`. A Rust assertion whose message
#   is the check's name alone has an empty `<what>`.
# - Rust's `NonZeroUsize` limit is an `Int` of at least 1; `NonZeroUsize::MAX`
#   is `LARGEST`, a limit far above the table's size (the store clamps a page
#   to `MAX_PAGE`, as Rust does).
# - Rust's `scanned` answers a tuple; here it is `_Scan`.
# - The reads a page makes are compared as `List[Read]` with `_list_eq`.
# =============================================================================

from js_jobs._eq import _list_eq
from js_jobs._ordered import OrderedMap
from js_jobs.codec.core import FORMAT
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.error import JobStoreError
from js_jobs.ids import ClientName
from js_jobs.keys import ACTIVE, UNREAD_JOB
from js_jobs.keys import active as active_key
from js_jobs.keys import job as job_key
from js_jobs.states import JobState
from js_jobs.store.jobs import JobPage
from js_jobs.store.live import LiveFilter
from js_state import Cond, ResumeToken, Txn
from js_state_conformance import Backend

from .fixtures import cancelled, exited
from .harness import Rig, rig as open_rig
from .interfere import Read
from .jobs_ops import (
    commit_past,
    end_ok,
    expect_error,
    expect_strings,
    job_bytes,
    move_ok,
    read_job,
)
from .say import check, fail

# A limit above any table the checks build (Rust's `NonZeroUsize::MAX`).
comptime LARGEST: Int = 1 << 62


def _live_page[
    B: Backend
](
    rig: Rig[B],
    name: String,
    after: Optional[ResumeToken],
    limit: Int,
    filter: LiveFilter,
    what: String,
) raises -> JobPage:
    """A page of the live list; a refusal raises `what`."""
    try:
        return rig.jobs.list_live_jobs(after, limit, filter)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def _live_err[
    B: Backend
](rig: Rig[B], limit: Int) -> Optional[JobStoreError]:
    """The error of a page of the live list, or nothing."""
    try:
        _ = rig.jobs.list_live_jobs(
            Optional[ResumeToken](), limit, LiveFilter()
        )
        return None
    except e:
        return Optional[JobStoreError](e^)


def _walk[
    B: Backend
](
    rig: Rig[B], name: String, after: Optional[ResumeToken], limit: Int
) raises -> List[JobPage]:
    """Every page of the live list from `after`, `limit` jobs to a page."""
    var pages = List[JobPage]()
    var token = after.copy()
    while True:
        var page = _live_page(
            rig, name, token, limit, LiveFilter(), "a page of live jobs"
        )
        token = page.resume.copy()
        var last = token is None
        pages.append(page^)
        if last:
            return pages^


def _ids(pages: List[JobPage]) -> List[String]:
    """The ids of the jobs of `pages`, in order."""
    var out = List[String]()
    for p in range(len(pages)):
        for j in range(len(pages[p].jobs)):
            out.append(pages[p].jobs[j].id.as_str())
    return out^


def _page_ids(page: JobPage) -> List[String]:
    """The ids of the jobs of one page, in order."""
    var out = List[String]()
    for j in range(len(page.jobs)):
        out.append(page.jobs[j].id.as_str())
    return out^


def _skipped(pages: List[JobPage]) -> List[String]:
    """The keys `pages` skipped, in order."""
    var out = List[String]()
    for p in range(len(pages)):
        for k in range(len(pages[p].skipped)):
            out.append(pages[p].skipped[k].copy())
    return out^


@fieldwise_init
struct _Scan(Copyable, Movable):
    """What a walk of the whole table found: the ids of its jobs that have not
    ended and the keys of the rows it skipped."""

    # The ids of the jobs that have not ended, in order.
    var live: List[String]
    # The keys of the rows skipped, in order.
    var skipped: List[String]


def _scanned[B: Backend](rig: Rig[B], name: String) raises -> _Scan:
    """The jobs of a walk of the whole table, one row to a page, that have not
    ended, and the rows it skipped: what the live list must answer."""
    var live = List[String]()
    var skipped = List[String]()
    var token = Optional[ResumeToken]()
    while True:
        var page: JobPage
        try:
            page = rig.jobs.list_jobs(Optional[JobState](), token, 1)
        except e:
            raise Error(name + ": a page of the table: " + String(e))
        for j in range(len(page.jobs)):
            if not page.jobs[j].state.is_ended():
                live.append(page.jobs[j].id.as_str())
        for k in range(len(page.skipped)):
            skipped.append(page.skipped[k].copy())
        if page.resume is None:
            return _Scan(live^, skipped^)
        token = page.resume.copy()


def _later_row() -> List[UInt8]:
    """The one byte of a row a later build wrote."""
    var row = List[UInt8]()
    row.append(LATER_FORMAT)
    return row^


def _mixed[B: Backend](rig: Rig[B], name: String) raises:
    """A table of jobs in every live state with ended jobs between them and
    rows a later build wrote (one of a live job, one of an ended job, both read
    through the space of rows this build cannot read), in id order:

    `a-queued`, `b-ended`, `c-placed`, `d-later`, `e-ended`, `f-running`,
    `g-ended`, `h-later`, `i-queued`, `j-ended`, `k-starting`.
    """
    _ = rig.queue("a-queued")
    var ended = rig.queue("b-ended")
    _ = end_ok(rig, name, "ends", ended, cancelled())
    _ = rig.placed("c-placed")
    ended = rig.running("e-ended")
    _ = end_ok(rig, name, "ends", ended, exited(0))
    _ = rig.running("f-running")
    ended = rig.queue("g-ended")
    _ = end_ok(rig, name, "ends", ended, cancelled())
    _ = rig.queue("i-queued")
    ended = rig.queue("j-ended")
    _ = end_ok(rig, name, "ends", ended, cancelled())
    var starting = rig.placed("k-starting")
    _ = move_ok(
        rig, name, "placed to starting", starting, JobState.Placed, JobState.Starting
    )
    rig.put_raw("job/d-later", _later_row())
    rig.put_raw("job/h-later", _later_row())


def _live_names() -> List[String]:
    """The ids of the jobs `_mixed` leaves that have not ended."""
    var out = List[String]()
    out.append("a-queued")
    out.append("c-placed")
    out.append("f-running")
    out.append("i-queued")
    out.append("k-starting")
    return out^


def _from_key[
    B: Backend
](rig: Rig[B], name: String, key: String) raises -> List[String]:
    """The ids of a walk of the live list at two jobs a page that resumes after
    `key`."""
    return _ids(
        _walk(rig, name, Optional[ResumeToken](ResumeToken.after(key)), 2)
    )


def list_live_jobs_pages_as_the_table_filtered_to_live_jobs[
    B: Backend
](backend: B) raises:
    """Over `_mixed`, the live list's walk at every page size from one to past
    the table's size (and at the largest) lists the jobs that have not ended,
    in id order, each once, and skips the two rows a later build wrote, as a
    walk of the whole table filtered to those jobs does; a page is never larger
    than its limit; a page holding every live entry is the last; the walk from
    a token of the table's list (the key of an ended row, the bare table
    prefix, a key before the table, a key past it) resumes where the table's
    would; and a list filtered by a label no job carries lists no job and still
    skips (and so names) the two rows a later build wrote, whose labels it
    cannot read. Catches a job lost or listed twice where the two index spaces
    meet, an ended job listed, a token that skips or repeats an entry, a next
    page after the last entry, a token read in the wrong space, and a filter
    that drops a row it cannot read without a word."""
    var name = String("list_live_jobs_pages_as_the_table_filtered_to_live_jobs")
    var rig = open_rig(backend)
    var empty = _live_page(
        rig, name, Optional[ResumeToken](), 5, LiveFilter(), "a page"
    )
    check(
        len(empty.jobs) == 0 and len(empty.skipped) == 0 and empty.resume is None,
        name,
        "an empty table is not one empty page",
    )
    _mixed(rig, name)
    var scan = _scanned(rig, name)
    var live = scan.live.copy()
    var later = scan.skipped.copy()
    expect_strings(
        live,
        _live_names(),
        name,
        "the table does not hold the live jobs the check expects",
    )
    var later_keys = List[String]()
    later_keys.append("job/d-later")
    later_keys.append("job/h-later")
    expect_strings(later, later_keys, name, "")
    for size in range(1, 10):
        var pages = _walk(rig, name, Optional[ResumeToken](), size)
        expect_strings(_ids(pages), live, name, "page size " + String(size))
        expect_strings(
            _skipped(pages), later, name, "page size " + String(size)
        )
        var largest = 0
        for p in range(len(pages)):
            var held = len(pages[p].jobs) + len(pages[p].skipped)
            if held > largest:
                largest = held
        check(largest <= size, name, "page size " + String(size))
    var one = _live_page(
        rig, name, Optional[ResumeToken](), 7, LiveFilter(), "a page"
    )
    check(
        len(one.jobs) == 5 and one.resume is None,
        name,
        "a page of every live entry is not the last",
    )
    var short = _live_page(
        rig, name, Optional[ResumeToken](), 6, LiveFilter(), "a page"
    )
    check(
        short.resume is not None and short.resume.value().key() == "job/i-queued",
        name,
        "a page one entry short does not resume after its last entry",
    )
    var all = _walk(rig, name, Optional[ResumeToken](), LARGEST)
    check(len(all) == 1, name, "")
    expect_strings(_ids(all), live, name, "")
    var labels = OrderedMap[String, String]()
    _ = labels.insert(String("absent"), String("x"))
    var none_labelled = LiveFilter(labels^, Optional[ClientName]())
    var filtered = _live_page(
        rig,
        name,
        Optional[ResumeToken](),
        100,
        none_labelled,
        "a filtered page",
    )
    check(
        len(filtered.jobs) == 0 and filtered.resume is None,
        name,
        "a filter does not pass over a row whose labels it cannot read",
    )
    expect_strings(
        filtered.skipped,
        later,
        name,
        "a filter does not pass over a row whose labels it cannot read",
    )

    var after_ended = List[String]()
    after_ended.append("f-running")
    after_ended.append("i-queued")
    after_ended.append("k-starting")
    expect_strings(
        _from_key(rig, name, "job/e-ended"),
        after_ended,
        name,
        "a token of an ended row",
    )
    expect_strings(
        _from_key(rig, name, "job/"), live, name, "the bare prefix"
    )
    expect_strings(
        _from_key(rig, name, "alloc/x"), live, name, "a key before the table"
    )
    check(
        len(_from_key(rig, name, "node/x")) == 0,
        name,
        "a key past the table",
    )
    var table: JobPage
    try:
        table = rig.jobs.list_jobs(
            Optional[JobState](), Optional[ResumeToken](), 3
        )
    except e:
        raise Error(name + ": a page: " + String(e))
    if table.resume is None:
        fail(name, "more than one page of the table")
    var token = table.resume.value().copy()
    check(token.key() == "job/c-placed", name, "")
    expect_strings(
        _ids(_walk(rig, name, Optional[ResumeToken](token^), 2)),
        after_ended,
        name,
        "a token of the table's list",
    )


def list_live_jobs_reads_no_ended_row[B: Backend](backend: B) raises:
    """Over 120 ended jobs and three live ones, a page of the live list reads
    one page of the active space and one of the space of rows this build cannot
    read, and gets the three live rows by key: no scan of the job table and no
    get of an ended row. Catches a live list that scans the table, whose cost
    would grow with the ended jobs kept."""
    var name = String("list_live_jobs_reads_no_ended_row")
    var rig = open_rig(backend)
    for n in range(120):
        var digits = String(n)
        while digits.byte_length() < 3:
            var joined = String("0") + digits
            digits = joined^
        var id = rig.queue("e-" + digits)
        _ = end_ok(rig, name, "ends", id, cancelled())
    _ = rig.queue("l-1")
    _ = rig.placed("l-2")
    _ = rig.running("l-3")
    _ = rig.store[].take_reads()
    var page = _live_page(
        rig, name, Optional[ResumeToken](), 100, LiveFilter(), "a page"
    )
    var wanted = List[String]()
    wanted.append("l-1")
    wanted.append("l-2")
    wanted.append("l-3")
    expect_strings(_page_ids(page), wanted, name, "")
    var reads = List[Read]()
    reads.append(Read.scan(String(ACTIVE)))
    reads.append(Read.scan(String(UNREAD_JOB)))
    reads.append(Read.get("job/l-1"))
    reads.append(Read.get("job/l-2"))
    reads.append(Read.get("job/l-3"))
    check(
        _list_eq(rig.store[].take_reads(), reads),
        name,
        "the live list read more than the live jobs",
    )


def list_live_jobs_judges_the_row_not_the_entry[B: Backend](backend: B) raises:
    """An entry is followed to its row and the row judged: a row deleted past
    the job store, its entry left, is passed over; a row that ended past the job
    store, its active entry left, is left out; a row under an active entry that
    does not parse fails the read as corrupt, naming its key. Catches a list
    that trusts the entry, listing a job gone or ended, or that reads a broken
    row as no job."""
    var name = String("list_live_jobs_judges_the_row_not_the_entry")
    var rig = open_rig(backend)
    var gone = rig.queue("r-gone")
    var ended = rig.running("r-ended")
    _ = rig.queue("r-kept")
    var record = read_job(rig, name, ended)
    if record is None:
        raise Error(name + ": kept")
    var ended_now = record.value().copy()
    ended_now.state = JobState.Cancelled
    var past = Txn().delete(job_key(gone), Cond.any()).put(
        job_key(ended), job_bytes(name, ended_now), Cond.any()
    )
    commit_past(rig, name, past^, "unconditional writes commit")
    var page = _live_page(
        rig, name, Optional[ResumeToken](), 10, LiveFilter(), "a page"
    )
    var kept = List[String]()
    kept.append("r-kept")
    expect_strings(
        _page_ids(page), kept, name, "an entry trusted over its row"
    )
    var entry_kept = False
    try:
        entry_kept = rig.jobs.index_entries().contains(active_key(gone))
    except e:
        raise Error(name + ": reads: " + String(e))
    check(entry_kept, name, "the check's entry is gone")

    var short = List[UInt8]()
    short.append(FORMAT)
    short.append(0)
    var broken = Txn().put(job_key(gone), short^, Cond.any())
    commit_past(rig, name, broken^, "unconditional writes commit")
    expect_error(
        _live_err(rig, 10),
        JobStoreError.corrupt(String("job/r-gone"), DecodeError.truncated()),
        name,
        "a broken row read as no job",
    )
