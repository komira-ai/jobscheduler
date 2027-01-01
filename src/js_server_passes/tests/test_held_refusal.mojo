# =============================================================================
# test_held_refusal.mojo: what `held_or_end` makes of a refused start, over the
# job tables on a manual clock: the requeue of a start a host refused as held,
# for capacity, while it fetches the job's bundle or while its input provider
# waits; the three bounds and the detail that names every host; the refusals
# that end as before; a requeue whose commit fails.
#
# The port of the tests of crates/js-lease-server/src/job_held_tests.rs that
# read `job_held` alone: the_detail_names_each_host_once_in_the_order_each_
# first_refused (ported as it is). The other tests of job_held_tests.rs,
# job_held_bundle_tests.rs and job_held_input_tests.rs serve a whole heartbeat
# through `per_job::serve` and assert its reply; this file asserts what
# `held_or_end` returns and writes for the same refusals, and is not those
# tests.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds; the
# refusal is a `JobEnd` built as `per_job::refused` builds it from the agent's
# detail.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    AllocationRecord,
    AllocationStep,
    Booked,
    EndReason,
    Exclusion,
    JobEnd,
    JobId,
    JobEvent,
    JobRecord,
    JobSpec,
    JobState,
    Needs,
    StartFailure,
)
from js_jobs_suite.interfere import INJECTED
from js_types import HostId, JobEventKind, QueueCode

from js_server_passes.held_refusal import (
    BUNDLE_PENDING_BAR_NS,
    HELD_BAR_NS,
    INPUT_BAR_NS,
    MAX_HELD_REQUEUES,
    MAX_INPUT_REQUEUES,
    held_or_end,
    named,
    provider_wait,
    requeues_by_design,
)
from js_server_passes.limits import JobLimits
from js_server_passes.testing import (
    Tables,
    booked_share,
    placed,
    secs,
    spec,
    tables,
)

comptime _WAITED = "input-unavailable: provider-wait"


def _host(name: String) raises -> HostId:
    return HostId.new(name)


def _end(code: String) -> JobEnd:
    """The end `per_job::refused` makes of the agent's `code`."""
    var failure = StartFailure.AgentRefused
    var at = code.find(":").or_else(-1)
    var head = code.copy()
    if at >= 0:
        head = String(code[byte=:at])
    if head == "input-unavailable":
        failure = StartFailure.InputUnavailable
    return JobEnd.refused(failure, code)


def _job(r: Tables, id: JobId) raises -> JobRecord:
    return r.jobs.get_job(id).value().copy()


def _allocation(r: Tables, id: JobId) raises -> AllocationRecord:
    return r.jobs.get_allocation(id).value().copy()


def _refuse(
    r: Tables, id: JobId, host: String, code: String, limits: JobLimits
) raises -> Optional[JobEnd]:
    """What `held_or_end` answers for the refusal `code` of the job `id`,
    which the host `host` listed."""
    return held_or_end(r.jobs, _host(host), _job(r, id), _end(code), limits)


def _requeue(
    r: Tables, id: JobId, host: String, code: String
) raises:
    """Sends the job `id` back to the queue with the refusal `code` of the
    host `host`."""
    assert_true(_refuse(r, id, host, code, JobLimits.default()) is None, code)
    assert_true(_job(r, id).state == JobState.Queued, code)


def _place_on(r: Tables, id: JobId, host: String) raises:
    _ = r.jobs.place(id, _host(host), booked_share())


def _commits(r: Tables) -> UInt64:
    return r.store[].commit_stats().txns


def _whole_spec() raises -> JobSpec:
    """A job that books the whole host, as `spec` otherwise."""
    var job_spec = spec(None)
    job_spec.needs = Needs.whole_host()
    return job_spec^


def _last_event(job: JobRecord) -> JobEvent:
    return job.queue.events()[len(job.queue.events()) - 1].copy()


