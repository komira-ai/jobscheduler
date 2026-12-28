# =============================================================================
# test_health.mojo: whether the host can take a job, as the session tells the
# agent's `Health` (js_agent_core.health).
#
# Ports the state tests of crates/js-agent/src/health_tests.rs
# (`a_new_health_is_not_placeable_for_want_of_a_session_and_says_so_once`,
# `an_admitted_host_with_no_taint_is_placeable`,
# `the_lease_servers_taint_names_its_reason_check_and_run`,
# `the_agents_own_taint_makes_the_host_not_placeable`,
# `the_agents_own_taint_names_what_changed_in_one_line`,
# `the_reasons_come_in_order_and_the_host_is_placeable_when_all_are_gone`,
# `one_line_is_kept_for_each_change_of_the_verdict`). The route over a socket
# is test_health_route.mojo.
#
# Catches: a host that looks well before the session is admitted, a first
# verdict that never reaches the log, a taint shown without its cause, a
# multi-line body made of a process's name, a stale detail left behind after
# the taint went, a reason that hides a more basic one, a taint that is never
# forgotten, a log that repeats itself on every heartbeat, and a state that
# two handles do not share.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire import Taint

from js_agent_core.health import (
    NO_SESSION,
    OWN_TAINT,
    Health,
    HealthVerdict,
    one_line,
)

comptime SERVER_RESIDUE = "the lease server holds a taint on this host (reason residue, check daemonised-child, run run-1)"


def _taint(reason: String, check: Optional[String], run: Optional[String]) -> Taint:
    return Taint(reason.copy(), run.copy(), check.copy())


def _residue() -> Taint:
    return _taint("residue", Optional[String](String("daemonised-child")), Optional[String](String("run-1")))


def _admitted() -> Health:
    """A health state that was told of a welcome, with the lines up to then
    taken."""
    var health = Health()
    health.admitted(True)
    _ = health.take_lines()
    return health^


def _expect_not_placeable(health: Health, why: String) raises:
    var verdict = health.verdict()
    assert_false(verdict.is_placeable(), "the host is placeable, expected: " + why)
    assert_equal(verdict.reason, why)


def _expect_lines(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want), "the number of lines: " + String(len(got)))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def test_a_new_health_is_not_placeable_for_want_of_a_session_and_says_so_once() raises:
    """A health state nobody has told anything is not placeable for want of a
    session, and the first line says so and is taken once.

    Catches: a host that looks well before the session is admitted, and a
    first verdict that never reaches the log."""
    var health = Health()
    _expect_not_placeable(health, String(NO_SESSION))
    assert_equal(String(NO_SESSION), "no session with the lease server")
    _expect_lines(health.take_lines(), ["health: not placeable: no session with the lease server"])
    assert_equal(len(health.take_lines()), 0)


def test_an_admitted_host_with_no_taint_is_placeable() raises:
    """A welcome makes the host placeable, in one line.

    Catches: a verdict that stays unhealthy once the session is admitted."""
    var health = Health()
    _ = health.take_lines()
    health.admitted(True)
    assert_true(health.verdict().is_placeable())
    _expect_lines(health.take_lines(), ["health: placeable"])


def test_the_lease_servers_taint_names_its_reason_check_and_run() raises:
    """The server's taint makes the host not placeable, and the reason names
    the taint's reason, check and run id, and only those it has.

    Catches: a taint shown without its cause, which leaves the operator to
    look the host up on the server; a check or a run printed when absent."""
    var health = _admitted()
    health.server_taint(_residue())
    _expect_not_placeable(health, String(SERVER_RESIDUE))
    _expect_lines(health.take_lines(), ["health: not placeable: " + String(SERVER_RESIDUE)])
    health.server_taint(_taint("host-job", None, None))
    _expect_not_placeable(health, "the lease server holds a taint on this host (reason host-job)")
    health.server_taint(_taint("host-job", Optional[String](String("c1")), None))
    _expect_not_placeable(health, "the lease server holds a taint on this host (reason host-job, check c1)")
    health.server_taint(_taint("host-job", None, Optional[String](String("r9"))))
    _expect_not_placeable(health, "the lease server holds a taint on this host (reason host-job, run r9)")


