# =============================================================================
# test_pass_absent.mojo: what the job pass does with the hosts it reads absent,
# silent, or returning.
#
# The port of the tests `a_silence_inside_the_limit_shows_and_ends_nothing`,
# `absent_frees_and_the_job_is_lost`, `a_returning_host_that_does_not_list_a_
# running_job_loses_it`, `cancel_then_absent_is_lost_with_cancel_requested`,
# `a_host_with_no_row_is_lost_once_by_the_pass_that_claims_the_period`,
# `a_host_whose_row_was_deleted_is_lost_by_the_tick_and_a_returning_one_is_not`
# and `the_rows_read_a_host_absent_only_when_it_has_no_row` of
# crates/js-lease-server/src/job_pass_tests.rs.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds; a
# tick is the job pass and the registry's advance; the provider's failed read is
# `Provider.fail`. The job service of the rig does not read the host silence
# from the rows (`js_job_service` has not ported it), so the assertions of
# `a_silence_inside_the_limit_shows_and_ends_nothing` on `host_silent_since_ms`
# (none before the grace, the instant the grace ran out after it, none again
# once the host beats) are not made; the rest of that test is.
#
# Catches a silence shorter than the server's limit that ends a silent host's
# jobs or frees their allocations, a host forgotten under its jobs, a free on
# an unknown or failed read, a free in a write of its own (each job's end and
# its free are one commit), a lost job a returning agent revives, a placed job
# taken for lost, a running job the returning host does not list left running,
# a job ended cancelled without a host report, a lost job whose record drops
# the cancel, a pass that bypasses its claim for a removal, one that reads
# absence from its own registry, one that settles a host again, the registry's
# removal still deciding, a removal of the row not read absent by the tick, a
# host that came back still read absent, and an unreadable row taken for a
# removal.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import AllocationStep, EndReason, JobId, JobState
from js_jobs._log import LogSink
from js_proto.job import JobState as WireState
from js_types import HostId
from js_wire import HeldState

from js_server_passes.job_pass import Passed, RowsObserver
from js_server_passes.loss import RowRead, Seen
from js_server_passes.testing_agent import FakeAgent, starts, stops
from js_server_passes.testing_pass import (
    HOUR,
    MINUTE,
    SECOND,
    Provider,
    agent_beat,
    api_get_job,
    api_get_result,
    delete_row,
    grace_ns,
    never,
    pass_over,
    started,
)
from js_server_passes.testing_rig import PassRig
from js_server_passes.testing import spec



def _is(rig: PassRig, id: JobId, state: JobState, step: AllocationStep) raises -> Bool:
    var states = rig.states(id)
    return states[0] == state and states[1] == step


def test_a_silence_inside_the_limit_shows_and_ends_nothing() raises:
    """A host silent for a month, hourly ticks over, ends none of its jobs,
    frees no allocation, and does not end a queued job; the registry still
    holds it."""
    var rig = PassRig.clocked(never())
    rig.register("host-a", True)
    var agent = FakeAgent("host-a")
    var running = started(rig, agent, "job-run", True)
    var starting = started(rig, agent, "job-start", False)
    agent_beat(rig, agent)

    rig.advance(grace_ns() + 1_000_000)
    var waiting = rig.queue("job-waits", spec(None))
    for _ in range(30 * 24):
        rig.advance(HOUR)
        rig.tick()
    assert_true(_is(rig, running, JobState.Running, AllocationStep.Booked), "running")
    assert_true(_is(rig, starting, JobState.Starting, AllocationStep.Booked), "starting")
    assert_true(rig.job(waiting).state == JobState.Queued, "queued")
    var a = HostId.new("host-a")
    var held = False
    for view in rig.server.registry.hosts():
        if view.id == a:
            held = True
    assert_true(held, "the registry still holds the host")
    agent.take(rig.beat(agent))


