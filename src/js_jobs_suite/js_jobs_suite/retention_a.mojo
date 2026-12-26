# =============================================================================
# retention_a.mojo: the first seven checks of the results and retention suite:
# a result is written with its end, read back whole (after a restart too) until
# its retention end and not after, and kept past an outage by the raise at
# boot; the result and the state change are one commit.
#
# The port of crates/js-jobs/src/suite/retention.rs
# (`a_result_is_readable_until_the_retention_end_and_not_after`,
# `restart_keeps_results`, `a_result_survives_the_end_of_its_allocation`,
# `a_boot_raises_floors_and_retention_ends_a_row_to_a_commit`,
# `retention_ends_are_raised_at_boot_after_a_long_outage`,
# `retention_uses_the_injected_clock` and
# `the_result_and_the_state_change_commit_together`). The other checks of the
# file are in retention_b.mojo; the helpers are in retention_support.mojo.
#
# Differences from the Rust code:
# - A `Duration` is a `UInt64` of nanoseconds; the clock moves with
#   `advance_ns`.
# - A Rust `assert_eq!` of a tuple, or of a `Result`, is one `check` of the
#   parts (and of a `Tried`, retention_support.mojo); the message is Rust's,
#   with what a failed call answered added to it.
# - `restart_keeps_results` restarts through `Rig.restart`, which takes the
#   store out of the shared slot and opens the job store again over the
#   restarted store.
# - `the_result_and_the_state_change_commit_together` arms the cancel of the
#   second writer as `Hook.request_cancel` (HOOKS.md, retention.rs:465).
# - A check is generic over the back end only; Rust's `B::Store: 'static`
#   bound has no Mojo counterpart.
# =============================================================================

from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.error import JobStoreError
from js_jobs.ids import RandomIds
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result import (
    BOOT_GRACE_NS,
    JobEnd,
    JobResult,
    JobTiming,
    ResourceUsage,
)
from js_jobs.result_ops import sweep
from js_jobs.states import AllocationStep, EndReason, JobState, ResultReason
from js_state import StoreTime
from js_state_conformance import Backend
from js_types import CpuSeries, JobId
from js_wire.limits import MAX_LOG_STREAM_LEN

from .common_marks import now
from .common_whole import injected
from .fixtures import cancelled, exited, output, secs, series
from .harness import Rig, rig
from .hooks import Hook
from .retention_support import (
    SECOND_NS,
    WEEK_NS,
    ask_cancel,
    ended_job,
    ids_ok,
    moved_job,
    opt_eq,
    raise_txn,
    read_allocation,
    read_job,
    stored,
    try_boot,
    try_end,
    try_get,
    try_swept,
    try_tick,
    window,
)
from .say import check, debug_duration_ns


