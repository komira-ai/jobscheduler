# =============================================================================
# test_held_capacity.mojo: a start a host refused for lack of room, served
# through the per-job half of a heartbeat on the job tables alone: the job goes
# back to the queue with no failure counted, the capacity bound ends it naming
# every host, the held and capacity bounds are counted apart, each refused
# start is told once, and the pool's settings change the count and the bar.
#
# The port of the tests of crates/js-lease-server/src/job_held_tests.rs on
# capacity refusals: a_start_refused_for_capacity_sends_the_job_back_to_the_
# queue_and_counts_no_failure, a_capacity_refusal_listed_again_after_the_
# requeue_is_stale_and_requeues_nothing, the_refusal_after_the_last_capacity_
# requeue_ends_the_job_naming_every_host, a_capacity_refusal_of_a_cancelled_
# job_ends_it_as_before, held_and_capacity_refusals_are_counted_apart,
# each_accepted_refused_start_is_told_once_with_its_host_and_code,
# a_pool_that_sets_the_capacity_requeue_count_changes_when_the_job_ends and
# a_pool_that_sets_the_capacity_refusal_bar_bars_the_host_for_that_long.
#
# Differences from the Rust tests: the sink of start failures and refused
# starts is a `PassMetrics`; a `Duration` is a number of nanoseconds; the
# limits are `JobLimits` with the field set.
#
# Catches: a capacity refusal that fails the job, that counts a failure, that
# leaves its allocation booking the host, that does not keep the job off the
# host or that is written as a held refusal; a bound never reached or reached
# early; a cancelled job requeued; a refusal not counted, counted twice or
# counted again when the agent lists it again; a count or a bar that is still
# the built-in one.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import AllocationStep, Exclusion, JobState, StartFailure
from js_types import QueueCode
from js_wire import Ack

from js_server_passes.held_refusal import MAX_HELD_REQUEUES
from js_server_passes.limits import JobLimits
from js_server_passes.metrics import PassMetrics, RefusedStart
from js_server_passes.testing import booked_share, placed, secs, spec, tables
from js_server_passes.testing_held import (
    allocation_of,
    beat,
    beat_under,
    host_of,
    job_of,
    names_of,
    refusal,
    refused,
    refused_then_placed,
    requeue_once,
)
from js_server_passes.testing_per_job import spec_once


def _told(host: String, code: String) raises -> RefusedStart:
    return RefusedStart(host_of(host), code.copy())


def _same(found: List[RefusedStart], want: List[RefusedStart]) -> Bool:
    if len(found) != len(want):
        return False
    for i in range(len(found)):
        if found[i] != want[i]:
            return False
    return True


def test_a_start_refused_for_capacity_sends_the_job_back_to_the_queue_and_counts_no_failure() raises:
    """A start a host refused for capacity, of a job placed on a share of the
    host and of the same job once it is starting, is answered `Accepted` and
    sends the job back to the queue in one commit: the host in its capacity
    refusals and not its held ones, barred for the capacity bar from the
    store's time, the reason in the queue detail. No start failure is told."""
    var names = List[String]()
    names.append("placed")
    names.append("starting")
    for k in range(2):
        var metrics = PassMetrics()
        var done = requeue_once(
            names[k],
            spec(None),
            booked_share(),
            k == 1,
            QueueCode.WaitingForCapacity,
            "no-capacity",
            metrics,
        )
        var requeued = done.job.copy()
        assert_equal(names_of(requeued.capacity_refusals), "host-a,", names[k])
        assert_equal(len(requeued.held_refusals), 0, names[k])
        assert_true(
            requeued.prepare_bars.get(host_of("host-a")).value()
            == Exclusion.until(
                done.now.saturating_add(JobLimits.default().capacity_refusal_bar_ns)
            ),
            names[k] + ": the host is not barred for the capacity bar",
        )
        assert_equal(
            requeued.queue.detail(),
            "host host-a had no room for the job when its start reached it; the job is queued again",
            names[k],
        )
        assert_equal(len(metrics.failures()), 0, names[k])


def test_a_capacity_refusal_listed_again_after_the_requeue_is_stale_and_requeues_nothing() raises:
    """A refusal for capacity listed again after the requeue is answered
    `Stale` and requeues nothing."""
    var r = tables()
    var made = placed(r.jobs, "again", "host-a", spec(None), booked_share())
    var metrics = PassMetrics()
    assert_true(refused(r.jobs, made[1], "no-capacity", metrics) == Ack.Accepted)
    var reply = beat(r.jobs, made[1], refusal(made[1], "no-capacity"), metrics)
    assert_true(reply.job_acks[0].ack == Ack.Stale)
    var requeued = job_of(r.jobs, made[0].id)
    assert_true(requeued.state == JobState.Queued)
    assert_equal(names_of(requeued.capacity_refusals), "host-a,")
    assert_equal(len(metrics.failures()), 0)


