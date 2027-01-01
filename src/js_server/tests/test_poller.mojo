# =============================================================================
# test_poller.mojo: the placement poller's wake signal, its spacing of the
# passes heartbeats bring, and its turns.
#
# The port of crates/js-lease-server/src/poller_tests.rs: the tests
# pokes_before_the_poller_waits_are_kept_as_one, a_poked_pass_places_the_queued_job,
# a_poked_turn_runs_a_pass_only_when_poked,
# a_submits_and_a_heartbeats_poke_bring_the_same_skipping_pass,
# a_heartbeats_poke_within_the_gap_runs_no_pass_until_the_gap_is_over,
# a_heartbeats_pass_waits_for_the_rest_of_the_gap_from_the_last_one,
# the_poller_runs_a_put_off_heartbeats_pass_once_the_gap_is_over,
# the_ticks_pass_answers_a_heartbeats_pass_put_off_before_it and
# a_poked_pass_of_a_draining_server_places_nothing. The test
# a_heartbeat_pokes_the_poller_and_places_nothing_itself is not ported: it
# sends a heartbeat through the agent route of the Rust server's agents, which
# the Mojo agent routes do not yet wire to the poller (the route's poke is
# `Poller.poke_after_beat`, which the gap tests call).
#
# Differences from the Rust tests:
# - The agents are `FakePlacing` (js_server.testing_poller): a queue, a pass
#   that places what is queued, and a clock the test moves, where Rust runs the
#   job rig's agents with a placer and a store. So the Rust test 'a_submits_and_a_heartbeats_poke_bring_the_same_skipping_pass'
#   reads the fake's own skipped count: the placer's rule for what a pass
#   depends on is tested with the placer.
# - The Rust test that spawns the poller's task on tokio's paused time
#   (the_poller_runs_a_put_off_heartbeats_pass_once_the_gap_is_over) steps
#   `PollerLoop.turn` on the fake's clock: a turn before the gap is over is
#   idle, the turn at its end runs the put-off pass.
# - The gap's rest is exact: the fake's store does not move the clock on each
#   sync, as the Rust rig's does, so the rest is 150 ms where Rust asserts at
#   most 150.
# Tests for what Rust does not name: a stop is heeded between passes only; the
# blocking driver `poll`; the park of an idle turn; the names of a turn.
# Nothing here reads real time or sleeps.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_server.poller import (
    BEAT_PASS_GAP_MS,
    Poller,
    PollerLoop,
    Turn,
    poked_pass,
    poll,
    run,
    run_put_off,
)
from js_server.testing_poller import FakePlacing
from js_types import HostId, JobId


def _rig_with_a_queued_job() -> FakePlacing:
    """A fake with a host that has room, and the queued job `job-a`."""
    var agents = FakePlacing()
    agents.host_came()
    agents.queue("job-a")
    return agents^


def _pass(poller: Poller, agents: FakePlacing) raises -> Optional[UInt64]:
    """One turn of the poller: takes the poke that must be waiting, and runs
    it."""
    assert_true(poller.take_poke())
    return run(poller, agents)


def _gap_left(poller: Poller, agents: FakePlacing) -> UInt64:
    """The rest of the gap at the server's clock now."""
    var began = poller.beat_pass_started().value()
    return BEAT_PASS_GAP_MS - (agents.now_ms() - began)


def test_pokes_before_the_poller_waits_are_kept_as_one() raises:
    var poller = Poller()
    assert_false(poller.take_poke())
    poller.poke()
    poller.poke()
    assert_true(poller.take_poke())
    assert_false(poller.take_poke())


def test_a_poked_pass_places_the_queued_job() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    poller.poke()
    _ = _pass(poller, agents)
    assert_equal(agents.state_of("job-a"), "placed")
    assert_false(poller.take_poke())
    assert_equal(agents.passes(), 1)
    assert_equal(agents.keeps(), 1)


def test_a_poked_pass_keeps_the_taints_it_returned_after_the_pass() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    agents.taint_next(HostId.new("host-a"), JobId.parse("job-a"))
    poller.poke()
    _ = _pass(poller, agents)
    var kept = agents.kept()
    assert_equal(len(kept), 1)
    assert_equal(kept[0].host.as_str(), "host-a")
    assert_equal(kept[0].job.as_str(), "job-a")


def test_a_poked_turn_runs_a_pass_only_when_poked() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    assert_false(poked_pass(poller, agents))
    assert_equal(agents.state_of("job-a"), "queued")
    poller.poke()
    assert_true(poked_pass(poller, agents))
    assert_equal(agents.state_of("job-a"), "placed")
    assert_false(poller.take_poke())


def test_a_poked_turn_runs_a_heartbeats_poke_at_once_and_clears_the_submit_mark() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    # The beat's pass began just now: a second beat's poke is spaced for `run`.
    poller.poke_after_beat()
    assert_false(Bool(_pass(poller, agents)))
    agents.queue("job-b")
    poller.poke()
    assert_true(poked_pass(poller, agents))
    assert_equal(agents.state_of("job-b"), "placed")
    # The submit's mark is gone: a beat's poke after it is spaced again.
    agents.queue("job-c")
    poller.poke_after_beat()
    assert_true(Bool(_pass(poller, agents)))
    assert_equal(agents.state_of("job-c"), "queued")