def test_a_held_refusal_requeues_the_job_in_one_commit() raises:
    """A start a held host refused, of a job placed on a share, of the same job
    once it is starting, and of a whole-host job once it is starting, sends the
    job back to the queue in one commit: no host and no placement time, the
    host in its held refusals and barred for the held bar from the store's
    time, a requeued event naming the host and the job waiting again as it
    waited before it was placed; its allocation is freed as refused; no failed
    prepare is counted and no start failure detail stored."""
    var names = List[String]()
    names.append("share-placed")
    names.append("share-starting")
    names.append("whole-starting")
    for k in range(3):
        var r = tables()
        var starting = k > 0
        var job_spec = spec(None)
        var booking = booked_share()
        var waits = QueueCode.WaitingForCapacity
        if k == 2:
            job_spec = _whole_spec()
            booking = Booked.whole_host()
            waits = QueueCode.WaitingForWholeHost
        var made = placed(r.jobs, names[k], "host-a", job_spec^, booking)
        var id = made[0].id.copy()
        if starting:
            _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
        var now = r.jobs.now()
        var commits = _commits(r)
        assert_true(
            _refuse(r, id, "host-a", "host-held", JobLimits.default()) is None,
            names[k],
        )
        assert_equal(_commits(r), commits + 1, names[k])
        var requeued = _job(r, id)
        assert_true(requeued.state == JobState.Queued, names[k])
        assert_true(requeued.host is None and requeued.placed_at is None)
        assert_equal(len(requeued.held_refusals), 1)
        assert_true(requeued.held_refusals[0] == _host("host-a"))
        assert_true(
            requeued.prepare_bars.get(_host("host-a")).value()
            == Exclusion.until(now.saturating_add(HELD_BAR_NS)),
            names[k],
        )
        assert_equal(requeued.failed_prepares, UInt32(0))
        assert_true(requeued.start_failure_detail is None)
        var event = _last_event(requeued)
        assert_true(event.kind == JobEventKind.Requeued, names[k])
        assert_true(event.host.value() == _host("host-a"), names[k])
        assert_true(requeued.queue.code() == waits, names[k])
        var freed = _allocation(r, id)
        assert_true(freed.step == AllocationStep.Freed, names[k])
        assert_true(freed.end_reason.value() == EndReason.Refused, names[k])


def test_held_or_end_after_the_last_held_requeue_answers_the_end_naming_every_host() raises:
    """Each refusal before the bound requeues the job, which is placed on
    another host each time; the refusal after the bound answers the refusal's
    own end, a start failure `AgentRefused` whose detail names each host that
    refused once, in the order each first did, and writes nothing."""
    var r = tables()
    var made = placed(r.jobs, "bounded", "host-a", spec(None), booked_share())
    var id = made[0].id.copy()
    var hosts = List[String]()
    hosts.append("host-b")
    hosts.append("host-a")
    hosts.append("host-c")
    assert_equal(len(hosts), MAX_HELD_REQUEUES)
    var on = String("host-a")
    for k in range(len(hosts)):
        _requeue(r, id, on, "host-held")
        _place_on(r, id, hosts[k])
        on = hosts[k].copy()
    var before = _job(r, id)
    var commits = _commits(r)
    var ended = _refuse(r, id, "host-c", "host-held", JobLimits.default())
    assert_true(ended is not None)
    assert_true(
        ended.value().state()
        == JobState.failed_to_start(StartFailure.AgentRefused)
    )
    assert_equal(
        ended.value().detail().value(), "host-held: host-a, host-b, host-c"
    )
    assert_equal(_commits(r), commits)
    assert_true(_job(r, id) == before)
    assert_equal(len(before.held_refusals), MAX_HELD_REQUEUES)


