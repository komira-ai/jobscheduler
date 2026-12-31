# =============================================================================
# test_alloc_history.mojo: the usage history row a free writes beside it: one
# row per free, what it names, books and measures.
#
# The port of the tests `a_freed_job_allocation_writes_one_usage_row`, `the_
# history_row_of_a_free_names_its_allocation_its_booking_and_its_reason` and
# `a_job_row_holds_the_peak_and_the_cpu_its_host_reported` of
# crates/js-lease-server/src/job_alloc_tests.rs. The rest of that file's
# history tests are in test_alloc_history_more.mojo.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds; the
# rows are read through `EndedHistory` over the rig's store
# (`testing_alloc.history_rows`).
#
# Catches a row written in a second transaction, twice, or not at all; a row
# lost for an id, a wrong booking, a reason recorded as another; a row that
# drops the job's measurement and a CPU divided by the wrong time.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import (
    AllocationStep,
    Booked,
    EndReason,
    JobEnd,
    JobId,
    JobState,
    NewJob,
    Output,
    ResourceUsage,
    keys,
)
from js_placer import class_name
from js_types import CpuSeries, HostId, MemorySeries, Prediction
from js_usage import (
    AllocationId,
    Booked as UsageBooked,
    DrainOutcome,
    EndedReason,
    EndedRow,
    JobOutcome,
    OutcomeReason,
    OutcomeState,
    Used,
)

from js_server_passes.alloc import (
    Freed,
    answer_retired,
    free_allocation,
)
from js_server_passes.alloc_history import (
    ended_reason,
    profile_of,
    used_of,
)
from js_server_passes.testing import (
    booked_share,
    exited,
    placed,
    run,
    secs,
    spec,
    tables,
)
from js_server_passes.testing_alloc import (
    history_rows,
    usage,
    usage_keys,
)


def _ms(ns: UInt64) -> UInt64:
    """`ns` nanoseconds in whole milliseconds."""
    return ns // 1_000_000


def _free_writes_one_row(freed: Freed, reason: EndedReason) raises:
    """Freeing the allocation of an exited job because `freed` writes exactly
    one usage history row, in the commit that frees; freeing again writes
    nothing; and a failed commit leaves neither the free nor the row."""
    var r = tables()
    var id = JobId.parse("job-a")
    _ = r.jobs.insert_queued(
        NewJob(
            id=Optional[JobId](id.copy()),
            spec=spec(None),
            priority=0,
            client=None,
        )
    )
    r.clock.advance_ns(secs(2))
    _ = r.jobs.place(id, HostId.new("host-a"), booked_share())
    r.clock.advance_ns(secs(1))
    _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    r.clock.advance_ns(secs(1))
    _ = r.jobs.transition(id, JobState.Starting, JobState.Running)
    r.clock.advance_ns(secs(5))
    _ = r.jobs.end_job(id, exited(0))
    r.clock.advance_ns(secs(1))

    r.store[].fail_next()
    var failed = False
    try:
        _ = free_allocation(r.jobs, id, freed)
    except:
        failed = True
    assert_true(failed, String(freed) + ": the failed commit did not raise")
    assert_equal(r.jobs.get_allocation(id).value().step, AllocationStep.Releasing)
    assert_equal(usage_keys(r), 0)

    var before = r.store[].commit_stats().txns
    var allocation = free_allocation(r.jobs, id, freed)
    assert_equal(r.store[].commit_stats().txns, before + 1)
    # The queue wait is submit to placement, the run start to end.
    var job = r.jobs.get_job(id).value().copy()
    var queued = _ms(allocation.created_at.since(job.submitted_at))
    var ran = _ms(job.ended_at.value().since(job.started_at.value()))
    assert_true(
        queued >= 2_000 and ran >= 5_000,
        String(freed) + ": " + String(queued) + " " + String(ran),
    )
    var ended = _ms(allocation.freed_at.value().ns)
    var row = EndedRow(
        id=AllocationId.parse("job-a"),
        profile=profile_of(job),
        host=Optional[HostId](HostId.new("host-a")),
        booked=Optional[UsageBooked](
            UsageBooked(
                whole_host=False, cpu_milli=1500, memory_bytes=UInt64(1) << 30
            )
        ),
        queued_ms=Optional[UInt64](queued),
        run_ms=Optional[UInt64](ran),
        ended_reason=reason,
        drain_outcome=DrainOutcome.None_,
        give_up_outcome=Optional[UInt32](),
        estimated_end=Optional[UInt64](),
        actual_end=ended,
        error_ms=Optional[Int64](),
        used=Optional[Used](),
        cpu_series=Optional[CpuSeries](),
        class_=Optional[String](class_name(job)),
        attempt=Optional[UInt32](),
        memory_series=Optional[MemorySeries](),
        started_ms=Optional[UInt64](_ms(job.started_at.value().ns)),
        prediction=Optional[Prediction](),
        # The job exited 0 before its host was confirmed gone or read absent:
        # its row says so either way.
        end=Optional[JobOutcome](
            JobOutcome(
                state=OutcomeState.Succeeded,
                reason=Optional[OutcomeReason](OutcomeReason.Exit),
            )
        ),
    )
    var rows = history_rows(r)
    assert_equal(len(rows), 1)
    assert_equal(rows[0], row)
    assert_equal(usage_keys(r), 2)

    before = r.store[].commit_stats().txns
    r.clock.advance_ns(secs(1))
    _ = free_allocation(r.jobs, id, freed)
    assert_equal(r.store[].commit_stats().txns, before)
    assert_equal(usage_keys(r), 2)


