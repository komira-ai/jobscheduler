# =============================================================================
# test_per_job_more.mojo: what the per-job half of a heartbeat does for a host
# that polls its dispatch queue, for an allocation whose job row is gone, for a
# job a retry sent back to the queue, and for results it cannot answer.
#
# New tests, over the behaviour of crates/js-lease-server/src/per_job.rs
# (`commands_over`, `carried_by_queue`, `stops_for`, `starts_for`,
# `exclusive_of`), per_job_listing.rs (`judge`) and per_job_result.rs
# (`output_of`, `tell_started`, `report`) as the Rust tests of per_job_tests.rs
# and agent_api/dispatch_tests.rs assert it.
#
# Differences from the Rust tests: the dispatch queue is the store's, read
# through `JobStore.dispatch_queue`; a job whose row is gone is one the
# retention sweep deleted (`JobStore.tick`).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import (
    AllocationStep,
    AttemptRecord,
    DispatchKind,
    EndReason,
    JobEnd,
    JobId,
    JobState,
    LogLengths,
    Retention,
)
from js_wire import HeldJob, HeldState, JobResult, LogReport, Outcome, StopReason

from js_server_passes.limits import JobLimits
from js_server_passes.metrics import PassMetrics
from js_server_passes.per_job_result import tell_started
from js_server_passes.testing import booked_share, exited, placed, run, secs, spec, tables
from js_server_passes.testing_loss import at, at_default
from js_server_passes.testing_per_job import (
    beat_context,
    ended,
    host_a,
    listed,
    listed_end,
    output_of,
    result,
    running,
    serve_beat,
    starts_of,
    status,
    stop_reasons,
    stops_of,
)


def test_a_host_that_polls_is_sent_no_start_or_stop_the_dispatch_queue_hands_out() raises:
    """A host that polls its dispatch queue is sent no start and no stop of an
    allocation the queue carries one of, in the reply to its heartbeat: the poll
    hands them out. A host that does not poll is sent both."""
    var r = tables()
    var fresh = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].id.copy()
    var cancelled = placed(r.jobs, "job-b", "host-a", spec(None), booked_share())[0].id.copy()
    _ = run(r.jobs, cancelled)
    _ = r.jobs.request_cancel(cancelled)
    var queue = r.jobs.dispatch_queue(host_a())
    var queued_starts = 0
    var queued_stops = 0
    for i in range(len(queue)):
        if queue[i].kind == DispatchKind.Start:
            queued_starts += 1
        if queue[i].kind == DispatchKind.Stop:
            queued_stops += 1
    assert_true(queued_starts >= 1 and queued_stops == 1, "a start and a stop are queued")

    var listing = List[HeldJob]()
    listing.append(running("job-b"))
    var plain = beat_context(PassMetrics(), JobLimits.default(), None)
    var sent = serve_beat(r.jobs, plain, listing, List[String](), 8)
    var started = starts_of(sent.commands)
    assert_equal(len(started), 1)
    assert_equal(started[0].job_id, "job-a")
    var stopped = stops_of(sent.commands)
    assert_equal(len(stopped), 1)
    assert_equal(stopped[0], "job-b")

    var polling = beat_context(PassMetrics(), JobLimits.default(), None)
    polling.polls_dispatch = True
    var left = serve_beat(r.jobs, polling, listing, List[String](), 8)
    assert_equal(len(left.commands), 0)
    assert_true(r.jobs.get_job(fresh).value().state == JobState.Placed)


def test_an_allocation_whose_job_row_is_gone_is_sent_no_stop_start_or_prepare() raises:
    """A live allocation whose job the retention sweep deleted is sent nothing
    and names no exclusive allocation; the host that lists the job is told it is
    unknown, and the listed job it holds is not stopped."""
    var r = tables()
    r.clock.advance_ns(secs(3600))
    var swept = at(r, "job-swept", "host-a", JobState.Running)
    var kept = at(r, "job-kept", "host-a", JobState.Running)
    _ = r.jobs.end_job(swept, exited(0))
    r.clock.advance_ns(Retention.DEFAULT.window_ns())
    _ = r.jobs.tick()
    assert_true(not r.jobs.get_job(swept))
    var listing = List[HeldJob]()
    listing.append(running("job-swept"))
    listing.append(running("job-kept"))
    var reply = serve_beat(
        r.jobs, beat_context(PassMetrics(), JobLimits.default(), None), listing, List[String](), 8
    )
    assert_equal(len(reply.commands), 0)
    assert_true(not reply.exclusive)
    assert_equal(len(reply.unknown_jobs), 1)
    assert_equal(reply.unknown_jobs[0], "job-swept")
    assert_true(r.jobs.get_job(kept).value().state == JobState.Running)


