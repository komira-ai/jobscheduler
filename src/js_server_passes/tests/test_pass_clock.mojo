# =============================================================================
# test_pass_clock.mojo: the job pass and the reads of its results judge time by
# the store's clock, never the server's.
#
# The port of the tests of crates/js-lease-server/src/job_pass_clock_tests.rs:
# `the_pass_judges_a_queue_wait_by_the_store_clock_not_the_servers`,
# `the_pass_is_claimed_for_a_period_of_the_store_clock`,
# `a_pass_whose_store_cannot_read_its_clock_decides_nothing`,
# `a_result_is_read_until_its_retention_end_by_the_store_clock` and
# `a_hello_restarts_a_whole_host_prepare_on_the_store_clock`.
#
# A rig of two clocks keeps the store's and the server's apart; every test moves
# one of them and shows which one a decision reads. A store whose clock cannot
# be read is `fail_clock`.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds; the
# server's clock moves with `advance_server`; the job service of the rig is the
# `js_job_service` service over the tables, and its answers are `CallStatus`es.
#
# Catches a queue wait judged by the server's clock, a duty claimed by it, a
# pass that decides on a clock it could not read (or writes without it), a
# result served past its retention end by the store's clock or refused for the
# server's, a prepare deadline set from the server's clock, a refused prepare
# that writes without the clock, and a hello that does not restart a prepare.
# =============================================================================

from std.testing import assert_equal, assert_true

from connect import GRPC_STATUS_INTERNAL
from js_job_service.testing import ops
from js_proto.service import GetResultRequest
from js_jobs import (
    AllocationStep,
    Booked,
    JobEnd,
    JobId,
    JobState,
    Needs,
    NewJob,
    Output,
    Placement,
    StartFailure,
)
from js_state import StoreError, StoreTime
from js_types import HostId
from js_wire import ExclusiveRefusal, RefusalReason

from js_server_passes.store_health import FailureKind, Pass
from js_server_passes.limits import JobLimits
from js_server_passes.testing import spec
from js_server_passes.testing_agent import FakeAgent
from js_server_passes.testing_pass import (
    DAY,
    HOUR,
    MINUTE,
    api_get_result,
    refused_result,
)
from js_server_passes.testing_rig import PassRig


def _limits() -> JobLimits:
    """A queue wait of half an hour, and a start timeout of a year."""
    var limits = JobLimits.default()
    limits.max_queue_wait_ns = 30 * MINUTE
    limits.start_timeout_ns = 365 * DAY
    return limits^


def _stopped() -> StoreError:
    return StoreError.disconnected("the database is stopped")


def _ran(seen: Optional[Pass]) -> Int:
    """1 for a pass that ran, 0 for one that failed, -1 for none."""
    if not seen:
        return -1
    if seen.value().did_run():
        return 1
    return 0


def test_the_pass_judges_a_queue_wait_by_the_store_clock_not_the_servers() raises:
    """A day on the server's clock ends no queued job; the store's clock at
    the queue wait ends it with no capacity."""
    var rig = PassRig.two_clocks(_limits())
    var id = rig.queue("job-q", spec(None))
    rig.advance_server(DAY)
    assert_equal(_ran(rig.server.job_pass()), 1)
    assert_true(rig.job(id).state == JobState.Queued, "queued")

    rig.advance(_limits().max_queue_wait_ns)
    assert_equal(_ran(rig.server.job_pass()), 1)
    assert_true(rig.job(id).state == JobState.failed_to_start(StartFailure.NoCapacity), "ended")


def test_the_pass_is_claimed_for_a_period_of_the_store_clock() raises:
    """A pass claimed for a period is left to its claimant until the store's
    clock passes the period, whatever the server's clock reads."""
    var rig = PassRig.two_clocks(_limits())
    rig.set_duty_period(MINUTE)
    assert_equal(_ran(rig.server.job_pass()), 1)
    rig.advance_server(HOUR)
    assert_equal(_ran(rig.server.job_pass()), -1)
    rig.advance(MINUTE)
    assert_equal(_ran(rig.server.job_pass()), 1)


def test_a_pass_whose_store_cannot_read_its_clock_decides_nothing() raises:
    """A store whose clock cannot be read fails the pass, with and without a
    duty period, before any write; once it reads again the pass ends the job."""
    var rig = PassRig.two_clocks(_limits())
    var id = rig.queue("job-q", spec(None))
    rig.advance(HOUR)
    rig.advance_server(HOUR)
    rig.store[].fail_with(_stopped())
    rig.store[].fail_clock(True)
    var commits = rig.commits()
    var failed = Pass.failed(FailureKind.Disconnected)
    var first = rig.server.job_pass()
    assert_true(Bool(first) and first.value() == failed, "the first pass failed as disconnected")
    rig.set_duty_period(MINUTE)
    var second = rig.server.job_pass()
    assert_true(Bool(second) and second.value() == failed, "the second pass failed as disconnected")
    assert_true(rig.job(id).state == JobState.Queued, "queued")
    assert_equal(rig.commits(), commits, "a pass without the store's clock wrote")

    rig.store[].fail_clock(False)
    assert_equal(_ran(rig.server.job_pass()), 1)
    assert_true(rig.job(id).state == JobState.failed_to_start(StartFailure.NoCapacity), "ended")


