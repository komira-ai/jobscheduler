# =============================================================================
# compat.mojo: more of the rows' compatibility (B8): a field a later build
# added survives every rewrite, a row this build cannot read refuses every
# write, a reserved label a later build sets is an unknown row, and a row under
# another job's key is refused.
#
# The port of crates/js-jobs/src/suite/compat.rs: the checks
# `unknown_fields_survive_every_rewrite`,
# `a_row_this_build_cannot_read_refuses_every_write`,
# `a_reserved_label_of_a_later_build_is_an_unknown_row` and
# `a_row_under_another_jobs_key_is_refused`, with the helpers `add_later`,
# `later`, `framed` and the constants `LATER_TAG` and `LATER_VALUES`.
#
# Differences from the Rust code:
# - A check takes its back end by value, as `def <check>[B: Backend](backend:
#   B) raises`; an assertion failure raises an `Error` whose text starts with
#   the check's name (say.mojo).
# - Rust's table of calls with their names is `_Answers` (each call made under
#   its own `try`, its error or none recorded); the table of unreadable rows
#   with the error each answers is the loop over `0` (a later build's format
#   byte, `UnknownRow`) and `1` (a row that is cut short, `Corrupt` with
#   `Truncated`) and `_unreadable_error`.
# - `LATER_VALUES` is `_later_values()`; `list_jobs(None, None, 10)` is
#   `list_jobs(Optional[JobState](), Optional[ResumeToken](), 10)`.
# =============================================================================

from js_jobs.codec.core import FORMAT
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT, field_of, set_field
from js_jobs.codec.tags import JOB_LABELS
from js_jobs.error import JobStoreError
from js_jobs.keys import allocation as allocation_key, job as job_key
from js_jobs.record import Booked
from js_jobs.result import JobEnd
from js_jobs.states import EndReason, JobState
from js_jobs.store.jobs import JobPage, NewJob
from js_state import ResumeToken
from js_state_conformance import Backend
from js_types import JobId

from .fixtures import full_spec, host, job_id, share, whole_host_spec
from .harness import Rig, rig
from .say import check

# A tag no build has used, standing for a field a later build adds.
comptime LATER_TAG: UInt16 = 901


def _later_values() -> List[List[UInt8]]:
    """What the later field holds: bytes of any value, and none."""
    var values = List[List[UInt8]]()
    var some = List[UInt8]()
    some.append(0)
    some.append(255)
    some.append(7)
    values.append(some^)
    values.append(List[UInt8]())
    return values^


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _value_of[B: Backend](rg: Rig[B], key: String) raises -> List[UInt8]:
    """The bytes of the row `key`, which must be there
    (`rig.raw(key).expect("written").value`)."""
    var row = rg.raw(key)
    if row is None:
        raise Error("written")
    return row.value().value.copy()


def _add_later[
    B: Backend
](rg: Rig[B], key: String, value: List[UInt8]) raises:
    """Adds the later field holding `value` to the row `key`."""
    var row = _value_of(rg, key)
    var changed = set_field(row, LATER_TAG, value)
    if changed is None:
        raise Error("the row parses")
    rg.put_raw(key, changed.value())


def _later[
    B: Backend
](rg: Rig[B], key: String) raises -> Optional[List[UInt8]]:
    """The later field of the row `key`, if it holds one."""
    return field_of(_value_of(rg, key), LATER_TAG)


def _same(a: Optional[List[UInt8]], b: Optional[List[UInt8]]) -> Bool:
    """Whether two optional byte strings are equal."""
    if a is None and b is None:
        return True
    if a is not None and b is not None:
        return a.value() == b.value()
    return False


def _framed(items: List[List[UInt8]]) -> List[UInt8]:
    """A list value of `items`: each one's length as four big-endian bytes,
    then the item."""
    var out = List[UInt8]()
    for i in range(len(items)):
        var n = len(items[i])
        out.append(UInt8((n >> 24) & 0xFF))
        out.append(UInt8((n >> 16) & 0xFF))
        out.append(UInt8((n >> 8) & 0xFF))
        out.append(UInt8(n & 0xFF))
        out.extend(items[i].copy())
    return out^


def _unreadable_error(kind: Int, key: String) -> JobStoreError:
    """The error a read of the unreadable row `key` of kind `kind` answers."""
    if kind == 0:
        return JobStoreError.unknown_row(key)
    return JobStoreError.corrupt(key, DecodeError.truncated())


