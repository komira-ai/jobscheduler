# =============================================================================
# retention_b.mojo: the last seven checks of the results and retention suite:
# an overlong tail is cut on a character boundary, a second end keeps the first
# result, rows from before results decode, a job that has not ended is never
# swept, the tick deletes in batches, a failed sweep or raise changes nothing,
# and a sweep that loses to a raise is stale.
#
# The port of crates/js-jobs/src/suite/retention.rs
# (`an_overlong_tail_is_cut_on_a_character_boundary`,
# `ending_an_ended_job_keeps_the_first_result`,
# `a_job_without_a_result_decodes`,
# `sweep_never_lists_a_job_that_has_not_ended`,
# `the_tick_deletes_in_batches_and_leaves_what_it_cannot_read`,
# `a_failed_sweep_or_raise_changes_nothing` and
# `a_sweep_that_loses_to_a_raise_is_stale`). The first seven checks of the file
# are in retention_a.mojo; the helpers are in retention_support.mojo.
#
# Differences from the Rust code:
# - A `Duration` is a `UInt64` of nanoseconds; the clock moves with
#   `advance_ns`.
# - `sweep_never_lists_a_job_that_has_not_ended` asks the tick 200 years on
#   (Rust: 2^40 seconds, about 35 000 years): a time in nanoseconds is a
#   `UInt64` here, and the SQLite store keeps times as signed 64-bit numbers,
#   which hold 292 years. `sweep` is asked at the latest time, as in Rust.
# - `a_job_without_a_result_decodes` reads the golden rows from
#   `golden/job-before-results.bin` and `golden/job-before-network.bin` of the
#   test's working directory (fixtures.golden).
# - The five operations of `a_failed_sweep_or_raise_changes_nothing` are the
#   cases of one function (`_failing`) chosen by number, where Rust boxes five
#   closures.
# - `a_sweep_that_loses_to_a_raise_is_stale` arms the second writer's raise as
#   `Hook.raise_deadlines_at_boot` (HOOKS.md, retention.rs:861).
# - A check is generic over the back end only; Rust's `B::Store: 'static`
#   bound has no Mojo counterpart.
# =============================================================================

from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.codec.job_row import encode_job
from js_jobs.error import JobStoreError
from js_jobs.keys import job as job_key
from js_jobs.record_rows import JobRecord
from js_jobs.ids import IdSource
from js_jobs.result import BOOT_GRACE_NS, JobEnd, JobResult, Output, SWEEP_BATCH
from js_jobs.result_ops import sweep
from js_jobs.states import JobState, StartFailure
from js_jobs.store.job_store import JobStore
from js_state import Cond, Store, StoreTime, Txn
from js_state_conformance import Backend
from js_types import JobId
from js_wire.limits import MAX_LOG_STREAM_LEN

from .common_marks import now
from .common_whole import injected
from .fixtures import (
    cancelled,
    exited,
    golden,
    job_id,
    output,
    secs,
    before_network,
)
from .harness import Rig, rig
from .hooks import Hook
from .retention_support import (
    WEEK_NS,
    ask_cancel,
    ended_job,
    err_is,
    err_show,
    ids_ok,
    moved_job,
    opt_eq,
    padded,
    stored,
    try_boot,
    try_end,
    try_get,
    try_raise,
    try_swept,
    try_tick,
    try_transition,
)
from .say import check


def an_overlong_tail_is_cut_on_a_character_boundary[
    B: Backend
](backend: B) raises:
    """A standard output one byte over the cap, whose cut falls inside a
    character and which ends in another, is stored as its last bytes from the
    next character on: within the cap, whole characters, marked truncated; a
    standard error exactly at the cap is stored whole."""
    var name = String("an_overlong_tail_is_cut_on_a_character_boundary")
    var r = rig(backend)
    var id = r.running("tails")
    var body = String("a") * (MAX_LOG_STREAM_LEN - 4)
    var stdout = String("é") + body + String("€")
    check(stdout.byte_length() == MAX_LOG_STREAM_LEN + 1, name, "the setup")
    var stderr = String("e") * MAX_LOG_STREAM_LEN
    var reported = Output(
        stdout=stdout^,
        stderr=stderr.copy(),
        truncated=False,
        usage=None,
        logs=None,
        cpu_series=None,
        memory_series=None,
    )
    var ended = ended_job(r.jobs, id, JobEnd.exited(1, reported^), name)
    var read_ = stored(r.jobs, id, name)
    check(read_.result is not None, name, "a result")
    var result = read_.result.value().copy()
    check(
        opt_eq(Optional[JobResult](result.copy()), ended.result),
        name,
        "not what was stored",
    )
    check(
        result.stdout_tail == body + String("€"),
        name,
        "the cut is not the last whole characters",
    )
    check(
        result.stdout_tail.byte_length() <= MAX_LOG_STREAM_LEN,
        name,
        "the stored tail is over the cap",
    )
    check(result.truncated, name, "a cut tail is not marked truncated")
    check(
        result.stderr_tail == stderr,
        name,
        "a tail within the cap was not stored whole",
    )


