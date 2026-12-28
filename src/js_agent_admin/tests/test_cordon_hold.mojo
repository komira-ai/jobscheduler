# =============================================================================
# test_cordon_hold.mojo: the window of `js-agent cordon` over a fake lease server and a clock moved
# by hand (js_agent_admin.cordon_hold).
#
# Ports crates/js-agent/tests/agent/cordon/hold.rs (all thirteen tests) and the unit cases of
# `idle` and `explain` of crates/js-agent/src/cordon/hold.rs: which calls the window makes and
# when, which lines it prints, when it lifts and when it must not. Nothing waits: a wait is a number
# the test reads back (`FakePace.waits`, in milliseconds). The fakes are js_agent_admin.fake's.
#
# Differences from Rust: times are whole milliseconds (`UInt64`) and the calls the fake took are
# listed as text (`cordon 300`, `uncordon`, `host`).
#
# Catches: a renewal at the wrong step, a renewal at the very end of the window, a poll that goes on
# after the host read idle, a missing or repeated line, a call that does not name the holder, an idle
# test that forgets one condition of the operator's drain gate, a stop that leaves the cordon to
# lapse, a cordon of another holder extended or lifted, a take-over sent at each renewal, an uncordon sent
# on the word of a server that talks about another host, an error that blames the server for a bad
# credential, a failure that leaves the cordon in force without a try to lift it, a window counted in
# sleeps instead of on the clock, and a lapse reported as a lift.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import CordonHolder

from js_agent_admin.cordon_hold import IDLE_POLL_MS, Outcome, Plan, hold, idle
from js_agent_admin.fake import (
    EDIT_DRAINING,
    EDIT_LAPSE,
    EDIT_NO_HOLDER,
    EDIT_OTHER_HOLDER,
    EDIT_QUIET,
    EDIT_RELEASING,
    Effect,
    FakeLease,
    FakePace,
    HOST,
    KIND_CORDON,
    KIND_HOST,
    KIND_UNCORDON,
    Lines,
)
from js_agent_admin.own_host import HostReading, LeaseError

comptime CORDONED = "cordoned host=h-1 holder=me expires_in_ms=300000 leases=0"
comptime IDLE = "idle host=h-1"
comptime LIFTED = "lifted host=h-1"


def _me() raises -> CordonHolder:
    return CordonHolder.new("me")


def _plan(lease_secs: UInt64, window_secs: UInt64) raises -> Plan:
    """A plan for `HOST` with cordons of `lease_secs` held for `window_secs`."""
    return Plan(String(HOST), lease_secs, window_secs * 1000, _me(), False)


def _run(lease: FakeLease, pace: FakePace, plan: Plan, lines: Lines) -> Outcome:
    """Runs the window; the fakes' copies share their worlds, so the test reads the results from its own."""
    var l = lease.copy()
    var p = pace.copy()
    var w = lines.copy()
    return hold(l, p, plan, w)


