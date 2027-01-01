# =============================================================================
# test_metrics_ends.mojo: the ends the job store tells its metrics: the jobs a
# commit ended, taken from the job store's `EndRecorder` into the recorder of
# the server's metrics (`PassMetrics.count_ends`), each counted once under the
# state it ended in and why.
#
# The port of `a_lost_job_and_a_host_memory_kill_retried_to_success_count_by_their_ends`
# of crates/js-lease-server/src/metrics/ends_tests.rs, through a server's heartbeats
# and job pass over fake agents, and new tests of the drain that takes Rust's
# `counting_ends` hook of the job store (`tell_ends`) to the recorder.
# `every_end_is_counted_once_under_its_state_and_reason` and
# `a_memory_kill_is_counted_at_its_jobs_end_by_kind_and_outcome` of that file
# are in test_metrics_recorder.mojo. `ends_go_to_the_meter_set_when_they_commit`
# is not ported: the meter of the agent side is given when the server is built,
# so no end commits before it, and what a commit tells is kept by the job
# store's recorder until a drain counts it (the second test below).
#
# Differences from the Rust tests: Rust's hook counts each end at the commit
# that made it; here the recorder of the job store keeps the ends told and
# `count_ends` counts them, which the test does where a scrape would; a
# `Duration` is a number of nanoseconds.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import EndRecorder, JobId, JobState
from js_types import HostId
from js_wire import Outcome

from js_server_passes.limits import JobLimits
from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import booked_share, exited, placed, run, spec, tables
from js_server_passes.testing_agent import FakeAgent
from js_server_passes.testing_metrics import counted, hello_again, text_of
from js_server_passes.testing_pass import SECOND, agent_beat
from js_server_passes.testing_rig import PassRig


def _run_on(mut rig: PassRig, mut agent: FakeAgent, id: JobId) raises:
    """The agent `agent` takes the job `id`'s start and runs it, and lists it
    running."""
    agent_beat(rig, agent)
    agent.run(String(id.as_str()))
    agent_beat(rig, agent)
    assert_true(rig.job(id).state == JobState.Running)


def test_a_lost_job_and_a_host_memory_kill_retried_to_success_count_by_their_ends() raises:
    """A job lost with its host, and a job the kernel ended for its host's
    memory that the server ran again on another host where it then succeeded,
    are counted by how each ended: one `lost`/`host-lost` end, one
    `succeeded`/`exit` end and one `host-memory` job that was retried and
    succeeded, and nothing else in either family; the killed attempt itself is
    a retry, not an end. The ends go through the server's own paths (the
    heartbeat that lists the kill and the result, and the hello that does not
    list the lost job)."""
    var rig = PassRig.clocked(JobLimits.default())
    rig.register("host-0", True)
    rig.register("host-1", True)
    var zero = FakeAgent("host-0")
    var one = FakeAgent("host-1")
    var ends = EndRecorder()
    rig.jobs[].tell_ends(ends)
    var metrics = rig.server.metrics.copy()

    var killed = rig.place_once("job-killed", "host-0")
    _run_on(rig, zero, killed)
    zero.end_for_host_memory(String(killed.as_str()), Outcome.Failed, Optional[Int32](137))
    agent_beat(rig, zero)
    assert_true(rig.job(killed).state == JobState.Queued)
    metrics.count_ends(ends)
    var text = text_of(metrics.recorder())
    assert_equal(len(counted(text, "js_jobs_ended_total")), 0)
    # The host lists the job no more: the job is placed again, on the other
    # host.
    agent_beat(rig, zero)
    rig.advance(10 * SECOND)
    rig.tick()
    rig.placer.hold(HostId.new("host-1"))
    _ = rig.jobs[].place(killed, HostId.new("host-1"), booked_share())
    agent_beat(rig, zero)
    _run_on(rig, one, killed)
    one.end(String(killed.as_str()), Outcome.Succeeded, Optional[Int32](0))
    agent_beat(rig, one)
    assert_true(rig.job(killed).state == JobState.Succeeded)

    var lost = rig.place_once("job-lost", "host-0")
    _run_on(rig, zero, lost)
    hello_again(rig, "host-0")
    assert_true(rig.job(lost).state == JobState.Lost)

    metrics.count_ends(ends)
    text = text_of(metrics.recorder())
    var ended = counted(text, "js_jobs_ended_total")
    assert_equal(len(ended), 2)
    assert_equal(ended[0], 'js_jobs_ended_total{state="lost",reason="host-lost"} 1')
    assert_equal(ended[1], 'js_jobs_ended_total{state="succeeded",reason="exit"} 1')
    var memory = counted(text, "js_job_memory_ends_total")
    assert_equal(len(memory), 1)
    assert_equal(memory[0], 'js_job_memory_ends_total{kind="host-memory",outcome="retried-succeeded"} 1')


def test_the_ends_a_job_store_told_are_counted_once_when_they_are_taken() raises:
    """Each end a commit of the job store made is counted once when the ends are
    taken into the metrics, and a second take counts nothing more; a second
    recorder given to the job store is ignored, so the ends still go to the
    first."""
    var r = tables()
    var ends = EndRecorder()
    r.jobs.tell_ends(ends)
    var metrics = PassMetrics()
    metrics.count_ends(ends)
    assert_equal(len(counted(text_of(metrics.recorder()), "js_jobs_ended_total")), 0)
    var first = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].id.copy()
    _ = run(r.jobs, first)
    _ = r.jobs.end_job(first, exited(0))
    metrics.count_ends(ends)
    metrics.count_ends(ends)
    var ended = counted(text_of(metrics.recorder()), "js_jobs_ended_total")
    assert_equal(len(ended), 1)
    assert_equal(ended[0], 'js_jobs_ended_total{state="succeeded",reason="exit"} 1')
    var other = EndRecorder()
    r.jobs.tell_ends(other)
    var second = placed(r.jobs, "job-b", "host-a", spec(None), booked_share())[0].id.copy()
    _ = run(r.jobs, second)
    _ = r.jobs.end_job(second, exited(0))
    assert_equal(other.count(), 0)
    metrics.count_ends(ends)
    ended = counted(text_of(metrics.recorder()), "js_jobs_ended_total")
    assert_equal(len(ended), 1)
    assert_equal(ended[0], 'js_jobs_ended_total{state="succeeded",reason="exit"} 2')


def main() raises:
    test_a_lost_job_and_a_host_memory_kill_retried_to_success_count_by_their_ends()
    test_the_ends_a_job_store_told_are_counted_once_when_they_are_taken()
    print("test_metrics_ends: PASS")
