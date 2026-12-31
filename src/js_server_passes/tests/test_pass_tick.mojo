# =============================================================================
# test_pass_tick.mojo: the job pass of the tick across restarts, failures and
# the change feed.
#
# The port of the tests `an_outage_longer_than_max_queue_wait_fails_no_queued_
# job`, `a_job_pass_reads_no_wall_clock`, `a_failed_pass_changes_nothing_and_
# the_next_one_acts`, `a_pass_logs_the_jobs_it_ended_and_a_failed_pass_says_the_
# next_tick_passes`, `the_job_pass_trims_the_feed_to_the_newest_changes`, `a_
# failed_feed_trim_does_not_fail_the_pass_and_the_next_tick_trims` and `a_server_
# without_a_feed_handle_trims_nothing` of crates/js-lease-server/src/
# job_pass_tests.rs.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds; a
# tick is the job pass and the registry's advance; the server's lines are its
# `LogSink`'s, read since the last time a test took them; the last step of `a_
# failed_pass_changes_nothing_and_the_next_one_acts` (a server with no job
# tables, whose pass does nothing) is not ported: a `PassServer` always holds
# its tables.
#
# Catches every queued job failed at the first tick after an outage, a result
# deleted before a client could read it, a raise that adds the grace to a later
# deadline or stretches on each restart, a stray read of a wall clock, a failed
# pass that settles what it did not act on, a line logged at every pass,
# counts that are not the pass's, a failed pass that says nothing, a tick that
# never trims the feed, one that keeps more or fewer than the newest N changes,
# one that trims by a clock, a feed trim whose failure fails the pass or is
# never tried again, and a server never given a feed trimming one.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import BOOT_GRACE_NS, JobState, Retention, StartFailure
from js_state import Revision, StoreError

from js_server_passes.limits import JobLimits
from js_server_passes.testing import spec
from js_server_passes.testing_pass import (
    DAY,
    HOUR,
    MINUTE,
    SECOND,
    api_get_result,
    feed_after,
    head_of,
    never,
    pass_lines,
    refused_result,
    stale,
    trimming,
)
from js_server_passes.testing_rig import PassRig


def _no_capacity() -> JobState:
    return JobState.failed_to_start(StartFailure.NoCapacity)


def _queue_wait_at(offset: UInt64) raises -> Tuple[JobState, JobState]:
    """The states of a queued job of a rig whose clock starts `offset` past its
    start, one tick before its queue wait runs out and one tick at it."""
    var limits = JobLimits.default()
    limits.max_queue_wait_ns = 30 * MINUTE
    var rig = PassRig.clocked(limits)
    rig.advance(offset)
    var id = rig.queue("job-q", spec(None))
    rig.advance(30 * MINUTE - SECOND)
    rig.tick()
    var before = rig.job(id).state
    rig.advance(SECOND)
    rig.tick()
    return (before, rig.job(id).state)


def test_an_outage_longer_than_max_queue_wait_fails_no_queued_job() raises:
    """After an outage the first tick fails no queued job and deletes no result;
    the raise lasts the boot grace from the boot, a later job's own deadline past
    it keeps it, and a second boot raises the floor from the later boot alone."""
    var rig = PassRig.clocked_keeping(JobLimits.default(), Optional[Retention](Retention.new(HOUR)))
    var queued = rig.queue("job-queued", spec(None))
    var ended = rig.queue("job-ended", spec(None))
    _ = rig.jobs[].request_cancel(ended)
    rig.advance(150 * MINUTE)
    var later = rig.queue("job-later", spec(None))
    rig.advance(30 * MINUTE)

    var boot = rig.jobs[].now()
    assert_equal(rig.jobs[].raise_at_boot(boot), 3)
    rig.advance(5 * SECOND)
    rig.tick()
    assert_true(rig.job(queued).state == JobState.Queued, "queued")
    _ = api_get_result(rig, ended)
    rig.advance(115 * SECOND - SECOND)
    rig.tick()
    assert_true(rig.job(queued).state == JobState.Queued, "queued until the grace is out")
    rig.advance(SECOND)
    rig.tick()
    assert_true(rig.job(queued).state == _no_capacity(), "ended at the grace")
    assert_true(rig.job(later).state == JobState.Queued, "the later job keeps its own deadline")
    assert_equal(refused_result(rig, ended), "unknown-job")
    rig.advance(30 * MINUTE - 120 * SECOND)
    rig.tick()
    assert_true(rig.job(later).state == _no_capacity(), "the later job ended at its own")

    # Two boots a minute apart after another outage: the floor is the later boot
    # plus the grace, never the first floor plus it.
    var again = rig.queue("job-again", spec(None))
    rig.advance(3 * HOUR)
    var first = rig.jobs[].now()
    _ = rig.jobs[].raise_at_boot(first)
    rig.advance(MINUTE)
    var second = rig.jobs[].now()
    _ = rig.jobs[].raise_at_boot(second)
    var floor = rig.job(again).deadline_floor
    assert_true(Bool(floor), "the job has a floor")
    assert_true(floor.value() == second.saturating_add(BOOT_GRACE_NS), "the later boot plus the grace")
    rig.advance(BOOT_GRACE_NS - SECOND)
    rig.tick()
    assert_true(rig.job(again).state == JobState.Queued, "queued until the floor")
    rig.advance(SECOND)
    rig.tick()
    assert_true(rig.job(again).state == _no_capacity(), "ended at the floor")