def _j(items: List[String]) -> String:
    """The items joined with `|`."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += "|"
        out += items[i]
    return out^


def _ju(items: List[UInt64]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += "|"
        out += String(items[i])
    return out^


def _times(item: String, n: Int) -> String:
    """`item` joined `n` times with `|`."""
    var out = String()
    for i in range(n):
        if i > 0:
            out += "|"
        out += item
    return out^


def _times_u(item: UInt64, n: Int) -> String:
    return _times(String(item), n)


def test_a_cordon_is_renewed_every_third_of_its_lease_until_the_window_ends_and_then_lifted() raises:
    """Over an hour with cordons of 300 s: one cordon, then a renewal every 100 s (a third), no read of the host (it read
    idle at once), one uncordon at the end, and the three lines `cordoned`, `idle`, `lifted` and no more, every call
    naming the holder.

    Catches: a renewal at the wrong step, a renewal at the very end of the window, a poll that goes on after the host
    read idle, a missing or repeated line, and a call that does not name the holder."""
    var lease = FakeLease()
    var lines = Lines()
    var pace = FakePace()
    var outcome = _run(lease, pace, _plan(300, 3600), lines)
    assert_true(outcome.is_done())
    assert_equal(_ju(pace.waits()), _times_u(100_000, 36))
    var calls = lease.calls()
    assert_equal(len(calls), 37)
    assert_equal(_j(calls), _times("cordon 300", 36) + "|uncordon")
    assert_equal(_j(lines.all()), CORDONED + "|" + IDLE + "|" + LIFTED)
    assert_equal(pace.elapsed_ms(), UInt64(3_600_000))
    assert_false(lease.cordoned())
    assert_equal(_j(lease.cordon_asks()), _times("me take_over=false", 36))
    assert_equal(_j(lease.uncordon_asks()), "me")


def test_the_idle_line_comes_once_when_the_host_reads_idle() raises:
    """A host that holds a lease, then only runs to finish, then a mark, is read every 5 s (not every renewal) and no line
    says `idle` until the read after all three have ended; the line is printed once; after it the host is not read again
    and the waits go back to the renewal step.

    Catches: an idle line that waits for the next renewal, one printed while `releasing` or a `mark` is still there, one
    printed twice, and a poll that never stops."""
    var lease = FakeLease()
    var lines = Lines()
    lease.set_reading(Optional[String]("1-1"), 1, False, None)
    var pace = FakePace()
    pace.watch(lines)
    pace.at_wait(lease, 1, EDIT_RELEASING)
    pace.at_wait(lease, 2, EDIT_DRAINING)
    pace.at_wait(lease, 3, EDIT_QUIET)
    var outcome = _run(lease, pace, _plan(300, 600), lines)
    assert_true(outcome.is_done())

    var cordoned = "cordoned host=h-1 holder=me expires_in_ms=300000 leases=1"
    var seen = pace.seen()
    assert_true(len(seen) >= 4)
    for i in range(3):
        assert_equal(seen[i], cordoned + "\n", "no idle line while the host is busy")
    assert_equal(seen[3], cordoned + "\n" + IDLE + "\n")
    assert_equal(_j(lines.all()), cordoned + "|" + IDLE + "|" + LIFTED)
    var waits = pace.waits()
    assert_equal(waits[0], IDLE_POLL_MS)
    assert_equal(waits[1], IDLE_POLL_MS)
    assert_equal(waits[2], IDLE_POLL_MS)
    assert_equal(waits[3], UInt64(85_000), "back to the renewal step")
    assert_equal(waits[4], UInt64(100_000))
    var reads = 0
    for call in lease.calls():
        if call == "host":
            reads += 1
    assert_equal(reads, 3, "the host is read no more once it read idle")


def _busy_run(leases: UInt64, named: Optional[String], releasing: Bool, mark: Optional[String]) raises:
    var lease = FakeLease()
    var lines = Lines()
    lease.set_reading(named.copy(), leases, releasing, mark.copy())
    var outcome = _run(lease, FakePace(), _plan(300, 60), lines)
    var cordoned = "cordoned host=h-1 holder=me expires_in_ms=300000 leases=" + String(leases)
    assert_true(outcome.is_done())
    assert_equal(_j(lines.all()), cordoned + "|" + LIFTED)
    var read = False
    for call in lease.calls():
        if call == "host":
            read = True
    assert_true(read)


def test_a_lease_a_release_or_a_mark_keeps_the_host_from_reading_idle() raises:
    """A lease, a `leases` count with no lease named, a release in progress and each of the four marks keep the host from
    reading idle for the whole window, so no idle line is printed, while the cordon is still renewed and lifted.

    Catches: an idle test that forgets one of the conditions of the operator's drain gate."""
    _busy_run(1, Optional[String]("1-1"), False, None)
    _busy_run(1, None, False, None)
    _busy_run(0, None, True, None)
    _busy_run(0, None, False, Optional[String]("reserved"))
    _busy_run(0, None, False, Optional[String]("held"))
    _busy_run(0, None, False, Optional[String]("draining"))
    _busy_run(0, None, False, Optional[String]("releasing"))


def test_idle_is_no_lease_no_leases_not_releasing_and_no_mark() raises:
    """`idle` of a reading is true only when each of the four conditions holds.

    Catches: an idle test that reads one condition twice and another not at all."""
    var reading = HostReading.new("h-1")
    assert_true(idle(reading))
    var with_lease = reading.copy()
    with_lease.lease = Optional[String]("1-1")
    assert_false(idle(with_lease))
    var with_count = reading.copy()
    with_count.leases = 1
    assert_false(idle(with_count))
    var releasing = reading.copy()
    releasing.releasing = True
    assert_false(idle(releasing))
    var marked = reading.copy()
    marked.mark = Optional[String]("held")
    assert_false(idle(marked))