def a_result_is_readable_until_the_retention_end_and_not_after[
    B: Backend
](backend: B) raises:
    """Ends a job at T with a retention of seven days: at T + 7 d - 1 s the
    store reads the whole result and nothing is past its end; at T + 7 d the
    sweep lists the job, and once deleted the store reads none (design
    section 8, row 30)."""
    var name = String(
        "a_result_is_readable_until_the_retention_end_and_not_after"
    )
    var r = rig(backend)
    var jobs = r.minting(RandomIds()).with_retention(window(WEEK_NS, name))
    check(jobs.retention().window_ns() == WEEK_NS, name, "the window set")
    var id = r.running("keep")
    var running = stored(jobs, id, name)
    r.tick()
    var ended_at = now(r)
    var ended = ended_job(jobs, id, exited(0), name)
    var want = JobResult(
        exit_code=Optional[Int32](0),
        reason=ResultReason.Exit,
        stdout_tail=String("done\n"),
        stderr_tail=String("warning: slow disk\n"),
        truncated=False,
        timing=JobTiming(
            queued_at=running.submitted_at,
            placed_at=running.placed_at.copy(),
            started_at=running.started_at.copy(),
            ended_at=ended_at,
        ),
        usage=Optional[ResourceUsage](
            ResourceUsage(
                cpu_time_ns=2_500_000_000,
                peak_memory_bytes=UInt64(64) << 20,
                cpu_throttle=None,
                cpu_pressure_some_ns=None,
                cpu_peak=None,
                peak_swap_bytes=None,
                peak_open_files=None,
            )
        ),
        logs=None,
        cpu_series=Optional[CpuSeries](series()),
        memory_series=None,
        input_failure=None,
    )
    check(
        ended.state == JobState.Succeeded
        and opt_eq(ended.result, Optional[JobResult](want.copy()))
        and opt_eq(
            ended.retention_ends,
            Optional[StoreTime](ended_at.saturating_add(WEEK_NS)),
        ),
        name,
        "the end is not stored with its result and retention end",
    )

    r.clock.advance_ns(WEEK_NS - SECOND_NS)
    var read_ = stored(jobs, id, name)
    check(read_ == ended, name, "the record changed within the window")
    check(
        opt_eq(read_.result, Optional[JobResult](want^)),
        name,
        "the result is not readable within the window",
    )
    var one = List[JobRecord]()
    one.append(read_.copy())
    check(
        len(sweep(one, now(r))) == 0,
        name,
        "the sweep listed the job a second before its end",
    )
    var early = try_tick(jobs)
    check(
        ids_ok(early, List[JobId]()),
        name,
        "the tick deleted the job a second before its end (got "
        + early.show()
        + ")",
    )

    r.clock.advance_ns(SECOND_NS)
    var listed = sweep(one, now(r))
    check(
        len(listed) == 1 and listed[0] == id,
        name,
        "the sweep did not list the job at its end",
    )
    var ids = List[JobId]()
    ids.append(id.copy())
    var swept = try_swept(jobs, ids)
    check(
        ids_ok(swept, ids),
        name,
        "the swept job was not deleted (got " + swept.show() + ")",
    )
    var after = try_get(jobs, id)
    check(
        after.is_ok() and after.value is None,
        name,
        "the job is readable after its retention end (got "
        + after.show()
        + ")",
    )


def restart_keeps_results[B: Backend](backend: B) raises:
    """Three jobs end (a clean exit, a wall limit, a cancel) with tails, the
    store restarts, and every record (result, tails, truncation, timing, usage,
    retention end) reads as written (design section 8, row 3)."""
    var name = String("restart_keeps_results")
    var r = rig(backend)
    var clean = r.running("r-clean")
    var limit = r.running("r-limit")
    var cancel = r.running("r-cancel")
    ask_cancel(r.jobs, cancel, name)
    r.tick()
    var written = List[JobRecord]()
    written.append(ended_job(r.jobs, clean, exited(0), name))
    r.tick()
    var cut = output()
    cut.stdout = String("x") * (MAX_LOG_STREAM_LEN + 10)
    cut.truncated = True
    written.append(
        ended_job(
            r.jobs, limit, JobEnd.wall_limit(Optional[Int32](137), cut^), name
        )
    )
    r.tick()
    var stopped_output = output()
    stopped_output.usage = None
    written.append(
        ended_job(
            r.jobs,
            cancel,
            JobEnd.cancelled(Optional[Int32](143), stopped_output^),
            name,
        )
    )
    var reasons_ok = (
        written[0].result is not None
        and written[1].result is not None
        and written[2].result is not None
    )
    if reasons_ok:
        reasons_ok = (
            written[0].result.value().reason == ResultReason.Exit
            and written[1].result.value().reason == ResultReason.WallLimit
            and written[2].result.value().reason == ResultReason.Cancelled
        )
    check(reasons_ok, name, "the ends did not store their results")

    r.restart(backend)
    for i in range(len(written)):
        var got = read_job(r.jobs, written[i].id, name)
        check(
            got is not None and got.value() == written[i],
            name,
            String(written[i].id) + " did not survive a restart as written",
        )