def test_a_result_is_read_until_its_retention_end_by_the_store_clock() raises:
    """A result is served until its retention end by the store's clock though
    the server's is far past it; with the store's clock unreadable the read of
    an ended job's result is internal and a job that has not ended is
    not finished; the store's clock at the end makes it expired."""
    var rig = PassRig.two_clocks(_limits())
    var ended = rig.place("job-ended", "host-a")
    _ = rig.jobs[].transition(ended, JobState.Placed, JobState.Starting)
    _ = rig.jobs[].transition(ended, JobState.Starting, JobState.Running)
    _ = rig.jobs[].end_job(ended, JobEnd.exited(0, Output()))
    var waiting = rig.queue("job-waiting", spec(None))
    var window = rig.jobs[].retention().window_ns()

    rig.advance_server(window + DAY)
    _ = api_get_result(rig, ended)

    rig.store[].fail_with(_stopped())
    rig.store[].fail_clock(True)
    var service = rig.service()
    var unread = Optional[UInt8]()
    var unread_message = String()
    try:
        _ = service.get_result(ops(), GetResultRequest(job_id=String(ended.as_str())))
    except e:
        unread = Optional[UInt8](e.code)
        unread_message = e.message.copy()
    assert_true(Bool(unread) and unread.value() == GRPC_STATUS_INTERNAL, "internal")
    assert_equal(unread_message, "internal")
    assert_equal(refused_result(rig, waiting), "not-finished")
    rig.store[].fail_clock(False)

    rig.advance(window)
    assert_equal(refused_result(rig, ended), "expired")


def test_a_hello_restarts_a_whole_host_prepare_on_the_store_clock() raises:
    """A whole-host job placed with a prepare timeout has its prepare restarted
    by the host's hello at the store's clock, never the server's: a beat that
    cannot read the store's clock is refused 503 and changes nothing, including
    the refused prepare it reports, which fails the prepare once the clock reads
    again."""
    var rig = PassRig.two_clocks(_limits())
    rig.register("host-a", True)
    var agent = FakeAgent("host-a")
    var id = JobId.parse("job-w")
    var job = spec(None)
    job.needs = Needs.whole_host()
    _ = rig.jobs[].insert_queued(
        NewJob(id=Optional[JobId](id.copy()), spec=job^, priority=0, client=None)
    )
    var placement = Placement()
    placement.prepare_timeout_ns = Optional[UInt64](HOUR)
    _ = rig.jobs[].place_with(id, HostId.new("host-a"), Booked.whole_host(), placement^)
    var placed = rig.allocation(id).prepare_deadline.copy()

    rig.advance_server(DAY)
    rig.advance(MINUTE)
    rig.register("host-a", True)
    rig.store[].fail_with(_stopped())
    rig.store[].fail_clock(True)
    var refused = Optional[Int]()
    try:
        _ = rig.beat(agent)
    except e:
        refused = Optional[Int](e.status)
        assert_equal(e.code, "state-write-failed")
    assert_true(Bool(refused) and refused.value() == 503, "the beat is refused 503")
    assert_true(rig.allocation(id).prepare_deadline == placed, "the deadline is as placed")

    rig.store[].fail_clock(False)
    var hello_at = rig.store[].now().saturating_add(2_000_000)
    _ = rig.beat(agent)
    var timeout = rig.server.whole_rules().prepare_timeout_ms * 1_000_000
    assert_true(
        rig.allocation(id).prepare_deadline.value() == hello_at.saturating_add(timeout),
        "the deadline is the hello's store time plus the timeout",
    )

    var before = rig.allocation(id)
    agent.refused = Optional[ExclusiveRefusal](
        ExclusiveRefusal(String(before.allocation_id), RefusalReason.NotQuiet, String())
    )
    rig.store[].fail_clock(True)
    var commits = rig.commits()
    var again = Optional[Int]()
    try:
        _ = rig.beat(agent)
    except e:
        again = Optional[Int](e.status)
    assert_true(Bool(again) and again.value() == 503, "the refused prepare is refused 503")
    assert_equal(rig.commits(), commits, "a refused prepare wrote without the clock")
    assert_true(rig.job(id).state == JobState.Placed, "still placed")
    assert_true(rig.allocation(id) == before, "the allocation is as it was")

    rig.store[].fail_clock(False)
    _ = rig.beat(agent)
    var requeued = rig.job(id)
    assert_true(requeued.state == JobState.Queued, "queued again")
    assert_equal(Int(requeued.failed_prepares), 1)


def main() raises:
    test_the_pass_judges_a_queue_wait_by_the_store_clock_not_the_servers()
    test_the_pass_is_claimed_for_a_period_of_the_store_clock()
    test_a_pass_whose_store_cannot_read_its_clock_decides_nothing()
    test_a_result_is_read_until_its_retention_end_by_the_store_clock()
    test_a_hello_restarts_a_whole_host_prepare_on_the_store_clock()
    print("test_pass_clock: ok")
