# =============================================================================
# test_metrics_events.mojo: what the job pass, a host's heartbeat and the
# prepare of a whole-host job count in the recorder of the server's metrics.
#
# Ported from crates/js-lease-server/src/metrics/events_tests.rs:
# `a_job_pass_counts_its_start_failures_its_duration_and_its_failure`,
# `a_heartbeat_counts_a_refused_start_a_lost_job_and_a_listing_that_does_not_commit`
# and `a_terminal_failed_prepare_counts_exclusive_not_ready`. The counts are
# the recorder's text, read through the sink the server's passes tell
# (`PassMetrics`); the rigs are the job pass's and the prepare's own.
#
# `the_first_meter_of_the_agent_side_stays` of the same file is not ported: the
# agent side of a server in Mojo is given its `PassMetrics` when it is built,
# and there is no meter to set a second time. The queue statuses, the
# placements and the timed placement passes of that file are in
# test_metrics_placed.mojo.
#
# Differences from the Rust tests: the job pass is timed by the server's clock,
# which in the rig is the store's, moved by each commit, so the times counted
# are not asserted (Rust's meter steps 7 ms at each reading, and a test reads the
# 7 ms); the count of passes timed is.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import Booked, JobId, JobState, Needs, NewJob, Placement, StartFailure
from js_types import HostId
from js_whole import WholeNodeConfig
from js_wire import ExclusiveRefusal, HeldState, Outcome, Phase, RefusalReason

from js_server_passes.limits import JobLimits
from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import Tables, secs, spec, tables
from js_server_passes.testing_agent import FakeAgent
from js_server_passes.testing_metrics import counted, expect, remove_host, text_of
from js_server_passes.testing_pass import SECOND
from js_server_passes.testing_rig import PassRig
from js_server_passes.whole_host import Beat, HostTaints, serve


def _failures(text: String) -> List[String]:
    """The start failures `text` counts above zero, by code."""
    return counted(text, "js_job_start_failures_total")


def test_a_job_pass_counts_its_start_failures_its_duration_and_its_failure() raises:
    """A job pass counts each job it fails to start by its code (a queued job
    past its queue wait is `no-capacity`, a placed one past its start timeout
    `start-timeout`), its duration, and a pass that fails as a failed write,
    still timed, the start failures it committed before the failure counted."""
    var limits = JobLimits.default()
    limits.max_queue_wait_ns = 600 * SECOND
    limits.start_timeout_ns = 300 * SECOND
    var rig = PassRig.clocked(limits)
    var recorder = rig.server.metrics.recorder()
    _ = rig.queue("waits-too-long", spec(None))
    _ = rig.place_once("starts-too-late", "host-a")
    rig.advance(660 * SECOND)
    _ = rig.server.job_pass()
    var text = text_of(recorder)
    var failed = _failures(text)
    assert_equal(len(failed), 2)
    assert_equal(failed[0], 'js_job_start_failures_total{code="no-capacity"} 1')
    assert_equal(failed[1], 'js_job_start_failures_total{code="start-timeout"} 1')
    expect(text, "js_jobs_lost_total 0")
    expect(text, "js_store_write_failures_total 0")
    expect(text, "js_job_pass_duration_seconds_count 1")
    rig.store[].fail_read_after(0)
    _ = rig.server.job_pass()
    text = text_of(recorder)
    assert_equal(len(_failures(text)), 2)
    expect(text, "js_store_write_failures_total 1")
    expect(text, "js_job_pass_duration_seconds_count 2")
    # A pass that ends one job and fails at the next commit still counts the
    # one it ended.
    _ = rig.queue("ends-first", spec(None))
    _ = rig.queue("fails-second", spec(None))
    rig.advance(660 * SECOND)
    rig.store[].fail_after(1)
    _ = rig.server.job_pass()
    text = text_of(recorder)
    failed = _failures(text)
    assert_equal(len(failed), 2)
    assert_equal(failed[0], 'js_job_start_failures_total{code="no-capacity"} 2')
    assert_equal(failed[1], 'js_job_start_failures_total{code="start-timeout"} 1')
    expect(text, "js_store_write_failures_total 2")
    expect(text, "js_job_pass_duration_seconds_count 3")


def _running(mut rig: PassRig, mut agent: FakeAgent, id: String) raises -> JobId:
    """A running job of the host of `agent`, as its agent lists it. It asks for
    one attempt (`PassRig.place_once`), so the loss of its host ends it."""
    var job = rig.place_once(id, agent.host)
    var allocation = String(rig.allocation(job).allocation_id)
    agent.hold(id, allocation, HeldState.Running)
    _ = rig.beat(agent)
    assert_true(rig.job(job).state == JobState.Running)
    return job^


