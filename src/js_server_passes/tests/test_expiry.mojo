# =============================================================================
# test_expiry.mojo: the time rules alone (`deadline`, `due`, `expire`), over the
# job tables on a manual clock.
#
# The port of the tests of crates/js-lease-server/src/job_expiry_tests.rs:
# each_deadline_counts_from_its_stored_instant_and_is_held_to_the_floor,
# expire_ends_the_jobs_out_of_time_and_releases_their_allocations,
# a_start_that_times_out_for_a_job_with_no_policy_is_requeued_until_its_fourth_
# attempt, a_job_that_moved_since_the_read_is_left_for_the_next_pass,
# a_failed_commit_ends_the_expiry_with_its_error, the_limits_are_the_pools_
# settings, a_whole_host_job_has_no_start_timeout_while_placed_and_counts_from_
# its_prepare_deadline and a_queued_whole_host_job_past_its_queue_wait_ends_
# with_its_mark_in_one_commit.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds; the
# racing writer is a `Hook` of the rig's store; `the_limits_are_the_pools_
# settings` reads the farm's configuration (`JobLimits.of`) where Rust reads a
# pool's settings; the metrics are a `PassMetrics`, whose `failures()` the
# expiry test reads.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_config.config import JobLimits as ConfigJobLimits
from js_jobs import (
    AllocationStep,
    Booked,
    BOOT_GRACE_NS,
    EndReason,
    FARM_REQUEUES,
    JobEnd,
    JobId,
    JobRecord,
    JobSpec,
    JobState,
    MarkRecord,
    Needs,
    NewJob,
    Placement,
    StartFailure,
)
from js_jobs_suite.hooks import Hook
from js_jobs_suite.interfere import INJECTED
from js_state import StoreTime
from js_types import HostId, RetryPolicy

from js_server_passes.expiry import Deadline, Expired, deadline, due, expire
from js_server_passes.limits import JobLimits
from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import (
    Tables,
    booked_share,
    policy,
    secs,
    spec,
    tables,
)


def _limits() -> JobLimits:
    """The limits of these tests: a queue wait of 30 minutes, a start timeout
    of 10."""
    var limits = JobLimits.default()
    limits.max_queue_wait_ns = secs(1800)
    limits.start_timeout_ns = secs(600)
    return limits


def _tables() raises -> Tables:
    """Job tables on a clock at an hour past its origin."""
    var r = tables()
    r.clock.advance_ns(secs(3600))
    return r^


def _host() raises -> HostId:
    return HostId.new("host-a")


def _queue_under(
    r: Tables, text: String, var job_spec: JobSpec
) raises -> JobId:
    """The job `text`, queued, with `job_spec`."""
    var id = JobId.parse(text)
    _ = r.jobs.insert_queued(
        NewJob(
            id=Optional[JobId](id.copy()),
            spec=job_spec^,
            priority=0,
            client=None,
        )
    )
    return id^


def _queue(r: Tables, text: String) raises -> JobId:
    return _queue_under(r, text, spec(None))


def _record(r: Tables, id: JobId) raises -> JobRecord:
    return r.jobs.get_job(id).value().copy()


def _now(r: Tables) raises -> StoreTime:
    return r.jobs.now()


def _before(at: StoreTime, by: UInt64) -> StoreTime:
    """`at` less `by`."""
    return StoreTime(at.ns - by)


def _of(r: Tables, id: JobId) raises -> Optional[Deadline]:
    return deadline(_record(r, id), None, _limits())


def _start_end(r: Tables, id: JobId) raises -> StoreTime:
    """The store stamps each commit at its own instant: each start counts from
    its placement."""
    return _record(r, id).placed_at.value().saturating_add(
        _limits().start_timeout_ns
    )


def _expects(found: List[Expired], expected: List[Expired], what: String) raises:
    assert_equal(len(found), len(expected), what)
    for i in range(len(found)):
        assert_true(found[i] == expected[i], what + ": " + String(found[i]))


