# =============================================================================
# hosts.mojo: what one host holds (`JobStore.live_on`) and the end and free of
# a job in one commit (`JobStore.end_and_free`).
#
# The port of crates/js-jobs/src/suite/hosts.rs: its three checks.
#
# Differences from the Rust code:
# - A check is `def <name>[B: Backend](backend: B) raises`; a failed assertion
#   raises an `Error` whose text starts with the check's name.
# - A call a check expects to be refused is made in a `try` that keeps the
#   `JobStoreError` (`_live_on_refusal`, `_end_free_refusal`), compared with
#   `expect_refused`.
# - `live_on` answers `LiveJob`s; the check turns each into a line of text
#   (job id, step and the job's state or `None`) and compares the lines.
# - `rows_of_jobs` answers `JobRows` (an error or the two rows), which the
#   check compares with `_rows_eq` against what a get of each job's allocation
#   and then its record gives.
# - The racing write of the third check is `Hook.put("alloc/e-raced", row)`:
#   the same bytes put with `Cond.any()` on the wrapped store.
# - `JobRecord` and `AllocationRecord` have no text form, so the checks that
#   compare them report their message without the two sides.
# =============================================================================

from js_jobs.codec.core import FORMAT
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.error import JobStoreError
from js_jobs.keys import allocation as allocation_key
from js_jobs.keys import job as job_key
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result import JobEnd
from js_jobs.states import AllocationStep, EndReason, JobState, StartFailure
from js_jobs.store.hosts import JobRows, LiveJob
from js_state_conformance import Backend
from js_types import JobId

from .common_whole import injected
from .fixtures import cancelled, exited, host, job_id, share
from .harness import Rig, rig
from .hooks import Hook
from .host_support import expect_lines, expect_refused
from .say import check, expect_eq, expect_opt_eq


def _later_row() -> List[UInt8]:
    """The row of a later build: its format byte alone."""
    var row = List[UInt8]()
    row.append(LATER_FORMAT)
    return row^


def _truncated_row() -> List[UInt8]:
    """A row that ends after one stray byte."""
    var row = List[UInt8]()
    row.append(FORMAT)
    row.append(UInt8(0))
    return row^


def _end_job[
    B: Backend
](r: Rig[B], id: JobId, end: JobEnd, name: String) raises -> JobRecord:
    try:
        return r.jobs.end_job(id, end)
    except e:
        raise Error(name + ": the job ends: " + String(e))


def _place_on[
    B: Backend
](r: Rig[B], id: JobId, on: String, name: String) raises:
    try:
        _ = r.jobs.place(id, host(on), share())
    except e:
        raise Error(name + ": placed on " + on + ": " + String(e))


def _live_on[
    B: Backend
](r: Rig[B], on: String, name: String) raises -> List[LiveJob]:
    try:
        return r.jobs.live_on(host(on))
    except e:
        raise Error(name + ": reads: " + String(e))


def _live_on_refusal[B: Backend](r: Rig[B], on: String) -> Optional[JobStoreError]:
    try:
        _ = r.jobs.live_on(host(on))
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _line(id: JobId, step: AllocationStep, state: Optional[JobState]) -> String:
    """A live allocation as one line: its job, its step and its job's state."""
    var out = id.as_str() + " " + String(step) + " "
    if state is None:
        out += "None"
    else:
        out += "Some(" + String(state.value()) + ")"
    return out^