def test_a_stop_request_lifts_the_cordon_it_placed() raises:
    """A stop request lifts the cordon the verb placed, whether it comes after two renewals or before the first wait: the
    last call is the uncordon, the lines end with `lifted`, and no time passes after the stop.

    Catches: a stop that leaves the cordon to lapse and one that is only noticed at the next renewal."""
    var lease = FakeLease()
    var lines = Lines()
    var pace = FakePace.stopping_at(2)
    assert_true(_run(lease, pace, _plan(300, 3600), lines).is_done())
    assert_equal(pace.elapsed_ms(), UInt64(200_000))
    assert_equal(_j(lease.calls()), "cordon 300|cordon 300|cordon 300|uncordon")
    assert_equal(_j(lines.all()), CORDONED + "|" + IDLE + "|" + LIFTED)

    var again = FakeLease()
    var quick = FakePace.stopping_at(0)
    _ = _run(again, quick, _plan(300, 3600), Lines())
    assert_equal(_j(again.calls()), "cordon 300|uncordon")
    assert_equal(quick.elapsed_ms(), UInt64(0))


def _kept_run(found: Optional[String], shown: String) raises:
    var lease = FakeLease()
    var lines = Lines()
    lease.set_cordoned(True)
    lease.set_holder(found.copy())
    lease.set_lease_secs(120)
    var pace = FakePace()
    var outcome = _run(lease, pace, _plan(300, 3600), lines)
    assert_true(outcome.is_other_holder())
    assert_equal(_j(lease.calls()), "cordon 300")
    var kept = "kept host=h-1 reason=already_cordoned holder=" + shown + " expires_in_ms=120000"
    assert_equal(_j(lines.all()), kept)
    assert_equal(_j(lease.cordon_asks()), "me take_over=false")
    assert_equal(len(lease.uncordon_asks()), 0)
    assert_equal(len(pace.waits()), 0)
    assert_true(lease.cordoned())
    var state_holder = lease.holder()
    assert_equal(Bool(state_holder), Bool(found), "the holder is left as it was")
    if found:
        assert_equal(state_holder.value(), found.value())


def test_a_cordon_another_holder_holds_is_neither_extended_nor_lifted() raises:
    """A cordon found in force that another holder holds (a named one, or one that names none) is neither extended, renewed
    nor lifted: the verb makes the one call that told it, prints `kept ... reason=already_cordoned` with the holder (`-`
    for none) and the time the cordon has left, does not wait or lift, and the cordon stays as it was.

    Catches: a verb that lifts or extends a cordon it did not place, and a kept line that hides whose it is."""
    _kept_run(Optional[String]("someone"), "someone")
    _kept_run(None, "-")


def test_a_take_over_makes_the_cordon_found_the_verbs_and_it_is_lifted() raises:
    """With `take_over` the first call carries the flag, finds another holder's cordon and takes it (the reply is not
    `held_by_other`), so the verb prints `cordoned` as its own, renews without the flag, and lifts it at the end naming
    itself.

    Catches: a take-over that is not sent, one sent on every renewal, and one whose cordon is then left in force."""
    var lease = FakeLease()
    var lines = Lines()
    lease.set_cordoned(True)
    lease.set_holder(Optional[String]("someone"))
    var taking = Plan(String(HOST), 300, 200_000, _me(), True)
    var outcome = _run(lease, FakePace(), taking, lines)
    assert_true(outcome.is_done())
    assert_equal(_j(lines.all()), CORDONED + "|" + IDLE + "|" + LIFTED)
    assert_equal(_j(lease.cordon_asks()), "me take_over=true|me take_over=false")
    assert_equal(_j(lease.uncordon_asks()), "me")
    assert_false(lease.cordoned())


def _named_run(kind: Int, nth: Int, busy: Bool, calls: String, printed: Int) raises:
    var lease = FakeLease()
    var lines = Lines()
    if busy:
        lease.set_reading(Optional[String]("1-1"), 1, False, None)
    lease.on(kind, nth, Effect.name("h-2"))
    var window: UInt64 = 3600
    if kind == KIND_UNCORDON:
        window = 200
    var outcome = _run(lease, FakePace(), _plan(300, window), lines)
    assert_true(outcome.is_failed(), String(kind) + " " + String(nth))
    assert_true(outcome.text.contains('"h-2"') and outcome.text.contains('"h-1"'), outcome.text)
    assert_true(outcome.text.startswith("server error: "), outcome.text)
    assert_equal(_j(lease.calls()), calls, String(kind) + " " + String(nth))
    assert_equal(len(lines.all()), printed, String(kind) + " " + String(nth))
    for line in lines.all():
        assert_false(line.startswith("lifted"))