def test_the_agents_own_taint_makes_the_host_not_placeable() raises:
    """The agent's own taint makes the host not placeable, with its own
    reason.

    Catches: a tainted agent that reports itself well."""
    var health = _admitted()
    health.own_taint(True, None)
    _expect_not_placeable(health, String(OWN_TAINT))
    assert_equal(String(OWN_TAINT), "the agent holds a taint on this host")
    _expect_lines(health.take_lines(), ["health: not placeable: " + String(OWN_TAINT)])


def test_the_agents_own_taint_names_what_changed_in_one_line() raises:
    """The own taint names what changed when the check that found it said so,
    as one line (a control character is a space, a blank detail says
    nothing); the reason follows a detail that changes and falls back to the
    bare text when the next beat has none; the detail of a host that is not
    tainted is not kept.

    Catches: a taint that hides its cause from the route, a multi-line body
    made of a process's name, and a stale detail left behind after the taint
    went."""
    var health = _admitted()
    health.own_taint(True, Optional[String](String("pid 7 (sleep, state S) is running")))
    var named = String(OWN_TAINT) + ": pid 7 (sleep, state S) is running"
    _expect_not_placeable(health, named)
    health.own_taint(True, Optional[String](String("mount /mnt/a\nb\t(ext4)\r")))
    _expect_not_placeable(health, String(OWN_TAINT) + ": mount /mnt/a b (ext4) ")
    health.own_taint(True, Optional[String](String(" \n ")))
    _expect_not_placeable(health, String(OWN_TAINT))
    health.own_taint(True, Optional[String](String("")))
    _expect_not_placeable(health, String(OWN_TAINT))
    health.own_taint(True, None)
    _expect_not_placeable(health, String(OWN_TAINT))
    health.own_taint(False, Optional[String](String("left over from a taint that cleared")))
    assert_true(health.verdict().is_placeable())
    health.own_taint(True, None)
    _expect_not_placeable(health, String(OWN_TAINT))
    _expect_lines(
        health.take_lines(),
        [
            "health: not placeable: " + named,
            "health: not placeable: " + String(OWN_TAINT) + ": mount /mnt/a b (ext4) ",
            "health: not placeable: " + String(OWN_TAINT),
            "health: placeable",
            "health: not placeable: " + String(OWN_TAINT),
        ],
    )


def test_the_reasons_come_in_order_and_the_host_is_placeable_when_all_are_gone() raises:
    """No session comes before the server's taint, which comes before the
    agent's own; the host is placeable once every one is gone.

    Catches: a reason that hides a more basic one, and a taint that is never
    forgotten."""
    var health = Health()
    health.server_taint(_residue())
    health.own_taint(True, None)
    _expect_not_placeable(health, String(NO_SESSION))
    health.admitted(True)
    _expect_not_placeable(health, String(SERVER_RESIDUE))
    health.server_taint(None)
    _expect_not_placeable(health, String(OWN_TAINT))
    health.own_taint(False, None)
    assert_true(health.verdict().is_placeable())
    health.admitted(False)
    _expect_not_placeable(health, String(NO_SESSION))


def test_one_line_is_kept_for_each_change_of_the_verdict() raises:
    """A line is kept for each change of the verdict and for nothing else: the
    same verdict told again, and a taint hidden behind a reason that already
    holds, add no line; a change of the reason's text adds one.

    Catches: a log that repeats itself on every heartbeat."""
    var health = Health()
    health.admitted(True)
    health.admitted(True)
    health.own_taint(False, None)
    health.server_taint(_residue())
    health.server_taint(_residue())
    health.own_taint(True, None)
    health.server_taint(_taint("host-job", None, None))
    health.server_taint(None)
    health.own_taint(False, None)
    _expect_lines(
        health.take_lines(),
        [
            "health: not placeable: no session with the lease server",
            "health: placeable",
            "health: not placeable: " + String(SERVER_RESIDUE),
            "health: not placeable: the lease server holds a taint on this host (reason host-job)",
            "health: not placeable: " + String(OWN_TAINT),
            "health: placeable",
        ],
    )