def _one(id: JobId, failure: StartFailure) -> List[Expired]:
    var out = List[Expired]()
    out.append(Expired(id.copy(), failure))
    return out^


def test_each_deadline_counts_from_its_stored_instant_and_is_held_to_the_floor() raises:
    """Each deadline counts from the instant its record stores (the submit for
    a queued job, the placement for a placed or starting one), a running and an
    ended job have none, a job is due at its deadline and not a second before,
    and a boot's floor raises a deadline it is past and leaves one it is
    not."""
    var r = _tables()
    var limits = _limits()
    var queued = _queue(r, "job-q")
    var submitted = _record(r, queued).submitted_at
    r.clock.advance_ns(secs(100))
    var placed = _queue(r, "job-p")
    _ = r.jobs.place(placed, _host(), booked_share())
    var starting = _queue(r, "job-s")
    _ = r.jobs.place(starting, _host(), booked_share())
    _ = r.jobs.transition(starting, JobState.Placed, JobState.Starting)
    var running = _queue(r, "job-r")
    _ = r.jobs.place(running, _host(), booked_share())
    _ = r.jobs.transition(running, JobState.Placed, JobState.Starting)
    _ = r.jobs.transition(running, JobState.Starting, JobState.Running)
    var ended = _queue(r, "job-e")
    _ = r.jobs.end_job(ended, JobEnd.failed_to_start(StartFailure.NoCapacity))

    var queue_end = submitted.saturating_add(limits.max_queue_wait_ns)
    assert_true(
        _of(r, queued).value() == Deadline(queue_end, StartFailure.NoCapacity)
    )
    assert_true(
        _of(r, placed).value()
        == Deadline(_start_end(r, placed), StartFailure.StartTimeout)
    )
    assert_true(
        _of(r, starting).value()
        == Deadline(_start_end(r, starting), StartFailure.StartTimeout)
    )
    assert_true(_of(r, running) is None)
    assert_true(_of(r, ended) is None)

    var job = _record(r, queued)
    assert_true(due(job, None, limits, _before(queue_end, secs(1))) is None)
    assert_true(
        due(job, None, limits, queue_end).value() == StartFailure.NoCapacity
    )
    assert_true(
        due(_record(r, running), None, limits, StoreTime(UInt64.MAX)) is None
    )

    # A boot past both deadlines raises the floor: each deadline moves to it.
    var boot = submitted.saturating_add(secs(3000))
    _ = r.jobs.raise_at_boot(boot)
    var floor = boot.saturating_add(BOOT_GRACE_NS)
    assert_true(
        _of(r, queued).value() == Deadline(floor, StartFailure.NoCapacity)
    )
    assert_true(
        _of(r, placed).value() == Deadline(floor, StartFailure.StartTimeout)
    )
    # A boot long before a deadline: the floor is below it, and the deadline
    # stays.
    var other = _tables()
    var late = _queue(other, "job-late")
    _ = other.jobs.raise_at_boot(StoreTime(secs(1)))
    var late_job = _record(other, late)
    assert_true(
        deadline(late_job, None, limits).value()
        == Deadline(
            late_job.submitted_at.saturating_add(limits.max_queue_wait_ns),
            StartFailure.NoCapacity,
        ),
        "a floor before the deadline replaced it",
    )


def test_expire_ends_the_jobs_out_of_time_and_releases_their_allocations() raises:
    """A placed job that did not start within the start timeout fails to start
    with its allocation releasing, a queued one past its queue wait fails with
    no-capacity, a fresh job is left, and a second pass ends nothing; a job
    that asks for one attempt is the one whose start timeout ends it."""
    var r = _tables()
    var limits = _limits()
    var queued = _queue(r, "job-q")
    var placed = _queue_under(r, "job-p", spec(Optional[RetryPolicy](policy(1))))
    _ = r.jobs.place(placed, _host(), booked_share())
    r.clock.advance_ns(limits.start_timeout_ns)
    var fresh = _queue(r, "job-fresh")
    var metrics = PassMetrics()
    var ended = expire(r.jobs, limits, _now(r), metrics)
    _expects(ended, _one(placed, StartFailure.StartTimeout), "the start timeout")
    assert_true(
        r.jobs.get_allocation(placed).value().step == AllocationStep.Releasing
    )
    r.clock.advance_ns(limits.max_queue_wait_ns - limits.start_timeout_ns)
    ended = expire(r.jobs, limits, _now(r), metrics)
    _expects(ended, _one(queued, StartFailure.NoCapacity), "the queue wait")
    assert_true(_record(r, fresh).state == JobState.Queued)
    assert_equal(len(expire(r.jobs, limits, _now(r), metrics)), 0)
    assert_equal(len(metrics.failures()), 2)