def ending_an_ended_job_keeps_the_first_result[B: Backend](backend: B) raises:
    """A second end of an ended job, whatever it says, answers the first record
    and writes nothing; an end the job's state does not allow, and an end of a
    job that does not exist, are refused and write nothing; and `transition`
    makes no end."""
    var name = String("ending_an_ended_job_keeps_the_first_result")
    var r = rig(backend)
    var id = r.running("twice")
    var first = ended_job(r.jobs, id, exited(0), name)
    var before = r.snapshot()
    r.tick()
    var seconds = List[JobEnd]()
    seconds.append(exited(3))
    seconds.append(cancelled())
    seconds.append(JobEnd.memory(Optional[Int32](), output()))
    seconds.append(JobEnd.lost())
    for i in range(len(seconds)):
        var again = try_end(r.jobs, id, seconds[i])
        check(
            again.has_value() and again.value.value() == first,
            name,
            "a second end did not answer the first (got "
            + again.show()
            + ")",
        )
    check(r.snapshot() == before, name, "a second end wrote")

    var queued = r.queue("twice-queued")
    var running = r.running("twice-running")
    before = r.snapshot()
    var exit_queued = try_end(r.jobs, queued, exited(0))
    check(
        exit_queued.failed_with(
            JobStoreError.illegal_transition(
                queued, JobState.Queued, JobState.Succeeded
            )
        ),
        name,
        "a queued job exited (got " + exit_queued.show() + ")",
    )
    var no_start = try_end(
        r.jobs, running, JobEnd.failed_to_start(StartFailure.NoCapacity)
    )
    check(
        no_start.failed_with(
            JobStoreError.illegal_transition(
                running,
                JobState.Running,
                JobState.failed_to_start(StartFailure.NoCapacity),
            )
        ),
        name,
        "a running job failed to start (got " + no_start.show() + ")",
    )
    var moved = try_transition(
        r.jobs, running, JobState.Running, JobState.Succeeded
    )
    check(
        moved.failed_with(
            JobStoreError.illegal_transition(
                running, JobState.Running, JobState.Succeeded
            )
        ),
        name,
        "a move ended a job without a result (got " + moved.show() + ")",
    )
    var missing = job_id("twice-missing")
    var gone = try_end(r.jobs, missing, exited(0))
    check(
        gone.failed_with(JobStoreError.not_found(missing)),
        name,
        "a missing job ended (got " + gone.show() + ")",
    )
    check(r.snapshot() == before, name, "a refused end wrote")


def a_job_without_a_result_decodes[B: Backend](backend: B) raises:
    """Rows written before results were stored read with no result and no
    retention end: an ended job's (`job-before-results.bin`) and a queued
    job's (`job-before-network.bin`). Neither is ever swept, and the ended one
    cannot end again."""
    var name = String("a_job_without_a_result_decodes")
    var r = rig(backend)
    r.put_raw("job/golden-2", golden("job-before-results.bin"))
    r.put_raw("job/golden-1", before_network())
    var ended = stored(r.jobs, job_id("golden-2"), name)
    check(
        ended.state == JobState.Succeeded
        and opt_eq(ended.placed_at, Optional[StoreTime](StoreTime(secs(6))))
        and opt_eq(ended.started_at, Optional[StoreTime](StoreTime(secs(7))))
        and opt_eq(ended.ended_at, Optional[StoreTime](StoreTime(secs(8))))
        and ended.host is not None
        and ended.host.value().as_str() == "host-a"
        and ended.result is None
        and ended.retention_ends is None,
        name,
        "an ended row written before results does not read as written",
    )
    var queued = stored(r.jobs, job_id("golden-1"), name)
    check(
        queued.result is None and queued.retention_ends is None,
        name,
        "a queued row written before results does not read without a result",
    )
    var far = StoreTime(UInt64.MAX)
    var both = List[JobRecord]()
    both.append(ended.copy())
    both.append(queued.copy())
    check(
        len(sweep(both, far)) == 0,
        name,
        "a job with no retention end was swept",
    )
    var again = try_end(r.jobs, ended.id, exited(1))
    check(
        again.has_value() and again.value.value() == ended,
        name,
        "an ended job written before results ended again (got "
        + again.show()
        + ")",
    )