def test_absent_frees_and_the_job_is_lost() raises:
    """A read that is not absent (unknown, failed, present) writes nothing;
    absent ends the three jobs of the host in job id order, each end and its
    free one commit, and the returning host is told to stop the running one
    while the pass after it finds nothing."""
    var rig = PassRig.clocked(never())
    rig.register("host-a", True)
    var agent = FakeAgent("host-a")
    var running = started(rig, agent, "job-run", True)
    var starting = started(rig, agent, "job-start", False)
    var placed = rig.place_once("job-placed", "host-a")
    var provider = Provider()

    var before = rig.commits()
    for step in range(4):
        if step == 1:
            provider.fail("host-a")
        elif step == 3:
            provider.set("host-a", Seen.Present)
        else:
            provider.set("host-a", Seen.Unknown)
        assert_true(pass_over(rig, never(), provider) == Passed(), "a read that is not absent")
        rig.advance(5 * SECOND)
    assert_equal(rig.commits(), before, "a read that is not absent wrote something")

    provider.set("host-a", Seen.Absent)
    var passed = pass_over(rig, never(), provider)
    # In job id order: job-placed, job-run, job-start.
    assert_equal(len(passed.lost), 3)
    assert_true(passed.lost[0] == placed, "job-placed")
    assert_true(passed.lost[1] == running, "job-run")
    assert_true(passed.lost[2] == starting, "job-start")
    assert_equal(rig.commits(), before + 3, "each end and its free are one commit")
    var all = List[JobId]()
    all.append(running.copy())
    all.append(starting.copy())
    all.append(placed.copy())
    for id in all:
        var freed = rig.allocation(id)
        assert_true(rig.job(id).state == JobState.Lost, "lost")
        assert_true(freed.step == AllocationStep.Freed, "freed")
        assert_true(freed.end_reason.value() == EndReason.HostAbsent, "for the host's absence")

    var reply = rig.beat(agent)
    var told = stops(reply)
    var told_run = False
    for id in told:
        if id == "job-run":
            told_run = True
    assert_true(told_run, "the returning host is told to stop the running job")
    assert_true(rig.job(running).state == JobState.Lost, "the lost job stays lost")
    assert_true(pass_over(rig, never(), provider) == Passed(), "nothing is settled twice")


def test_a_returning_host_that_does_not_list_a_running_job_loses_it() raises:
    """A listing that omits a running job of the same session loses nothing; the
    first listing after a hello that omits it loses it (freed), keeps the job it
    lists and the placed job, whose start is due again."""
    var rig = PassRig.clocked(never())
    rig.register("host-a", True)
    var agent = FakeAgent("host-a")
    var gone = started(rig, agent, "job-gone", True)
    var kept = started(rig, agent, "job-kept", True)
    var placed = rig.place("job-placed", "host-a")
    var kept_allocation = String(rig.allocation(kept).allocation_id)

    # The same session omits the job: that is no hello, so nothing is lost.
    var forgetful = FakeAgent("host-a")
    forgetful.hold("job-kept", kept_allocation, HeldState.Running)
    _ = rig.beat(forgetful)
    assert_true(_is(rig, gone, JobState.Running, AllocationStep.Booked), "no hello, nothing lost")

    # The agent restarts: past the grace (a host heard within it cannot say
    # hello again), a new hello, and a listing of the job it kept.
    rig.advance(grace_ns() + SECOND)
    rig.register("host-a", True)
    var reply = rig.beat(forgetful)
    assert_true(_is(rig, gone, JobState.Lost, AllocationStep.Freed), "the unlisted job is lost")
    assert_true(_is(rig, kept, JobState.Running, AllocationStep.Booked), "the listed job is kept")
    assert_true(_is(rig, placed, JobState.Placed, AllocationStep.Booked), "the placed job is kept")
    var started_now = starts(reply)
    assert_equal(len(started_now), 1)
    assert_equal(started_now[0].job_id, "job-placed")


def test_cancel_then_absent_is_lost_with_cancel_requested() raises:
    """A job asked to cancel on a host read absent is lost, not cancelled, with
    its intent kept and its allocation freed; one on a host merely silent, read
    unknown, stays running with its intent and its allocation booked."""
    var rig = PassRig.clocked(never())
    rig.register("host-a", True)
    rig.register("host-b", True)
    var a = FakeAgent("host-a")
    var b = FakeAgent("host-b")
    var doomed = started(rig, a, "job-a", True)
    var waiting = started(rig, b, "job-b", True)
    _ = rig.jobs[].request_cancel(doomed)
    _ = rig.jobs[].request_cancel(waiting)
    var provider = Provider()
    provider.set("host-a", Seen.Absent)
    provider.set("host-b", Seen.Unknown)
    rig.advance(grace_ns() + SECOND)
    _ = pass_over(rig, never(), provider)
    rig.tick()

    assert_true(_is(rig, doomed, JobState.Lost, AllocationStep.Freed), "lost")
    var shown = api_get_job(rig, doomed)
    assert_true(shown.cancel_requested, "the job service shows the intent")
    var result = api_get_result(rig, doomed)
    assert_equal(result.state.value, WireState.JOB_STATE_LOST)

    assert_true(_is(rig, waiting, JobState.Running, AllocationStep.Booked), "running")
    assert_true(rig.job(waiting).cancel_requested, "the intent is kept")