def test_a_submits_and_a_heartbeats_poke_bring_the_same_skipping_pass() raises:
    var agents = FakePlacing()
    var poller = Poller()
    agents.host_came()
    agents.tick_pass(poller)
    var skipped = agents.passes_skipped()
    poller.poke_after_beat()
    assert_false(Bool(_pass(poller, agents)))
    assert_equal(agents.passes_skipped(), skipped + 1)
    poller.poke_after_beat()
    poller.poke()
    assert_false(Bool(_pass(poller, agents)))
    assert_equal(agents.passes_skipped(), skipped + 2)
    assert_false(poller.take_poke())
    assert_false(poller.is_owed())


def test_a_heartbeats_poke_within_the_gap_runs_no_pass_until_the_gap_is_over() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    poller.poke_after_beat()
    assert_false(Bool(_pass(poller, agents)))
    assert_equal(agents.state_of("job-a"), "placed")
    agents.queue("job-b")
    agents.advance_ms(100)
    var left = _gap_left(poller, agents)
    assert_true(left > 0 and left <= 150)
    poller.poke_after_beat()
    var wait = _pass(poller, agents)
    assert_equal(wait.value(), left)
    assert_equal(agents.state_of("job-b"), "queued")
    assert_true(poller.is_owed())
    agents.advance_ms(_gap_left(poller, agents))
    poller.poke_after_beat()
    assert_false(Bool(_pass(poller, agents)))
    assert_equal(agents.state_of("job-b"), "placed")
    assert_false(poller.is_owed())


def test_a_heartbeats_pass_waits_for_the_rest_of_the_gap_from_the_last_one() raises:
    var poller = Poller()
    assert_false(Bool(poller.beat_wait(1_000)))
    assert_equal(poller.beat_wait(1_249).value(), UInt64(1))
    assert_false(Bool(poller.beat_wait(1_250)))
    assert_equal(poller.beat_wait(1_260).value(), UInt64(240))
    assert_equal(BEAT_PASS_GAP_MS, UInt64(250))
    assert_equal(poller.beat_pass_started().value(), UInt64(1_250))


def test_a_gap_that_cannot_be_counted_is_never_over() raises:
    var poller = Poller()
    assert_false(Bool(poller.beat_pass_started()))
    assert_false(Bool(poller.beat_wait(UInt64.MAX - 10)))
    assert_equal(poller.beat_wait(UInt64.MAX - 10).value(), UInt64(10))


def test_the_poller_runs_a_put_off_heartbeats_pass_once_the_gap_is_over() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    var loop = PollerLoop()
    poller.poke_after_beat()
    assert_equal(loop.turn(poller, agents), Turn.RAN)
    assert_equal(agents.state_of("job-a"), "placed")
    assert_false(Bool(loop.put_off_until()))
    agents.queue("job-b")
    poller.poke_after_beat()
    assert_equal(loop.turn(poller, agents), Turn.RAN)
    assert_equal(agents.state_of("job-b"), "queued")
    assert_equal(loop.put_off_until().value(), agents.now_ms() + 250)
    assert_equal(loop.turn(poller, agents), Turn.IDLE)
    agents.advance_ms(249)
    assert_equal(loop.turn(poller, agents), Turn.IDLE)
    assert_equal(agents.state_of("job-b"), "queued")
    agents.advance_ms(1)
    assert_equal(loop.turn(poller, agents), Turn.RAN_PUT_OFF)
    assert_equal(agents.state_of("job-b"), "placed")
    assert_false(Bool(loop.put_off_until()))
    assert_equal(loop.turn(poller, agents), Turn.IDLE)
    poller.stop()
    assert_equal(loop.turn(poller, agents), Turn.STOPPED)


def test_a_poke_that_comes_while_a_pass_is_put_off_replaces_the_wait() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    var loop = PollerLoop()
    poller.poke_after_beat()
    assert_equal(loop.turn(poller, agents), Turn.RAN)
    agents.queue("job-b")
    poller.poke_after_beat()
    assert_equal(loop.turn(poller, agents), Turn.RAN)
    assert_true(Bool(loop.put_off_until()))
    # A submit's poke runs a pass at once and answers what was put off.
    poller.poke()
    assert_equal(loop.turn(poller, agents), Turn.RAN)
    assert_equal(agents.state_of("job-b"), "placed")
    assert_false(Bool(loop.put_off_until()))
    assert_false(poller.is_owed())


def test_the_ticks_pass_answers_a_heartbeats_pass_put_off_before_it() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    poller.poke_after_beat()
    assert_false(Bool(_pass(poller, agents)))
    poller.poke_after_beat()
    assert_true(Bool(_pass(poller, agents)))
    agents.tick_pass(poller)
    agents.queue("job-b")
    run_put_off(poller, agents)
    assert_equal(agents.state_of("job-b"), "queued")
    assert_equal(agents.passes(), 2)