def sweep_never_lists_a_job_that_has_not_ended[B: Backend](backend: B) raises:
    """Jobs that have not ended (queued, placed, starting, running, running
    with a cancel asked for) have no retention end: the sweep lists none of
    them however late it is asked, and a tick centuries on deletes nothing."""
    var name = String("sweep_never_lists_a_job_that_has_not_ended")
    var r = rig(backend)
    var starting = r.placed("live-starting")
    _ = moved_job(r.jobs, starting, JobState.Placed, JobState.Starting, name)
    var cancelling = r.running("live-cancelling")
    ask_cancel(r.jobs, cancelling, name)
    var ids = List[JobId]()
    ids.append(r.queue("live-queued"))
    ids.append(r.placed("live-placed"))
    ids.append(starting.copy())
    ids.append(r.running("live-running"))
    ids.append(cancelling.copy())
    var live = List[JobRecord]()
    for i in range(len(ids)):
        live.append(stored(r.jobs, ids[i], name))
    var none_ends = True
    for i in range(len(live)):
        if live[i].retention_ends is not None:
            none_ends = False
    check(none_ends, name, "a live job has a retention end")
    check(
        len(sweep(live, StoreTime(UInt64.MAX))) == 0,
        name,
        "the sweep listed a job that has not ended",
    )
    r.clock.advance_ns(secs(200 * 365 * 24 * 60 * 60))
    var ticked = try_tick(r.jobs)
    check(
        ids_ok(ticked, List[JobId]()),
        name,
        "the tick deleted a job that has not ended (got "
        + ticked.show()
        + ")",
    )
    check(r.job_rows() == len(ids), name, "a job row is gone")


def the_tick_deletes_in_batches_and_leaves_what_it_cannot_read[
    B: Backend
](backend: B) raises:
    """A tick over more ended jobs than one batch deletes them all, one commit
    per batch of at most `SWEEP_BATCH` rows; a job not yet at its end and a row
    a later build wrote are left (the raise at boot leaves the later row too);
    and a row that does not parse stops the tick and the raise with an error
    naming it."""
    var name = String(
        "the_tick_deletes_in_batches_and_leaves_what_it_cannot_read"
    )
    var r = rig(backend)
    var template_id = r.running("b-template")
    var template = ended_job(r.jobs, template_id, exited(0), name)
    var bulk = Txn()
    var want = List[JobId]()
    for n in range(SWEEP_BATCH + 1):
        var id = job_id(String("b-") + padded(n, 4))
        var record = template.copy()
        record.id = id.copy()
        var row: List[UInt8]
        try:
            row = encode_job(record)
        except e:
            raise Error(name + ": encodes: " + String(e))
        bulk = bulk^.put(job_key(id), row^, Cond.any())
        want.append(id^)
    want.append(template.id.copy())
    var inner = r.store[].inner()
    var committed = False
    try:
        committed = inner[].txn(bulk^).is_ok()
    except e:
        raise Error(name + ": reachable: " + String(e))
    check(committed, name, "unconditional puts commit")
    var later = List[UInt8]()
    later.append(LATER_FORMAT)
    r.put_raw("job/b-later", later^)
    r.clock.advance_ns(WEEK_NS)
    var young = r.running("b-young")
    _ = ended_job(r.jobs, young, exited(0), name)

    var commits = r.store[].commit_stats().txns
    var ticked = try_tick(r.jobs)
    check(
        ids_ok(ticked, want),
        name,
        "the tick did not delete exactly the jobs past their end, in key order (got "
        + ticked.show()
        + ")",
    )
    check(
        r.store[].commit_stats().txns == commits + 2,
        name,
        "the deletes were not one commit per batch",
    )
    var left = List[String]()
    try:
        var rows = r.store[].scan_prefix(String("job/"))
        for i in range(len(rows)):
            left.append(rows[i].key.copy())
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        len(left) == 2
        and left[0] == "job/b-later"
        and left[1] == "job/b-young",
        name,
        "the tick left the wrong rows",
    )

    var corrupt_row = List[UInt8]()
    corrupt_row.append(0)
    r.put_raw("job/b-corrupt", corrupt_row^)
    var corrupt = JobStoreError.corrupt(
        String("job/b-corrupt"), DecodeError.bad_format()
    )
    var read_tick = try_tick(r.jobs)
    check(
        read_tick.failed_with(corrupt),
        name,
        "the tick read a corrupt row (got " + read_tick.show() + ")",
    )
    var read_raise = try_raise(r.jobs, now(r))
    check(
        read_raise.failed_with(corrupt),
        name,
        "the raise read a corrupt row (got " + read_raise.show() + ")",
    )
    var read_boot = try_boot(r.jobs, now(r))
    check(
        read_boot.failed_with(corrupt),
        name,
        "the boot raise read a corrupt row (got " + read_boot.show() + ")",
    )