def test_a_freed_job_allocation_writes_one_usage_row() raises:
    """Freeing a job's allocation, on its host's confirmation or on the
    provider's absence, writes exactly one usage history row, in the commit
    that frees: keyed by the free's time and the job id, naming the host, what
    it booked, its queue wait (submit to placement, at least the 2 s the test
    waits) and its run time (start to end, at least 5 s), and the reason; that
    freeing again writes nothing; and that a failed commit leaves neither the
    free nor the row."""
    _free_writes_one_row(Freed.HostConfirmed, EndedReason.Released)
    _free_writes_one_row(Freed.ProviderAbsent, EndedReason.Lost)


def test_the_history_row_of_a_free_names_its_allocation_its_booking_and_its_reason() raises:
    """The history row of a job whose id the history's ids do not take (an
    upper-case letter) is named by the allocation's id, a whole-host allocation
    is recorded as booking the whole host, a cancel answered by a retired id
    records a job that never ran (zero run time) for the reason it was freed, a
    job whose row was swept is recorded with no queue wait or run time, and the
    history's reason for every reason an allocation is freed for."""
    var r = tables()
    var host = HostId.new("host-a")
    var upper = placed(
        r.jobs, "Job-Upper", "host-a", spec(None), Booked.whole_host()
    )
    r.clock.advance_ns(secs(1))
    _ = free_allocation(r.jobs, upper[0].id, Freed.ProviderAbsent)
    var hex = String(upper[1].allocation_id)
    var rows = history_rows(r)
    assert_equal(rows[0].id.as_str(), hex)
    assert_true(
        rows[0].booked.value()
        == UsageBooked(whole_host=True, cpu_milli=0, memory_bytes=0)
    )
    assert_equal(rows[0].run_ms.value(), UInt64(0))
    assert_true(rows[0].ended_reason == EndedReason.Lost)

    var cancelled = placed(
        r.jobs, "job-cancel", "host-a", spec(None), booked_share()
    )[0].id.copy()
    _ = r.jobs.request_cancel(cancelled)
    r.clock.advance_ns(secs(1))
    answer_retired(r.jobs, host, cancelled)
    rows = history_rows(r)
    assert_equal(rows[1].id.as_str(), "job-cancel")
    assert_equal(rows[1].run_ms.value(), UInt64(0))
    assert_true(rows[1].ended_reason == EndedReason.Released)

    var swept = placed(
        r.jobs, "job-swept", "host-a", spec(None), booked_share()
    )[0].id.copy()
    _ = r.jobs.end_job(swept, JobEnd.lost())
    r.delete_raw(keys.job(swept))
    r.clock.advance_ns(secs(1))
    _ = free_allocation(r.jobs, swept, Freed.HostConfirmed)
    rows = history_rows(r)
    assert_equal(rows[2].id.as_str(), "job-swept")
    assert_true(rows[2].queued_ms is None)
    assert_true(rows[2].run_ms is None)

    var none = Optional[EndReason]()
    assert_true(ended_reason(Optional[EndReason](EndReason.Exited)) == EndedReason.Released)
    assert_true(ended_reason(Optional[EndReason](EndReason.Memory)) == EndedReason.Released)
    assert_true(ended_reason(Optional[EndReason](EndReason.Cancelled)) == EndedReason.Released)
    assert_true(ended_reason(none) == EndedReason.Released)
    assert_true(
        ended_reason(Optional[EndReason](EndReason.WallLimit))
        == EndedReason.StoppedAtWallLimit
    )
    assert_true(ended_reason(Optional[EndReason](EndReason.HostAbsent)) == EndedReason.Lost)
    assert_true(
        ended_reason(Optional[EndReason](EndReason.FailedPrepare))
        == EndedReason.FailedToStart
    )
    assert_true(
        ended_reason(Optional[EndReason](EndReason.StartTimeout))
        == EndedReason.FailedToStart
    )
    assert_true(
        ended_reason(Optional[EndReason](EndReason.Refused))
        == EndedReason.FailedToStart
    )


