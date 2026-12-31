# =============================================================================
# test_loss_silent.mojo: the third way a job becomes lost: its host is silent
# past the limit its welcome carried (`lose_silent`).
#
# The port of the tests `a_host_silent_for_the_limit_has_its_live_jobs_lost_
# and_its_allocations_released`, `a_host_is_ended_only_at_the_limit_its_row_
# holds_and_never_without_one`, `a_later_hello_without_a_limit_turns_the_host_
# off_and_one_with_a_limit_turns_it_on`, `a_beat_that_lands_before_an_end_
# commits_ends_nothing_more_on_the_host`, `a_job_another_writer_ends_meanwhile_
# keeps_its_end_and_the_rest_are_lost` and `a_failed_end_is_the_stores_error_
# and_changes_nothing` of crates/js-lease-server/src/job_loss_tests.rs.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds; the
# second writer of the two racing tests is a `Hook` of the rig's store (a second
# job store over the same rows, run just before the next commit).
#
# Catches a host ended a moment before the limit, or not at it; a job of a host
# heard within the limit, or of a host with no row, ended; a retry of a job
# with no policy, which the farm requeues on any other loss but never on a
# silent host; a cancel intent turned into a cancel or dropped; an ended job's
# end replaced; an allocation freed rather than released; a floor ignored; a
# second pass that ends anything again; a limit read from anywhere but the row;
# a limit kept across a hello that carries none; a pass that goes on ending a
# host's jobs after a beat landed; and a commit the store failed taken as an
# end, or swallowed.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import (
    AllocationStep,
    JobEnd,
    JobId,
    JobState,
    LostCause,
    Output,
    StartFailure,
)
from js_jobs_suite.hooks import Hook
from js_jobs_suite.interfere import INJECTED
from js_state import StoreTime
from js_types import HostId

from js_server_passes.loss_more import lose_silent
from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import Tables, exited, secs, tables
from js_server_passes.testing_loss import (
    LIMIT_NS,
    at_default,
    hello,
    hello_with,
)


def _silent_tables() raises -> Tables:
    """Job tables on a clock an hour past its origin."""
    var r = tables()
    r.clock.advance_ns(secs(3600))
    return r^


def _silent_pass(r: Tables) raises -> List[JobId]:
    """The third way over the jobs at the store's clock now, with no floor."""
    var now = r.jobs.now()
    return lose_silent(r.jobs, StoreTime.ZERO, now, PassMetrics())


def _silenced(
    r: Tables,
    id: JobId,
    state: JobState,
    cause: Optional[LostCause],
    step: AllocationStep,
    what: String,
) raises:
    """The job `id` is in `state` with the lost cause `cause` and its
    allocation at `step`."""
    var job = r.jobs.get_job(id).value().copy()
    var found = r.jobs.get_allocation(id).value().step
    assert_true(job.state == state, what + ": state of " + String(id.as_str()))
    assert_equal(
        Bool(job.lost_cause), Bool(cause), what + ": cause of " + String(id.as_str())
    )
    if cause:
        assert_true(
            job.lost_cause.value() == cause.value(),
            what + ": cause of " + String(id.as_str()),
        )
    assert_true(found == step, what + ": step of " + String(id.as_str()))


def _same(found: List[JobId], expected: List[JobId], what: String) raises:
    """`found` is `expected`, in order."""
    assert_equal(len(found), len(expected), what)
    for i in range(len(found)):
        assert_true(found[i] == expected[i], what + ": " + String(found[i].as_str()))


def _one(id: JobId) -> List[JobId]:
    """The list of the one id `id`."""
    var out = List[JobId]()
    out.append(id.copy())
    return out^


