# Ported from crates/js-registry/tests/heartbeat_reply.rs. Difference: a Mojo
# `HeartbeatReply` has no equality, so "equals the empty reply" is
# `assert_empty_reply`, which checks every field of it.

from std.testing import assert_equal, assert_false, assert_true

from js_registry.testing import cred, fixture, hello
from js_wire import HeartbeatReply, HeldRun, HeldState, Outcome, RunResult, Taint
from js_wire.limits import MAX_COMMANDS


def held(run: String) -> HeldRun:
    return HeldRun(run.copy(), HeldState.Running)


def result(run: String, outcome: Outcome) -> RunResult:
    return RunResult(run.copy(), "1-1", outcome, None, None, None)


def assert_empty_reply(reply: HeartbeatReply) raises:
    assert_equal(len(reply.commands), 0)
    assert_equal(len(reply.result_acks), 0)
    assert_false(reply.taint_ack)
    assert_false(reply.taint_cleared_ack)
    assert_false(Bool(reply.host_taint))
    assert_false(Bool(reply.exclusive))
    assert_equal(len(reply.job_acks), 0)
    assert_equal(len(reply.retired_acks), 0)
    assert_equal(len(reply.unknown_jobs), 0)
    assert_false(Bool(reply.log_grant))
    assert_false(reply.beat_now)


# (ported)
def test_a_heartbeat_listing_held_runs_and_results_is_answered_with_an_empty_reply() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    var beat = fx.heartbeat("a", epoch)
    beat.held.append(held("r1"))
    beat.held.append(HeldRun("r2", HeldState.ExitedUnacked))
    beat.held.append(held("r3"))
    var elsewhere = result("r6", Outcome.Killed)
    elsewhere.lease_id = "9-9"
    beat.results.append(result("r4", Outcome.Succeeded))
    beat.results.append(result("r5", Outcome.Failed))
    beat.results.append(elsewhere^)
    assert_empty_reply(fx.registry.heartbeat(beat, cred("t")))


# (ported)
def test_a_long_held_list_is_answered_with_an_empty_reply() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    var beat = fx.heartbeat("a", epoch)
    for n in range(MAX_COMMANDS + 1):
        beat.held.append(held("r" + String(n)))
    assert_empty_reply(fx.registry.heartbeat(beat, cred("t")))
    assert_equal(len(fx.registry.hosts()), 1)


# (ported)
def test_the_taint_acknowledgement_goes_alone_beside_a_listing() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    var beat = fx.heartbeat("a", epoch)
    beat.held.append(held("r1"))
    beat.results.append(result("r2", Outcome.Succeeded))
    beat.taint = Optional[Taint](Taint(String("residue"), Optional[String](), Optional[String]()))
    var reply = fx.registry.heartbeat(beat, cred("t"))
    assert_true(reply.taint_ack)
    assert_equal(len(reply.commands), 0)
    assert_equal(len(reply.result_acks), 0)
    beat.taint = Optional[Taint]()
    var next = fx.registry.heartbeat(beat, cred("t"))
    assert_false(next.taint_ack)


# (ported)
def test_the_runs_a_hello_lists_are_not_adopted_and_release_once_unlisted() raises:
    var fx = fixture(2)
    var said = hello("a")
    said.held.append(held("r1"))
    said.held.append(held("r2"))
    var welcome = fx.hello(said, cred("t"))
    assert_true(fx.registry.hosts()[0].releasing)
    var beat = fx.heartbeat("a", welcome.epoch)
    beat.held = said.held.copy()
    assert_empty_reply(fx.registry.heartbeat(beat, cred("t")))
    assert_true(fx.registry.hosts()[0].releasing)
    beat.held = List[HeldRun]()
    var quiet = fx.registry.heartbeat(beat, cred("t"))
    assert_equal(len(quiet.commands), 0)
    assert_false(fx.registry.hosts()[0].releasing)


def main() raises:
    test_a_heartbeat_listing_held_runs_and_results_is_answered_with_an_empty_reply()
    test_a_long_held_list_is_answered_with_an_empty_reply()
    test_the_taint_acknowledgement_goes_alone_beside_a_listing()
    test_the_runs_a_hello_lists_are_not_adopted_and_release_once_unlisted()
    print("test_heartbeat_reply: PASS")