def live_on_lists_the_live_allocations_of_one_host[B: Backend](backend: B) raises:
    """A host's live allocations are its booked and releasing ones, in job id
    order, each with its job; a freed allocation and another host's are left
    out, and a releasing allocation whose job's row was deleted at its retention
    end is listed with no job. Catches a freed or foreign allocation listed, a
    list out of job id order, a job row that was deleted taken as an error, a
    row a later build wrote taken as a deleted job, and a failed read of the
    jobs swallowed."""
    var name = String("live_on_lists_the_live_allocations_of_one_host")
    var r = rig(backend)
    var booked = r.placed("h-booked")
    var releasing = r.running("h-releasing")
    _ = _end_job(r, releasing, exited(0), name)
    var swept = r.running("h-swept")
    _ = _end_job(r, swept, exited(1), name)
    r.delete_raw(job_key(swept))
    var freed = r.placed("h-freed")
    try:
        _ = r.jobs.end_and_free(freed, cancelled(), EndReason.Cancelled)
    except e:
        raise Error(name + ": ended and freed: " + String(e))
    var elsewhere = r.queue("h-elsewhere")
    _place_on(r, elsewhere, "host-b", name)

    var live = _live_on(r, "host-a", name)
    var seen = List[String]()
    for i in range(len(live)):
        var state = Optional[JobState]()
        if live[i].job is not None:
            state = Optional[JobState](live[i].job.value().state)
        seen.append(_line(live[i].allocation.job, live[i].allocation.step, state))
    var want = List[String]()
    want.append(_line(booked, AllocationStep.Booked, Optional[JobState](JobState.Placed)))
    want.append(
        _line(releasing, AllocationStep.Releasing, Optional[JobState](JobState.Succeeded))
    )
    want.append(_line(swept, AllocationStep.Releasing, Optional[JobState]()))
    expect_lines(
        seen,
        want,
        name,
        "the host's live allocations are not listed as they are",
    )
    check(
        len(_live_on(r, "host-c", name)) == 0,
        name,
        "a host with nothing booked lists something",
    )

    # A live allocation whose job's row this build cannot read is that row's
    # error, never a job taken as deleted; a failed read of the jobs is the
    # call's error.
    var unreadable = r.queue("h-unreadable")
    _place_on(r, unreadable, "host-d", name)
    r.put_raw(job_key(unreadable), _later_row())
    expect_refused(
        _live_on_refusal(r, "host-d"),
        JobStoreError.unknown_row(job_key(unreadable)),
        name,
        "a live job's row that cannot be read",
    )
    var failing = r.queue("h-failing")
    _place_on(r, failing, "host-e", name)
    # The two scans of the host's entries and the get of its one allocation
    # pass; the get of its job fails.
    r.store[].fail_read_after(3)
    expect_refused(
        _live_on_refusal(r, "host-e"),
        injected(),
        name,
        "a failed read of the live jobs",
    )
    expect_eq(
        len(_live_on(r, "host-e", name)),
        1,
        name,
        failing.as_str() + " is not listed once the reads pass",
    )


def _gets[B: Backend](r: Rig[B], id: JobId) -> JobRows:
    """What a get of the job's allocation and then its record gives."""
    var allocation: Optional[AllocationRecord]
    try:
        allocation = r.jobs.get_allocation(id)
    except e:
        return JobRows(e^)
    var job: Optional[JobRecord]
    try:
        job = r.jobs.get_job(id)
    except e:
        return JobRows(e^)
    return JobRows(allocation^, job^)


def _rows_eq(a: JobRows, b: JobRows) -> Bool:
    """Whether two answers of `rows_of_jobs` are the same `Result`."""
    if a.error is not None or b.error is not None:
        if a.error is None or b.error is None:
            return False
        return a.error.value() == b.error.value()
    if (a.allocation is None) != (b.allocation is None):
        return False
    if a.allocation is not None and not (a.allocation.value() == b.allocation.value()):
        return False
    if (a.job is None) != (b.job is None):
        return False
    if a.job is not None and not (a.job.value() == b.job.value()):
        return False
    return True


def _shape(rows: JobRows) -> String:
    """A job's rows as the pair of its allocation's step and its job's state,
    or `Err` for a job whose row cannot be read."""
    if rows.error is not None:
        return String("Err")
    var out = String("(")
    if rows.allocation is None:
        out += "None"
    else:
        out += "Some(" + String(rows.allocation.value().step) + ")"
    out += ", "
    if rows.job is None:
        out += "None"
    else:
        out += "Some(" + String(rows.job.value().state) + ")"
    return out + ")"


def _rows_refusal(rows: JobRows) -> Optional[JobStoreError]:
    return rows.error.copy()


def _rows_of[
    B: Backend
](r: Rig[B], ids: List[JobId]) raises JobStoreError -> List[JobRows]:
    return r.jobs.rows_of_jobs(ids)