def _failing[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], which: Int, ids: List[JobId], boot: StoreTime
) -> Optional[JobStoreError]:
    """The error of operation number `which` of
    `a_failed_sweep_or_raise_changes_nothing`: 0 and 1 a sweep, 2 and 3 a tick,
    4 a raise at boot; none when it did not fail."""
    if which == 0 or which == 1:
        return try_swept(jobs, ids).error.copy()
    if which == 2 or which == 3:
        return try_tick(jobs).error.copy()
    return try_raise(jobs, boot).error.copy()


def a_failed_sweep_or_raise_changes_nothing[B: Backend](backend: B) raises:
    """Each read and each commit of a sweep, a tick and a raise at boot failing
    in turn: the operation answers the store's error and every row and the
    commit counters read as before."""
    var name = String("a_failed_sweep_or_raise_changes_nothing")
    var r = rig(backend)
    var id = r.running("fail-sweep")
    _ = ended_job(r.jobs, id, exited(0), name)
    r.clock.advance_ns(WEEK_NS)
    var ids = List[JobId]()
    ids.append(id^)
    var boot = now(r)
    var whats = List[String]()
    var reads = List[Bool]()
    whats.append(String("a sweep's read"))
    reads.append(True)
    whats.append(String("a sweep's commit"))
    reads.append(False)
    whats.append(String("a tick's read"))
    reads.append(True)
    whats.append(String("a tick's commit"))
    reads.append(False)
    whats.append(String("a raise's read"))
    reads.append(True)
    for which in range(len(whats)):
        var before = r.snapshot()
        if reads[which]:
            r.store[].fail_read_after(0)
        else:
            r.store[].fail_next()
        var got = _failing(r.jobs, which, ids, boot)
        check(
            err_is(got, injected()),
            name,
            whats[which] + " answered otherwise (got " + err_show(got) + ")",
        )
        check(
            r.snapshot() == before,
            name,
            whats[which] + " failing changed the store",
        )


def _arm_raise[B: Backend](r: Rig[B]) raises -> StoreTime:
    """Arms a second writer's raise at the store's clock now, before the next
    commit, and answers that boot."""
    var boot = now(r)
    r.store[].before_next(Hook.raise_deadlines_at_boot(boot))
    return boot


def a_sweep_that_loses_to_a_raise_is_stale[B: Backend](backend: B) raises:
    """A sweep whose job had its retention end raised between the read and the
    commit is stale and deletes nothing; swept again, the raised job is not due
    and is left, as is a job that is gone; a tick that loses the same race is
    stale too."""
    var name = String("a_sweep_that_loses_to_a_raise_is_stale")
    var r = rig(backend)
    var id = r.running("raced")
    _ = ended_job(r.jobs, id, exited(0), name)
    r.clock.advance_ns(WEEK_NS)

    var boot = _arm_raise(r)
    var ids = List[JobId]()
    ids.append(id.copy())
    var stale = try_swept(r.jobs, ids)
    check(
        stale.failed_with(JobStoreError.stale(id)),
        name,
        "a sweep over a raised end was not stale (got " + stale.show() + ")",
    )
    var raised = stored(r.jobs, id, name)
    check(
        opt_eq(
            raised.retention_ends,
            Optional[StoreTime](boot.saturating_add(BOOT_GRACE_NS)),
        ),
        name,
        "the raise did not commit",
    )
    var before = r.snapshot()
    var gone = job_id("raced-gone")
    var both = List[JobId]()
    both.append(id.copy())
    both.append(gone^)
    var nothing = try_swept(r.jobs, both)
    check(
        ids_ok(nothing, List[JobId]()),
        name,
        "a job no longer due, or one that is gone, was deleted (got "
        + nothing.show()
        + ")",
    )
    check(r.snapshot() == before, name, "a sweep with nothing due wrote")

    # Past the raised end, a tick loses the same race against a second raise.
    r.clock.advance_ns(BOOT_GRACE_NS)
    _ = _arm_raise(r)
    var ticked = try_tick(r.jobs)
    check(
        ticked.failed_with(JobStoreError.stale(id)),
        name,
        "a tick over a raised end was not stale (got " + ticked.show() + ")",
    )
    var kept = try_get(r.jobs, id)
    check(
        kept.has_value(), name, "the stale tick deleted the job"
    )
