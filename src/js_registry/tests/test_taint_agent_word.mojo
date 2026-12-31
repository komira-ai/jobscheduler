# =============================================================================
# test_taint_agent_word.mojo: the agent's own word about its taint
# (`Heartbeat.tainted`) and the taint the registry names in its reply
# (`HeartbeatReply.host_taint`). The registry is driven directly, on a manual
# clock, with hand-built heartbeats.
#
# The port of crates/js-registry/tests/taint_agent_word.rs: every test.
#
# Catches: a registry that keeps a taint for good after the agent that made it
# holds none, an agent's word that ends a taint the agent's marker never held,
# a missing field read as an agent that holds none, a host the agent says is
# tainted that the registry offers jobs, a clear the agent's own `tainted`
# undoes, a reply that names the taint held before the beat, a delayed beat that
# undoes or gives a taint, an equal sequence number let through, a missing
# number read as zero, and a count carried over from an old session.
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
from js_wire import Heartbeat, HeartbeatReply, Taint
from js_wire import refusal as wire_refusal


def _taint(reason: String) -> Taint:
    return taint_with(reason, Optional[String]("run-1"), Optional[String]("daemonised-child"))


def _mirror() -> Taint:
    """The taint the registry gives a host whose agent says it is tainted while
    the registry holds none: it names no run and no check."""
    return taint_with(String(wire_refusal.HOST_TAINTED), Optional[String](), Optional[String]())


def _view_taint(fx: Fixture) raises -> Optional[Taint]:
    return host_view(fx, "a").taint.copy()


def _joined() raises -> Fixture:
    """A fixture with host `a` joined (epoch 1)."""
    var fx = fixture(2)
    _ = fx.join("a", "t")
    return fx^


def _holding(held: Taint) raises -> Fixture:
    """A fixture with host `a` joined and tainted with `held`, as the lease
    server taints a host it makes the taint for."""
    var fx = _joined()
    assert_true(fx.registry.taint_host(host("a"), held.copy()))
    return fx^


def _saying(fx: Fixture, epoch: UInt64, tainted: Optional[Bool]) -> Heartbeat:
    """A beat of host `a` that says whether the agent is tainted."""
    var beat = fx.heartbeat("a", epoch)
    beat.tainted = tainted
    return beat^


def _numbered(fx: Fixture, epoch: UInt64, seq: Optional[UInt64], tainted: Optional[Bool]) -> Heartbeat:
    """A beat of host `a` numbered `seq` (none for an agent that predates the
    number) that says whether the agent is tainted."""
    var beat = _saying(fx, epoch, tainted)
    beat.seq = seq
    return beat^


def _beat_agreeing(fx: Fixture, beat: Heartbeat) raises -> HeartbeatReply:
    """Checks `beat`, then sends it, and asserts the check named what the beat
    then did: its `cleared` flag says whether the taint held before ended, and
    the taint it names is the one the host holds after when the beat gave it
    one. Returns the reply."""
    var prior = _view_taint(fx)
    var check = fx.registry.check_heartbeat(beat, cred("t"))
    assert_true(same_taint(_view_taint(fx), prior))  # a check changes nothing
    var reply = fx.registry.heartbeat(beat, cred("t"))
    var expected = Optional[Taint]()
    if prior and not check.cleared:
        expected = prior.copy()
    if check.taint:
        expected = check.taint.copy()
    assert_true(same_taint(_view_taint(fx), expected))
    assert_true(same_taint(bound_taint(fx, "a"), expected))
    assert_true(same_taint(reply.host_taint, expected))
    return reply^


def _host_taint_is(reply: HeartbeatReply, want: Optional[Taint]) -> Bool:
    return same_taint(reply.host_taint, want)


