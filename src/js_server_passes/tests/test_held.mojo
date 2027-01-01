# =============================================================================
# test_held.mojo: a start a held host refused, served through the per-job half
# of a heartbeat on the job tables alone: the job goes back to the queue with
# no failure counted, the bound on such requeues ends it naming every host, and
# a cancelled or running job, or another code, ends as before.
#
# The port of the held tests of crates/js-lease-server/src/job_held_tests.rs:
# a_start_refused_as_held_sends_the_job_back_to_the_queue_and_counts_no_failure,
# a_held_refusal_listed_again_after_the_requeue_is_stale_and_requeues_nothing,
# the_refusal_after_the_last_held_requeue_ends_the_job_naming_every_host,
# a_held_refusal_of_a_cancelled_or_running_job_and_another_code_are_not_requeued,
# a_held_requeue_whose_commit_fails_is_the_heartbeats_error_and_moves_nothing
# and a_capacity_refusal_keeps_a_longer_bar_on_its_host. The capacity tests of
# the file are in test_held_capacity.mojo.
#
# Differences from the Rust tests: the sink of start failures and refused
# starts is a `PassMetrics`; a `Duration` is a number of nanoseconds; a failed
# commit is an error whose text holds the store's injected-failure text.
#
# Catches: a held refusal that fails the job, that counts a failure, that
# leaves its allocation booking the held host or that does not keep the job off
# the host; a second requeue for one refusal; a bound never reached or reached
# early; a cancelled or running job requeued; a failed requeue answered as if
# it had landed; a short capacity bar replacing a longer one.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import (
    AllocationStep,
    Booked,
    Exclusion,
    JobId,
    JobState,
    StartFailure,
)
from js_jobs_suite.interfere import INJECTED
from js_types import QueueCode
from js_wire import Ack

from js_server_passes.held_refusal import HELD_BAR_NS, MAX_HELD_REQUEUES
from js_server_passes.limits import JobLimits
from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import booked_share, placed, spec, tables
from js_server_passes.testing_held import (
    allocation_of,
    beat,
    host_of,
    job_of,
    names_of,
    refusal,
    refused,
    refused_then_placed,
    requeue_once,
    whole_spec,
)
from js_server_passes.testing_per_job import spec_once


def test_a_start_refused_as_held_sends_the_job_back_to_the_queue_and_counts_no_failure() raises:
    """A start a held host refused, of a job placed on a share of the host, of
    the same job once it is starting, and of a whole-host job once it is
    starting, is answered `Accepted` and sends the job back to the queue in one
    commit: the host in its held refusals and barred for the held bar from the
    store's time. No start failure is told."""
    var names = List[String]()
    names.append("share-placed")
    names.append("share-starting")
    names.append("whole-starting")
    for k in range(3):
        var metrics = PassMetrics()
        var job_spec = spec(None)
        var booking = booked_share()
        var waits = QueueCode.WaitingForCapacity
        if k == 2:
            job_spec = whole_spec()
            booking = Booked.whole_host()
            waits = QueueCode.WaitingForWholeHost
        var done = requeue_once(
            names[k], job_spec^, booking, k > 0, waits, "host-held", metrics
        )
        var requeued = done.job.copy()
        assert_equal(names_of(requeued.held_refusals), "host-a,", names[k])
        assert_true(
            requeued.prepare_bars.get(host_of("host-a")).value()
            == Exclusion.until(done.now.saturating_add(HELD_BAR_NS)),
            names[k] + ": the host is not barred for as long as a hold's cordon",
        )
        assert_equal(len(metrics.failures()), 0, names[k])