def test_the_refusal_after_the_last_capacity_requeue_ends_the_job_naming_every_host() raises:
    """The refusal after the capacity bound ends the job as a refused start
    ends, failed to start with `AgentRefused` and told once, its detail naming
    each host that refused once, in the order each first did."""
    var r = tables()
    var made = placed(r.jobs, "bounded", "host-a", spec_once(), booked_share())
    var booking = made[1].copy()
    var metrics = PassMetrics()
    var hosts = List[String]()
    for name in ["host-b", "host-a", "host-c", "host-b", "host-d", "host-a", "host-e", "host-c"]:
        hosts.append(String(name))
    assert_equal(len(hosts), JobLimits.default().capacity_requeues)
    for k in range(len(hosts)):
        booking = refused_then_placed(
            r.jobs, booking, "no-capacity", hosts[k], metrics
        )
    assert_true(refused(r.jobs, booking, "no-capacity", metrics) == Ack.Accepted)
    var ended = job_of(r.jobs, made[0].id)
    assert_true(
        ended.state == JobState.failed_to_start(StartFailure.AgentRefused)
    )
    assert_equal(
        ended.start_failure_detail.value(),
        "no-capacity: host-a, host-b, host-c, host-d, host-e",
    )
    assert_equal(
        len(ended.capacity_refusals), JobLimits.default().capacity_requeues
    )
    var told = metrics.failures()
    assert_equal(len(told), 1)
    assert_true(told[0] == StartFailure.AgentRefused)
    assert_true(
        allocation_of(r.jobs, made[0].id).step == AllocationStep.Releasing
    )


def test_a_capacity_refusal_of_a_cancelled_job_ends_it_as_before() raises:
    """A start refused for capacity of a job whose cancel was asked for ends it
    as before (failed to start, with the code, told once) and writes no
    capacity refusal."""
    var r = tables()
    var metrics = PassMetrics()
    var made = placed(r.jobs, "cancelled", "host-a", spec(None), booked_share())
    _ = r.jobs.request_cancel(made[0].id)
    assert_true(refused(r.jobs, made[1], "no-capacity", metrics) == Ack.Accepted)
    var ended = job_of(r.jobs, made[0].id)
    assert_true(
        ended.state == JobState.failed_to_start(StartFailure.AgentRefused)
    )
    assert_equal(ended.start_failure_detail.value(), "no-capacity")
    assert_equal(len(ended.capacity_refusals), 0)
    var told = metrics.failures()
    assert_equal(len(told), 1)
    assert_true(told[0] == StartFailure.AgentRefused)


def test_held_and_capacity_refusals_are_counted_apart() raises:
    """A job the held bound sent back is still requeued by a capacity refusal,
    and one the capacity bound sent back is still requeued by a held refusal;
    the next refusal of each code then ends the job naming only the hosts that
    refused it for that code."""
    var metrics = PassMetrics()

    var r = tables()
    var made = placed(r.jobs, "held-first", "host-a", spec_once(), booked_share())
    var booking = made[1].copy()
    for next in ["host-b", "host-c", "host-d"]:
        booking = refused_then_placed(
            r.jobs, booking, "host-held", String(next), metrics
        )
    booking = refused_then_placed(
        r.jobs, booking, "no-capacity", "host-e", metrics
    )
    var mixed = job_of(r.jobs, made[0].id)
    assert_equal(len(mixed.held_refusals), MAX_HELD_REQUEUES)
    assert_equal(names_of(mixed.capacity_refusals), "host-d,")
    assert_true(refused(r.jobs, booking, "host-held", metrics) == Ack.Accepted)
    assert_equal(
        job_of(r.jobs, made[0].id).start_failure_detail.value(),
        "host-held: host-a, host-b, host-c, host-e",
    )

    var second = tables()
    var capacity = placed(
        second.jobs, "capacity-first", "host-a", spec_once(), booked_share()
    )
    var next_booking = capacity[1].copy()
    for _ in range(JobLimits.default().capacity_requeues):
        next_booking = refused_then_placed(
            second.jobs, next_booking, "no-capacity", "host-b", metrics
        )
    next_booking = refused_then_placed(
        second.jobs, next_booking, "host-held", "host-c", metrics
    )
    var other = job_of(second.jobs, capacity[0].id)
    assert_equal(
        len(other.capacity_refusals), JobLimits.default().capacity_requeues
    )
    assert_equal(names_of(other.held_refusals), "host-b,")
    assert_true(
        refused(second.jobs, next_booking, "no-capacity", metrics) == Ack.Accepted
    )
    assert_equal(
        job_of(second.jobs, capacity[0].id).start_failure_detail.value(),
        "no-capacity: host-a, host-b, host-c",
    )
    var told = metrics.failures()
    assert_equal(len(told), 2)
    assert_true(told[0] == StartFailure.AgentRefused)
    assert_true(told[1] == StartFailure.AgentRefused)