# (ported)
def test_a_beat_that_says_the_agent_holds_none_ends_an_agent_made_taint() raises:
    var reasons = List[String]()
    reasons.append("residue")
    reasons.append("unchecked")
    reasons.append("cleanup-failed")
    reasons.append("marker-unreadable")
    reasons.append("check-owed")
    reasons.append(String(wire_refusal.HOST_TAINTED))
    for reason in reasons:
        var held = _taint(reason)
        var fx = _holding(held)
        var beat = _saying(fx, 1, Optional[Bool](False))
        assert_true(check_is(fx, beat, Optional[Taint](), True), reason)
        var reply = _beat_agreeing(fx, beat)
        assert_false(Bool(reply.host_taint), reason)
        assert_true(not reply.taint_cleared_ack and not reply.taint_ack, reason)
        assert_false(Bool(_view_taint(fx)), reason)
        assert_false(Bool(bound_taint(fx, "a")), reason)


def _stays(fx: Fixture, held: Taint) raises:
    """An agent that says it holds none leaves the server-made taint `held`:
    the check names no clearing, the reply and the view name it, and only the
    operator's clear ends it."""
    var beat = _saying(fx, 1, Optional[Bool](False))
    assert_true(check_is(fx, beat, Optional[Taint](), False))
    var reply = _beat_agreeing(fx, beat)
    assert_true(_host_taint_is(reply, Optional[Taint](held.copy())))
    assert_true(same_taint(_view_taint(fx), Optional[Taint](held.copy())))
    assert_true(same_taint(fx.registry.clear_taint(host("a")), Optional[Taint](held.copy())))
    assert_false(Bool(_view_taint(fx)))


# (ported)
def test_a_beat_that_says_the_agent_holds_none_leaves_a_host_job_and_a_host_unsafe_taint() raises:
    var fx = _joined()
    assert_true(fx.registry.taint_after_prepare(host("a")))
    var unsafe_taint = _view_taint(fx).value().copy()
    assert_equal(unsafe_taint.reason, "host-unsafe")
    var job_taint = taint_with("host-job", Optional[String](), Optional[String]())
    var fx_job = _holding(job_taint)
    _stays(fx, unsafe_taint)
    _stays(fx_job, job_taint)


# (ported)
def test_a_beat_without_the_field_ends_nothing_and_records_nothing() raises:
    var held = _taint("residue")
    var fx = _holding(held)
    var beat = _saying(fx, 1, Optional[Bool]())
    assert_true(check_is(fx, beat, Optional[Taint](), False))
    var reply = _beat_agreeing(fx, beat)
    assert_true(_host_taint_is(reply, Optional[Taint](held.copy())))
    assert_true(same_taint(_view_taint(fx), Optional[Taint](held.copy())))

    var clean = _joined()
    var again = _saying(clean, 1, Optional[Bool]())
    var second = _beat_agreeing(clean, again)
    assert_false(Bool(second.host_taint))
    assert_false(Bool(_view_taint(clean)))


# (ported)
def test_a_beat_that_says_the_agent_is_tainted_records_the_mirror_on_an_untainted_host() raises:
    var fx = _joined()
    var beat = _saying(fx, 1, Optional[Bool](True))
    assert_true(check_is(fx, beat, Optional[Taint](_mirror()), False))
    var reply = _beat_agreeing(fx, beat)
    assert_true(_host_taint_is(reply, Optional[Taint](_mirror())))
    assert_true(same_taint(_view_taint(fx), Optional[Taint](_mirror())))
    assert_true(same_taint(bound_taint(fx, "a"), Optional[Taint](_mirror())))

    var report = _saying(fx, 1, Optional[Bool](True))
    report.taint = Optional[Taint](_taint("residue"))
    assert_true(check_is(fx, report, Optional[Taint](), False))
    var second = _beat_agreeing(fx, report)
    assert_true(_host_taint_is(second, Optional[Taint](_mirror())))
    var again = _saying(fx, 1, Optional[Bool](True))
    assert_true(_host_taint_is(_beat_agreeing(fx, again), Optional[Taint](_mirror())))

    var clean = _saying(fx, 1, Optional[Bool](False))
    assert_false(Bool(_beat_agreeing(fx, clean).host_taint))
    assert_false(Bool(_view_taint(fx)))


