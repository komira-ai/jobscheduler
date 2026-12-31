# =============================================================================
# test_held_input.mojo: a start whose host's input provider did not mount a
# source of the job within the agent's wait (`input-unavailable:
# provider-wait`), served through the per-job half of a heartbeat on the job
# tables alone: the job goes back to the queue with no failure counted and the
# host barred for the input bar, at most the input bound times, the refusal
# after that ending it naming every host; an `input-unavailable` with any other
# detail (an input that is not there) and a cancelled job's refusal end the job
# at once, as before.
#
# The port of the tests of crates/js-lease-server/src/job_held_input_tests.rs.
#
# Differences from the Rust tests: the sink of start failures and refused
# starts is a `PassMetrics`; a `Duration` is a number of nanoseconds.
#
# Catches: a provider's wait that fails the job, that counts a failure, that
# leaves its allocation booking the host, that does not keep the job off the
# host or that is written as a held or a capacity refusal; an `input-
# unavailable` that is not the wait requeued; a bound never reached, an end read
# as the agent's refusal, a detail that loses the hosts or the word; an input
# refusal counted against another bound or the reverse; a cancelled job
# requeued.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, Exclusion, JobState, StartFailure
from js_types import QueueCode
from js_wire import Ack

from js_server_passes.held_refusal import INPUT_BAR_NS, MAX_INPUT_REQUEUES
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

# What an agent's provider wait answers: the code, the word, and the provider's
# last reason.
comptime _WAITED: StaticString = "input-unavailable: provider-wait: connection refused"


def test_a_start_refused_for_the_providers_wait_sends_the_job_back_to_the_queue() raises:
    """A start refused `input-unavailable: provider-wait`, with the provider's
    reason after it and without one, of a job placed on a share of the host, of
    the same job once it is starting, and of a whole-host job once it is
    starting, is answered `Accepted` and sends the job back to the queue in one
    commit: the host in its input refusals alone and barred for the input bar
    from the store's time, the provider's wait in the queue detail. No start
    failure is told, and the refused start is told once with its host and
    detail."""
    var names = List[String]()
    names.append("share-placed")
    names.append("share-starting")
    names.append("whole-starting")
    var details = List[String]()
    details.append(String(_WAITED))
    details.append("input-unavailable: provider-wait")
    details.append(String(_WAITED))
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
            names[k], job_spec^, booking, k > 0, waits, details[k], metrics
        )
        var requeued = done.job.copy()
        assert_true(
            names_of(requeued.input_refusals) == "host-a,"
            and len(requeued.held_refusals) == 0
            and len(requeued.capacity_refusals) == 0,
            names[k] + ": the host is not in the input refusals alone",
        )
        assert_true(
            requeued.prepare_bars.get(host_of("host-a")).value()
            == Exclusion.until(done.now.saturating_add(INPUT_BAR_NS)),
            names[k] + ": the host is not barred for the input bar",
        )
        assert_equal(
            requeued.queue.detail(),
            "the input provider of host host-a did not mount the job's input in time; the job is queued again",
            names[k],
        )
        assert_equal(len(metrics.failures()), 0, names[k])
        var told = metrics.refused()
        assert_equal(len(told), 1, names[k])
        assert_true(told[0].host == host_of("host-a"), names[k])
        assert_equal(told[0].code, details[k], names[k])


def test_an_input_that_is_not_there_still_fails_the_job_at_once() raises:
    """A start refused `input-unavailable` with no word after it, or with text
    after it that is not the provider's wait, still ends the job at once,
    failed to start for its input with the agent's detail whole, told once as a
    start failure and as a refused start: it is not requeued, names no host and
    bars none. So does `provider-wait` without the code before it."""
    var details = List[String]()
    details.append("input-unavailable")
    details.append("input-unavailable: provider-waiting")
    details.append("input-unavailable:provider-wait")
    details.append("input-unavailable: no such file: provider-wait")
    details.append("provider-wait")
    details.append("provider-failed: provider-wait")
    for k in range(len(details)):
        var detail = details[k].copy()
        var failure = StartFailure.InputUnavailable
        if k >= 4:
            failure = StartFailure.AgentRefused
        var r = tables()
        var metrics = PassMetrics()
        # One attempt: a job with no policy would be requeued by the farm's
        # requeue after a refusal of the host's cause, and this test reads how
        # the job ends.
        var made = placed(r.jobs, "absent", "host-a", spec_once(), booked_share())
        assert_true(
            refused(r.jobs, made[1], detail, metrics) == Ack.Accepted, detail
        )
        var ended = job_of(r.jobs, made[0].id)
        assert_true(
            ended.state == JobState.failed_to_start(failure),
            detail + ": the job did not fail with the agent's detail",
        )
        assert_equal(ended.start_failure_detail.value(), detail)
        assert_equal(len(ended.input_refusals), 0, detail + ": a host was named")
        assert_true(
            ended.prepare_bars.get(host_of("host-a")) is None,
            detail + ": a host was barred",
        )
        var failures = metrics.failures()
        assert_equal(len(failures), 1, detail)
        assert_true(failures[0] == failure, detail)
        var told = metrics.refused()
        assert_equal(len(told), 1, detail)
        assert_true(told[0].host == host_of("host-a"), detail)
        assert_equal(told[0].code, detail)