def test_a_start_that_times_out_for_a_job_with_no_policy_is_requeued_until_its_fourth_attempt() raises:
    """A start that times out for a job with no retry policy is requeued as the
    same job at once, its allocation released, and no end is returned or
    counted; the job that timed out on its fourth attempt ends failed to
    start."""
    var r = _tables()
    var limits = _limits()
    var id = _queue(r, "job-p")
    var metrics = PassMetrics()
    for round in range(1, Int(FARM_REQUEUES) + 1):
        _ = r.jobs.place(id, HostId.new("host-" + String(round)), booked_share())
        r.clock.advance_ns(limits.start_timeout_ns + secs(1))
        var ended = expire(r.jobs, limits, _now(r), metrics)
        assert_equal(len(ended), 0, "round " + String(round))
        var job = _record(r, id)
        assert_true(job.state == JobState.Queued, "round " + String(round))
        assert_equal(len(job.attempt.history()), round, "round " + String(round))
        assert_true(
            r.jobs.get_allocation(id).value().step == AllocationStep.Releasing
        )
        _ = r.jobs.free(id, EndReason.Exited)
    _ = r.jobs.place(id, HostId.new("host-last"), booked_share())
    r.clock.advance_ns(limits.start_timeout_ns + secs(1))
    var ended = expire(r.jobs, limits, _now(r), metrics)
    _expects(ended, _one(id, StartFailure.StartTimeout), "the last attempt")
    assert_true(
        _record(r, id).state == JobState.failed_to_start(StartFailure.StartTimeout)
    )


def test_a_job_that_moved_since_the_read_is_left_for_the_next_pass() raises:
    """A job another writer placed between the pass's read and its commit keeps
    the placement, and the pass answers no end and no error."""
    var r = _tables()
    var limits = _limits()
    var id = _queue(r, "job-q")
    r.clock.advance_ns(limits.max_queue_wait_ns)
    r.store[].before_next(Hook.place(id, _host(), booked_share()))
    assert_equal(len(expire(r.jobs, limits, _now(r), PassMetrics())), 0)
    assert_true(_record(r, id).state == JobState.Placed)


def test_a_failed_commit_ends_the_expiry_with_its_error() raises:
    """A commit the store failed is the pass's answer, not an end and not
    swallowed, and the job is as it was."""
    var r = _tables()
    var limits = _limits()
    var id = _queue(r, "job-q")
    r.clock.advance_ns(limits.max_queue_wait_ns)
    r.store[].fail_next()
    var failed = String()
    try:
        _ = expire(r.jobs, limits, _now(r), PassMetrics())
    except e:
        failed = String(e)
    assert_true(String(INJECTED) in failed, failed)
    assert_true(_record(r, id).state == JobState.Queued)


def test_the_limits_are_the_pools_settings() raises:
    """The limits are the configuration's, each in nanoseconds, and the default
    limits are the configuration's default."""
    var config = ConfigJobLimits.default()
    config.max_queue_wait_ms = 1_800_000
    config.start_timeout_ms = 90_000
    var limits = JobLimits.of(config)
    assert_equal(limits.max_queue_wait_ns, secs(1800))
    assert_equal(limits.start_timeout_ns, secs(90))
    assert_true(JobLimits.default() == JobLimits.of(ConfigJobLimits.default()))
    assert_equal(JobLimits.default().max_queue_wait_ns, secs(3600))
    assert_equal(JobLimits.default().start_timeout_ns, secs(900))