def _unreadable_bytes(kind: Int) -> List[UInt8]:
    """Bytes this build cannot read as a row: a later build's format byte, or
    the format byte of this build and one more byte."""
    var out = List[UInt8]()
    if kind == 0:
        out.append(LATER_FORMAT)
    else:
        out.append(FORMAT)
        out.append(0)
    return out^


def _wrong_key(key: String) -> JobStoreError:
    """The error a row stored under another job's key `key` answers."""
    return JobStoreError.corrupt(key, DecodeError.wrong_key())


def _expect_refused(
    got: Optional[JobStoreError],
    want: JobStoreError,
    name: String,
    what: String,
) raises:
    """`assert_eq!(got, Err(want), "{name}: {what}")`."""
    if got is None:
        raise Error(
            name
            + ": "
            + what
            + " (left: Ok(()), right: Err("
            + String(want)
            + "))"
        )
    if not (got.value() == want):
        raise Error(
            name
            + ": "
            + what
            + " (left: Err("
            + String(got.value())
            + "), right: Err("
            + String(want)
            + "))"
        )


def _placed[
    B: Backend
](rg: Rig[B], id: JobId, at: String, booked: Booked) raises:
    """Places the job `id` on the host `at` (`place(..).expect("placed")`)."""
    try:
        _ = rg.jobs.place(id, host(at), booked)
    except e:
        raise Error("placed: " + String(e))


struct _Answers(Movable):
    """What each of a list of writes answered: its description, the key of the
    row it should be refused over and its error, when it raised one."""

    # What each write was.
    var whats: List[String]
    # The key of the row each write read.
    var keys: List[String]
    # The error each write raised; nothing for a write that succeeded.
    var errors: List[Optional[JobStoreError]]

    def __init__(out self):
        """No write yet."""
        self.whats = List[String]()
        self.keys = List[String]()
        self.errors = List[Optional[JobStoreError]]()

    def record(
        mut self, what: String, key: String, var error: Optional[JobStoreError]
    ):
        """Notes that the write `what` over the row `key` answered `error`."""
        self.whats.append(what.copy())
        self.keys.append(key.copy())
        self.errors.append(error^)

    def expect_all(self, kind: Int, name: String, over: String) raises:
        """Checks that every write was refused with the error of the unreadable
        row `kind` over the key it recorded."""
        for i in range(len(self.whats)):
            _expect_refused(
                self.errors[i].copy(),
                _unreadable_error(kind, self.keys[i]),
                name,
                self.whats[i] + " over an unreadable " + over,
            )


def unknown_fields_survive_every_rewrite[B: Backend](backend: B) raises:
    """Every operation that rewrites a row keeps the later field of that row,
    with a value and with none; a new placement writes a new allocation row, so
    the freed row it replaces is not carried into it (the replacement is
    documented as an overwrite). Catches a rewrite that drops a field a later
    build added, and a new allocation that inherits the one it replaced."""
    var name = String("unknown_fields_survive_every_rewrite")
    var rg = rig(backend)
    var values = _later_values()
    for n in range(len(values)):
        ref value = values[n]
        var kept = Optional[List[UInt8]](value.copy())
        var queued = rg.queue("u" + String(n) + "-queued")
        var job = job_key(queued)
        _add_later(rg, job, value)
        try:
            _ = rg.jobs.request_cancel(queued)
        except e:
            raise Error("cancels: " + String(e))
        check(
            _same(_later(rg, job), kept),
            name,
            "a queued job's cancel lost it",
        )

        var placed = rg.placed("u" + String(n) + "-placed")
        job = job_key(placed)
        var allocation = allocation_key(placed)
        _add_later(rg, job, value)
        _add_later(rg, allocation, value)
        try:
            _ = rg.jobs.request_cancel(placed)
        except e:
            raise Error("an intent: " + String(e))
        check(
            _same(_later(rg, job), kept), name, "the cancel intent lost it"
        )
        try:
            _ = rg.jobs.mark_releasing(placed)
        except e:
            raise Error("releases: " + String(e))
        check(
            _same(_later(rg, allocation), kept),
            name,
            "the release lost it",
        )
        try:
            _ = rg.jobs.transition(placed, JobState.Placed, JobState.Starting)
        except e:
            raise Error("starting: " + String(e))
        check(_same(_later(rg, job), kept), name, "a move lost it")
        try:
            _ = rg.jobs.free(placed, EndReason.Cancelled)
        except e:
            raise Error("frees: " + String(e))
        check(
            _same(_later(rg, allocation), kept), name, "the free lost it"
        )

        var whole = rg.queue_spec("u" + String(n) + "-whole", whole_host_spec())
        job = job_key(whole)
        allocation = allocation_key(whole)
        _placed(rg, whole, "host-a", Booked.whole_host())
        _add_later(rg, job, value)
        _add_later(rg, allocation, value)
        try:
            _ = rg.jobs.requeue_failed_prepare(whole)
        except e:
            raise Error("requeued: " + String(e))
        check(
            _same(_later(rg, job), kept),
            name,
            "the requeue lost the job's",
        )
        check(
            _same(_later(rg, allocation), kept),
            name,
            "the requeue lost the allocation's",
        )
        _placed(rg, whole, "host-a", Booked.whole_host())
        check(
            _same(_later(rg, job), kept),
            name,
            "the placement lost the job's",
        )
        check(
            _same(_later(rg, allocation), Optional[List[UInt8]]()),
            name,
            "the replaced allocation's field was carried into the new one",
        )