def test_a_put_off_pass_that_is_still_owed_runs_and_begins_the_next_gap() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    poller.poke_after_beat()
    assert_false(Bool(_pass(poller, agents)))
    agents.queue("job-b")
    poller.poke_after_beat()
    assert_true(Bool(_pass(poller, agents)))
    agents.advance_ms(300)
    run_put_off(poller, agents)
    assert_equal(agents.state_of("job-b"), "placed")
    assert_equal(poller.beat_pass_started().value(), agents.now_ms())
    assert_false(poller.is_owed())


def test_a_poked_pass_of_a_draining_server_places_nothing() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    agents.begin_drain()
    poller.poke()
    _ = _pass(poller, agents)
    assert_equal(agents.state_of("job-a"), "queued")
    assert_equal(agents.passes(), 0)


def test_a_stop_is_heeded_only_between_passes() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    var loop = PollerLoop()
    agents.stop_in_pass(poller)
    poller.poke()
    assert_equal(loop.turn(poller, agents), Turn.RAN)
    # The pass under way ended, and placed the job, though stop came in it.
    assert_equal(agents.state_of("job-a"), "placed")
    assert_true(poller.is_stopped())
    agents.queue("job-b")
    poller.poke()
    assert_equal(loop.turn(poller, agents), Turn.STOPPED)
    assert_equal(agents.state_of("job-b"), "queued")


def test_the_driver_runs_the_pass_it_began_and_returns_once_stopped() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    agents.stop_in_pass(poller)
    poller.poke()
    poll(poller, agents, ManualClock())
    assert_equal(agents.state_of("job-a"), "placed")
    assert_equal(agents.passes(), 1)


def test_the_driver_parks_on_an_idle_turn_until_a_poke_and_runs_the_pass() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    var loop = PollerLoop()
    assert_equal(loop.turn(poller, agents), Turn.IDLE)
    # A poke that came before the park ends it at once.
    poller.poke()
    loop.park(poller, agents, ManualClock())
    assert_equal(loop.turn(poller, agents), Turn.RAN)
    assert_equal(agents.state_of("job-a"), "placed")


def test_a_park_whose_put_off_wait_is_over_returns_without_a_signal() raises:
    var agents = _rig_with_a_queued_job()
    var poller = Poller()
    var loop = PollerLoop()
    poller.poke_after_beat()
    assert_equal(loop.turn(poller, agents), Turn.RAN)
    agents.queue("job-b")
    poller.poke_after_beat()
    assert_equal(loop.turn(poller, agents), Turn.RAN)
    # Take the signal the pokes gave, then pass the wait's end: no signal is
    # left, and the park returns because the deadline is reached.
    loop.park(poller, agents, ManualClock())
    agents.advance_ms(250)
    loop.park(poller, agents, ManualClock())
    assert_equal(loop.turn(poller, agents), Turn.RAN_PUT_OFF)


def test_a_turn_is_written_by_its_name() raises:
    assert_equal(String(Turn.STOPPED), "stopped")
    assert_equal(String(Turn.RAN), "ran")
    assert_equal(String(Turn.RAN_PUT_OFF), "ran-put-off")
    assert_equal(String(Turn.IDLE), "idle")
    assert_true(Turn.RAN != Turn.IDLE)


def main() raises:
    test_pokes_before_the_poller_waits_are_kept_as_one()
    test_a_poked_pass_places_the_queued_job()
    test_a_poked_pass_keeps_the_taints_it_returned_after_the_pass()
    test_a_poked_turn_runs_a_pass_only_when_poked()
    test_a_poked_turn_runs_a_heartbeats_poke_at_once_and_clears_the_submit_mark()
    test_a_submits_and_a_heartbeats_poke_bring_the_same_skipping_pass()
    test_a_heartbeats_poke_within_the_gap_runs_no_pass_until_the_gap_is_over()
    test_a_heartbeats_pass_waits_for_the_rest_of_the_gap_from_the_last_one()
    test_a_gap_that_cannot_be_counted_is_never_over()
    test_the_poller_runs_a_put_off_heartbeats_pass_once_the_gap_is_over()
    test_a_poke_that_comes_while_a_pass_is_put_off_replaces_the_wait()
    test_the_ticks_pass_answers_a_heartbeats_pass_put_off_before_it()
    test_a_put_off_pass_that_is_still_owed_runs_and_begins_the_next_gap()
    test_a_poked_pass_of_a_draining_server_places_nothing()
    test_a_stop_is_heeded_only_between_passes()
    test_the_driver_runs_the_pass_it_began_and_returns_once_stopped()
    test_the_driver_parks_on_an_idle_turn_until_a_poke_and_runs_the_pass()
    test_a_park_whose_put_off_wait_is_over_returns_without_a_signal()
    test_a_turn_is_written_by_its_name()
    print("test_poller: PASS")