def test_a_reply_that_names_another_host_lifts_nothing() raises:
    """A reply naming another host stops the verb and lifts nothing, whichever reply it is: the first cordon (nothing is
    printed), a renewal, a read of the host, and the uncordon itself (which was sent, and whose `lifted` is not printed).
    Each ends as a failure whose text names both hosts.

    Catches: an uncordon sent on the word of a server that is talking about another host."""
    _named_run(KIND_CORDON, 0, False, "cordon 300", 0)
    _named_run(KIND_CORDON, 1, False, "cordon 300|cordon 300", 2)
    _named_run(KIND_HOST, 0, True, "cordon 300|host", 1)
    _named_run(KIND_UNCORDON, 0, False, "cordon 300|cordon 300|uncordon", 2)

    var lease = FakeLease()
    lease.on(KIND_CORDON, 0, Effect.name("h-2"))
    var outcome = _run(lease, FakePace(), _plan(300, 600), Lines())
    assert_equal(outcome.text, 'server error: a reply names host "h-2", not "h-1"; nothing is lifted')


def test_a_server_error_ends_the_window_and_says_which_call_and_whose_fault() raises:
    """The failed call names itself and whose fault it is (`server error` for an unreachable server, a refusal and an
    unknown host; `credential error` for the codes that mean the host certificate was not accepted), a failure after the
    cordon was placed still tries to lift it, and a failure of the first cordon sends nothing more.

    Catches: an error that blames the server for a bad credential, one that hides the call, and a failure that leaves the
    cordon we placed in force without an attempt to lift it."""
    # The first cordon fails: nothing was placed that is known, so nothing is lifted.
    var lease = FakeLease()
    var lines = Lines()
    lease.on(KIND_CORDON, 0, Effect.fail(LeaseError.unreachable("boom")))
    var outcome = _run(lease, FakePace(), _plan(300, 600), lines)
    assert_true(outcome.is_failed())
    assert_equal(outcome.text, "server error: cannot cordon the host: boom")
    assert_equal(_j(lease.calls()), "cordon 300")
    assert_equal(len(lines.all()), 0)

    # A renewal fails: the cordon is lifted all the same.
    lease = FakeLease()
    lines = Lines()
    lease.on(KIND_CORDON, 1, Effect.fail(LeaseError.unreachable("boom")))
    outcome = _run(lease, FakePace(), _plan(300, 600), lines)
    assert_equal(outcome.text, "server error: cannot renew the cordon: boom")
    assert_equal(lease.calls()[len(lease.calls()) - 1], "uncordon")
    assert_equal(lines.all()[len(lines.all()) - 1], LIFTED)

    # A read of the host fails.
    lease = FakeLease()
    lines = Lines()
    lease.set_reading(None, 1, False, None)
    lease.on(KIND_HOST, 0, Effect.fail(LeaseError.refused("invalid-cordon")))
    outcome = _run(lease, FakePace(), _plan(300, 600), lines)
    assert_equal(outcome.text, "server error: cannot read the host: the server refused (invalid-cordon)")
    assert_equal(lease.calls()[len(lease.calls()) - 1], "uncordon")

    # The uncordon fails: the window itself went well.
    lease = FakeLease()
    lines = Lines()
    lease.on(KIND_UNCORDON, 0, Effect.fail(LeaseError.unknown_host()))
    outcome = _run(lease, FakePace(), _plan(300, 600), lines)
    assert_equal(
        outcome.text,
        "server error: cannot lift the cordon: the server holds no such host (it has not said hello since the server"
        " started)",
    )
    assert_equal(_j(lines.all()), CORDONED + "|" + IDLE)

    # An answer that was not understood and a server that could not be reached say the text as it is.
    lease = FakeLease()
    lease.on(KIND_CORDON, 0, Effect.fail(LeaseError.unusable("the answer is not understood: x")))
    outcome = _run(lease, FakePace(), _plan(300, 600), Lines())
    assert_equal(outcome.text, "server error: cannot cordon the host: the answer is not understood: x")

    # The server does not accept the host certificate.
    for code in ["host-certificate-required", "certificate-host-mismatch", "http-401"]:
        lease = FakeLease()
        lease.on(KIND_CORDON, 0, Effect.fail(LeaseError.refused(String(code))))
        outcome = _run(lease, FakePace(), _plan(300, 600), Lines())
        assert_equal(
            outcome.text,
            "credential error: cannot cordon the host: the server refused the host certificate (" + String(code) + ")",
        )


