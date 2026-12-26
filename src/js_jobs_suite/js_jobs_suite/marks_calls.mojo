# =============================================================================
# marks_calls.mojo: the private helpers of the mark checks (marks_a.mojo and
# marks_b.mojo).
#
# The port of the private items of crates/js-jobs/src/suite/marks.rs: `View`,
# `view` and `unmarked_rows`, and of the `.expect(..)` calls and `assert_eq!(..,
# Err(..))` comparisons that the checks make on the mark operations of
# `JobStore` (`put_mark`, `get_mark`, `marks`, `raise_at_boot`, `delete_mark`,
# `wait_for_hello`, `end_and_unmark`, `end_job`). The `pub(super)` helpers of
# marks.rs that other check files use are in common_marks.mojo.
#
# Differences from the Rust code:
# - Rust compares a whole `Result` with `assert_eq!(call, Ok(v))` or
#   `assert_eq!(call, Err(e))`; a Mojo call raises, so each operation has two
#   helpers: `<op>_ok`, which answers the value and raises
#   `"<name>: <what>: <error>"` when the call raised, and `<op>_err`, which
#   answers the error the call raised, or none when it did not raise.
# - `View` is a struct of the three lists, where Rust uses a tuple.
# =============================================================================

from js_jobs._eq import _list_eq, _opt_eq
from js_jobs.codec.fixtures import field_of, set_field
from js_jobs.error import JobStoreError
from js_jobs.ids import IdSource
from js_jobs.keys import MARK
from js_jobs.record_rows import AllocationRecord, JobRecord, MarkRecord
from js_jobs.result import JobEnd
from js_jobs.states import JobState
from js_jobs.store.job_store import JobStore
from js_state import Entry, ResumeToken, Store, StoreTime
from js_state_conformance import Backend
from js_types import HostId, JobId

from .harness import Rig
from .say import check

# A tag no build has used, standing for a field a later build adds to a mark
# row.
comptime LATER_TAG: UInt16 = 902


struct View(Copyable, Movable, Equatable):
    """What a reader of the job and allocation tables sees: every job, the
    queue, and every live allocation."""

    # Every job, in key order.
    var all: List[JobRecord]
    # The queue, in queue order.
    var queued: List[JobRecord]
    # Every live allocation.
    var live: List[AllocationRecord]

    def __init__(
        out self,
        var all: List[JobRecord],
        var queued: List[JobRecord],
        var live: List[AllocationRecord],
    ):
        """A view of the three lists."""
        self.all = all^
        self.queued = queued^
        self.live = live^

    def __eq__(self, other: Self) -> Bool:
        return (
            _list_eq(self.all, other.all)
            and _list_eq(self.queued, other.queued)
            and _list_eq(self.live, other.live)
        )


def view[
    S: Store, I: IdSource
](jobs: JobStore[S, I], name: String) raises -> View:
    """The view of `jobs`: every job (one page of 100), the queue and every
    live allocation."""
    var page = List[JobRecord]()
    var one_page = False
    try:
        var listed = jobs.list_jobs(
            Optional[JobState](), Optional[ResumeToken](), 100
        )
        one_page = listed.resume is None
        page = listed.jobs.copy()
    except e:
        raise Error(name + ": lists: " + String(e))
    check(one_page, name, "the view is one page")
    var queued: List[JobRecord]
    try:
        queued = jobs.queued()
    except e:
        raise Error(name + ": reads the queue: " + String(e))
    var live: List[AllocationRecord]
    try:
        live = jobs.live_allocations()
    except e:
        raise Error(name + ": reads the allocations: " + String(e))
    return View(page^, queued^, live^)


def unmarked_rows[B: Backend](rig: Rig[B]) raises -> List[Entry]:
    """Every row outside the mark table, as stored."""
    var snapshot = rig.snapshot()
    var out = List[Entry]()
    for i in range(len(snapshot.rows)):
        if not snapshot.rows[i].key.startswith(String(MARK)):
            out.append(snapshot.rows[i].copy())
    return out^


def value_at[B: Backend](rig: Rig[B], key: String) raises -> Optional[List[UInt8]]:
    """The bytes of the row `key` as stored; none when there is no such row."""
    var row = rig.raw(key)
    if row is None:
        return Optional[List[UInt8]]()
    return Optional[List[UInt8]](row.value().value.copy())


def same_bytes(a: Optional[List[UInt8]], b: Optional[List[UInt8]]) -> Bool:
    """Whether two optional byte rows are both absent or hold the same bytes."""
    return _opt_eq(a, b)