def a_result_survives_the_end_of_its_allocation[B: Backend](backend: B) raises:
    """The result of a job outlives its allocation's end, and the allocation
    outlives the job's deletion: freeing the allocation leaves the result, and
    sweeping the job leaves the allocation's row (design section 8, row 30;
    question 14)."""
    var name = String("a_result_survives_the_end_of_its_allocation")
    var r = rig(backend)
    var id = r.running("alloc-end")
    var ended = ended_job(r.jobs, id, exited(2), name)
    check(ended.state == JobState.Failed, name, "a nonzero exit did not fail")
    r.tick()
    var freed: Optional[AllocationRecord]
    try:
        freed = Optional[AllocationRecord](r.jobs.free(id, EndReason.Exited))
    except e:
        raise Error(name + ": frees: " + String(e))
    check(freed.value().step == AllocationStep.Freed, name, "not freed")
    check(
        stored(r.jobs, id, name) == ended,
        name,
        "freeing the allocation changed the job or its result",
    )

    r.clock.advance_ns(WEEK_NS)
    var ids = List[JobId]()
    ids.append(id.copy())
    var ticked = try_tick(r.jobs)
    check(
        ids_ok(ticked, ids),
        name,
        "the tick did not delete the job past its end (got "
        + ticked.show()
        + ")",
    )
    var gone = try_get(r.jobs, id)
    check(
        gone.is_ok() and gone.value is None,
        name,
        "the job is kept",
    )
    var kept = read_allocation(r.jobs, id, name)
    check(
        opt_eq(kept, freed),
        name,
        "sweeping the job removed its allocation",
    )


def a_boot_raises_floors_and_retention_ends_a_row_to_a_commit[
    B: Backend
](backend: B) raises:
    """At boot the retention end of an ended job is raised and each queued,
    placed and starting job gets a deadline floor of the boot plus the boot
    grace, each row in a transaction of its own, all four in one store batch
    (one sync); a running job and a row a later build wrote are left as they
    are; a second raise at the same boot, or at an earlier instant, writes
    nothing; and a boot a minute later raises each floor to that boot plus the
    grace, never to the first floor plus it (design section 6.7, step 7;
    section 8, row 36)."""
    var name = String(
        "a_boot_raises_floors_and_retention_ends_a_row_to_a_commit"
    )
    var r = rig(backend)
    var ended = r.running("b-ended")
    _ = ended_job(r.jobs, ended, exited(0), name)
    var queued = r.queue("b-queued")
    var placed = r.placed("b-placed")
    var starting = r.placed("b-starting")
    _ = moved_job(r.jobs, starting, JobState.Placed, JobState.Starting, name)
    var running = r.running("b-running")
    var later = List[UInt8]()
    later.append(LATER_FORMAT)
    r.put_raw("job/b-zz-later", later^)
    r.clock.advance_ns(WEEK_NS + secs(3600))
    var boot = now(r)
    var floor = boot.saturating_add(BOOT_GRACE_NS)
    var running_before = r.raw("job/b-running")
    var later_before = r.raw("job/b-zz-later")
    var commits = r.store[].commit_stats()

    var raised = try_boot(r.jobs, boot)
    check(
        raised.has_value() and raised.value.value() == 4,
        name,
        "not every waiting or ended job was raised (got "
        + raised.show()
        + ")",
    )
    var after = r.store[].commit_stats()
    check(
        after.txns == commits.txns + 4 and after.syncs == commits.syncs + 1,
        name,
        "the boot raise was not a transaction a row in one store batch",
    )
    var waiting = List[JobId]()
    waiting.append(queued.copy())
    waiting.append(placed.copy())
    waiting.append(starting.copy())
    for i in range(len(waiting)):
        check(
            opt_eq(
                stored(r.jobs, waiting[i], name).deadline_floor,
                Optional[StoreTime](floor),
            ),
            name,
            String(waiting[i]) + " has no floor of the boot plus the grace",
        )
    var ended_now = stored(r.jobs, ended, name)
    check(
        opt_eq(ended_now.retention_ends, Optional[StoreTime](floor))
        and ended_now.deadline_floor is None,
        name,
        "the ended job's retention end was not raised, or it was given a floor",
    )
    check(
        opt_eq(r.raw("job/b-running"), running_before)
        and opt_eq(r.raw("job/b-zz-later"), later_before),
        name,
        "a running job, or a later build's row, was written",
    )
    check(
        stored(r.jobs, running, name).deadline_floor is None,
        name,
        "a running job was given a floor",
    )

    var agains = List[StoreTime]()
    agains.append(boot)
    agains.append(StoreTime.ZERO)
    for i in range(len(agains)):
        var again = try_boot(r.jobs, agains[i])
        check(
            again.has_value() and again.value.value() == 0,
            name,
            "a raise at "
            + String(agains[i])
            + " wrote a floor that was already as late (got "
            + again.show()
            + ")",
        )
    check(
        r.store[].commit_stats() == after,
        name,
        "a raise with nothing to write committed",
    )

    r.clock.advance_ns(secs(60))
    var second = now(r)
    var twice = try_boot(r.jobs, second)
    check(
        twice.has_value() and twice.value.value() == 4,
        name,
        "a second boot did not raise every waiting or ended job (got "
        + twice.show()
        + ")",
    )
    check(
        opt_eq(
            stored(r.jobs, queued, name).deadline_floor,
            Optional[StoreTime](second.saturating_add(BOOT_GRACE_NS)),
        ),
        name,
        "a second boot stretched the floor past that boot plus the grace",
    )


