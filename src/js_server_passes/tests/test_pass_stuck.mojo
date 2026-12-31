# =============================================================================
# test_pass_stuck.mojo: a start that never completes, through the real
# placement: the job pass ends it at the start timeout and keeps its room
# booked until the host confirms; the next job waits for that room, and the beat
# that confirms frees it, the job pass and the placement of the next job running
# on that beat. Hosts are registered through the route's writes (the registry's
# hello and the host's row), beats answered by `serve_heartbeat` and followed by
# the turn of the placement poller that the beat poked
# (`place_jobs_if_changed`), on a manual clock that moves the server's and
# the store's together.
#
# The port of the test a_stuck_start_ends_start_timeout_and_frees_after_confirmation
# of crates/js-lease-server/src/job_pass_tests.rs.
#
# Differences from the Rust test: the rig is `testing_engine.Rig` (its pool
# has the host's 8 cores); `_beat` runs `place_jobs_if_changed` after the route as the
# poller's poked turn does, and `_tick` is the job pass, the registry's advance
# and the placement pass; the job is placed through the store's own writes
# (`testing.placed`) and the placer takes up its booking at the next pass.
#
# Catches: an allocation freed at the timeout without the host's confirmation,
# a stop never sent or sent once only, the room of a timed-out start offered to
# the next job before the host gives it back, and an allocation of a silent host
# freed by a clock.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationStep, EndReason, JobId, JobState, Needs, NewJob, StartFailure
from js_registry.credential import Credential

from js_server_passes.beat import heartbeat as serve_heartbeat
from js_server_passes.beat import record_hello
from js_server_passes.place import place_jobs, place_jobs_if_changed
from js_server_passes.testing import booked_share, placed, spec
from js_server_passes.testing_agent import FakeAgent, stops
from js_server_passes.testing_engine import GIB, JOIN, Rig, hello_of, pool, rig
from js_server_passes.testing_per_job import spec_once
from js_types import HostId, Resources
from js_wire import HeartbeatReply

comptime _SECOND: UInt64 = 1_000
comptime _MINUTE: UInt64 = 60_000


def _register(mut r: Rig, host: String) raises:
    var said = hello_of(host, 8_000, 32 * GIB)
    _ = said.capabilities.insert("per-job", "true")
    said.agent_process = Optional[String]("process-" + host)
    var welcome = r.agents.server.registry.hello(said, Credential.of_token(JOIN))
    record_hello(r.agents.server, HostId.new(host), said, welcome)
    r.sessions.append((host.copy(), welcome.epoch, welcome.session.copy()))


def _beat(mut r: Rig, agent: FakeAgent) raises -> HeartbeatReply:
    var sent = Optional[UInt64](r.next_seq())
    var held = r.heartbeat(agent.host, None)
    var beat = agent.heartbeat(held.epoch, held.session, sent)
    var reply = serve_heartbeat(r.agents.server, beat, Credential.of_token(JOIN))
    place_jobs_if_changed(r.agents)
    return reply^


def _tick(mut r: Rig) raises:
    _ = r.agents.server.job_pass()
    r.agents.server.registry.advance()
    _ = place_jobs(r.agents)


def _states(r: Rig, id: JobId) raises -> Tuple[JobState, AllocationStep]:
    return (r.jobs[].get_job(id).value().state, r.jobs[].get_allocation(id).value().step)


def test_a_stuck_start_ends_start_timeout_and_frees_after_confirmation() raises:
    var r = rig(pool(2, 8000, ""), List[String](), List[String]())
    _register(r, "host-a")
    var agent = FakeAgent("host-a")
    var stuck = JobId.parse("job-stuck")
    _ = placed(r.jobs[], "job-stuck", "host-a", spec_once(), booked_share())
    agent.take(_beat(r, agent))
    agent.take(_beat(r, agent))
    var first = _states(r, stuck)
    assert_true(first[0] == JobState.Starting)
    assert_true(first[1] == AllocationStep.Booked)

    r.advance_both(15 * _MINUTE - _SECOND)
    _tick(r)
    assert_true(r.jobs[].get_job(stuck).value().state == JobState.Starting)
    r.advance_both(_SECOND)
    _tick(r)
    var timed_out = JobState.failed_to_start(StartFailure.StartTimeout)
    var second = _states(r, stuck)
    assert_true(second[0] == timed_out)
    assert_true(second[1] == AllocationStep.Releasing)

    # A job that needs the room the stuck one books waits while the host has not confirmed.
    var next = JobId.parse("job-next")
    var needing = spec(None)
    needing.needs = Needs.shape(Resources.new(8000, 1 << 30, 0, Optional[String]()))
    _ = r.jobs[].insert_queued(NewJob(id=Optional[JobId](next.copy()), spec=needing^, priority=0, client=None))
    for _ in range(3):
        var reply = _beat(r, agent)
        var said = stops(reply)
        assert_equal(len(said), 1, "the stop is resent on each reply")
        assert_equal(said[0], "job-stuck", "the stop is resent on each reply")
        r.advance_both(5 * _SECOND)
        _tick(r)
        var held = _states(r, stuck)
        assert_true(held[0] == timed_out)
        assert_true(held[1] == AllocationStep.Releasing)
        assert_true(r.jobs[].get_job(next).value().state == JobState.Queued)

    # The agent stops it, reports it, and drops it once acknowledged: that listing frees.
    agent.take(_beat(r, agent))
    agent.take(_beat(r, agent))
    assert_false(agent.holds("job-stuck"))
    assert_true(r.jobs[].get_allocation(stuck).value().step == AllocationStep.Releasing)
    var before = r.store[].commit_stats().txns
    _ = _beat(r, agent)
    var freed = r.jobs[].get_allocation(stuck).value().copy()
    assert_true(freed.step == AllocationStep.Freed)
    assert_true(freed.end_reason.value() == EndReason.StartTimeout)
    assert_equal(
        r.store[].commit_stats().txns,
        before + 4,
        "the free, then the next job's placement, and the beat's two row writes",
    )
    assert_true(r.jobs[].get_job(next).value().state == JobState.Placed)

    # A silent host: the job ends, its allocation is never freed by a clock.
    _register(r, "host-b")
    var quiet = FakeAgent("host-b")
    var silent = JobId.parse("job-silent")
    _ = placed(r.jobs[], "job-silent", "host-b", spec_once(), booked_share())
    quiet.take(_beat(r, quiet))
    r.advance_both(15 * _MINUTE)
    _tick(r)
    var gone = _states(r, silent)
    assert_true(gone[0] == timed_out)
    assert_true(gone[1] == AllocationStep.Releasing)
    for _ in range(200):
        r.advance_both(15 * _MINUTE)
        _tick(r)
    var last = _states(r, silent)
    assert_true(last[0] == timed_out)
    assert_true(last[1] == AllocationStep.Releasing)


def main() raises:
    test_a_stuck_start_ends_start_timeout_and_frees_after_confirmation()
    print("test_pass_stuck: PASS")