def test_a_job_a_retry_sent_back_to_the_queue_is_told_to_stop_as_replaced() raises:
    """A host that lists a job without its result whose attempt there a retry
    ended (the job is queued again) is told to stop it as replaced, whether the
    allocation of that attempt is still live or already freed."""
    var r = tables()
    var live = at_default(r, "job-live", "host-a", JobState.Running)
    var freed = at_default(r, "job-freed", "host-a", JobState.Running)
    var ids = List[JobId]()
    ids.append(live.copy())
    ids.append(freed.copy())
    for i in range(len(ids)):
        var queued = r.jobs.retry_txn(ids[i], AttemptRecord.of_end(JobEnd.lost()), r.jobs.now())
        assert_true(queued.state == JobState.Queued)
    assert_true(r.jobs.get_allocation(live).value().step == AllocationStep.Releasing)
    _ = r.jobs.free(freed, EndReason.HostAbsent)
    var listing = List[HeldJob]()
    listing.append(running("job-freed"))
    listing.append(running("job-live"))
    var reply = serve_beat(
        r.jobs, beat_context(PassMetrics(), JobLimits.default(), None), listing, List[String](), 8
    )
    var told = stop_reasons(reply.commands)
    assert_equal(len(told), 2)
    var names = List[String]()
    for i in range(len(told)):
        assert_true(Bool(told[i][1]) and told[i][1].value() == StopReason.Replaced, told[i][0])
        names.append(told[i][0].copy())
    assert_true("job-freed" in names and "job-live" in names, "both are told to stop")


def test_a_result_with_a_log_report_is_stored_with_the_stream_lengths_when_it_is_consistent() raises:
    """A result that carries a log report ends the job with the stream lengths
    it reports; a report in which a stream dropped more bytes than it had is
    dropped, the rest of the result still stored."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var reported = ended(Outcome.Succeeded, status(0))
    reported.logs = Optional[LogReport](LogReport(100, 200, 10, 20))
    var logs = output_of(job, reported).logs.copy()
    assert_true(Bool(logs))
    assert_true(logs.value() == LogLengths(100, 200, 10, 20))
    reported.logs = Optional[LogReport](LogReport(100, 200, 101, 20))
    assert_true(not output_of(job, reported).logs)


def test_a_job_without_both_stamps_is_not_told_as_started() raises:
    """A job the listing moved to running is told to the metrics once, from its
    placement to its start; one whose record holds no start stamp or no
    placement stamp is not told."""
    var r = tables()
    var id = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].id.copy()
    _ = run(r.jobs, id)
    var job = r.jobs.get_job(id).value().copy()
    var context = beat_context(PassMetrics(), JobLimits.default(), None)
    tell_started(context, JobState.Placed, job)
    assert_equal(len(context.metrics.started()), 1)
    var unstarted = job.copy()
    unstarted.started_at = None
    tell_started(context, JobState.Placed, unstarted)
    var unplaced = job.copy()
    unplaced.placed_at = None
    tell_started(context, JobState.Placed, unplaced)
    assert_equal(len(context.metrics.started()), 1)


def test_a_result_whose_outcome_this_version_does_not_know_is_left_unanswered() raises:
    """A listed result whose outcome this version does not know gets no verdict
    and moves nothing: the job stays running and the agent lists it again."""
    var r = tables()
    var made = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())
    _ = run(r.jobs, made[0].id)
    var metrics = PassMetrics()
    var unknown = result("job-a", String(made[1].allocation_id), Outcome.Unknown, None)
    assert_true(not listed_end(r.jobs, metrics, unknown^))
    assert_true(r.jobs.get_job(made[0].id).value().state == JobState.Running)


def main() raises:
    test_a_host_that_polls_is_sent_no_start_or_stop_the_dispatch_queue_hands_out()
    test_an_allocation_whose_job_row_is_gone_is_sent_no_stop_start_or_prepare()
    test_a_job_a_retry_sent_back_to_the_queue_is_told_to_stop_as_replaced()
    test_a_result_with_a_log_report_is_stored_with_the_stream_lengths_when_it_is_consistent()
    test_a_job_without_both_stamps_is_not_told_as_started()
    test_a_result_whose_outcome_this_version_does_not_know_is_left_unanswered()
    print("test_per_job_more: PASS")