def test_a_cancelled_or_running_job_and_another_code_are_answered_as_they_are() raises:
    """A held refusal of a job whose cancel was asked for, one of a job that
    is running, and a refusal of another code, each answer the end itself and
    write nothing: none requeues the job."""
    var r = tables()
    var cancelled = placed(r.jobs, "cancelled", "host-a", spec(None), booked_share())
    _ = r.jobs.request_cancel(cancelled[0].id)
    var other = placed(r.jobs, "other", "host-a", spec(None), booked_share())
    var running = placed(r.jobs, "running", "host-a", spec(None), booked_share())
    _ = r.jobs.transition(running[0].id, JobState.Placed, JobState.Starting)
    _ = r.jobs.transition(running[0].id, JobState.Starting, JobState.Running)
    var ids = List[JobId]()
    ids.append(cancelled[0].id.copy())
    ids.append(other[0].id.copy())
    ids.append(running[0].id.copy())
    var codes = List[String]()
    codes.append("host-held")
    codes.append("input-not-allowed")
    codes.append("host-held")
    for k in range(3):
        var before = _job(r, ids[k])
        var commits = _commits(r)
        var answer = _refuse(r, ids[k], "host-a", codes[k], JobLimits.default())
        assert_true(answer is not None, codes[k])
        assert_equal(answer.value().detail().value(), codes[k])
        assert_equal(_commits(r), commits, codes[k])
        assert_true(_job(r, ids[k]) == before, codes[k])
    # A job that is not a refusal is answered as it is.
    var exited = JobEnd.lost()
    var kept = held_or_end(
        r.jobs, _host("host-a"), _job(r, ids[1]), exited^, JobLimits.default()
    )
    assert_true(kept.value().tag() == JobEnd.LOST)


def test_a_requeue_whose_commit_fails_is_the_error_and_moves_nothing() raises:
    """A requeue whose commit fails, after a held or a capacity refusal, is the
    error of the call, and the job stays placed on its booked allocation."""
    var codes = List[String]()
    codes.append("host-held")
    codes.append("no-capacity")
    for k in range(2):
        var r = tables()
        var made = placed(r.jobs, "failing", "host-a", spec(None), booked_share())
        var id = made[0].id.copy()
        r.store[].fail_next()
        var failed = String()
        try:
            _ = _refuse(r, id, "host-a", codes[k], JobLimits.default())
        except e:
            failed = String(e)
        assert_true(String(INJECTED) in failed, codes[k] + ": " + failed)
        assert_true(_job(r, id).state == JobState.Placed, codes[k])
        assert_true(_allocation(r, id).step == AllocationStep.Booked, codes[k])


def test_held_or_end_keeps_a_longer_bar_on_the_host_of_a_capacity_refusal() raises:
    """A capacity refusal on a host the job is still barred from for longer
    (a held host's bar) keeps the longer bar, and the held bar outlasts the
    capacity bar."""
    var r = tables()
    var made = placed(r.jobs, "barred", "host-a", spec(None), booked_share())
    var id = made[0].id.copy()
    var held_at = r.jobs.now()
    _requeue(r, id, "host-a", "host-held")
    _place_on(r, id, "host-a")
    _requeue(r, id, "host-a", "no-capacity")
    var requeued = _job(r, id)
    assert_equal(len(requeued.capacity_refusals), 1)
    var bar = requeued.prepare_bars.get(_host("host-a")).value()
    assert_true(bar.is_until())
    assert_true(bar.ends().value() >= held_at.saturating_add(HELD_BAR_NS))
    assert_true(HELD_BAR_NS > JobLimits.default().capacity_refusal_bar_ns)


def test_the_detail_names_each_host_once_in_the_order_each_first_refused() raises:
    """The detail names each host once, the latest refusal's host last unless
    it refused before, and the code first."""
    var none = List[HostId]()
    assert_equal(named("host-held", none, _host("host-a")), "host-held: host-a")
    var earlier = List[HostId]()
    earlier.append(_host("host-b"))
    earlier.append(_host("host-a"))
    earlier.append(_host("host-b"))
    assert_equal(
        named("host-held", earlier, _host("host-c")),
        "host-held: host-b, host-a, host-c",
    )
    assert_equal(
        named("host-held", earlier, _host("host-a")), "host-held: host-b, host-a"
    )
    assert_equal(
        named("no-capacity", earlier, _host("host-c")),
        "no-capacity: host-b, host-a, host-c",
    )


