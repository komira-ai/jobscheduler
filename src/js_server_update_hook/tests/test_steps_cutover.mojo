# =============================================================================
# test_steps_cutover.mojo: the `cutover` step over the rig's fakes: the acts it
# makes and in which order, how each wait ends, and the reruns after a kill.
#
# The ported tests of crates/js-lease-server/tests/update_hook/
# steps_prepare_cutover/cutover.rs (`LimitedUnits` is `show_allowed`,
# `ScriptedLink` is `link_script` of `FakePorts`; the kill point's panic is a
# `Done` that says it was killed).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Outcome, Step

from js_server_update_hook.reason import Reason
from js_server_update_hook.testing import (
    Rig,
    START_MS,
    LinkAnswer,
    Shown,
    UNIT,
    assert_ends,
    assert_success,
    calls_are,
    cut_rig,
    free,
    held,
    stopped_calls,
    unreachable,
)


def _same(got: List[String], expected: List[String]) -> Bool:
    if len(got) != len(expected):
        return False
    for i in range(len(got)):
        if got[i] != expected[i]:
            return False
    return True


def _count(calls: List[String], what: String) -> Int:
    var n = 0
    for call in calls:
        if call == what:
            n += 1
    return n


def test_cutover_without_a_record_says_prepare_has_not_run() raises:
    """`cutover` with no record fails `state_invalid`, still reversible, and calls nothing."""
    var rig = Rig()
    var done = rig.run(Step.CUTOVER)
    assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)
    assert_equal(done.report.detail.value(), "there is no record: prepare has not run")
    assert_true(done.report.reversible)
    assert_equal(len(rig.calls()), 0)


def test_cutover_stops_before_it_moves_the_link_and_the_link_before_the_start() raises:
    """The acts of `cutover` are the stop, the move of the link to the staged release and the start, in this order; it exits 0 irreversible and the record carries the three marks."""
    var rig = cut_rig()
    var done = rig.run(Step.CUTOVER)
    assert_success(done)
    assert_false(done.report.reversible)
    assert_true(_same(rig.calls(), stopped_calls(rig)))
    assert_equal(rig.env.ports.link_target.value(), rig.staged())
    var record = rig.record().value().copy()
    assert_true(record.stop_begun and record.link_moved and record.start_issued)


def test_cutover_on_a_first_install_links_and_starts() raises:
    """A first install's `cutover` (unit down, no link) moves the link and starts the unit, with no stop call."""
    var rig = Rig.first_install()
    rig.put(rig.prepared(None))
    assert_success(rig.run(Step.CUTOVER))
    assert_true(calls_are(rig, rig.relink_to(rig.staged()), "start"))
    assert_equal(rig.env.ports.link_target.value(), rig.staged())


def test_cutover_fails_with_the_link_unmoved_when_the_lock_is_still_held_after_the_stop() raises:
    """A lock still held after the stop fails `cutover` with `lock_not_released` (environment, irreversible) naming the holder and the wait, link unmoved, never started, and not marked moved."""
    var rig = cut_rig()
    rig.env.ports.answer([held("old")])
    var done = rig.run(Step.CUTOVER)
    assert_ends(done, Outcome.FAILURE, Reason.LOCK_NOT_RELEASED, Class.ENVIRONMENT)
    assert_false(done.report.reversible)
    assert_equal(
        done.report.detail.value(),
        "the unit is down and old still holds the store's writer lock after 30 s",
    )
    assert_true(calls_are(rig, "stop"))
    assert_equal(rig.env.ports.link_target.value(), rig.previous())
    assert_equal(rig.env.ports.now, START_MS + 30_000)
    assert_false(rig.record().value().link_moved)


def test_cutover_fails_when_the_store_is_unreachable_at_the_bound_of_the_lock_wait() raises:
    """A store that does not answer at the wait's bound fails `cutover` with `store_unreachable`, environment, irreversible, link unmoved, no start."""
    var rig = cut_rig()
    rig.env.ports.answer([unreachable()])
    var done = rig.run(Step.CUTOVER)
    assert_ends(done, Outcome.FAILURE, Reason.STORE_UNREACHABLE, Class.ENVIRONMENT)
    assert_false(done.report.reversible)
    assert_equal(done.report.detail.value(), "the store could not be reached")
    assert_true(calls_are(rig, "stop"))
    assert_equal(rig.env.ports.link_target.value(), rig.previous())