def _rows_of_refusal[B: Backend](r: Rig[B], ids: List[JobId]) -> Optional[JobStoreError]:
    try:
        _ = _rows_of(r, ids)
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def rows_of_jobs_reads_each_job_as_its_gets_do[B: Backend](backend: B) raises:
    """The rows of many jobs read at once (`rows_of_jobs`) are what a get of
    each job's allocation and then its record gives, in the order asked for: a
    placed job's allocation and record, a queued job's record and no
    allocation, an ended job's releasing allocation and no record once its row
    was deleted at its retention end, nothing for an id the store never held,
    the same answer again for an id asked twice; a row this build cannot read
    is the error of its job alone, its allocation's before its record's;
    nothing asked is nothing read; a failed read of the allocations or of the
    jobs is the call's error. Catches a batched read that differs from the
    single gets, an unreadable row that fails the whole call or hides the next
    job's rows, the record's error shown before the allocation's, and a failed
    read answered as rows."""
    var name = String("rows_of_jobs_reads_each_job_as_its_gets_do")
    var r = rig(backend)
    var placed = r.placed("r-placed")
    var queued = r.queue("r-queued")
    var swept = r.running("r-swept")
    _ = _end_job(r, swept, exited(0), name)
    r.delete_raw(job_key(swept))
    var later = r.queue("r-later")
    r.put_raw(job_key(later), _later_row())
    var truncated = r.placed("r-truncated")
    r.put_raw(allocation_key(truncated), _truncated_row())
    r.put_raw(job_key(truncated), _later_row())
    var never = job_id("r-never")
    var ids = List[JobId]()
    ids.append(placed.copy())
    ids.append(queued.copy())
    ids.append(swept.copy())
    ids.append(never.copy())
    ids.append(placed.copy())
    ids.append(later.copy())
    ids.append(truncated.copy())

    var rows: List[JobRows]
    try:
        rows = r.jobs.rows_of_jobs(ids)
    except e:
        raise Error(name + ": reads: " + String(e))
    check(len(rows) == len(ids), name, "the rows differ from the gets")
    for i in range(len(ids)):
        check(
            _rows_eq(rows[i], _gets(r, ids[i])),
            name,
            "the rows differ from the gets",
        )
    var shapes = List[String]()
    for i in range(len(rows)):
        shapes.append(_shape(rows[i]))
    var placed_rows = String("(Some(Booked), Some(Placed))")
    var want = List[String]()
    want.append(placed_rows)
    want.append(String("(None, Some(Queued))"))
    want.append(String("(Some(Releasing), None)"))
    want.append(String("(None, None)"))
    want.append(placed_rows)
    want.append(String("Err"))
    want.append(String("Err"))
    for i in range(len(want)):
        expect_eq(
            shapes[i], want[i], name, "the rows are not each job's (job " + String(i) + ")"
        )
    expect_refused(
        _rows_refusal(rows[5]),
        JobStoreError.unknown_row(job_key(later)),
        name,
        "a row that cannot be read is not its job's error alone",
    )
    expect_refused(
        _rows_refusal(rows[6]),
        JobStoreError.corrupt(allocation_key(truncated), DecodeError.truncated()),
        name,
        "a row that cannot be read is not its job's error alone",
    )
    var none = List[JobId]()
    var empty: List[JobRows]
    try:
        empty = r.jobs.rows_of_jobs(none)
    except e:
        raise Error(name + ": nothing asked: " + String(e))
    check(len(empty) == 0, name, "nothing asked")
    var first = List[JobId]()
    first.append(placed.copy())
    var reads = List[Int]()
    reads.append(0)
    reads.append(1)
    var whats = List[String]()
    whats.append("the allocations")
    whats.append("the jobs")
    for i in range(len(reads)):
        r.store[].fail_read_after(reads[i])
        expect_refused(
            _rows_of_refusal(r, first),
            injected(),
            name,
            "a failed read of " + whats[i] + " is not the call's error",
        )


def _end_free[
    B: Backend
](
    r: Rig[B], id: JobId, var end: JobEnd, reason: EndReason, name: String, what: String
) raises -> Tuple[JobRecord, AllocationRecord]:
    try:
        return r.jobs.end_and_free(id, end^, reason)
    except e:
        raise Error(name + ": " + what + ": " + String(e))


def _end_free_refusal[
    B: Backend
](r: Rig[B], id: JobId, var end: JobEnd, reason: EndReason) -> Optional[JobStoreError]:
    try:
        _ = r.jobs.end_and_free(id, end^, reason)
    except e:
        return Optional[JobStoreError](e^)
    return Optional[JobStoreError]()


def _state_of[B: Backend](r: Rig[B], id: JobId, name: String) raises -> Optional[JobState]:
    try:
        var job = r.jobs.get_job(id)
        if job is None:
            return Optional[JobState]()
        return Optional[JobState](job.value().state)
    except e:
        raise Error(name + ": reads: " + String(e))