def retention_ends_are_raised_at_boot_after_a_long_outage[
    B: Backend
](backend: B) raises:
    """An outage outlasts a retention end: at boot the end is raised to the
    boot plus the boot grace, so the result reads at boot, the sweep lists
    nothing then and lists the job at the boot plus the grace. An end already
    later stays; a job with no end (queued) and a row a later build wrote are
    not touched; and a second raise at the same boot adds nothing (design
    section 6.7, step 7; section 8, row 36)."""
    var name = String("retention_ends_are_raised_at_boot_after_a_long_outage")
    var r = rig(backend)
    var early = r.running("o-early")
    var early_ended = ended_job(r.jobs, early, exited(0), name)
    var queued = r.queue("o-queued")
    var later = List[UInt8]()
    later.append(LATER_FORMAT)
    r.put_raw("job/o-zz-later", later^)
    # The outage: past the first end by an hour; then a job ends just before
    # the boot.
    r.clock.advance_ns(WEEK_NS + secs(3600))
    var late = r.running("o-late")
    var late_ended = ended_job(r.jobs, late, exited(0), name)
    r.clock.advance_ns(secs(10))
    var boot = now(r)
    var queued_row = r.raw("job/o-queued")
    var later_row = r.raw("job/o-zz-later")

    var txn = raise_txn(r.jobs, boot, name)
    var committed = False
    try:
        committed = r.store[].txn(txn^).is_ok()
    except e:
        raise Error(name + ": reachable: " + String(e))
    check(committed, name, "nothing changed since the read")

    var raised = stored(r.jobs, early, name)
    var floor = boot.saturating_add(BOOT_GRACE_NS)
    var want = early_ended.copy()
    want.retention_ends = Optional[StoreTime](floor)
    check(
        raised == want,
        name,
        "the end was not raised to the boot plus the grace, or more than it changed",
    )
    var one = List[JobRecord]()
    one.append(raised.copy())
    check(
        len(sweep(one, boot)) == 0, name, "the sweep lists the job at boot"
    )
    var first = try_tick(r.jobs)
    check(
        ids_ok(first, List[JobId]()),
        name,
        "the first tick deleted a result (got " + first.show() + ")",
    )
    check(
        stored(r.jobs, late, name) == late_ended,
        name,
        "a later end was changed",
    )
    check(
        opt_eq(r.raw("job/o-queued"), queued_row)
        and opt_eq(r.raw("job/o-zz-later"), later_row),
        name,
        "a job with no end, or a later build's row, was written",
    )
    check(
        stored(r.jobs, queued, name).retention_ends is None,
        name,
        "a queued job was given an end",
    )
    var again = raise_txn(r.jobs, boot, name)
    check(
        len(again.ops) == 0,
        name,
        "a second raise at the same boot raised again",
    )

    r.clock.advance_ns(BOOT_GRACE_NS)
    var listed = sweep(one, now(r))
    check(
        len(listed) == 1 and listed[0] == early,
        name,
        "the sweep does not list the job at the boot plus the grace",
    )
    var want_ids = List[JobId]()
    want_ids.append(early.copy())
    var last = try_tick(r.jobs)
    check(
        ids_ok(last, want_ids),
        name,
        "the tick did not delete the job at the boot plus the grace (got "
        + last.show()
        + ")",
    )


