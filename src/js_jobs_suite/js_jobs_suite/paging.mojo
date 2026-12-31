# =============================================================================
# paging.mojo: the job list's pages at their edges: an empty table, pages with
# nothing to show, the page cap, limits at and around the table's size, and
# rows that change between pages.
#
# The port of crates/js-jobs/src/suite/paging.rs: `list_jobs_walks_past_pages_
# with_nothing_to_show`, `list_jobs_is_capped_at_max_page` and
# `list_jobs_follows_rows_that_change_between_pages`, with its private helpers
# `limit`, `walk` and `ids`.
#
# Differences from the Rust code:
# - A limit is an `Int` (Rust's `NonZeroUsize`; `NonZeroUsize::MAX` is
#   `Int.MAX`), and `limit` is not needed.
# - `walk` answers a `List[JobPage]`; a `Vec` of numbers or ids that Rust
#   compares with `assert_eq!` is compared by a local helper that writes both
#   sides as Rust's `{:?}` does.
# - The batch of the cap check is written through the wrapped store's
#   `apply_batch`, and a row's id is zero-padded by `_padded` (`{n:04}`).
# =============================================================================

from js_state import Cond, Outcome, ResumeToken, Store, Txn
from js_state_conformance import Backend
from js_types import JobId

from js_jobs._eq import _opt_eq
from js_jobs.codec.fixtures import LATER_FORMAT, set_field
from js_jobs.codec.tags import JOB_ID
from js_jobs.ids import IdSource
from js_jobs.states import JobState
from js_jobs.store.core import MAX_PAGE
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import JobPage

from .fixtures import host, job_id, share
from .harness import rig as open_rig
from .nodes_support import bytes_of
from .say import check, debug_list


def _padded(n: Int, width: Int) -> String:
    """`n` in decimal, padded with zeros on the left to `width` digits
    (`{n:02}`, `{n:04}`)."""
    var text = String(n)
    while text.byte_length() < width:
        var joined = String("0") + text
        text = joined^
    return text^


def _list[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    state: Optional[JobState],
    resume: Optional[ResumeToken],
    limit: Int,
) raises -> JobPage:
    """A page of the job list; raises the error the call refused with."""
    try:
        return jobs.list_jobs(state, resume, limit)
    except e:
        raise Error("a page: " + String(e))


def _walk[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], state: Optional[JobState], limit: Int
) raises -> List[JobPage]:
    """Every page of a list with `state` as the filter and `limit` as the page
    size."""
    var pages = List[JobPage]()
    var page = _list(jobs, state, Optional[ResumeToken](), limit)
    while page.resume is not None:
        var token = page.resume.value().copy()
        pages.append(page^)
        page = _list(jobs, state, Optional[ResumeToken](token^), limit)
    pages.append(page^)
    return pages^


def _ids(pages: List[JobPage]) -> List[JobId]:
    """The id of every job of every page, in order."""
    var out = List[JobId]()
    for p in range(len(pages)):
        for j in range(len(pages[p].jobs)):
            out.append(pages[p].jobs[j].id.copy())
    return out^


def _debug_ids(ids: List[JobId]) -> String:
    """`ids` as Rust's `{:?}` writes a `Vec<JobId>`."""
    var names = List[String]()
    for i in range(len(ids)):
        names.append(ids[i].as_str())
    return debug_list(names)


def _same_ids(a: List[JobId], b: List[JobId]) -> Bool:
    """Whether the two lists hold the same ids in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _cancel[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) raises:
    """Asks to cancel the job `id`."""
    try:
        _ = jobs.request_cancel(id)
    except e:
        raise Error("cancels: " + String(e))


def _debug_counts(counts: List[Int]) -> String:
    """`counts` as Rust's `{:?}` writes a `Vec<usize>`."""
    var out = String("[")
    for i in range(len(counts)):
        if i > 0:
            out += ", "
        out += String(counts[i])
    out += "]"
    return out^


def list_jobs_walks_past_pages_with_nothing_to_show[
    B: Backend
](backend: B) raises:
    """An empty table is one empty page; a page with no job that passes the
    filter, or only rows a later build wrote, still leads on to the next page; a
    limit of one walks every job; a limit equal to the table holds it all in one
    page, and one less needs a second. Catches a list that ends at a page with
    nothing to show, one that drops the rows a later build wrote without naming
    them, and an off-by-one at the table's size."""
    var name = String("list_jobs_walks_past_pages_with_nothing_to_show")
    var rig = open_rig(backend)
    var empty = _list(rig.jobs, Optional[JobState](), Optional[ResumeToken](), 10)
    check(
        len(empty.jobs) == 0
        and len(empty.skipped) == 0
        and empty.resume is None,
        name,
        "an empty table is not one empty page",
    )

    # j00..j29, the middle ten cancelled; then ten rows a later build wrote;
    # then z00.
    var queued = List[JobId]()
    for n in range(30):
        var id = rig.queue(String("j") + _padded(n, 2))
        if n >= 10 and n < 20:
            _cancel(rig.jobs, id)
        else:
            queued.append(id^)
    var newer = List[String]()
    for n in range(10):
        newer.append(String("job/n") + _padded(n, 2))
    for i in range(len(newer)):
        var row = List[UInt8]()
        row.append(LATER_FORMAT)
        rig.put_raw(newer[i], row^)
    queued.append(rig.queue("z00"))

    var pages = _walk(rig.jobs, Optional[JobState](JobState.Queued), 10)
    var shown = List[Int]()
    for i in range(len(pages)):
        shown.append(len(pages[i].jobs))
    var want = List[Int]()
    want.append(10)
    want.append(0)
    want.append(10)
    want.append(0)
    want.append(1)
    check(
        _debug_counts(shown) == _debug_counts(want),
        name,
        "the filtered pages are not ten, none, ten, none (skipped) and one (left: "
        + _debug_counts(shown)
        + ")",
    )
    var listed = _ids(pages)
    check(
        _same_ids(listed, queued),
        name,
        "the filtered walk is not the queued jobs (left: "
        + _debug_ids(listed)
        + ", right: "
        + _debug_ids(queued)
        + ")",
    )
    var skipped = List[String]()
    for i in range(len(pages)):
        for j in range(len(pages[i].skipped)):
            skipped.append(pages[i].skipped[j].copy())
    check(
        debug_list(skipped) == debug_list(newer),
        name,
        "the skipped rows are not named (left: " + debug_list(skipped) + ")",
    )

    var one_by_one = _walk(rig.jobs, Optional[JobState](), 1)
    check(
        len(one_by_one) == 41 and len(_ids(one_by_one)) == 31,
        name,
        "a limit of one does not walk every row (left: ("
        + String(len(one_by_one))
        + ", "
        + String(len(_ids(one_by_one)))
        + "))",
    )
    var whole = _list(rig.jobs, Optional[JobState](), Optional[ResumeToken](), 41)
    check(
        len(whole.jobs) == 31 and whole.resume is None,
        name,
        "a limit of the table's size needs a second page",
    )
    var short = _list(rig.jobs, Optional[JobState](), Optional[ResumeToken](), 40)
    var short_key = Optional[String]()
    if short.resume is not None:
        short_key = Optional[String](short.resume.value().key())
    check(
        _opt_eq(short_key, Optional[String]("job/n09")),
        name,
        "a limit one below the table's size has no second page",
    )