def end_and_free_is_one_commit[B: Backend](backend: B) raises:
    """A job's end and its allocation's free are one commit, and a failed or
    raced commit writes neither; a job already ended keeps its first end and
    only its allocation is freed; a second call writes nothing; an end the
    job's state cannot take is refused unwritten. Catches an end and a free
    in two commits (a crash between leaves a job ended on a booked allocation),
    a second call that ends again, an ended job's first end replaced, a failed
    or raced commit that wrote one of the two rows, and an end the state cannot
    take that is written anyway."""
    var name = String("end_and_free_is_one_commit")
    var r = rig(backend)
    var id = r.placed("e-placed")
    try:
        _ = r.jobs.request_cancel(id)
    except e:
        raise Error(name + ": an intent: " + String(e))
    r.tick()
    var commits = r.store[].commit_stats().txns
    var pair = _end_free(r, id, cancelled(), EndReason.Cancelled, name, "ends and frees")
    var job = pair[0].copy()
    var allocation = pair[1].copy()
    expect_eq(
        r.store[].commit_stats().txns,
        commits + 1,
        name,
        "the end and the free took other than one commit",
    )
    check(
        job.state == JobState.Cancelled
        and allocation.step == AllocationStep.Freed
        and allocation.end_reason is not None
        and allocation.end_reason.value() == EndReason.Cancelled,
        name,
        "the job or its allocation did not end",
    )
    check(
        job.ended_at is not None,
        name,
        "the end does not carry the commit's time",
    )
    expect_opt_eq(
        allocation.freed_at,
        job.ended_at,
        name,
        "the free does not carry the end's time",
    )
    var stored_job: Optional[JobRecord]
    var stored_allocation: Optional[AllocationRecord]
    try:
        stored_job = r.jobs.get_job(id)
        stored_allocation = r.jobs.get_allocation(id)
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        stored_job is not None and stored_job.value() == job,
        name,
        "the end is not what the store holds",
    )
    check(
        stored_allocation is not None and stored_allocation.value() == allocation,
        name,
        "the free is not what the store holds",
    )
    var before = r.snapshot()
    var again = _end_free(
        r, id, JobEnd.lost(), EndReason.HostAbsent, name, "a second call"
    )
    check(
        again[0] == job and again[1] == allocation,
        name,
        "a second call did not answer the first end and free",
    )
    check(r.snapshot() == before, name, "a second call wrote")

    var ended = r.running("e-ended")
    var first = _end_job(r, ended, exited(3), name)
    var freed_pair = _end_free(
        r, ended, cancelled(), EndReason.Cancelled, name, "frees"
    )
    check(freed_pair[0] == first, name, "an ended job's first end was replaced")
    check(
        freed_pair[1].step == AllocationStep.Freed
        and freed_pair[1].end_reason is not None
        and freed_pair[1].end_reason.value() == EndReason.Cancelled,
        name,
        "an ended job's allocation was not freed",
    )

    var failing = r.placed("e-failing")
    var before_failing = r.snapshot()
    r.store[].fail_next()
    expect_refused(
        _end_free_refusal(r, failing, cancelled(), EndReason.Cancelled),
        injected(),
        name,
        "a failed commit is not the store's error",
    )
    check(
        r.snapshot() == before_failing,
        name,
        "a failed end and free changed the store",
    )

    # A second writer rewrites the allocation after the call read it: neither
    # row is written.
    var raced = r.placed("e-raced")
    var row = r.raw("alloc/e-raced")
    check(row is not None, name, "an allocation")
    r.store[].before_next(Hook.put(String("alloc/e-raced"), row.value().value.copy()))
    expect_refused(
        _end_free_refusal(r, raced, cancelled(), EndReason.Cancelled),
        JobStoreError.stale(raced),
        name,
        "an end over a changed allocation was not stale",
    )
    expect_opt_eq(
        _state_of(r, raced, name),
        Optional[JobState](JobState.Placed),
        name,
        "the job ended without its allocation",
    )

    var running = r.running("e-running")
    var before_running = r.snapshot()
    expect_refused(
        _end_free_refusal(
            r,
            running,
            JobEnd.failed_to_start(StartFailure.StartTimeout),
            EndReason.StartTimeout,
        ),
        JobStoreError.illegal_transition(
            running,
            JobState.Running,
            JobState.failed_to_start(StartFailure.StartTimeout),
        ),
        name,
        "an end the job cannot take was not refused",
    )
    check(r.snapshot() == before_running, name, "a refused end wrote")

    var queued = r.queue("e-queued")
    expect_refused(
        _end_free_refusal(r, queued, cancelled(), EndReason.Cancelled),
        JobStoreError.no_allocation(queued),
        name,
        "a job with no allocation was ended",
    )