def test_each_accepted_refused_start_is_told_once_with_its_host_and_code() raises:
    """A listed refused start is told to the metrics once with its host and
    code, and a refusal that lists no code as `none`; a relisting of a result
    the server already took is answered a duplicate, and of one that sent its
    job back to the queue stale, and neither is told again."""
    var r = tables()
    var metrics = PassMetrics()
    var on_a = placed(r.jobs, "on-a", "host-a", spec(None), booked_share())
    var on_b = placed(r.jobs, "on-b", "host-b", spec_once(), booked_share())
    var held = placed(r.jobs, "held", "host-c", spec(None), booked_share())
    var bare = placed(r.jobs, "bare", "host-d", spec(None), booked_share())
    assert_true(refused(r.jobs, on_a[1], "no-capacity", metrics) == Ack.Accepted)
    assert_true(
        refused(r.jobs, on_b[1], "input-not-allowed", metrics) == Ack.Accepted
    )
    assert_true(refused(r.jobs, held[1], "host-held", metrics) == Ack.Accepted)
    var none = refusal(bare[1], "x")
    none.detail = None
    _ = beat(r.jobs, bare[1], none^, metrics)
    var once = List[RefusedStart]()
    once.append(_told("host-a", "no-capacity"))
    once.append(_told("host-b", "input-not-allowed"))
    once.append(_told("host-c", "host-held"))
    once.append(_told("host-d", "none"))
    assert_true(_same(metrics.refused(), once))
    assert_true(
        refused(r.jobs, on_b[1], "input-not-allowed", metrics) == Ack.Duplicate
    )
    assert_true(_same(metrics.refused(), once), "a duplicate was counted")
    # The capacity refusal sent its job back to the queue: its listing again is
    # stale.
    assert_true(refused(r.jobs, on_a[1], "no-capacity", metrics) == Ack.Stale)
    assert_true(_same(metrics.refused(), once), "a stale listing was counted")


def test_a_pool_that_sets_the_capacity_requeue_count_changes_when_the_job_ends() raises:
    """A pool that sets `capacity_requeues` to 1 ends the job at its second
    capacity refusal while the first still requeues it; a pool that sets 0 ends
    it at the first."""
    var counts = List[Int]()
    counts.append(0)
    counts.append(1)
    counts.append(3)
    var ends = List[Int]()
    ends.append(1)
    ends.append(2)
    ends.append(4)
    for k in range(3):
        var limits = JobLimits.default()
        limits.capacity_requeues = counts[k]
        var metrics = PassMetrics()
        var r = tables()
        var made = placed(r.jobs, "counted", "host-a", spec_once(), booked_share())
        var booking = made[1].copy()
        var label = "count " + String(counts[k])
        for number in range(1, ends[k]):
            var reply = beat_under(
                limits, r.jobs, booking, refusal(booking, "no-capacity"), metrics
            )
            assert_true(reply.job_acks[0].ack == Ack.Accepted)
            assert_true(
                job_of(r.jobs, made[0].id).state == JobState.Queued,
                label + ": refusal " + String(number) + " ended the job",
            )
            var next = "host-" + chr(Int(ord("b")) + number)
            booking = r.jobs.place(made[0].id, host_of(next), booked_share())[
                1
            ].copy()
        var last = beat_under(
            limits, r.jobs, booking, refusal(booking, "no-capacity"), metrics
        )
        assert_true(last.job_acks[0].ack == Ack.Accepted)
        var ended = job_of(r.jobs, made[0].id)
        assert_true(
            ended.state == JobState.failed_to_start(StartFailure.AgentRefused),
            label + ": refusal " + String(ends[k]) + " did not end the job",
        )
        assert_equal(len(ended.capacity_refusals), ends[k] - 1)
        var told = metrics.failures()
        assert_equal(len(told), 1)
        assert_true(told[0] == StartFailure.AgentRefused)


def test_a_pool_that_sets_the_capacity_refusal_bar_bars_the_host_for_that_long() raises:
    """A pool that sets the capacity refusal bar to five minutes bars the
    refusing host for five minutes from the store's time, not for the default
    minute."""
    var bar = secs(300)
    var limits = JobLimits.default()
    limits.capacity_refusal_bar_ns = bar
    var r = tables()
    var made = placed(r.jobs, "long-bar", "host-a", spec(None), booked_share())
    var now = r.jobs.now()
    var metrics = PassMetrics()
    _ = beat_under(
        limits, r.jobs, made[1], refusal(made[1], "no-capacity"), metrics
    )
    assert_true(
        job_of(r.jobs, made[0].id).prepare_bars.get(host_of("host-a")).value()
        == Exclusion.until(now.saturating_add(bar))
    )


def main() raises:
    test_a_start_refused_for_capacity_sends_the_job_back_to_the_queue_and_counts_no_failure()
    test_a_capacity_refusal_listed_again_after_the_requeue_is_stale_and_requeues_nothing()
    test_the_refusal_after_the_last_capacity_requeue_ends_the_job_naming_every_host()
    test_a_capacity_refusal_of_a_cancelled_job_ends_it_as_before()
    test_held_and_capacity_refusals_are_counted_apart()
    test_each_accepted_refused_start_is_told_once_with_its_host_and_code()
    test_a_pool_that_sets_the_capacity_requeue_count_changes_when_the_job_ends()
    test_a_pool_that_sets_the_capacity_refusal_bar_bars_the_host_for_that_long()
    print("test_held_capacity: PASS")