# (ported)
def test_a_beat_that_reports_a_clear_records_no_mirror() raises:
    var cleared = _taint("residue")
    var fx = _joined()
    var beat = _saying(fx, 1, Optional[Bool](True))
    beat.taint_cleared = Optional[Taint](cleared.copy())
    assert_true(check_is(fx, beat, Optional[Taint](), False))
    var reply = _beat_agreeing(fx, beat)
    assert_true(reply.taint_cleared_ack)
    assert_false(Bool(reply.host_taint))
    assert_false(Bool(_view_taint(fx)))

    var held_fx = _holding(cleared)
    var second = _saying(held_fx, 1, Optional[Bool](True))
    second.taint_cleared = Optional[Taint](cleared.copy())
    assert_true(check_is(held_fx, second, Optional[Taint](), True))
    var answer = _beat_agreeing(held_fx, second)
    assert_true(answer.taint_cleared_ack)
    assert_false(Bool(answer.host_taint))
    assert_false(Bool(_view_taint(held_fx)))


# (ported)
def test_the_reply_names_the_taint_held_after_the_beat() raises:
    var fx = _joined()
    var clean = fx.heartbeat("a", 1)
    assert_false(Bool(_beat_agreeing(fx, clean).host_taint))

    var held = _taint("residue")
    var report = fx.heartbeat("a", 1)
    report.taint = Optional[Taint](held.copy())
    var reply = _beat_agreeing(fx, report)
    assert_true(reply.taint_ack)
    assert_true(_host_taint_is(reply, Optional[Taint](held.copy())))

    var quiet = fx.heartbeat("a", 1)
    assert_true(_host_taint_is(_beat_agreeing(fx, quiet), Optional[Taint](held.copy())))

    var cleared = fx.heartbeat("a", 1)
    cleared.taint_cleared = Optional[Taint](held.copy())
    assert_false(Bool(_beat_agreeing(fx, cleared).host_taint))


# (ported)
def test_a_late_beat_that_says_the_agent_holds_none_leaves_the_taint_held() raises:
    var held = _taint("residue")
    var fx = _holding(held)
    var newest = _numbered(fx, 1, Optional[UInt64](5), Optional[Bool](True))
    assert_true(_host_taint_is(_beat_agreeing(fx, newest), Optional[Taint](held.copy())))

    var late = _numbered(fx, 1, Optional[UInt64](4), Optional[Bool](False))
    assert_true(check_is(fx, late, Optional[Taint](), False))
    assert_true(_host_taint_is(_beat_agreeing(fx, late), Optional[Taint](held.copy())))
    assert_true(same_taint(_view_taint(fx), Optional[Taint](held.copy())))

    var next = _numbered(fx, 1, Optional[UInt64](6), Optional[Bool](False))
    assert_true(check_is(fx, next, Optional[Taint](), True))
    assert_false(Bool(_beat_agreeing(fx, next).host_taint))
    assert_false(Bool(_view_taint(fx)))


# (ported)
def test_a_late_beat_that_says_the_agent_is_tainted_records_no_mirror() raises:
    var fx = _joined()
    var newest = _numbered(fx, 1, Optional[UInt64](5), Optional[Bool](False))
    assert_false(Bool(_beat_agreeing(fx, newest).host_taint))

    var late = _numbered(fx, 1, Optional[UInt64](4), Optional[Bool](True))
    assert_true(check_is(fx, late, Optional[Taint](), False))
    assert_false(Bool(_beat_agreeing(fx, late).host_taint))
    assert_false(Bool(_view_taint(fx)))
    assert_false(Bool(bound_taint(fx, "a")))

    var next = _numbered(fx, 1, Optional[UInt64](6), Optional[Bool](True))
    assert_true(check_is(fx, next, Optional[Taint](_mirror()), False))
    assert_true(_host_taint_is(_beat_agreeing(fx, next), Optional[Taint](_mirror())))


# (ported)
def test_a_beat_with_the_newest_number_taken_is_late() raises:
    var held = _taint("residue")
    var fx = _holding(held)
    var first = _numbered(fx, 1, Optional[UInt64](3), Optional[Bool](True))
    assert_true(_host_taint_is(_beat_agreeing(fx, first), Optional[Taint](held.copy())))
    var again = _numbered(fx, 1, Optional[UInt64](3), Optional[Bool](False))
    assert_true(check_is(fx, again, Optional[Taint](), False))
    assert_true(_host_taint_is(_beat_agreeing(fx, again), Optional[Taint](held.copy())))

    var clean = _joined()
    var one = _numbered(clean, 1, Optional[UInt64](3), Optional[Bool](False))
    assert_false(Bool(_beat_agreeing(clean, one).host_taint))
    var repeat = _numbered(clean, 1, Optional[UInt64](3), Optional[Bool](True))
    assert_true(check_is(clean, repeat, Optional[Taint](), False))
    assert_false(Bool(_beat_agreeing(clean, repeat).host_taint))