def a_row_this_build_cannot_read_refuses_every_write[
    B: Backend
](backend: B) raises:
    """A job row, or an allocation row, that this build cannot read (a later
    build's, or one that does not parse) refuses every write that reads it,
    with that row's error, and nothing is written. Catches a write that goes
    through a row it cannot read, and one that answers another error."""
    var name = String("a_row_this_build_cannot_read_refuses_every_write")
    var rg = rig(backend)
    for kind in range(2):
        var bytes = _unreadable_bytes(kind)
        var text = String(kind)
        var id = rg.queue_spec("x" + text + "-job", whole_host_spec())
        _placed(rg, id, "host-a", Booked.whole_host())
        var key = job_key(id)
        rg.put_raw(key, bytes)
        var before = rg.snapshot()
        var writes = _Answers()
        var no_error = Optional[JobStoreError]()
        try:
            _ = rg.jobs.place(id, host("host-a"), share())
            writes.record("a placement", key, no_error.copy())
        except e:
            writes.record("a placement", key, Optional[JobStoreError](e.copy()))
        try:
            _ = rg.jobs.transition(id, JobState.Placed, JobState.Starting)
            writes.record("a move", key, no_error.copy())
        except e:
            writes.record("a move", key, Optional[JobStoreError](e.copy()))
        try:
            _ = rg.jobs.request_cancel(id)
            writes.record("a cancel", key, no_error.copy())
        except e:
            writes.record("a cancel", key, Optional[JobStoreError](e.copy()))
        try:
            _ = rg.jobs.requeue_failed_prepare(id)
            writes.record("a requeue", key, no_error.copy())
        except e:
            writes.record("a requeue", key, Optional[JobStoreError](e.copy()))
        try:
            _ = rg.jobs.mark_releasing(id)
            writes.record("a release", key, no_error.copy())
        except e:
            writes.record("a release", key, Optional[JobStoreError](e.copy()))
        try:
            _ = rg.jobs.insert_queued(
                NewJob(
                    id=Optional[JobId](id.copy()),
                    spec=full_spec(),
                    priority=0,
                    client=None,
                )
            )
            writes.record("an insert", key, no_error.copy())
        except e:
            writes.record("an insert", key, Optional[JobStoreError](e.copy()))
        writes.expect_all(kind, name, "job row")
        check(rg.snapshot() == before, name, "a refused write wrote")

        var placed = rg.queue_spec("x" + text + "-alloc", whole_host_spec())
        _placed(rg, placed, "host-a", Booked.whole_host())
        var held_key = allocation_key(placed)
        rg.put_raw(held_key, bytes)
        var queued = rg.queue("x" + text + "-queued")
        var queued_key = allocation_key(queued)
        rg.put_raw(queued_key, bytes)
        before = rg.snapshot()
        var allocs = _Answers()
        try:
            _ = rg.jobs.end_job(placed, JobEnd.lost())
            allocs.record("an end", held_key, no_error.copy())
        except e:
            allocs.record("an end", held_key, Optional[JobStoreError](e.copy()))
        try:
            _ = rg.jobs.free(placed, EndReason.Exited)
            allocs.record("a free", held_key, no_error.copy())
        except e:
            allocs.record("a free", held_key, Optional[JobStoreError](e.copy()))
        try:
            _ = rg.jobs.mark_releasing(placed)
            allocs.record("a release", held_key, no_error.copy())
        except e:
            allocs.record(
                "a release", held_key, Optional[JobStoreError](e.copy())
            )
        try:
            _ = rg.jobs.requeue_failed_prepare(placed)
            allocs.record("a requeue", held_key, no_error.copy())
        except e:
            allocs.record(
                "a requeue", held_key, Optional[JobStoreError](e.copy())
            )
        try:
            _ = rg.jobs.place(queued, host("host-b"), share())
            allocs.record("a placement", queued_key, no_error.copy())
        except e:
            allocs.record(
                "a placement", queued_key, Optional[JobStoreError](e.copy())
            )
        allocs.expect_all(kind, name, "allocation row")
        check(rg.snapshot() == before, name, "a refused write wrote")