def test_the_refusal_after_the_last_input_requeue_ends_the_job_naming_every_host() raises:
    """A job refused for its provider's wait the input bound times, on three
    hosts, goes back to the queue each time; the next such refusal, on a fourth
    host, ends it failed to start for its input, its detail the code and the
    word and then every host that refused it so, in order, told once."""
    var r = tables()
    var metrics = PassMetrics()
    # One attempt: a job with no policy would be requeued by the farm's requeue
    # after a refusal of the host's cause, and this test reads how the job ends.
    var made = placed(r.jobs, "waited", "host-a", spec_once(), booked_share())
    var booking = made[1].copy()
    assert_equal(MAX_INPUT_REQUEUES, 3)
    for next in ["host-b", "host-c", "host-d"]:
        booking = refused_then_placed(
            r.jobs, booking, String(_WAITED), String(next), metrics
        )
    assert_equal(
        names_of(job_of(r.jobs, made[0].id).input_refusals),
        "host-a,host-b,host-c,",
    )
    assert_equal(len(metrics.failures()), 0, "a requeue was told as a failure")
    assert_true(
        refused(r.jobs, booking, String(_WAITED), metrics) == Ack.Accepted
    )
    var ended = job_of(r.jobs, made[0].id)
    assert_true(
        ended.state == JobState.failed_to_start(StartFailure.InputUnavailable)
    )
    assert_equal(
        ended.start_failure_detail.value(),
        "input-unavailable: provider-wait: host-a, host-b, host-c, host-d",
    )
    var told = metrics.failures()
    assert_equal(len(told), 1)
    assert_true(told[0] == StartFailure.InputUnavailable)


def test_input_refusals_are_counted_apart_from_held_and_capacity_ones() raises:
    """A job that used up its held and its capacity requeues is still sent back
    by a provider's wait, and one that used up its input requeues is still sent
    back by a held refusal, whose bound then ends it naming only the hosts
    held."""
    var metrics = PassMetrics()

    var r = tables()
    # One attempt: a job with no policy would be requeued by the farm's requeue
    # after a refusal of the host's cause, and this test reads how the job ends.
    var used = placed(r.jobs, "others-used", "host-a", spec_once(), booked_share())
    var booking = used[1].copy()
    for _ in range(JobLimits.default().capacity_requeues):
        booking = refused_then_placed(
            r.jobs, booking, "no-capacity", "host-a", metrics
        )
    for next in ["host-b", "host-c", "host-d"]:
        booking = refused_then_placed(
            r.jobs, booking, "host-held", String(next), metrics
        )
    booking = refused_then_placed(
        r.jobs, booking, String(_WAITED), "host-e", metrics
    )
    var still = job_of(r.jobs, used[0].id)
    assert_true(
        still.state == JobState.Placed
        and names_of(still.input_refusals) == "host-d,",
        "the held or the capacity bound ended a provider's wait",
    )
    assert_true(refused(r.jobs, booking, "host-held", metrics) == Ack.Accepted)
    assert_equal(
        job_of(r.jobs, used[0].id).start_failure_detail.value(),
        "host-held: host-a, host-b, host-c, host-e",
    )

    var second = tables()
    var inputs = placed(
        second.jobs, "inputs-used", "host-a", spec_once(), booked_share()
    )
    var next_booking = inputs[1].copy()
    for next in ["host-b", "host-c", "host-d"]:
        next_booking = refused_then_placed(
            second.jobs, next_booking, String(_WAITED), String(next), metrics
        )
    next_booking = refused_then_placed(
        second.jobs, next_booking, "host-held", "host-e", metrics
    )
    var other = job_of(second.jobs, inputs[0].id)
    assert_true(
        other.state == JobState.Placed
        and names_of(other.held_refusals) == "host-d,"
        and len(other.input_refusals) == MAX_INPUT_REQUEUES,
        "the input bound ended a held refusal",
    )
    assert_true(
        refused(second.jobs, next_booking, String(_WAITED), metrics)
        == Ack.Accepted
    )
    assert_equal(
        job_of(second.jobs, inputs[0].id).start_failure_detail.value(),
        "input-unavailable: provider-wait: host-a, host-b, host-c, host-e",
    )


def test_a_providers_wait_of_a_cancelled_job_ends_it_as_before() raises:
    """A start refused for its provider's wait of a job whose cancel was asked
    for ends it as before (failed to start for its input, with the agent's
    detail, told once), names no host and bars none."""
    var r = tables()
    var metrics = PassMetrics()
    var made = placed(r.jobs, "cancelled", "host-a", spec(None), booked_share())
    _ = r.jobs.request_cancel(made[0].id)
    assert_true(
        refused(r.jobs, made[1], String(_WAITED), metrics) == Ack.Accepted
    )
    var ended = job_of(r.jobs, made[0].id)
    assert_true(
        ended.state == JobState.failed_to_start(StartFailure.InputUnavailable)
    )
    assert_equal(ended.start_failure_detail.value(), String(_WAITED))
    assert_true(ended.prepare_bars.get(host_of("host-a")) is None)
    assert_equal(len(ended.input_refusals), 0)
    var told = metrics.failures()
    assert_equal(len(told), 1)
    assert_true(told[0] == StartFailure.InputUnavailable)


def main() raises:
    test_a_start_refused_for_the_providers_wait_sends_the_job_back_to_the_queue()
    test_an_input_that_is_not_there_still_fails_the_job_at_once()
    test_the_refusal_after_the_last_input_requeue_ends_the_job_naming_every_host()
    test_input_refusals_are_counted_apart_from_held_and_capacity_ones()
    test_a_providers_wait_of_a_cancelled_job_ends_it_as_before()
    print("test_held_input: PASS")