def test_a_job_row_holds_the_peak_and_the_cpu_its_host_reported() raises:
    """What a job's usage history row says it used: its host's peak memory, and
    the CPU time it reported per second of its run (from its start to its end)
    as both its highest and its mean; nothing for a job whose host reported no
    usage or that has no result; and no CPU for a job that never started."""
    var r = tables()
    var peak = UInt64(3) << 30
    var out = Output()
    out.usage = Optional[ResourceUsage](usage(30, peak))
    var job = placed(r.jobs, "ran", "host-a", spec(None), booked_share())[0].copy()
    assert_true(used_of(job) is None, "no result")
    _ = run(r.jobs, job.id)
    r.clock.advance_ns(secs(10))
    var ended = r.jobs.end_job(job.id, JobEnd.exited(0, out.copy()))
    var timing_ran = ended.result.value().timing.ended_at.since(
        ended.result.value().timing.started_at.value()
    ) // 1000
    assert_true(timing_ran >= 10_000_000, String(timing_ran))
    var cpu = UInt64(30_000_000_000) // timing_ran
    assert_true(
        used_of(ended).value()
        == Used(cpu_milli=cpu, memory_bytes=peak, cpu_mean_milli=cpu)
    )

    var quiet = placed(r.jobs, "quiet", "host-a", spec(None), booked_share())[0].copy()
    var cancelled = r.jobs.end_job(
        quiet.id, JobEnd.cancelled(Optional[Int32](), Output())
    )
    assert_true(used_of(cancelled) is None, "no usage")

    var unstarted = placed(
        r.jobs, "unstarted", "host-a", spec(None), booked_share()
    )[0].copy()
    var never = r.jobs.end_job(
        unstarted.id, JobEnd.cancelled(Optional[Int32](), out^)
    )
    assert_true(
        used_of(never).value()
        == Used(cpu_milli=0, memory_bytes=peak, cpu_mean_milli=0),
        "never ran: no CPU",
    )


def main() raises:
    test_a_freed_job_allocation_writes_one_usage_row()
    test_the_history_row_of_a_free_names_its_allocation_its_booking_and_its_reason()
    test_a_job_row_holds_the_peak_and_the_cpu_its_host_reported()
    print("test_alloc_history: PASS")