def test_cutover_waits_for_the_lock_to_be_let_go() raises:
    """A lock let go after some looks (held, unreachable, then free) lets `cutover` go on, having paused once per look that did not succeed."""
    var rig = cut_rig()
    rig.env.ports.answer([held("old"), unreachable(), free()])
    assert_success(rig.run(Step.CUTOVER))
    assert_equal(rig.env.ports.pauses, 2)
    assert_true(_same(rig.calls(), stopped_calls(rig)))


def test_cutover_does_not_stop_a_unit_that_is_down() raises:
    """A unit that is down already is not stopped: `cutover` moves the link and starts, with no stop call."""
    var rig = cut_rig()
    rig.env.ports.set_state("inactive", "dead")
    assert_success(rig.run(Step.CUTOVER))
    assert_true(calls_are(rig, rig.relink_to(rig.staged()), "start"))


def test_cutover_counts_a_failed_unit_as_stopped() raises:
    """A unit in the `failed` state after the stop call counts as stopped and `cutover` goes on."""
    var rig = cut_rig()
    rig.fakes().after_stop = Shown("failed", "failed", 0)
    assert_success(rig.run(Step.CUTOVER))
    assert_true(_same(rig.calls(), stopped_calls(rig)))


def test_cutover_waits_for_a_unit_that_is_slow_to_stop() raises:
    """A unit that takes some looks to go down is waited for, a pause per look, before the lock is looked at and the link moved."""
    var rig = cut_rig()
    rig.env.ports.answer([free()])
    rig.fakes().after_stop = Shown("inactive", "dead", 2)
    assert_success(rig.run(Step.CUTOVER))
    assert_equal(rig.env.ports.pauses, 2)
    assert_true(_same(rig.calls(), stopped_calls(rig)))


def test_cutover_fails_when_the_unit_never_goes_down() raises:
    """A unit that never goes down fails `cutover` with `stop_failed` (release, irreversible) at the 90 s bound, link unmoved, no start."""
    var rig = cut_rig()
    rig.fakes().after_stop = Shown("active", "running", 0)
    var done = rig.run(Step.CUTOVER)
    assert_ends(done, Outcome.FAILURE, Reason.STOP_FAILED, Class.RELEASE)
    assert_false(done.report.reversible)
    assert_equal(done.report.detail.value(), String(UNIT) + " did not stop in 90 s")
    assert_equal(rig.env.ports.now, START_MS + 90_000)
    assert_true(calls_are(rig, "stop"))
    assert_equal(rig.env.ports.link_target.value(), rig.previous())


def test_cutover_fails_when_the_stop_call_fails() raises:
    """A failing stop call fails `cutover` with `stop_failed` and the manager's message, irreversible, link unmoved."""
    var rig = cut_rig()
    rig.fakes().stop_fails = True
    var done = rig.run(Step.CUTOVER)
    assert_ends(done, Outcome.FAILURE, Reason.STOP_FAILED, Class.RELEASE)
    assert_false(done.report.reversible)
    assert_equal(
        done.report.detail.value(),
        "cannot stop " + String(UNIT) + ": systemctl: exit status 5",
    )
    assert_true(calls_are(rig, "stop"))
    assert_equal(rig.env.ports.link_target.value(), rig.previous())


def test_cutover_fails_before_the_commit_when_the_unit_cannot_be_read() raises:
    """A unit state that cannot be read before anything is begun fails `cutover` with `stop_failed`, environment, still reversible, stop not marked, no call."""
    var rig = cut_rig()
    rig.fakes().show_fails = True
    var done = rig.run(Step.CUTOVER)
    assert_ends(done, Outcome.FAILURE, Reason.STOP_FAILED, Class.ENVIRONMENT)
    assert_true(done.report.reversible)
    assert_equal(
        done.report.detail.value(),
        "cannot read the state of " + String(UNIT) + ": systemctl: exit status 1",
    )
    assert_false(rig.record().value().stop_begun)
    assert_equal(len(rig.calls()), 0)


