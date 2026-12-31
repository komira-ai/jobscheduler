# =============================================================================
# test_held_bundle.mojo: a start a host refused while it fetches the bundle the
# job names (`bundle-pending`), served through the per-job half of a heartbeat
# on the job tables alone: the job goes back to the queue with no failure
# counted and the host barred for the bundle-pending bar, however many times it
# is refused and whatever other refusals counted; a cancelled job's refusal,
# and each bundle refusal that asking again cannot change, end the job as
# before.
#
# The port of the tests of crates/js-lease-server/src/job_held_bundle_tests.rs.
#
# Differences from the Rust tests: the sink of start failures and refused
# starts is a `PassMetrics`; a `Duration` is a number of nanoseconds.
#
# Catches: a bundle-pending refusal that fails the job, that counts a failure,
# that leaves its allocation booking the host, that does not keep the job off
# the host or that is written as a held or a capacity refusal; a bound on
# bundle-pending requeues; one counted against the held or the capacity bound
# or lifting them; a cancelled job requeued; a requeue that takes in every
# bundle refusal; a code lost from the detail.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, Exclusion, JobState, StartFailure
from js_types import QueueCode
from js_wire import Ack

from js_server_passes.held_refusal import BUNDLE_PENDING_BAR_NS
from js_server_passes.limits import JobLimits
from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import booked_share, placed, spec, tables
from js_server_passes.testing_held import (
    host_of,
    job_of,
    names_of,
    refused,
    refused_then_placed,
    requeue_once,
    whole_spec,
)
from js_server_passes.testing_per_job import spec_once


def _hard_bundle_codes() -> List[String]:
    """The codes of a bundle start that end the job as before: the fetch failed
    or its bundle is not one the host may run, or the host cannot run a bundle
    at all."""
    var out = List[String]()
    out.append("bundle-fetch-failed")
    out.append("bundle-not-allowed")
    out.append("bundle-denied")
    out.append("bundle-registry-not-allowed")
    out.append("bundle-not-held")
    out.append("bundle-no-space")
    out.append("bundle-os-too-old")
    out.append("bundle-xcode-mismatch")
    out.append("bundle-unsupported")
    out.append("bundle-index")
    out.append("invalid-bundle")
    out.append("no-full-disk-access")
    return out^


def test_a_start_refused_bundle_pending_sends_the_job_back_to_the_queue_and_counts_no_failure() raises:
    """A start refused `bundle-pending`, of a job placed on a share of the
    host, of the same job once it is starting, and of a whole-host job once it
    is starting, is answered `Accepted` and sends the job back to the queue in
    one commit: the host in neither its held nor its capacity refusals and
    barred for the bundle-pending bar from the store's time, the fetch in the
    queue detail. No start failure is told, and the refused start is told once
    with its host and code."""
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
            names[k], job_spec^, booking, k > 0, waits, "bundle-pending", metrics
        )
        var requeued = done.job.copy()
        assert_true(
            len(requeued.held_refusals) == 0
            and len(requeued.capacity_refusals) == 0,
            names[k] + ": the refusal was written as held or for capacity",
        )
        assert_true(
            requeued.prepare_bars.get(host_of("host-a")).value()
            == Exclusion.until(done.now.saturating_add(BUNDLE_PENDING_BAR_NS)),
            names[k] + ": the host is not barred for the bundle-pending bar",
        )
        assert_equal(
            requeued.queue.detail(),
            "host host-a is still fetching the job's bundle and refused the start; the job is queued again",
            names[k],
        )
        assert_equal(len(metrics.failures()), 0, names[k])
        var told = metrics.refused()
        assert_equal(len(told), 1, names[k])
        assert_true(told[0].host == host_of("host-a"), names[k])
        assert_equal(told[0].code, "bundle-pending", names[k])