def test_a_heartbeat_counts_a_refused_start_a_lost_job_and_a_listing_that_does_not_commit() raises:
    """A heartbeat counts a start the agent refused as `agent-refused`; a
    running job of a host the registry removed is counted lost by the pass; a
    running job the first listing after a new hello does not name is counted
    lost by the heartbeat; and a listing whose commit fails is counted as a
    failed write."""
    var rig = PassRig.clocked(JobLimits.default())
    rig.register("host-a", True)
    rig.register("host-b", True)
    var recorder = rig.server.metrics.recorder()
    var on_a = FakeAgent("host-a")
    var on_b = FakeAgent("host-b")
    var refused = rig.place_once("refused", "host-a")
    var allocation = String(rig.allocation(refused).allocation_id)
    on_a.hold("refused", allocation, HeldState.ExitedUnacked)
    on_a.end("refused", Outcome.FailedToStart, None)
    _ = rig.beat(on_a)
    assert_true(rig.job(refused).state == JobState.failed_to_start(StartFailure.AgentRefused))
    var text = text_of(recorder)
    var failed = _failures(text)
    assert_equal(len(failed), 1)
    assert_equal(failed[0], 'js_job_start_failures_total{code="agent-refused"} 1')
    expect(text, "js_jobs_lost_total 0")
    var gone_with_a = _running(rig, on_a, "gone-with-a")
    var gone_with_b = _running(rig, on_b, "gone-with-b")
    remove_host(rig, "host-a")
    rig.tick()
    assert_true(rig.job(gone_with_a).state == JobState.Lost)
    expect(text_of(recorder), "js_jobs_lost_total 1")
    remove_host(rig, "host-b")
    rig.register("host-b", True)
    var fresh = FakeAgent("host-b")
    fresh.take(rig.beat(fresh))
    assert_true(rig.job(gone_with_b).state == JobState.Lost)
    text = text_of(recorder)
    expect(text, "js_jobs_lost_total 2")
    expect(text, "js_store_write_failures_total 0")
    _ = rig.place("unwritten", "host-b")
    fresh.take(rig.beat(fresh))
    # The beat's own row write goes through; the listing's commit is the one
    # that fails.
    rig.store[].fail_after(1)
    var failed_beat = False
    try:
        _ = rig.beat(fresh)
    except e:
        failed_beat = True
    assert_true(failed_beat, "the beat that cannot commit its listing is refused")
    text = text_of(recorder)
    expect(text, "js_store_write_failures_total 1")
    expect(text, "js_jobs_lost_total 2")
    assert_equal(len(_failures(text)), 1)


struct _Taints(HostTaints, Movable):
    """The registry's taint of a host, which changes nothing here."""

    def __init__(out self):
        pass

    def taint(mut self, host: HostId) -> Bool:
        return True


def _prepare_beat(host: HostId, refusal: Optional[ExclusiveRefusal]) -> Beat:
    """A beat of an agent that is preparing, and reports `refusal`."""
    return Beat(
        host=host.copy(),
        phase=Phase.Preparing,
        ready=Optional[String](),
        refused=refusal.copy(),
        first=False,
        tainted=False,
    )


def test_a_terminal_failed_prepare_counts_exclusive_not_ready() raises:
    """A whole-host job whose prepare fails for the last time the pool allows
    ends failed to start, and the heartbeat that refused it counts it once, as
    `exclusive-not-ready`; a beat of the same agent that reports nothing counts
    nothing."""
    var r = tables()
    r.clock.advance_ns(secs(3600))
    var host = HostId.new("host-a")
    var id = JobId.parse("whole")
    var whole = spec(None)
    whole.needs = Needs.whole_host()
    _ = r.jobs.insert_queued(NewJob(id=Optional[JobId](id.copy()), spec=whole^, priority=0, client=None))
    var placement = Placement()
    placement.prepare_timeout_ns = Optional[UInt64](secs(600))
    placement.wall_limit_secs = None
    _ = r.jobs.place_with(id, host.copy(), Booked.whole_host(), placement^)
    var rules = WholeNodeConfig.dedicated(Optional[UInt64](2))
    rules.max_replace = 1
    var metrics = PassMetrics()
    var taints = _Taints()
    _ = serve(r.jobs, _prepare_beat(host, Optional[ExclusiveRefusal]()), rules, taints, metrics)
    assert_equal(len(_failures(text_of(metrics.recorder()))), 0)
    var lease = String(r.jobs.get_allocation(id).value().allocation_id)
    var refusal = ExclusiveRefusal(lease_id=lease, code=RefusalReason.NotQuiet, detail=String())
    _ = serve(r.jobs, _prepare_beat(host, Optional[ExclusiveRefusal](refusal^)), rules, taints, metrics)
    assert_true(r.jobs.get_job(id).value().state == JobState.failed_to_start(StartFailure.ExclusiveNotReady))
    var failed = _failures(text_of(metrics.recorder()))
    assert_equal(len(failed), 1)
    assert_equal(failed[0], 'js_job_start_failures_total{code="exclusive-not-ready"} 1')


def main() raises:
    test_a_job_pass_counts_its_start_failures_its_duration_and_its_failure()
    test_a_heartbeat_counts_a_refused_start_a_lost_job_and_a_listing_that_does_not_commit()
    test_a_terminal_failed_prepare_counts_exclusive_not_ready()
    print("test_metrics_events: PASS")