def test_a_held_refusal_listed_again_after_the_requeue_is_stale_and_requeues_nothing() raises:
    """A requeued job's refusal listed again is answered `Stale`, with no stop,
    and the job it names is among `unknown_jobs`; it is not requeued twice and
    counts nothing."""
    var r = tables()
    var made = placed(r.jobs, "again", "host-a", spec(None), booked_share())
    var metrics = PassMetrics()
    assert_true(refused(r.jobs, made[1], "host-held", metrics) == Ack.Accepted)
    var reply = beat(r.jobs, made[1], refusal(made[1], "host-held"), metrics)
    assert_true(reply.job_acks[0].ack == Ack.Stale)
    # The store holds no record that bears on the job on this host (the refusal
    # ran no attempt there), so it is named, not stopped; it ended there, so it
    # is no orphan.
    assert_equal(len(reply.commands), 0)
    assert_equal(len(reply.unknown_jobs), 1)
    assert_equal(reply.unknown_jobs[0], "again")
    assert_true((not reply.clean) and len(reply.orphans) == 0)
    var requeued = job_of(r.jobs, made[0].id)
    assert_true(requeued.state == JobState.Queued)
    assert_equal(names_of(requeued.held_refusals), "host-a,")
    assert_equal(len(metrics.failures()), 0)


def test_the_refusal_after_the_last_held_requeue_ends_the_job_naming_every_host() raises:
    """The refusal after the held bound ends the job as a refused start ends,
    failed to start with `AgentRefused` and told once, its detail naming each
    host that refused once, in the order each first did; every refusal before
    it requeued the job."""
    var r = tables()
    var made = placed(r.jobs, "bounded", "host-a", spec_once(), booked_share())
    var booking = made[1].copy()
    var metrics = PassMetrics()
    var hosts = List[String]()
    hosts.append("host-b")
    hosts.append("host-a")
    hosts.append("host-c")
    assert_equal(len(hosts), MAX_HELD_REQUEUES)
    for k in range(len(hosts)):
        assert_true(
            refused(r.jobs, booking, "host-held", metrics) == Ack.Accepted
        )
        assert_true(job_of(r.jobs, made[0].id).state == JobState.Queued)
        booking = r.jobs.place(made[0].id, host_of(hosts[k]), booked_share())[
            1
        ].copy()
    assert_true(refused(r.jobs, booking, "host-held", metrics) == Ack.Accepted)
    var ended = job_of(r.jobs, made[0].id)
    assert_true(
        ended.state == JobState.failed_to_start(StartFailure.AgentRefused)
    )
    assert_equal(
        ended.start_failure_detail.value(), "host-held: host-a, host-b, host-c"
    )
    assert_equal(names_of(ended.held_refusals), "host-a,host-b,host-a,")
    var told = metrics.failures()
    assert_equal(len(told), 1)
    assert_true(told[0] == StartFailure.AgentRefused)
    assert_true(
        allocation_of(r.jobs, made[0].id).step == AllocationStep.Releasing
    )


def test_a_held_refusal_of_a_cancelled_or_running_job_and_another_code_are_not_requeued() raises:
    """A start refused as held of a job whose cancel was asked for ends it as
    before, as does a refusal with another code; a refusal listed for a job
    that is running is answered `Stale` and moves nothing."""
    var r = tables()
    var metrics = PassMetrics()
    var cancelled = placed(
        r.jobs, "cancelled", "host-a", spec(None), booked_share()
    )
    _ = r.jobs.request_cancel(cancelled[0].id)
    assert_true(
        refused(r.jobs, cancelled[1], "host-held", metrics) == Ack.Accepted
    )
    var other = placed(r.jobs, "other", "host-a", spec_once(), booked_share())
    assert_true(
        refused(r.jobs, other[1], "input-not-allowed", metrics) == Ack.Accepted
    )
    var ids = List[JobId]()
    ids.append(cancelled[0].id.copy())
    ids.append(other[0].id.copy())
    var details = List[String]()
    details.append("host-held")
    details.append("input-not-allowed")
    for k in range(2):
        var ended = job_of(r.jobs, ids[k])
        assert_true(
            ended.state == JobState.failed_to_start(StartFailure.AgentRefused),
            details[k],
        )
        assert_equal(ended.start_failure_detail.value(), details[k])
        assert_equal(len(ended.held_refusals), 0, details[k])

    # A one-attempt policy: a job with none would be requeued by the farm's
    # requeue on a refusal of the host's cause, which is not what this part
    # asks.
    var running = placed(
        r.jobs, "running", "host-a", spec_once(), booked_share()
    )
    _ = r.jobs.transition(running[0].id, JobState.Placed, JobState.Starting)
    _ = r.jobs.transition(running[0].id, JobState.Starting, JobState.Running)
    assert_true(
        refused(r.jobs, running[1], "host-held", metrics) == Ack.Stale
    )
    assert_true(job_of(r.jobs, running[0].id).state == JobState.Running)
    assert_true(
        allocation_of(r.jobs, running[0].id).step == AllocationStep.Booked
    )
    var told = metrics.failures()
    assert_equal(len(told), 2)
    assert_true(told[0] == StartFailure.AgentRefused)
    assert_true(told[1] == StartFailure.AgentRefused)