def test_a_cordon_that_lapsed_by_the_end_is_reported_as_lapsed() raises:
    """A cordon which lapsed before the end of the window is reported as `lapsed` and the verb still ends well: the
    uncordon found nothing to lift.

    Catches: a verb that claims to have lifted a cordon that was not there, and one that treats the lapse as a failure."""
    var lease = FakeLease()
    var lines = Lines()
    var pace = FakePace()
    pace.at_wait(lease, 1, EDIT_LAPSE)
    # 100 s window, a renewal every 100 s: one wait, and the window is over before a renewal.
    var outcome = _run(lease, pace, _plan(300, 100), lines)
    assert_true(outcome.is_done())
    assert_equal(_j(lines.all()), CORDONED + "|" + IDLE + "|lapsed host=h-1")


def test_the_window_is_counted_on_the_clock_and_not_in_waits() raises:
    """With a server that takes 50 s to answer each call, the window of an hour ends when the clock says an hour has
    passed since the cordon was placed (and the uncordon's 50 s), within one call of it.

    Catches: a verb that counts only its sleeps, which holds the cordon for longer the slower the server is."""
    var lease = FakeLease()
    var pace = FakePace()
    lease.slow(pace.clock(), 50_000)
    var outcome = _run(lease, pace, _plan(300, 3600), Lines())
    assert_true(outcome.is_done())
    # The clock when the first cordon answered, the window, and the uncordon's own 50 s.
    var elapsed = pace.elapsed_ms()
    assert_true(elapsed >= 3_700_000 and elapsed < 3_750_000, String(elapsed))


def _renewal_finds(found: Optional[String], shown: String, edit: Int) raises:
    var lease = FakeLease()
    var lines = Lines()
    var pace = FakePace()
    pace.at_wait(lease, 1, edit)
    var outcome = _run(lease, pace, _plan(300, 3600), lines)
    assert_true(outcome.is_other_holder())
    assert_equal(_j(lease.calls()), "cordon 300|cordon 300")
    var kept = "kept host=h-1 reason=taken_over holder=" + shown
    assert_equal(_j(lines.all()), CORDONED + "|" + IDLE + "|" + kept)
    assert_equal(len(lease.uncordon_asks()), 0)
    assert_true(lease.cordoned())


def test_a_renewal_that_finds_another_holders_cordon_keeps_it() raises:
    """A renewal which finds the cordon another holder's (ours lapsed and another's took its place, or an operator took it
    over, which names no holder) says `kept ... reason=taken_over` with that holder (`-` for none), sends no lift, leaves
    the cordon and ends as another holder's.

    Catches: a verb that carries on, or lifts, a cordon that is not its own any more."""
    _renewal_finds(Optional[String]("someone"), "someone", EDIT_OTHER_HOLDER)
    _renewal_finds(None, "-", EDIT_NO_HOLDER)


def test_a_cordon_that_lapsed_and_was_not_taken_is_placed_again_and_lifted() raises:
    """A cordon this verb let lapse and that nobody took is placed again by the next renewal (the reply says the host was
    not cordoned), said again with a `cordoned` line, held for the rest of the window and lifted at its end.

    Catches: a verb that gives up its window after a lapse, one that does not say the cordon is placed again, and one
    that lifts nothing at the end because it no longer counts the cordon as its own."""
    var lease = FakeLease()
    var lines = Lines()
    var pace = FakePace()
    pace.at_wait(lease, 1, EDIT_LAPSE)
    var outcome = _run(lease, pace, _plan(300, 3600), lines)
    assert_true(outcome.is_done())
    assert_equal(lease.calls()[len(lease.calls()) - 1], "uncordon")
    assert_equal(_j(lines.all()), CORDONED + "|" + IDLE + "|" + CORDONED + "|" + LIFTED)
    assert_false(lease.cordoned())