# (ported)
def test_a_late_beat_still_reports_and_clears_taints() raises:
    var held = _taint("residue")
    var fx = _joined()
    var newest = _numbered(fx, 1, Optional[UInt64](5), Optional[Bool]())
    assert_false(Bool(_beat_agreeing(fx, newest).host_taint))
    var report = _numbered(fx, 1, Optional[UInt64](2), Optional[Bool](True))
    report.taint = Optional[Taint](held.copy())
    assert_true(_host_taint_is(_beat_agreeing(fx, report), Optional[Taint](held.copy())))
    var cleared = _numbered(fx, 1, Optional[UInt64](1), Optional[Bool](True))
    cleared.taint_cleared = Optional[Taint](held.copy())
    assert_false(Bool(_beat_agreeing(fx, cleared).host_taint))
    assert_false(Bool(_view_taint(fx)))


# (ported)
def test_a_beat_with_no_number_is_never_late_and_does_not_move_the_count() raises:
    var fx = _joined()
    var numbered_first = _numbered(fx, 1, Optional[UInt64](9), Optional[Bool]())
    assert_false(Bool(_beat_agreeing(fx, numbered_first).host_taint))
    var unnumbered = _numbered(fx, 1, Optional[UInt64](), Optional[Bool](True))
    assert_true(_host_taint_is(_beat_agreeing(fx, unnumbered), Optional[Taint](_mirror())))

    var late = _numbered(fx, 1, Optional[UInt64](8), Optional[Bool](False))
    assert_true(_host_taint_is(_beat_agreeing(fx, late), Optional[Taint](_mirror())))
    var clean = _numbered(fx, 1, Optional[UInt64](), Optional[Bool](False))
    assert_false(Bool(_beat_agreeing(fx, clean).host_taint))
    assert_false(Bool(_view_taint(fx)))


# (ported)
def test_a_new_hello_starts_the_numbering_over() raises:
    var held = _taint("residue")
    var fx = _holding(held)
    var old = _numbered(fx, 1, Optional[UInt64](5), Optional[Bool](True))
    assert_true(_host_taint_is(_beat_agreeing(fx, old), Optional[Taint](held.copy())))

    fx.pass_grace()
    var epoch = fx.join("a", "t")
    assert_equal(epoch, UInt64(2))
    assert_true(same_taint(_view_taint(fx), Optional[Taint](held.copy())))
    var first = _numbered(fx, epoch, Optional[UInt64](1), Optional[Bool](False))
    assert_true(check_is(fx, first, Optional[Taint](), True))
    assert_false(Bool(_beat_agreeing(fx, first).host_taint))
    assert_false(Bool(_view_taint(fx)))


def main() raises:
    test_a_beat_that_says_the_agent_holds_none_ends_an_agent_made_taint()
    test_a_beat_that_says_the_agent_holds_none_leaves_a_host_job_and_a_host_unsafe_taint()
    test_a_beat_without_the_field_ends_nothing_and_records_nothing()
    test_a_beat_that_says_the_agent_is_tainted_records_the_mirror_on_an_untainted_host()
    test_a_beat_that_reports_a_clear_records_no_mirror()
    test_the_reply_names_the_taint_held_after_the_beat()
    test_a_late_beat_that_says_the_agent_holds_none_leaves_the_taint_held()
    test_a_late_beat_that_says_the_agent_is_tainted_records_no_mirror()
    test_a_beat_with_the_newest_number_taken_is_late()
    test_a_late_beat_still_reports_and_clears_taints()
    test_a_beat_with_no_number_is_never_late_and_does_not_move_the_count()
    test_a_new_hello_starts_the_numbering_over()
    print("test_taint_agent_word: PASS")