def test_the_lines_are_taken_once_and_oldest_first() raises:
    """`take_lines` empties the pending lines, and the next change starts
    them again.

    Catches: lines that are printed twice, or lost after a take."""
    var health = Health()
    health.admitted(True)
    assert_equal(len(health.take_lines()), 2)
    assert_equal(len(health.take_lines()), 0)
    health.own_taint(True, None)
    _expect_lines(health.take_lines(), ["health: not placeable: " + String(OWN_TAINT)])


def test_two_handles_share_one_state() raises:
    """A copy of a `Health` is another handle on the same state: what the
    session's thread tells one, the route's thread reads from the other, and
    the lines are taken once between them.

    Catches: a copy that holds a state of its own, which would leave the
    route reading a verdict nobody feeds."""
    var health = Health()
    var other = health.copy()
    other.admitted(True)
    assert_true(health.verdict().is_placeable())
    health.own_taint(True, None)
    _expect_not_placeable(other, String(OWN_TAINT))
    assert_equal(len(other.take_lines()), 3)
    assert_equal(len(health.take_lines()), 0)


def test_a_verdict_writes_and_compares_as_its_answer_says() raises:
    """A verdict writes as `placeable` or `not placeable: <reason>` and is
    equal to another of the same kind and reason.

    Catches: a body that does not follow the verdict's text, and an equality
    that ignores the reason."""
    assert_equal(String(HealthVerdict.placeable()), "placeable")
    assert_equal(String(HealthVerdict.not_placeable("why")), "not placeable: why")
    assert_true(HealthVerdict.placeable() == HealthVerdict.placeable())
    assert_true(HealthVerdict.not_placeable("a") == HealthVerdict.not_placeable("a"))
    assert_false(HealthVerdict.not_placeable("a") == HealthVerdict.not_placeable("b"))
    assert_false(HealthVerdict.not_placeable("a") == HealthVerdict.placeable())
    assert_true(HealthVerdict.not_placeable("a") != HealthVerdict.placeable())


def test_one_line_turns_each_control_character_into_a_space() raises:
    """Each control character, a line break and a delete included, is a space;
    other text, tabs aside, is kept as it is, multi-byte characters too.

    Catches: a multi-line reason, and a character other than a control one
    changed."""
    assert_equal(one_line("a\nb"), "a b")
    assert_equal(one_line("a\r\nb"), "a  b")
    assert_equal(one_line("x\ty"), "x y")
    assert_equal(one_line("bell" + chr(7) + "!"), "bell !")
    assert_equal(one_line("del" + chr(127) + "!"), "del !")
    assert_equal(one_line("plain text"), "plain text")
    assert_equal(one_line("café €"), "café €")
    assert_equal(one_line(""), "")


def main() raises:
    test_a_new_health_is_not_placeable_for_want_of_a_session_and_says_so_once()
    test_an_admitted_host_with_no_taint_is_placeable()
    test_the_lease_servers_taint_names_its_reason_check_and_run()
    test_the_agents_own_taint_makes_the_host_not_placeable()
    test_the_agents_own_taint_names_what_changed_in_one_line()
    test_the_reasons_come_in_order_and_the_host_is_placeable_when_all_are_gone()
    test_one_line_is_kept_for_each_change_of_the_verdict()
    test_the_lines_are_taken_once_and_oldest_first()
    test_two_handles_share_one_state()
    test_a_verdict_writes_and_compares_as_its_answer_says()
    test_one_line_turns_each_control_character_into_a_space()
    print("test_health: PASS")