def test_a_lift_that_finds_another_holders_cordon_keeps_it() raises:
    """A lift which finds the cordon another holder's (it lapsed and another took it during the last wait) says `kept ...
    reason=taken_over`, leaves the cordon, and ends as another holder's; and the lift is sent naming the verb's holder,
    which is how the server knows to leave it.

    Catches: a lift that claims `lifted` or `lapsed` for a cordon that is in force and not ours."""
    var lease = FakeLease()
    var lines = Lines()
    var pace = FakePace()
    pace.at_wait(lease, 1, EDIT_OTHER_HOLDER)
    # 100 s window, a renewal every 100 s: one wait, and the window ends before a renewal.
    var outcome = _run(lease, pace, _plan(300, 100), lines)
    assert_true(outcome.is_other_holder())
    assert_equal(_j(lease.uncordon_asks()), "me")
    assert_equal(
        _j(lines.all()),
        CORDONED + "|" + IDLE + "|kept host=h-1 reason=taken_over holder=someone",
    )
    assert_true(lease.cordoned())


# ---- boundaries beyond the Rust cases ---------------------------------------------------------------------------------------


def test_a_window_shorter_than_one_renewal_waits_to_its_end_and_lifts() raises:
    """A window of 30 s with cordons of 300 s waits once, for the window, and lifts: one cordon, one uncordon.

    Catches: a renewal sent at the end of a window that never reached its first."""
    var lease = FakeLease()
    var pace = FakePace()
    assert_true(_run(lease, pace, _plan(300, 30), Lines()).is_done())
    assert_equal(_ju(pace.waits()), "30000")
    assert_equal(_j(lease.calls()), "cordon 300|uncordon")


def test_a_window_of_nothing_places_and_lifts_at_once() raises:
    """A plan with a window of 0 places the cordon, prints its line and lifts it without a wait.

    Catches: a loop that waits before it looks at the end."""
    var lease = FakeLease()
    var lines = Lines()
    var pace = FakePace()
    var none = Plan(String(HOST), 300, 0, _me(), False)
    assert_true(_run(lease, pace, none, lines).is_done())
    assert_equal(len(pace.waits()), 0)
    assert_equal(_j(lease.calls()), "cordon 300|uncordon")
    assert_equal(_j(lines.all()), CORDONED + "|" + IDLE + "|" + LIFTED)


def test_a_lease_of_one_second_renews_every_third_of_a_second_rounded_down() raises:
    """A lease of 1 s renews every 333 ms, and the last wait is cut at the end of the window.

    Catches: a renewal interval rounded up, which would let a one-second cordon lapse."""
    var lease = FakeLease()
    var pace = FakePace()
    var outcome = _run(lease, pace, _plan(1, 1), Lines())
    assert_true(outcome.is_done())
    assert_equal(_ju(pace.waits()), "333|333|333|1")
    assert_equal(_j(lease.calls()), "cordon 1|cordon 1|cordon 1|cordon 1|uncordon")


def test_the_idle_poll_is_five_seconds() raises:
    """The host is read every 5 s while it is not yet idle.

    Catches: a poll interval changed without the page that says it."""
    assert_equal(IDLE_POLL_MS, UInt64(5000))


def main() raises:
    test_a_cordon_is_renewed_every_third_of_its_lease_until_the_window_ends_and_then_lifted()
    test_the_idle_line_comes_once_when_the_host_reads_idle()
    test_a_lease_a_release_or_a_mark_keeps_the_host_from_reading_idle()
    test_idle_is_no_lease_no_leases_not_releasing_and_no_mark()
    test_a_stop_request_lifts_the_cordon_it_placed()
    test_a_cordon_another_holder_holds_is_neither_extended_nor_lifted()
    test_a_take_over_makes_the_cordon_found_the_verbs_and_it_is_lifted()
    test_a_reply_that_names_another_host_lifts_nothing()
    test_a_server_error_ends_the_window_and_says_which_call_and_whose_fault()
    test_a_cordon_that_lapsed_by_the_end_is_reported_as_lapsed()
    test_the_window_is_counted_on_the_clock_and_not_in_waits()
    test_a_renewal_that_finds_another_holders_cordon_keeps_it()
    test_a_cordon_that_lapsed_and_was_not_taken_is_placed_again_and_lifted()
    test_a_lift_that_finds_another_holders_cordon_keeps_it()
    test_a_window_shorter_than_one_renewal_waits_to_its_end_and_lifts()
    test_a_window_of_nothing_places_and_lifts_at_once()
    test_a_lease_of_one_second_renews_every_third_of_a_second_rounded_down()
    test_the_idle_poll_is_five_seconds()
    print("test_cordon_hold: PASS")