def test_a_job_pass_reads_no_wall_clock() raises:
    """With the server's clock at its start and three centuries ahead, a queued
    job is queued a second before its wait and ends at it."""
    var near = _queue_wait_at(0)
    var far = _queue_wait_at(300 * 365 * DAY)
    assert_true(near[0] == JobState.Queued and near[1] == _no_capacity(), "near")
    assert_true(far[0] == JobState.Queued and far[1] == _no_capacity(), "far")


def test_a_failed_pass_changes_nothing_and_the_next_one_acts() raises:
    """A pass whose read the store fails changes nothing; the next pass ends the
    queued job."""
    var rig = PassRig.clocked(JobLimits.default())
    var id = rig.queue("job-q", spec(None))
    rig.advance(HOUR)
    rig.store[].fail_read_after(0)
    _ = rig.server.job_pass()
    assert_true(rig.job(id).state == JobState.Queued, "the failed pass changed nothing")
    _ = rig.server.job_pass()
    assert_true(rig.job(id).state == _no_capacity(), "the next pass acted")


def test_a_pass_logs_the_jobs_it_ended_and_a_failed_pass_says_the_next_tick_passes() raises:
    """A pass that changes nothing logs nothing; one that fails a queued job past
    its wait logs one line with one expired job and none unprepared, deleted or
    lost; a pass the store fails says the next tick passes again."""
    var rig = PassRig.clocked(JobLimits.default())
    var taken = 0
    _ = rig.server.job_pass()
    assert_equal(pass_lines(rig, taken), "")

    _ = rig.queue("job-q", spec(None))
    rig.advance(HOUR)
    _ = rig.server.job_pass()
    var text = pass_lines(rig, taken)
    var said = 0
    var line = String()
    for each in text.split("\n"):
        if "the job pass ended or deleted jobs" in each:
            said += 1
            line = String(each)
    assert_equal(said, 1, text)
    assert_true("unprepared=0 expired=1 deleted=0 lost=0" in line, text)

    _ = rig.queue("job-r", spec(None))
    rig.advance(HOUR)
    rig.store[].fail_read_after(0)
    _ = rig.server.job_pass()
    text = pass_lines(rig, taken)
    assert_true("the job pass failed; the next tick passes again" in text, text)
    assert_true("ended or deleted jobs" not in text, text)


def test_the_job_pass_trims_the_feed_to_the_newest_changes() raises:
    """The feed ends at exactly the newest five revisions with the cursor of
    every older reader refused, and a second tick with no new change trims
    nothing more; the clock does not move between the writes and the tick."""
    var rig = trimming(5)
    for n in range(8):
        _ = rig.queue("job-" + String(n), spec(None))
    var head = head_of(rig)
    assert_true(head > 5, "the writes made more changes than the feed keeps")
    rig.tick()
    var kept = feed_after(rig, head - 5)
    assert_equal(len(kept), 5)
    for i in range(5):
        assert_equal(kept[i], head - 4 + UInt64(i))
    var refused = False
    try:
        _ = feed_after(rig, head - 6)
    except e:
        refused = True
        assert_true(
            e == StoreError.stale_cursor(Revision(head - 6), Revision(head - 5)),
            "the cursor below the cutoff is stale",
        )
    assert_true(refused, "an older reader is refused")
    rig.tick()
    assert_equal(len(feed_after(rig, head - 5)), 5, "a second tick trims nothing more")


def test_a_failed_feed_trim_does_not_fail_the_pass_and_the_next_tick_trims() raises:
    """The store refuses the trim's read of the head after the pass has ended
    the queued job that outlived its wait: the job is ended all the same, the
    feed is untouched, and the next tick trims."""
    var limits = JobLimits.default()
    limits.max_queue_wait_ns = MINUTE
    limits.start_timeout_ns = HOUR
    var rig = PassRig.clocked(limits)
    rig.with_feed(1)
    var id = rig.queue("job-wait", spec(None))
    rig.advance(2 * MINUTE)
    rig.store[].fail_after(1)
    rig.tick()
    assert_true(rig.job(id).state == _no_capacity(), "the pass ran though the trim failed")
    assert_true(len(feed_after(rig, 0)) > 1, "the failed trim deleted nothing")
    rig.tick()
    assert_true(stale(rig, 0), "the next tick trimmed")


def test_a_server_without_a_feed_handle_trims_nothing() raises:
    """A server never given a feed to trim has its whole feed after a tick."""
    var rig = PassRig.clocked(never())
    _ = rig.queue("job-a", spec(None))
    rig.tick()
    assert_equal(UInt64(len(feed_after(rig, 0))), head_of(rig))


def main() raises:
    test_an_outage_longer_than_max_queue_wait_fails_no_queued_job()
    test_a_job_pass_reads_no_wall_clock()
    test_a_failed_pass_changes_nothing_and_the_next_one_acts()
    test_a_pass_logs_the_jobs_it_ended_and_a_failed_pass_says_the_next_tick_passes()
    test_the_job_pass_trims_the_feed_to_the_newest_changes()
    test_a_failed_feed_trim_does_not_fail_the_pass_and_the_next_tick_trims()
    test_a_server_without_a_feed_handle_trims_nothing()
    print("test_pass_tick: ok")