def put_mark_ok[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], mark: MarkRecord, name: String, what: String
) raises -> MarkRecord:
    """`jobs.put_mark(mark)`; raises `"<name>: <what>: <error>"` when it
    raised."""
    try:
        return jobs.put_mark(mark.copy())
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def put_mark_err[
    S: Store, I: IdSource
](jobs: JobStore[S, I], mark: MarkRecord) -> Optional[JobStoreError]:
    """The error `jobs.put_mark(mark)` raised; none when it did not."""
    try:
        _ = jobs.put_mark(mark.copy())
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def get_mark_ok[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], id: JobId, name: String, what: String
) raises -> Optional[MarkRecord]:
    """`jobs.get_mark(id)`; raises `"<name>: <what>: <error>"` when it
    raised."""
    try:
        return jobs.get_mark(id)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def get_mark_err[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) -> Optional[JobStoreError]:
    """The error `jobs.get_mark(id)` raised; none when it did not."""
    try:
        _ = jobs.get_mark(id)
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def marks_ok[
    S: Store, I: IdSource
](jobs: JobStore[S, I], name: String, what: String) raises -> List[MarkRecord]:
    """`jobs.marks()`; raises `"<name>: <what>: <error>"` when it raised."""
    try:
        return jobs.marks()
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def marks_err[
    S: Store, I: IdSource
](jobs: JobStore[S, I]) -> Optional[JobStoreError]:
    """The error `jobs.marks()` raised; none when it did not."""
    try:
        _ = jobs.marks()
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def raise_ok[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], boot: StoreTime, name: String, what: String
) raises -> Int:
    """`jobs.raise_at_boot(boot)`; raises `"<name>: <what>: <error>"` when it
    raised."""
    try:
        return jobs.raise_at_boot(boot)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def raise_err[
    S: Store, I: IdSource
](jobs: JobStore[S, I], boot: StoreTime) -> Optional[JobStoreError]:
    """The error `jobs.raise_at_boot(boot)` raised; none when it did not."""
    try:
        _ = jobs.raise_at_boot(boot)
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def delete_mark_ok[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], id: JobId, name: String, what: String
) raises -> Bool:
    """`jobs.delete_mark(id)`; raises `"<name>: <what>: <error>"` when it
    raised."""
    try:
        return jobs.delete_mark(id)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def delete_mark_err[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId) -> Optional[JobStoreError]:
    """The error `jobs.delete_mark(id)` raised; none when it did not."""
    try:
        _ = jobs.delete_mark(id)
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def wait_ok[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    id: JobId,
    host: HostId,
    by: StoreTime,
    name: String,
    what: String,
) raises -> Bool:
    """`jobs.wait_for_hello(id, host, by)`; raises `"<name>: <what>:
    <error>"` when it raised."""
    try:
        return jobs.wait_for_hello(id, host, by)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def wait_err[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], id: JobId, host: HostId, by: StoreTime
) -> Optional[JobStoreError]:
    """The error `jobs.wait_for_hello(id, host, by)` raised; none when it did
    not."""
    try:
        _ = jobs.wait_for_hello(id, host, by)
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def end_job_ok[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    id: JobId,
    end: JobEnd,
    name: String,
    what: String,
) raises -> JobRecord:
    """`jobs.end_job(id, end)`; raises `"<name>: <what>: <error>"` when it
    raised."""
    try:
        return jobs.end_job(id, end)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def end_unmark_ok[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    id: JobId,
    end: JobEnd,
    name: String,
    what: String,
) raises -> JobRecord:
    """`jobs.end_and_unmark(id, end)`; raises `"<name>: <what>: <error>"` when
    it raised."""
    try:
        return jobs.end_and_unmark(id, end)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def end_unmark_err[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId, end: JobEnd) -> Optional[JobStoreError]:
    """The error `jobs.end_and_unmark(id, end)` raised; none when it did
    not."""
    try:
        _ = jobs.end_and_unmark(id, end)
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def written_value[
    B: Backend
](rig: Rig[B], key: String) raises -> List[UInt8]:
    """The bytes of the row `key`, which must be there (Rust's
    `rig.raw(key).expect("written").value`)."""
    var row = rig.raw(key)
    if row is None:
        raise Error("written: the row " + key + " is absent")
    return row.value().value.copy()


def sevens() -> List[UInt8]:
    """The value of the later build's field, `[7, 7]`."""
    var out = List[UInt8]()
    out.append(7)
    out.append(7)
    return out^


def with_later_field(row: List[UInt8]) raises -> List[UInt8]:
    """`row` with the field `LATER_TAG` set to `[7, 7]`; raises `parses` when
    `row` does not parse."""
    var set = set_field(row, LATER_TAG, sevens())
    if set is None:
        raise Error("parses: the row does not parse")
    return set.take()


def later_field[
    B: Backend
](rig: Rig[B], key: String) raises -> Optional[List[UInt8]]:
    """The value of the field `LATER_TAG` of the row `key`; none when the row
    does not hold it."""
    return field_of(written_value(rig, key), LATER_TAG)


def holds_sevens(found: Optional[List[UInt8]]) -> Bool:
    """Whether `found` is `Some([7, 7])`."""
    return _opt_eq(found, Optional[List[UInt8]](sevens()))


def mark_of[
    S: Store, I: IdSource
](jobs: JobStore[S, I], id: JobId, name: String) raises -> MarkRecord:
    """The mark of `id`, which must be there (Rust's `.expect("reads").expect(
    "a mark")`)."""
    var found = get_mark_ok(jobs, id, name, "reads")
    if found is None:
        raise Error(name + ": a mark: there is none")
    return found.take()


def expect_mark(
    got: Optional[MarkRecord], want: MarkRecord, name: String, what: String
) raises:
    """Raises `"<name>: <what>"` unless `got` is `Some(want)`."""
    check(got is not None and got.value() == want, name, what)


def expect_marks(
    got: List[MarkRecord], want: List[MarkRecord], name: String, what: String
) raises:
    """Raises `"<name>: <what>"` unless the two lists hold equal marks in the
    same order."""
    check(_list_eq(got, want), name, what + " (the lists differ)")


def indexes_agree[
    S: Store, I: IdSource
](jobs: JobStore[S, I], name: String) raises -> Bool:
    """Whether the index entries the tables hold are those a scan of the
    tables makes (`index_entries() == index_by_scan()`)."""
    try:
        var entries = jobs.index_entries()
        var scanned = jobs.index_by_scan()
        return entries == scanned
    except e:
        raise Error(name + ": reads the indexes: " + String(e))
