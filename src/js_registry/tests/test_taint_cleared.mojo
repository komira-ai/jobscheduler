# =============================================================================
# test_taint_cleared.mojo: the taint an agent reports cleared
# (`Heartbeat.taint_cleared`): one of the two ways the host's own word ends its
# taint in the registry (the other, `Heartbeat.tainted` false, is in
# test_taint_agent_word). The registry is driven directly, on a manual clock,
# with hand-built heartbeats.
#
# The port of crates/js-registry/tests/taint_cleared.rs: every test.
#
# Catches: a registry that keeps a taint for good, a check that does not say the
# binding changes, a clear by reason alone, a registry that invents a taint or
# refuses a beat that only retries a clear, a clear undone by the stale refusal
# that travels with it, and a host that cannot be tainted again after a clear.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry.testing import (
    Fixture,
    bound_taint,
    check_is,
    cred,
    fixture,
    host,
    host_view,
    same_taint,
    taint_with,
)
from js_wire import Outcome, RunResult, Taint
from js_wire import refusal as wire_refusal


def _taint(reason: String, check: String) -> Taint:
    return taint_with(reason, Optional[String]("run-1"), Optional[String](check))


def _taint_of_a(fx: Fixture) raises -> Optional[Taint]:
    return host_view(fx, "a").taint.copy()


def _refused_start(run: String) -> RunResult:
    """A start the agent refused as `host-tainted`, in a result not yet
    acknowledged."""
    return RunResult(run.copy(), "1-1", Outcome.FailedToStart, None, Optional[String](String(wire_refusal.HOST_TAINTED)), None)


def _tainted(held: Taint) raises -> Fixture:
    """A fixture with host `a` joined (epoch 1) and tainted by its own report
    of `held`."""
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    var beat = fx.heartbeat("a", epoch)
    beat.taint = Optional[Taint](held.copy())
    _ = fx.registry.heartbeat(beat, cred("t"))
    assert_true(same_taint(_taint_of_a(fx), Optional[Taint](held.copy())))
    return fx^


# (ported)
def test_a_cleared_report_equal_to_the_held_taint_ends_it() raises:
    var held = _taint("residue", "daemonised-child")
    var fx = _tainted(held)
    var beat = fx.heartbeat("a", 1)
    beat.taint_cleared = Optional[Taint](held.copy())

    assert_true(check_is(fx, beat, Optional[Taint](), True))
    assert_true(same_taint(_taint_of_a(fx), Optional[Taint](held.copy())))  # a check changes nothing

    var reply = fx.registry.heartbeat(beat, cred("t"))
    assert_true(reply.taint_cleared_ack)
    assert_false(reply.taint_ack)  # the report of a taint is not what is answered
    assert_false(Bool(_taint_of_a(fx)))
    assert_false(Bool(bound_taint(fx, "a")))


# (ported)
def test_a_cleared_report_of_another_taint_leaves_the_held_one() raises:
    var held = _taint("host-job", "none")
    var fx = _tainted(held)
    var others = List[Taint]()
    others.append(_taint("residue", "none"))
    others.append(_taint("host-job", "other"))
    others.append(Taint(held.reason.copy(), Optional[String](), held.check.copy()))
    for other in others:
        var beat = fx.heartbeat("a", 1)
        beat.taint_cleared = Optional[Taint](other.copy())
        assert_true(check_is(fx, beat, Optional[Taint](), False))
        var reply = fx.registry.heartbeat(beat, cred("t"))
        assert_true(reply.taint_cleared_ack)
        assert_true(same_taint(_taint_of_a(fx), Optional[Taint](held.copy())))


# (ported)
def test_a_cleared_report_from_an_untainted_host_is_only_acknowledged() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    var beat = fx.heartbeat("a", epoch)
    beat.taint_cleared = Optional[Taint](_taint("residue", "daemonised-child"))
    assert_true(check_is(fx, beat, Optional[Taint](), False))
    var reply = fx.registry.heartbeat(beat, cred("t"))
    assert_true(reply.taint_cleared_ack)
    assert_false(Bool(_taint_of_a(fx)))


# (ported)
def test_a_beat_that_clears_takes_the_new_taint_and_ignores_stale_refusals() raises:
    var held = _taint("residue", "daemonised-child")
    var fx = _tainted(held)
    var beat = fx.heartbeat("a", 1)
    beat.taint_cleared = Optional[Taint](held.copy())
    beat.results.append(_refused_start("r9"))
    assert_true(check_is(fx, beat, Optional[Taint](), True))
    _ = fx.registry.heartbeat(beat, cred("t"))
    assert_false(Bool(_taint_of_a(fx)))

    var again_fx = _tainted(held)
    var again = _taint("residue", "process-as-job-user")
    var second = again_fx.heartbeat("a", 1)
    second.taint_cleared = Optional[Taint](held.copy())
    second.taint = Optional[Taint](again.copy())
    assert_true(check_is(again_fx, second, Optional[Taint](again.copy()), True))
    _ = again_fx.registry.heartbeat(second, cred("t"))
    assert_true(same_taint(_taint_of_a(again_fx), Optional[Taint](again.copy())))
    assert_true(same_taint(bound_taint(again_fx, "a"), Optional[Taint](again.copy())))


# (ported)
def test_a_host_cleared_can_be_tainted_again() raises:
    var held = _taint("residue", "daemonised-child")
    var fx = _tainted(held)
    var beat = fx.heartbeat("a", 1)
    beat.taint_cleared = Optional[Taint](held.copy())
    _ = fx.registry.heartbeat(beat, cred("t"))
    assert_false(Bool(_taint_of_a(fx)))

    var refused = fx.heartbeat("a", 1)
    refused.results.append(_refused_start("r10"))
    _ = fx.registry.heartbeat(refused, cred("t"))
    assert_equal(_taint_of_a(fx).value().reason, "host-tainted")


# (ported)
def test_a_cleared_report_ends_the_taint_a_refused_start_made() raises:
    var fx = fixture(2)
    var epoch = fx.join("a", "t")
    var beat = fx.heartbeat("a", epoch)
    beat.results.append(_refused_start("r1"))
    _ = fx.registry.heartbeat(beat, cred("t"))
    assert_equal(_taint_of_a(fx).value().reason, "host-tainted")

    var clear = fx.heartbeat("a", epoch)
    clear.taint_cleared = Optional[Taint](_taint("residue", "daemonised-child"))
    assert_true(check_is(fx, clear, Optional[Taint](), True))
    var reply = fx.registry.heartbeat(clear, cred("t"))
    assert_true(reply.taint_cleared_ack)
    assert_false(Bool(_taint_of_a(fx)))
    assert_false(Bool(bound_taint(fx, "a")))


def main() raises:
    test_a_cleared_report_equal_to_the_held_taint_ends_it()
    test_a_cleared_report_of_another_taint_leaves_the_held_one()
    test_a_cleared_report_from_an_untainted_host_is_only_acknowledged()
    test_a_beat_that_clears_takes_the_new_taint_and_ignores_stale_refusals()
    test_a_host_cleared_can_be_tainted_again()
    test_a_cleared_report_ends_the_taint_a_refused_start_made()
    print("test_taint_cleared: PASS")