def _one_clock[B: Backend](r: Rig[B], set_ns: UInt64, name: String) raises:
    """Ends the job `same` in `r` and checks its retention end against the
    clock `r` was set to."""
    var id = r.running("same")
    var at = now(r)
    var ended = ended_job(r.jobs, id, exited(0), name)
    check(
        opt_eq(
            ended.retention_ends, Optional[StoreTime](at.saturating_add(WEEK_NS))
        ),
        name,
        "the end is not the store's clock plus the window",
    )
    var ended_at = at.ns
    check(
        ended_at >= set_ns and ended_at < set_ns + secs(3600),
        name,
        "the end at "
        + debug_duration_ns(ended_at)
        + " is not on the store's clock set to "
        + debug_duration_ns(set_ns),
    )


def retention_uses_the_injected_clock[B: Backend](backend: B) raises:
    """The same job ended in two stores whose clocks read far apart (one of
    them decades past the process's real time) gets retention ends that are
    each store's clock plus the window, exactly, and each lies within the hour
    after its own clock's setting: nothing reads the system clock. (A back end
    may move its clock on by its commits' cost, so the setting is a floor, not
    the exact end.)"""
    var name = String("retention_uses_the_injected_clock")
    var early = rig(backend)
    var late = rig(backend)
    early.clock.advance_ns(secs(1_000))
    # About the year 2096 as seconds since the Unix epoch: decades past any
    # real now.
    var far = secs(3_999_999_999)
    late.clock.advance_ns(far)
    _one_clock(early, secs(1_000), name)
    _one_clock(late, far, name)


def the_result_and_the_state_change_commit_together[
    B: Backend
](backend: B) raises:
    """The result, the retention end and the end state are one commit: when it
    fails, or the job changes before it, the job keeps its previous state with
    no result and no retention end; when it succeeds, it is one commit."""
    var name = String("the_result_and_the_state_change_commit_together")
    var r = rig(backend)
    var id = r.running("together")
    var before = r.snapshot()
    r.store[].fail_next()
    var failed = try_end(r.jobs, id, exited(0))
    check(
        failed.failed_with(injected()),
        name,
        "a failed commit is not the store's error (got " + failed.show() + ")",
    )
    check(r.snapshot() == before, name, "a failed end wrote")
    var job = stored(r.jobs, id, name)
    check(
        job.state == JobState.Running
        and job.result is None
        and job.retention_ends is None,
        name,
        "the job ended without its result",
    )

    # A second writer records a cancel between the end's read and its commit.
    r.store[].before_next(Hook.request_cancel(id))
    var stale = try_end(r.jobs, id, exited(0))
    check(
        stale.failed_with(JobStoreError.stale(id)),
        name,
        "an end over a changed job was not stale (got " + stale.show() + ")",
    )
    job = stored(r.jobs, id, name)
    check(
        job.state == JobState.Running
        and job.cancel_requested
        and job.result is None
        and job.retention_ends is None,
        name,
        "the stale end wrote part of the end",
    )

    var commits = r.store[].commit_stats().txns
    var ended = ended_job(r.jobs, id, cancelled(), name)
    check(
        r.store[].commit_stats().txns == commits + 1,
        name,
        "the end took more than one commit",
    )
    check(
        ended.result is not None and ended.retention_ends is not None,
        name,
        "the end has no result or no retention end",
    )
    check(
        stored(r.jobs, id, name) == ended, name, "not what was stored"
    )