def test_a_host_silent_for_the_limit_has_its_live_jobs_lost_and_its_allocations_released() raises:
    """A host heard the limit or more before the pass has each of its placed,
    starting and running jobs (a cancel asked for or not) ended as lost with
    the cause host-silent, never retried, its allocation released and not
    freed; a job that already ended keeps its end; a host heard within the
    limit and a host with no row lose nothing; a floor inside the limit
    holds the pass back; a second pass ends nothing."""
    var r = _silent_tables()
    _ = hello(r.jobs, "host-a")
    var running = at_default(r, "job-run", "host-a", JobState.Running)
    var starting = at_default(r, "job-start", "host-a", JobState.Starting)
    var placed = at_default(r, "job-placed", "host-a", JobState.Placed)
    var asked = at_default(r, "job-asked", "host-a", JobState.Running)
    _ = r.jobs.request_cancel(asked)
    var timed_out = at_default(r, "job-timeout", "host-a", JobState.Starting)
    _ = r.jobs.end_job(timed_out, JobEnd.failed_to_start(StartFailure.StartTimeout))
    var rowless = at_default(r, "job-rowless", "host-none", JobState.Running)
    r.clock.advance_ns(LIMIT_NS // 2)
    _ = hello(r.jobs, "host-b")
    var heard = at_default(r, "job-heard", "host-b", JobState.Running)

    # The boundary is measured from host-a's row: every commit of the fake
    # moves its clock on.
    var row = r.jobs.read_node(HostId.new("host-a")).value().copy()
    var limit_at = row.record.heard_at.saturating_add(LIMIT_NS)
    var before = row.record.heard_at.saturating_add(LIMIT_NS - 1_000_000)
    var none = Optional[LostCause]()
    var metrics = PassMetrics()
    assert_equal(
        len(lose_silent(r.jobs, StoreTime.ZERO, before, metrics)),
        0,
        "a moment before the limit",
    )
    var floor = row.record.heard_at.saturating_add(secs(1))
    assert_equal(
        len(lose_silent(r.jobs, floor, limit_at, metrics)),
        0,
        "a floor inside the limit",
    )

    var lost = lose_silent(r.jobs, StoreTime.ZERO, limit_at, metrics)
    # In job id order.
    var expected = List[JobId]()
    expected.append(asked.copy())
    expected.append(placed.copy())
    expected.append(running.copy())
    expected.append(starting.copy())
    _same(lost, expected, "the jobs lost")
    assert_equal(metrics.lost(), 4)
    var host_silent = Optional[LostCause](LostCause.HostSilent)
    for i in range(len(lost)):
        _silenced(r, lost[i], JobState.Lost, host_silent, AllocationStep.Releasing, "silent")
        assert_equal(r.jobs.get_job(lost[i]).value().attempt.number(), UInt32(1))
    assert_true(r.jobs.get_job(asked).value().cancel_requested)
    _silenced(
        r,
        timed_out,
        JobState.failed_to_start(StartFailure.StartTimeout),
        none,
        AllocationStep.Releasing,
        "timed out",
    )
    _silenced(r, rowless, JobState.Running, none, AllocationStep.Booked, "rowless")
    _silenced(r, heard, JobState.Running, none, AllocationStep.Booked, "heard")
    assert_equal(
        len(lose_silent(r.jobs, StoreTime.ZERO, limit_at, metrics)),
        0,
        "a second pass",
    )


def test_a_host_is_ended_only_at_the_limit_its_row_holds_and_never_without_one() raises:
    """A host whose row holds no limit is never ended for silence, a host's own
    limit is read from its row (one host's limit is not applied to another),
    and a host whose row holds twice the limit of another is ended at its own
    limit."""
    var r = _silent_tables()
    _ = hello_with(r.jobs, "host-none", None)
    _ = hello(r.jobs, "host-short")
    _ = hello_with(r.jobs, "host-long", Optional[UInt64](2 * LIMIT_NS // 1_000_000))
    var none = at_default(r, "job-none", "host-none", JobState.Running)
    var short = at_default(r, "job-short", "host-short", JobState.Running)
    var longer = at_default(r, "job-long", "host-long", JobState.Running)
    var no_cause = Optional[LostCause]()

    r.clock.advance_ns(LIMIT_NS + LIMIT_NS // 2)
    _same(_silent_pass(r), _one(short), "one limit and a half")
    _silenced(r, none, JobState.Running, no_cause, AllocationStep.Booked, "none after one limit")
    _silenced(r, longer, JobState.Running, no_cause, AllocationStep.Booked, "long after one limit")
    r.clock.advance_ns(10 * LIMIT_NS)
    _same(_silent_pass(r), _one(longer), "ten limits")
    _silenced(r, none, JobState.Running, no_cause, AllocationStep.Booked, "ten limits, no limit held")


def test_a_later_hello_without_a_limit_turns_the_host_off_and_one_with_a_limit_turns_it_on() raises:
    """A host whose later hello sent no limit (an agent that no longer reports
    `silence-bound`, or a server without the field) is silent for ten limits
    and nothing ends, and a hello that sends a limit again turns the pass
    on."""
    var r = _silent_tables()
    _ = hello(r.jobs, "host-a")
    _ = hello_with(r.jobs, "host-a", None)
    var running = at_default(r, "job-run", "host-a", JobState.Running)
    r.clock.advance_ns(10 * LIMIT_NS)
    assert_equal(len(_silent_pass(r)), 0)
    _ = hello(r.jobs, "host-a")
    r.clock.advance_ns(LIMIT_NS)
    _same(_silent_pass(r), _one(running), "after a hello with a limit")


def test_a_beat_that_lands_before_an_end_commits_ends_nothing_more_on_the_host() raises:
    """A pass that finds a beat of the host landed between its read of the
    host's row and an end: the first end conflicts, and nothing of the host
    ends."""
    var r = _silent_tables()
    var epoch = hello(r.jobs, "host-a")
    var first = at_default(r, "job-a", "host-a", JobState.Running)
    var second = at_default(r, "job-b", "host-a", JobState.Running)
    r.clock.advance_ns(LIMIT_NS)
    r.store[].before_next(
        Hook.beat_node(
            HostId.new("host-a"),
            epoch,
            Optional[UInt64](),
            want_applied=True,
        )
    )
    assert_equal(len(_silent_pass(r)), 0)
    var no_cause = Optional[LostCause]()
    _silenced(r, first, JobState.Running, no_cause, AllocationStep.Booked, "first")
    _silenced(r, second, JobState.Running, no_cause, AllocationStep.Booked, "second")


def test_a_job_another_writer_ends_meanwhile_keeps_its_end_and_the_rest_are_lost() raises:
    """A job another writer ended between the pass's read and its end is not
    counted as lost, or given the cause, and the pass goes on with the host's
    other jobs: another writer ends the first two jobs just before the first
    end commits, so that commit is stale and the second end finds its job
    ended; the third is lost."""
    var r = _silent_tables()
    _ = hello(r.jobs, "host-a")
    var stale = at_default(r, "job-a", "host-a", JobState.Running)
    var ended = at_default(r, "job-b", "host-a", JobState.Running)
    var lost = at_default(r, "job-c", "host-a", JobState.Running)
    r.clock.advance_ns(LIMIT_NS)
    r.store[].before_next(
        Hook.end_job(stale, exited(0)).then(Hook.end_job(ended, exited(0)))
    )
    _same(_silent_pass(r), _one(lost), "the jobs lost")
    var no_cause = Optional[LostCause]()
    _silenced(r, stale, JobState.Succeeded, no_cause, AllocationStep.Releasing, "stale")
    _silenced(r, ended, JobState.Succeeded, no_cause, AllocationStep.Releasing, "ended")
    _silenced(
        r,
        lost,
        JobState.Lost,
        Optional[LostCause](LostCause.HostSilent),
        AllocationStep.Releasing,
        "lost",
    )


def test_a_failed_end_is_the_stores_error_and_changes_nothing() raises:
    """A commit the store failed is the pass's answer, not an end and not
    swallowed, and the job is as it was."""
    var r = _silent_tables()
    _ = hello(r.jobs, "host-a")
    var running = at_default(r, "job-a", "host-a", JobState.Running)
    r.clock.advance_ns(LIMIT_NS)
    r.store[].fail_next()
    var failed = String()
    try:
        _ = _silent_pass(r)
    except e:
        failed = String(e)
    assert_true(String(INJECTED) in failed, failed)
    _silenced(
        r,
        running,
        JobState.Running,
        Optional[LostCause](),
        AllocationStep.Booked,
        "after the failed end",
    )


def main() raises:
    test_a_host_silent_for_the_limit_has_its_live_jobs_lost_and_its_allocations_released()
    test_a_host_is_ended_only_at_the_limit_its_row_holds_and_never_without_one()
    test_a_later_hello_without_a_limit_turns_the_host_off_and_one_with_a_limit_turns_it_on()
    test_a_beat_that_lands_before_an_end_commits_ends_nothing_more_on_the_host()
    test_a_job_another_writer_ends_meanwhile_keeps_its_end_and_the_rest_are_lost()
    test_a_failed_end_is_the_stores_error_and_changes_nothing()
    print("test_loss_silent: PASS")