def _queue_whole(r: Tables, text: String) raises -> JobId:
    """Records the whole-host job `text`, queued."""
    var job_spec = spec(None)
    job_spec.needs = Needs.whole_host()
    return _queue_under(r, text, job_spec^)


def test_a_whole_host_job_has_no_start_timeout_while_placed_and_counts_from_its_prepare_deadline() raises:
    """A placed whole-host job has no deadline (its prepare deadline governs
    it), and a starting one counts its start from its allocation's prepare
    deadline, not from its placement."""
    var r = _tables()
    var limits = _limits()
    var id = _queue_whole(r, "job-w")
    var placement = Placement()
    placement.prepare_timeout_ns = Optional[UInt64](secs(600))
    placement.wall_limit_secs = None
    var made = r.jobs.place_with(id, _host(), Booked.whole_host(), placement^)
    var prepared = made[1].prepare_deadline.copy()
    var far = StoreTime(UInt64.MAX)
    var job = _record(r, id)
    assert_true(deadline(job, prepared, limits) is None)
    assert_true(due(job, prepared, limits, far) is None)

    r.clock.advance_ns(secs(100))
    _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    job = _record(r, id)
    var counted = prepared.value().saturating_add(limits.start_timeout_ns)
    assert_true(
        deadline(job, prepared, limits).value()
        == Deadline(counted, StartFailure.StartTimeout)
    )
    var from_placement = job.placed_at.value().saturating_add(
        limits.start_timeout_ns
    )
    assert_true(counted != from_placement)
    assert_true(
        deadline(job, None, limits).value()
        == Deadline(from_placement, StartFailure.StartTimeout)
    )


def test_a_queued_whole_host_job_past_its_queue_wait_ends_with_its_mark_in_one_commit() raises:
    """A queued whole-host job past its queue wait ends with its mark deleted
    in the same commit, and a queued job that is not a whole-host job ends in
    a commit of its own: two ends, two commits."""
    var r = _tables()
    var limits = _limits()
    var id = _queue_whole(r, "job-w")
    var plain = _queue(r, "job-q")
    var made = _now(r)
    var give_up = made.saturating_add(secs(600))
    _ = r.jobs.put_mark(MarkRecord.new(id.copy(), _host(), made, give_up))
    r.clock.advance_ns(limits.max_queue_wait_ns)
    var before = r.store[].commit_stats().txns

    var metrics = PassMetrics()
    var ended = expire(r.jobs, limits, _now(r), metrics)
    assert_equal(len(ended), 2)
    var found_whole = False
    var found_plain = False
    for i in range(len(ended)):
        assert_true(ended[i].failure == StartFailure.NoCapacity)
        if ended[i].job == id:
            found_whole = True
        if ended[i].job == plain:
            found_plain = True
    assert_true(found_whole and found_plain)
    assert_equal(r.store[].commit_stats().txns, before + 2)
    assert_true(r.jobs.get_mark(id) is None)
    assert_true(
        _record(r, id).state == JobState.failed_to_start(StartFailure.NoCapacity)
    )


def main() raises:
    test_each_deadline_counts_from_its_stored_instant_and_is_held_to_the_floor()
    test_expire_ends_the_jobs_out_of_time_and_releases_their_allocations()
    test_a_start_that_times_out_for_a_job_with_no_policy_is_requeued_until_its_fourth_attempt()
    test_a_job_that_moved_since_the_read_is_left_for_the_next_pass()
    test_a_failed_commit_ends_the_expiry_with_its_error()
    test_the_limits_are_the_pools_settings()
    test_a_whole_host_job_has_no_start_timeout_while_placed_and_counts_from_its_prepare_deadline()
    test_a_queued_whole_host_job_past_its_queue_wait_ends_with_its_mark_in_one_commit()
    print("test_expiry: PASS")