def test_a_capacity_refusal_requeues_and_the_pool_sets_its_count_and_bar() raises:
    """A capacity refusal requeues the job with the host in its capacity
    refusals alone, barred for the pool's capacity bar, and the pool's
    `capacity_requeues` decides which refusal ends it, naming every host."""
    var r = tables()
    var made = placed(r.jobs, "capacity", "host-a", spec(None), booked_share())
    var id = made[0].id.copy()
    var limits = JobLimits.default()
    limits.capacity_refusal_bar_ns = secs(300)
    var now = r.jobs.now()
    assert_true(_refuse(r, id, "host-a", "no-capacity", limits) is None)
    var requeued = _job(r, id)
    assert_equal(len(requeued.capacity_refusals), 1)
    assert_equal(len(requeued.held_refusals), 0)
    assert_true(
        requeued.prepare_bars.get(_host("host-a")).value()
        == Exclusion.until(now.saturating_add(secs(300)))
    )
    assert_true(requeued.queue.code() == QueueCode.WaitingForCapacity)
    assert_equal(
        requeued.queue.detail(),
        "host host-a had no room for the job when its start reached it; the job is queued again",
    )

    for k in range(3):
        var counts = List[Int]()
        counts.append(0)
        counts.append(1)
        counts.append(3)
        var count = counts[k]
        var each = JobLimits.default()
        each.capacity_requeues = count
        var fresh = tables()
        var job = placed(fresh.jobs, "counted", "host-a", spec(None), booked_share())
        var jid = job[0].id.copy()
        for _ in range(count):
            assert_true(_refuse(fresh, jid, "host-a", "no-capacity", each) is None)
            _place_on(fresh, jid, "host-a")
        var ended = _refuse(fresh, jid, "host-a", "no-capacity", each)
        assert_true(ended is not None, String(count))
        assert_equal(ended.value().detail().value(), "no-capacity: host-a")
        assert_equal(len(_job(fresh, jid).capacity_refusals), count)


def test_a_bundle_pending_refusal_requeues_and_counts_against_no_bound() raises:
    """A start refused while the host fetches the bundle sends the job back to
    the queue, barred for the bundle bar, the host in none of the refusal
    lists, as often as it is refused."""
    var r = tables()
    var made = placed(r.jobs, "bundle", "host-a", spec(None), booked_share())
    var id = made[0].id.copy()
    var now = r.jobs.now()
    for _ in range(5):
        _requeue(r, id, "host-a", "bundle-pending")
        _place_on(r, id, "host-a")
    var requeued = _job(r, id)
    assert_equal(len(requeued.held_refusals), 0)
    assert_equal(len(requeued.capacity_refusals), 0)
    assert_equal(len(requeued.input_refusals), 0)
    var bar = requeued.prepare_bars.get(_host("host-a")).value()
    assert_true(bar.is_until())
    assert_true(bar.ends().value() >= now.saturating_add(BUNDLE_PENDING_BAR_NS))
    assert_true(BUNDLE_PENDING_BAR_NS < INPUT_BAR_NS)


def test_a_providers_wait_requeues_and_the_bound_ends_the_job_naming_every_host() raises:
    """A start refused for the input provider's wait sends the job back to the
    queue with the host in its input refusals alone, barred for the input bar;
    the refusal after the bound ends it as `InputUnavailable` with the code and
    every host named."""
    var r = tables()
    var made = placed(r.jobs, "waited", "host-a", spec(None), booked_share())
    var id = made[0].id.copy()
    var now = r.jobs.now()
    _requeue(r, id, "host-a", String(_WAITED))
    var requeued = _job(r, id)
    assert_equal(len(requeued.input_refusals), 1)
    assert_equal(len(requeued.held_refusals), 0)
    assert_equal(len(requeued.capacity_refusals), 0)
    assert_true(
        requeued.prepare_bars.get(_host("host-a")).value()
        == Exclusion.until(now.saturating_add(INPUT_BAR_NS))
    )
    assert_equal(
        requeued.queue.detail(),
        "the input provider of host host-a did not mount the job's input in time; the job is queued again",
    )
    var hosts = List[String]()
    hosts.append("host-b")
    hosts.append("host-c")
    hosts.append("host-d")
    assert_equal(len(hosts), MAX_INPUT_REQUEUES)
    for k in range(len(hosts) - 1):
        _place_on(r, id, hosts[k])
        _requeue(r, id, hosts[k], String(_WAITED))
    _place_on(r, id, hosts[2])
    var ended = _refuse(r, id, "host-d", String(_WAITED), JobLimits.default())
    assert_true(
        ended.value().state()
        == JobState.failed_to_start(StartFailure.InputUnavailable)
    )
    assert_equal(
        ended.value().detail().value(),
        "input-unavailable: provider-wait: host-a, host-b, host-c, host-d",
    )