def test_cutover_fails_when_the_unit_cannot_be_read_during_the_stop() raises:
    """A unit state that cannot be read at the first look of the stop, or while waiting for it, ends `cutover` `stop_failed`, environment, irreversible; the second after the stop call."""
    for allowed in range(1, 3):
        var rig = cut_rig()
        rig.fakes().show_allowed = allowed
        var done = rig.run(Step.CUTOVER)
        assert_ends(done, Outcome.FAILURE, Reason.STOP_FAILED, Class.ENVIRONMENT)
        assert_false(done.report.reversible)
        assert_equal(len(rig.calls()), allowed - 1)
        assert_equal(rig.env.ports.link_target.value(), rig.previous())


def test_cutover_fails_when_the_unit_cannot_be_read_around_the_start() raises:
    """A unit state that cannot be read before the start call, or while waiting after it, ends `cutover` with `start_failed`, environment, irreversible."""
    for allowed in range(3, 5):
        var rig = cut_rig()
        rig.fakes().show_allowed = allowed
        var done = rig.run(Step.CUTOVER)
        assert_ends(done, Outcome.FAILURE, Reason.START_FAILED, Class.ENVIRONMENT)
        assert_false(done.report.reversible)
        assert_equal(_count(rig.calls(), "start"), allowed - 3)


def test_cutover_fails_when_the_start_call_fails() raises:
    """A failing start call fails `cutover` with `start_failed` and the manager's message, irreversible, the link already on the staged release."""
    var rig = cut_rig()
    rig.fakes().start_fails = True
    var done = rig.run(Step.CUTOVER)
    assert_ends(done, Outcome.FAILURE, Reason.START_FAILED, Class.RELEASE)
    assert_false(done.report.reversible)
    assert_equal(
        done.report.detail.value(),
        "cannot start " + String(UNIT) + ": systemctl: exit status 1",
    )
    assert_equal(rig.env.ports.link_target.value(), rig.staged())


def test_cutover_fails_when_the_unit_dies_after_its_start() raises:
    """A unit that goes down after its start (`inactive`, `failed`) or waits to be restarted after a crash (`auto-restart`) ends `cutover` `start_failed` with the message that it ran and stopped."""
    for n in range(3):
        var rig = cut_rig()
        if n == 0:
            rig.fakes().after_start = Shown("inactive", "dead", 0)
        elif n == 1:
            rig.fakes().after_start = Shown("failed", "failed", 0)
        else:
            rig.fakes().after_start = Shown("activating", "auto-restart", 0)
        var done = rig.run(Step.CUTOVER)
        assert_ends(done, Outcome.FAILURE, Reason.START_FAILED, Class.RELEASE)
        assert_equal(
            done.report.detail.value(),
            String(UNIT) + " ran and stopped after its start",
        )
        assert_false(done.report.reversible)


def test_cutover_fails_when_the_unit_stays_activating() raises:
    """A unit that stays `activating` fails `cutover` with `start_failed` at the 120 s bound."""
    var rig = cut_rig()
    rig.env.ports.answer([free()])
    rig.fakes().after_start = Shown("activating", "start", 0)
    var done = rig.run(Step.CUTOVER)
    assert_ends(done, Outcome.FAILURE, Reason.START_FAILED, Class.RELEASE)
    assert_equal(
        done.report.detail.value(),
        String(UNIT) + " was not active 120 s after its start",
    )
    assert_equal(rig.env.ports.now, START_MS + 120_000)


def test_cutover_waits_for_a_unit_that_is_slow_to_start() raises:
    """A unit that is `activating` for some looks and then `active` is waited for, a pause per look, and `cutover` succeeds."""
    var rig = cut_rig()
    rig.fakes().link_target = Optional[String](rig.staged())
    rig.env.ports.set_state("activating", "start")
    rig.fakes().after_start = Shown("active", "running", 2)
    assert_success(rig.run(Step.CUTOVER))
    assert_equal(rig.env.ports.pauses, 2)


def test_cutover_makes_no_call_when_the_machine_is_already_done() raises:
    """A unit that is up already, with the link on the staged release, is neither stopped nor started: no call, exit 0, the stop and start marked."""
    var rig = cut_rig()
    rig.fakes().link_target = Optional[String](rig.staged())
    assert_success(rig.run(Step.CUTOVER))
    assert_equal(len(rig.calls()), 0)
    var record = rig.record().value().copy()
    assert_true(record.stop_begun and record.start_issued)
    assert_false(record.link_moved)