def test_a_host_with_no_row_is_lost_once_by_the_pass_that_claims_the_period() raises:
    """A host that holds a live allocation and has no row is lost by the pass of
    the server that claims the period; a period another server claimed is left
    to it; the next pass finds nothing to settle."""
    var rig = PassRig.clocked(never())
    rig.set_duty_period(MINUTE)
    var placed = rig.place_once("job-a", "host-a")
    assert_true(rig.jobs[].claim_duty("job-pass", MINUTE), "another server claims the period")
    assert_true(not rig.server.job_pass(), "the period is left to it")
    assert_true(_is(rig, placed, JobState.Placed, AllocationStep.Booked), "placed")

    rig.advance(MINUTE)
    var seen = rig.server.job_pass()
    assert_true(Bool(seen) and seen.value().did_run(), "the pass ran")
    assert_true(_is(rig, placed, JobState.Lost, AllocationStep.Freed), "lost")
    assert_true(rig.allocation(placed).end_reason.value() == EndReason.HostAbsent, "absent")
    var again = pass_over(rig, never(), RowsObserver(rig.server.log))
    assert_true(again == Passed(), "the host is settled once")


def test_a_host_whose_row_was_deleted_is_lost_by_the_tick_and_a_returning_one_is_not() raises:
    """The registry removing a host whose row stays loses nothing; the row
    deleted loses the host's job at the next tick; a host whose row is deleted
    and that says hello again before the tick keeps its job, which its first
    listing (omitting it) then loses."""
    var rig = PassRig.clocked(never())
    rig.register("host-a", True)
    rig.register("host-b", True)
    var a = FakeAgent("host-a")
    var b = FakeAgent("host-b")
    var on_a = started(rig, a, "job-a", True)
    var on_b = started(rig, b, "job-b", True)

    var host_a = HostId.new("host-a")
    rig.server.registry.drain(host_a)
    rig.server.registry.release_host(host_a)
    rig.server.registry.remove(host_a)
    rig.tick()
    assert_true(_is(rig, on_a, JobState.Running, AllocationStep.Booked), "the registry's removal decided")

    delete_row(rig, host_a)
    rig.tick()
    assert_true(_is(rig, on_a, JobState.Lost, AllocationStep.Freed), "the row's removal decided")
    assert_true(_is(rig, on_b, JobState.Running, AllocationStep.Booked), "the other host is kept")

    # The row deleted, then written again by a hello before any tick: not
    # absent.
    var host_b = HostId.new("host-b")
    delete_row(rig, host_b)
    rig.advance(grace_ns() + SECOND)
    rig.register("host-b", True)
    rig.tick()
    assert_true(_is(rig, on_b, JobState.Running, AllocationStep.Booked), "not absent after a hello")
    var fresh = FakeAgent("host-b")
    agent_beat(rig, fresh)
    assert_true(_is(rig, on_b, JobState.Lost, AllocationStep.Freed), "the first listing omitted it")


def test_the_rows_read_a_host_absent_only_when_it_has_no_row() raises:
    """No row is absent; a row that could not be read is unknown, never absent,
    and said so."""
    var host = HostId.new("host-a")
    var log = LogSink.capturing()
    var rows = RowsObserver(log)
    assert_true(rows.observe(host, RowRead(None, False)) == Seen.Absent, "no row is absent")
    assert_equal(len(log.lines()), 0)
    assert_true(rows.observe(host, RowRead(None, True)) == Seen.Unknown, "an unreadable row is unknown")
    var text = log.text()
    assert_true("a host whose row cannot be read is not read absent" in text, text)
    assert_true("host-a" in text, text)


def main() raises:
    test_a_silence_inside_the_limit_shows_and_ends_nothing()
    test_absent_frees_and_the_job_is_lost()
    test_a_returning_host_that_does_not_list_a_running_job_loses_it()
    test_cancel_then_absent_is_lost_with_cancel_requested()
    test_a_host_with_no_row_is_lost_once_by_the_pass_that_claims_the_period()
    test_a_host_whose_row_was_deleted_is_lost_by_the_tick_and_a_returning_one_is_not()
    test_the_rows_read_a_host_absent_only_when_it_has_no_row()
    print("test_pass_absent: ok")