def test_an_input_that_is_not_there_is_answered_as_it_is() raises:
    """An `input-unavailable` that is not the provider's wait (the bare code,
    another word, no space, text between) and a provider code that is not
    `input-unavailable` are not requeued, and bar no host."""
    var details = List[String]()
    details.append("input-unavailable")
    details.append("input-unavailable: provider-waiting")
    details.append("input-unavailable:provider-wait")
    details.append("input-unavailable: no such file: provider-wait")
    details.append("provider-wait")
    details.append("provider-failed: provider-wait")
    for k in range(len(details)):
        var r = tables()
        var made = placed(r.jobs, "absent", "host-a", spec(None), booked_share())
        var id = made[0].id.copy()
        var before = _job(r, id)
        var answer = _refuse(r, id, "host-a", details[k], JobLimits.default())
        assert_equal(answer.value().detail().value(), details[k])
        assert_true(_job(r, id) == before, details[k])
        assert_equal(len(before.input_refusals), 0)
        assert_false(provider_wait(details[k]), details[k])
    assert_true(provider_wait(String(_WAITED)))
    assert_true(provider_wait("input-unavailable: provider-wait: reason"))


def test_the_three_bounds_are_counted_apart() raises:
    """The held, capacity and input refusals of a job are counted in lists of
    their own: a job at the held bound still requeues for capacity, and the
    next held refusal ends it naming the hosts of the held refusals alone."""
    var r = tables()
    var made = placed(r.jobs, "apart", "host-a", spec(None), booked_share())
    var id = made[0].id.copy()
    var next = List[String]()
    next.append("host-b")
    next.append("host-c")
    next.append("host-d")
    var on = String("host-a")
    for k in range(len(next)):
        _requeue(r, id, on, "host-held")
        _place_on(r, id, next[k])
        on = next[k].copy()
    _requeue(r, id, "host-d", "no-capacity")
    _place_on(r, id, "host-e")
    var mixed = _job(r, id)
    assert_equal(len(mixed.held_refusals), MAX_HELD_REQUEUES)
    assert_equal(len(mixed.capacity_refusals), 1)
    var ended = _refuse(r, id, "host-e", "host-held", JobLimits.default())
    assert_equal(
        ended.value().detail().value(), "host-held: host-a, host-b, host-c, host-e"
    )


def test_the_refusals_that_send_a_job_back_by_design_are_named() raises:
    """`requeues_by_design` is true for a code that sends a job back (alone or
    followed by the hosts that refused it) and for the provider's wait, and
    false for any other."""
    assert_true(requeues_by_design("host-held"))
    assert_true(requeues_by_design("no-capacity"))
    assert_true(requeues_by_design("bundle-pending"))
    assert_true(requeues_by_design("host-held: host-a, host-b"))
    assert_true(requeues_by_design(String(_WAITED)))
    assert_true(requeues_by_design("input-unavailable: provider-wait: host-a"))
    assert_false(requeues_by_design("input-unavailable"))
    assert_false(requeues_by_design("input-not-allowed"))
    assert_false(requeues_by_design("bundle-fetch-failed"))
    assert_false(requeues_by_design(""))


def main() raises:
    test_a_held_refusal_requeues_the_job_in_one_commit()
    test_held_or_end_after_the_last_held_requeue_answers_the_end_naming_every_host()
    test_a_cancelled_or_running_job_and_another_code_are_answered_as_they_are()
    test_a_requeue_whose_commit_fails_is_the_error_and_moves_nothing()
    test_held_or_end_keeps_a_longer_bar_on_the_host_of_a_capacity_refusal()
    test_the_detail_names_each_host_once_in_the_order_each_first_refused()
    test_a_capacity_refusal_requeues_and_the_pool_sets_its_count_and_bar()
    test_a_bundle_pending_refusal_requeues_and_counts_against_no_bound()
    test_a_providers_wait_requeues_and_the_bound_ends_the_job_naming_every_host()
    test_an_input_that_is_not_there_is_answered_as_it_is()
    test_the_three_bounds_are_counted_apart()
    test_the_refusals_that_send_a_job_back_by_design_are_named()