def test_cutover_makes_no_call_when_the_link_is_on_the_staged_release_by_another_spelling() raises:
    """A link on the staged release spelt through a symbolic link on the way is on it: no stop, no relink, no start (catches a comparison by name)."""
    var rig = cut_rig()
    rig.fakes().link_target = Optional[String](rig.aliased("2.0.0"))
    assert_success(rig.run(Step.CUTOVER))
    assert_equal(len(rig.calls()), 0)
    assert_equal(rig.env.ports.link_target.value(), rig.aliased("2.0.0"))


def test_cutover_fails_when_the_link_cannot_be_read() raises:
    """A link that cannot be read fails `cutover` with `link_failed` (release, irreversible) naming the link, and nothing is stopped."""
    var rig = cut_rig()
    rig.fakes().read_fails = True
    var done = rig.run(Step.CUTOVER)
    assert_ends(done, Outcome.FAILURE, Reason.LINK_FAILED, Class.RELEASE)
    assert_false(done.report.reversible)
    assert_equal(
        done.report.detail.value(),
        "cannot read " + rig.path("link/current") + ": Invalid argument (os error 22)",
    )
    assert_equal(len(rig.calls()), 0)


def test_cutover_fails_when_the_link_cannot_be_read_before_the_move() raises:
    """A link that reads fine at first and fails at the second read ends `cutover` `link_failed` after the stop, with no relink and no start."""
    var rig = cut_rig()
    rig.env.ports.link_script.append(LinkAnswer(False, Optional[String](rig.previous())))
    rig.env.ports.link_script.append(LinkAnswer(True, None))
    var done = rig.run(Step.CUTOVER)
    assert_ends(done, Outcome.FAILURE, Reason.LINK_FAILED, Class.RELEASE)
    assert_true(calls_are(rig, "stop"))


def test_cutover_does_not_move_a_link_that_arrived_during_the_stop() raises:
    """A link found on the staged release by the read before the move is not moved: the calls are the stop and the start."""
    var rig = cut_rig()
    rig.env.ports.link_script.append(LinkAnswer(False, Optional[String](rig.previous())))
    rig.env.ports.link_script.append(LinkAnswer(False, Optional[String](rig.staged())))
    assert_success(rig.run(Step.CUTOVER))
    assert_true(calls_are(rig, "stop", "start"))


def test_cutover_fails_when_the_link_cannot_be_moved() raises:
    """A failing move of the link ends `cutover` `link_failed` (release, irreversible) naming both paths, the link as it was, no start."""
    var rig = cut_rig()
    rig.fakes().relink_fails = True
    var done = rig.run(Step.CUTOVER)
    assert_ends(done, Outcome.FAILURE, Reason.LINK_FAILED, Class.RELEASE)
    assert_false(done.report.reversible)
    assert_equal(
        done.report.detail.value(),
        "cannot point "
        + rig.path("link/current")
        + " at "
        + rig.staged()
        + ": Permission denied (os error 13)",
    )
    assert_true(calls_are(rig, "stop", rig.relink_to(rig.staged())))
    assert_equal(rig.env.ports.link_target.value(), rig.previous())
    assert_true(rig.record().value().link_moved)


def test_cutover_rerun_after_a_kill_after_the_link_move_makes_no_second_stop() raises:
    """A record with the stop begun and the link marked moved (unit down, link on the staged release) makes a rerun call `start` and nothing else."""
    var rig = cut_rig()
    var record = rig.prepared(Optional[String]("old"))
    record.stop_begun = True
    record.link_moved = True
    rig.put(record)
    rig.env.ports.set_state("inactive", "dead")
    rig.fakes().link_target = Optional[String](rig.staged())
    var done = rig.run(Step.CUTOVER)
    assert_success(done)
    assert_false(done.report.reversible)
    assert_true(calls_are(rig, "start"))
    assert_true(rig.record().value().start_issued)