def a_reserved_label_of_a_later_build_is_an_unknown_row[
    B: Backend
](backend: B) raises:
    """A reserved label key this build does not know is one a later build sets:
    the row is an unknown row, which a list skips and names while it lists the
    jobs around it. Catches a read that takes the row for something else, and
    a list that stops at the row or leaves it unnamed."""
    var name = String("a_reserved_label_of_a_later_build_is_an_unknown_row")
    var rg = rig(backend)
    var first = rg.queue("l-1")
    var middle = rg.queue("l-2")
    var last = rg.queue("l-3")
    var row = _value_of(rg, "job/l-2")
    var items = List[List[UInt8]]()
    items.append(_bytes("jobscheduler.dev/later"))
    items.append(_bytes("x"))
    items.append(_bytes("team"))
    items.append(_bytes("infra"))
    var changed = set_field(row, JOB_LABELS, _framed(items))
    if changed is None:
        raise Error("the row parses")
    rg.put_raw("job/l-2", changed.value())
    var read_ = Optional[JobStoreError]()
    try:
        _ = rg.jobs.get_job(middle)
    except e:
        read_ = Optional[JobStoreError](e.copy())
    _expect_refused(
        read_,
        JobStoreError.unknown_row(String("job/l-2")),
        name,
        "the row was read as something else",
    )
    var page: JobPage
    try:
        page = rg.jobs.list_jobs(
            Optional[JobState](), Optional[ResumeToken](), 10
        )
    except e:
        raise Error(name + ": the list answers: " + String(e))
    var listed_ok = len(page.jobs) == 2
    if listed_ok:
        listed_ok = page.jobs[0].id == first and page.jobs[1].id == last
    check(
        listed_ok
        and len(page.skipped) == 1
        and page.skipped[0] == "job/l-2",
        name,
        "the list did not go on past the row and name it",
    )


def a_row_under_another_jobs_key_is_refused[B: Backend](backend: B) raises:
    """A row stored under another job's key (a copy, a bad restore) is refused
    by every read, list and sum that meets it, and by a write that reads it,
    rather than taken for the job its key names. Catches a read, list, sum or
    write that takes a row for the job of the key it is under."""
    var name = String("a_row_under_another_jobs_key_is_refused")
    var rg = rig(backend)
    _ = rg.placed("k-1")
    var second = rg.queue("k-2")
    var job_row = _value_of(rg, "job/k-1")
    rg.put_raw("job/k-2", job_row)

    var got = Optional[JobStoreError]()
    try:
        _ = rg.jobs.get_job(second)
    except e:
        got = Optional[JobStoreError](e.copy())
    _expect_refused(
        got,
        _wrong_key(String("job/k-2")),
        name,
        "a read took the row for its key's job",
    )
    got = Optional[JobStoreError]()
    try:
        _ = rg.jobs.request_cancel(second)
    except e:
        got = Optional[JobStoreError](e.copy())
    _expect_refused(
        got,
        _wrong_key(String("job/k-2")),
        name,
        "a cancel took the row for its key's job",
    )
    got = Optional[JobStoreError]()
    try:
        _ = rg.jobs.list_jobs(Optional[JobState](), Optional[ResumeToken](), 10)
    except e:
        got = Optional[JobStoreError](e.copy())
    _expect_refused(
        got,
        _wrong_key(String("job/k-2")),
        name,
        "a list took the row for its key's job",
    )

    var allocation_row = _value_of(rg, "alloc/k-1")
    rg.put_raw("alloc/k-2", allocation_row)
    got = Optional[JobStoreError]()
    try:
        _ = rg.jobs.get_allocation(job_id("k-2"))
    except e:
        got = Optional[JobStoreError](e.copy())
    _expect_refused(
        got,
        _wrong_key(String("alloc/k-2")),
        name,
        "a read took the allocation row for its key's job",
    )
    got = Optional[JobStoreError]()
    try:
        _ = rg.jobs.booked_on(host("host-a"))
    except e:
        got = Optional[JobStoreError](e.copy())
    _expect_refused(
        got,
        _wrong_key(String("alloc/k-2")),
        name,
        "a sum counted the allocation row for its key's job",
    )