def list_jobs_is_capped_at_max_page[B: Backend](backend: B) raises:
    """A page never holds more than `MAX_PAGE` rows, whatever limit is asked
    for. Catches a page that grows with the limit asked for, and a list that
    ends at the cap instead of leading on with a token."""
    var name = String("list_jobs_is_capped_at_max_page")
    var rig = open_rig(backend)
    _ = rig.queue("cap-0000")
    var template = rig.raw("job/cap-0000")
    if template is None:
        raise Error("written")
    var batch = List[Txn]()
    for n in range(1, MAX_PAGE + 1):
        var id = String("cap-") + _padded(n, 4)
        var row = set_field(template.value().value, JOB_ID, bytes_of(id))
        if row is None:
            raise Error("the row parses")
        batch.append(Txn().put(String("job/") + id, row.take(), Cond.absent()))
    var results: List[Outcome]
    try:
        results = rig.store[].apply_batch(batch^)
    except e:
        raise Error("reachable: " + String(e))
    for i in range(len(results)):
        if not results[i].is_ok():
            raise Error("a fresh row commits")
    var first = _list(
        rig.jobs, Optional[JobState](), Optional[ResumeToken](), Int.MAX
    )
    check(
        len(first.jobs) == MAX_PAGE and first.resume is not None,
        name,
        "a page held more than the cap, or ended the list",
    )
    if first.resume is None:
        raise Error("a token")
    var token = first.resume.value().copy()
    var rest = _list(
        rig.jobs, Optional[JobState](), Optional[ResumeToken](token^), Int.MAX
    )
    check(
        len(rest.jobs) == 1 and rest.resume is None,
        name,
        "the page after the cap is not the one row left",
    )


def list_jobs_follows_rows_that_change_between_pages[
    B: Backend
](backend: B) raises:
    """Rows that change between pages, as the store's scan promises: a job
    recorded behind the token is not returned, one ahead of it is, one deleted
    ahead of it is not, one changed ahead of it shows its new state, and no job
    is returned twice. Catches a walk that returns a row behind its token or
    twice, one that lists a row deleted since the first page, and one that shows
    a changed row in its old state."""
    var name = String("list_jobs_follows_rows_that_change_between_pages")
    var rig = open_rig(backend)
    for n in range(1, 11):
        _ = rig.queue(String("c") + _padded(n * 2, 2))
    var first = _list(rig.jobs, Optional[JobState](), Optional[ResumeToken](), 5)
    if first.resume is None:
        raise Error("more than one page")
    var token = first.resume.value().copy()
    check(token.key() == "job/c10", name, "the first page ends elsewhere")

    _ = rig.queue("c01")
    _ = rig.queue("c11")
    rig.delete_raw("job/c12")
    var changed = job_id("c14")
    try:
        _ = rig.jobs.place(changed, host("host-a"), share())
    except e:
        raise Error("placed: " + String(e))

    # Five rows lie past the token now (c11, c14, c16, c18, c20): one page, and
    # the last.
    var second = _list(
        rig.jobs, Optional[JobState](), Optional[ResumeToken](token^), 5
    )
    check(
        second.resume is None,
        name,
        "the page after the change is not the last",
    )
    var pages = List[JobPage]()
    pages.append(first^)
    pages.append(second^)
    var listed = List[String]()
    var ids = _ids(pages)
    for i in range(len(ids)):
        listed.append(ids[i].as_str())
    var want = List[String]()
    for text in ["c02", "c04", "c06", "c08", "c10", "c11", "c14", "c16", "c18", "c20"]:
        want.append(String(text))
    check(
        debug_list(listed) == debug_list(want),
        name,
        "the walk does not follow the rows that changed (left: "
        + debug_list(listed)
        + ")",
    )
    var state = Optional[JobState]()
    for p in range(len(pages)):
        for j in range(len(pages[p].jobs)):
            if pages[p].jobs[j].id == changed:
                state = Optional[JobState](pages[p].jobs[j].state)
    check(
        state is not None and state.value() == JobState.Placed,
        name,
        "a row changed ahead of the token shows its old state",
    )