def test_cutover_rerun_after_the_link_mark_but_before_the_move_moves_the_link() raises:
    """A record with the link marked moved but the link still on the previous release makes a rerun move the link and start, the unit down not stopped again."""
    var rig = cut_rig()
    var record = rig.prepared(Optional[String]("old"))
    record.stop_begun = True
    record.link_moved = True
    rig.put(record)
    rig.env.ports.set_state("inactive", "dead")
    assert_success(rig.run(Step.CUTOVER))
    assert_true(calls_are(rig, rig.relink_to(rig.staged()), "start"))


def test_cutover_rerun_after_the_start_mark_starts_without_marking_again() raises:
    """A record with every mark of `cutover` set and the unit down makes a rerun only start the unit."""
    var rig = cut_rig()
    var record = rig.prepared(Optional[String]("old"))
    record.stop_begun = True
    record.link_moved = True
    record.start_issued = True
    rig.put(record)
    rig.env.ports.set_state("inactive", "dead")
    rig.fakes().link_target = Optional[String](rig.staged())
    assert_success(rig.run(Step.CUTOVER))
    assert_true(calls_are(rig, "start"))


def test_cutover_killed_at_every_kill_point_reruns_to_success_without_repeating_an_act() raises:
    """For every kill point of `cutover`, a run ended there and a clean rerun end in success with the link on the staged release and the unit active, with at most one stop, one move and one start."""
    var twin = cut_rig()
    assert_success(twin.run(Step.CUTOVER))
    var points = twin.env.ports.points
    assert_equal(points, 6)
    for n in range(1, points + 1):
        var rig = cut_rig()
        assert_false(Bool(rig.run_killed_at(Step.CUTOVER, n)), String(n))
        var calls = rig.calls()
        rig.env.ports.answer([free()])
        var done = rig.run(Step.CUTOVER)
        assert_success(done)
        calls.extend(rig.calls())
        assert_equal(rig.env.ports.link_target.value(), rig.staged())
        assert_equal(rig.env.ports.active, "active")
        assert_equal(rig.env.ports.sub, "running")
        assert_true(_count(calls, "stop") <= 1, String(n))
        assert_true(_count(calls, rig.relink_to(rig.staged())) <= 1, String(n))
        assert_true(_count(calls, "start") <= 1, String(n))
        assert_false(done.report.reversible)


def main() raises:
    test_cutover_without_a_record_says_prepare_has_not_run()
    test_cutover_stops_before_it_moves_the_link_and_the_link_before_the_start()
    test_cutover_on_a_first_install_links_and_starts()
    test_cutover_fails_with_the_link_unmoved_when_the_lock_is_still_held_after_the_stop()
    test_cutover_fails_when_the_store_is_unreachable_at_the_bound_of_the_lock_wait()
    test_cutover_waits_for_the_lock_to_be_let_go()
    test_cutover_does_not_stop_a_unit_that_is_down()
    test_cutover_counts_a_failed_unit_as_stopped()
    test_cutover_waits_for_a_unit_that_is_slow_to_stop()
    test_cutover_fails_when_the_unit_never_goes_down()
    test_cutover_fails_when_the_stop_call_fails()
    test_cutover_fails_before_the_commit_when_the_unit_cannot_be_read()
    test_cutover_fails_when_the_unit_cannot_be_read_during_the_stop()
    test_cutover_fails_when_the_unit_cannot_be_read_around_the_start()
    test_cutover_fails_when_the_start_call_fails()
    test_cutover_fails_when_the_unit_dies_after_its_start()
    test_cutover_fails_when_the_unit_stays_activating()
    test_cutover_waits_for_a_unit_that_is_slow_to_start()
    test_cutover_makes_no_call_when_the_machine_is_already_done()
    test_cutover_makes_no_call_when_the_link_is_on_the_staged_release_by_another_spelling()
    test_cutover_fails_when_the_link_cannot_be_read()
    test_cutover_fails_when_the_link_cannot_be_read_before_the_move()
    test_cutover_does_not_move_a_link_that_arrived_during_the_stop()
    test_cutover_fails_when_the_link_cannot_be_moved()
    test_cutover_rerun_after_a_kill_after_the_link_move_makes_no_second_stop()
    test_cutover_rerun_after_the_link_mark_but_before_the_move_moves_the_link()
    test_cutover_rerun_after_the_start_mark_starts_without_marking_again()
    test_cutover_killed_at_every_kill_point_reruns_to_success_without_repeating_an_act()
    print("test_steps_cutover: PASS")