def test_bundle_pending_refusals_are_not_counted_against_any_bound() raises:
    """A job refused `bundle-pending` more times than the held and the capacity
    bounds together goes back to the queue every time, and a job that used up
    its held and its capacity requeues is still sent back by a bundle-pending
    refusal, while the next held refusal still ends it naming the hosts that
    refused it as held."""
    var metrics = PassMetrics()

    var r = tables()
    var often = placed(r.jobs, "pending-often", "host-a", spec(None), booked_share())
    var booking = often[1].copy()
    for _ in range(3 + JobLimits.default().capacity_requeues + 1):
        booking = refused_then_placed(
            r.jobs, booking, "bundle-pending", "host-a", metrics
        )
    var still = job_of(r.jobs, often[0].id)
    assert_true(still.state == JobState.Placed, "the job was ended")
    assert_true(
        len(still.held_refusals) == 0 and len(still.capacity_refusals) == 0
    )

    var second = tables()
    var used = placed(
        second.jobs, "bounds-used", "host-a", spec_once(), booked_share()
    )
    var next_booking = used[1].copy()
    for _ in range(JobLimits.default().capacity_requeues):
        next_booking = refused_then_placed(
            second.jobs, next_booking, "no-capacity", "host-a", metrics
        )
    for next in ["host-b", "host-c", "host-d"]:
        next_booking = refused_then_placed(
            second.jobs, next_booking, "host-held", String(next), metrics
        )
    next_booking = refused_then_placed(
        second.jobs, next_booking, "bundle-pending", "host-e", metrics
    )
    assert_true(
        refused(second.jobs, next_booking, "host-held", metrics) == Ack.Accepted
    )
    var ended = job_of(second.jobs, used[0].id)
    assert_true(
        ended.state == JobState.failed_to_start(StartFailure.AgentRefused),
        "a bundle-pending refusal lifted the held bound",
    )
    assert_equal(
        ended.start_failure_detail.value(),
        "host-held: host-a, host-b, host-c, host-e",
    )
    var told = metrics.failures()
    assert_equal(len(told), 1)
    assert_true(told[0] == StartFailure.AgentRefused)


def test_a_bundle_pending_refusal_of_a_cancelled_job_ends_it_as_before() raises:
    """A start refused `bundle-pending` of a job whose cancel was asked for ends
    it as before (failed to start, with the code, told once) and bars no
    host."""
    var r = tables()
    var metrics = PassMetrics()
    var made = placed(r.jobs, "cancelled", "host-a", spec(None), booked_share())
    _ = r.jobs.request_cancel(made[0].id)
    assert_true(
        refused(r.jobs, made[1], "bundle-pending", metrics) == Ack.Accepted
    )
    var ended = job_of(r.jobs, made[0].id)
    assert_true(
        ended.state == JobState.failed_to_start(StartFailure.AgentRefused)
    )
    assert_equal(ended.start_failure_detail.value(), "bundle-pending")
    assert_true(ended.prepare_bars.get(host_of("host-a")) is None)
    var told = metrics.failures()
    assert_equal(len(told), 1)
    assert_true(told[0] == StartFailure.AgentRefused)


def test_a_start_refused_for_a_hard_bundle_reason_still_fails_the_job() raises:
    """A start refused with each bundle code that asking again cannot change
    still ends the job at once, failed to start as the agent's refusal with
    the agent's code as its detail, told once as a start failure and as a
    refused start: it is not requeued and bars no host."""
    var codes = _hard_bundle_codes()
    for k in range(len(codes)):
        var code = codes[k].copy()
        var r = tables()
        var metrics = PassMetrics()
        var made = placed(r.jobs, code, "host-a", spec_once(), booked_share())
        assert_true(refused(r.jobs, made[1], code, metrics) == Ack.Accepted, code)
        var ended = job_of(r.jobs, made[0].id)
        assert_true(
            ended.state == JobState.failed_to_start(StartFailure.AgentRefused),
            code + ": the job did not fail with the agent's code",
        )
        assert_equal(ended.start_failure_detail.value(), code)
        assert_true(
            ended.prepare_bars.get(host_of("host-a")) is None,
            code + ": a host was barred",
        )
        var failures = metrics.failures()
        assert_equal(len(failures), 1, code)
        assert_true(failures[0] == StartFailure.AgentRefused, code)
        var told = metrics.refused()
        assert_equal(len(told), 1, code)
        assert_true(told[0].host == host_of("host-a"), code)
        assert_equal(told[0].code, code)


def main() raises:
    test_a_start_refused_bundle_pending_sends_the_job_back_to_the_queue_and_counts_no_failure()
    test_bundle_pending_refusals_are_not_counted_against_any_bound()
    test_a_bundle_pending_refusal_of_a_cancelled_job_ends_it_as_before()
    test_a_start_refused_for_a_hard_bundle_reason_still_fails_the_job()
    print("test_held_bundle: PASS")