def test_a_held_requeue_whose_commit_fails_is_the_heartbeats_error_and_moves_nothing() raises:
    """A requeue whose commit fails, after a held or a capacity refusal, is the
    heartbeat's error, and the job stays placed on its booked allocation; the
    refusal is not counted until a requeue commits."""
    var codes = List[String]()
    codes.append("host-held")
    codes.append("no-capacity")
    for k in range(2):
        var r = tables()
        var made = placed(
            r.jobs, "failing", "host-a", spec(None), booked_share()
        )
        r.store[].fail_next()
        var metrics = PassMetrics()
        var failed = String()
        try:
            _ = beat(r.jobs, made[1], refusal(made[1], codes[k]), metrics)
        except e:
            failed = String(e)
        assert_true(String(INJECTED) in failed, codes[k] + ": " + failed)
        assert_true(job_of(r.jobs, made[0].id).state == JobState.Placed, codes[k])
        assert_true(
            allocation_of(r.jobs, made[0].id).step == AllocationStep.Booked,
            codes[k],
        )
        assert_equal(len(metrics.failures()), 0, codes[k])
        assert_equal(
            len(metrics.refused()),
            0,
            codes[k] + ": a refusal whose requeue did not commit was counted",
        )


def test_a_capacity_refusal_keeps_a_longer_bar_on_its_host() raises:
    """A capacity refusal on a host the job is still barred from for longer (a
    held host's bar, which outlasts the capacity bar) keeps the longer bar."""
    var metrics = PassMetrics()
    var r = tables()
    var made = placed(r.jobs, "barred", "host-a", spec(None), booked_share())
    var held_at = r.jobs.now()
    # Held on host-a, then placed on host-a again (as a placement past the bar
    # would) and refused there for capacity.
    var booking = refused_then_placed(
        r.jobs, made[1], "host-held", "host-a", metrics
    )
    assert_true(
        refused(r.jobs, booking, "no-capacity", metrics) == Ack.Accepted
    )
    var requeued = job_of(r.jobs, made[0].id)
    assert_equal(names_of(requeued.capacity_refusals), "host-a,")
    var bar = requeued.prepare_bars.get(host_of("host-a")).value()
    assert_true(bar.is_until(), "no bar on host-a")
    assert_true(
        bar.ends().value() >= held_at.saturating_add(HELD_BAR_NS),
        "the capacity bar replaced the held one",
    )
    assert_true(HELD_BAR_NS > JobLimits.default().capacity_refusal_bar_ns)


def main() raises:
    test_a_start_refused_as_held_sends_the_job_back_to_the_queue_and_counts_no_failure()
    test_a_held_refusal_listed_again_after_the_requeue_is_stale_and_requeues_nothing()
    test_the_refusal_after_the_last_held_requeue_ends_the_job_naming_every_host()
    test_a_held_refusal_of_a_cancelled_or_running_job_and_another_code_are_not_requeued()
    test_a_held_requeue_whose_commit_fails_is_the_heartbeats_error_and_moves_nothing()
    test_a_capacity_refusal_keeps_a_longer_bar_on_its_host()
    print("test_held: PASS")
