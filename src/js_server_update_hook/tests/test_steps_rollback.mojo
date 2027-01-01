# =============================================================================
# test_steps_rollback.mojo: the `rollback` step over the rig's fakes: the acts it
# makes and in which order, what it waits for, what it refuses, and how a rerun
# after a kill goes on, with the fakes that script what the plain rig's cannot:
# a unit manager or a link that fails at the `k`th look, a unit that dies in the
# serve wait, and a store whose lock follows the unit.
#
# The ported tests of crates/js-lease-server/tests/update_hook/
# steps_verify_rollback.rs (the rollback tests) and
# steps_rollback_scripted.rs. `Scripted`, `ReadsFail`, `RealFails` and
# `Following` are settings of `FakePorts` (`show_from`, `reads_fail_from`,
# `real_fails_for`, `follows`).
# =============================================================================

from std.os import makedirs
from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Outcome, Step

from js_server_update_hook.declaration import LOCK_WAIT_SECS, SERVE_WAIT_SECS
from js_server_update_hook.reason import Reason
from js_server_update_hook.record import Record
from js_server_update_hook.testing import (
    Rig,
    START_MS,
    Shown,
    UNIT,
    after_cutover,
    assert_ends,
    assert_success,
    calls_are,
    committed,
    free,
    held,
    unreachable,
)


def test_rollback_restores_the_previous_link() raises:
    """A rollback past the stop, with the unit up on the staged release and the lock held by `new`, calls exactly stop, relink to the previous release, start; the lock is waited for before the relink; the previous release holding the lock as another holder ends it; exit 0 irreversible, link on the previous release, record gone. Catches a rollback that moves the link under a server that still holds the lock, or restarts without moving the link."""
    var rig = after_cutover()
    rig.env.ports.answer([held("new"), held("new"), free(), held("prev")])
    var done = rig.run(Step.ROLLBACK)
    assert_success(done)
    assert_false(done.report.reversible)
    assert_true(calls_are(rig, "stop", rig.relink_to(rig.previous()), "start"))
    assert_equal(rig.env.ports.probed, 4)
    assert_equal(rig.env.ports.pauses, 1)
    assert_equal(rig.env.ports.link_target.value(), rig.previous())
    assert_false(Bool(rig.record()))


def test_rollback_stops_a_unit_that_is_moving_or_crashed_on_the_staged_release() raises:
    """A unit on its way up or crashed on the staged release is stopped and the previous release put back, as for an active one."""
    for i in range(2):
        var rig = after_cutover()
        if i == 0:
            rig.env.ports.set_state("activating", "start")
        else:
            rig.env.ports.set_state("activating", "auto-restart")
        rig.env.ports.answer([held("new"), free(), held("prev")])
        assert_success(rig.run(Step.ROLLBACK))
        assert_true(calls_are(rig, "stop", rig.relink_to(rig.previous()), "start"))


def test_rollback_with_the_unit_up_on_the_previous_release_by_another_spelling_makes_no_act() raises:
    """A unit up while the link is on the previous release spelt through a symbolic link is on it: no call. Catches a comparison by name, which would halt or stop the restored server."""
    var rig = after_cutover()
    rig.fakes().link_target = Optional[String](rig.aliased("1.0.0"))
    rig.env.ports.answer([free(), free(), held("whoever")])
    assert_success(rig.run(Step.ROLLBACK))
    assert_equal(len(rig.calls()), 0)
    assert_false(Bool(rig.record()))


def test_rollback_with_the_link_on_the_staged_release_by_another_spelling_goes_back() raises:
    """A unit up with the link on the staged release spelt through a symbolic link is on the staged release: stopped, the link put back, started. Catches a comparison by name, which halts the rollback `state_invalid`."""
    var rig = after_cutover()
    rig.fakes().link_target = Optional[String](rig.aliased("2.0.0"))
    rig.env.ports.answer([held("new"), free(), held("prev")])
    assert_success(rig.run(Step.ROLLBACK))
    assert_true(calls_are(rig, "stop", rig.relink_to(rig.previous()), "start"))


def test_rollback_before_any_stop_changes_nothing_and_deletes_the_record() raises:
    """A record without `stop_begun` is deleted with no call and no probe: exit 0 and reversible."""
    var rig = Rig()
    rig.put(rig.prepared(Optional[String]("old")))
    var done = rig.run(Step.ROLLBACK)
    assert_success(done)
    assert_true(done.report.reversible)
    assert_equal(len(rig.calls()), 0)
    assert_equal(rig.env.ports.probed, 0)
    assert_false(Bool(rig.record()))


def test_rollback_with_no_record_succeeds() raises:
    """A rollback with no record exits 0 saying why, and touches nothing."""
    var rig = Rig()
    var done = rig.run(Step.ROLLBACK)
    assert_success(done)
    assert_true(done.report.reversible)
    assert_equal(
        done.report.detail.value(),
        "there is no record: the rollback has finished, or prepare never wrote one",
    )
    assert_equal(len(rig.calls()), 0)


def test_rollback_with_the_unit_on_an_unknown_release_halts_with_76() raises:
    """A unit that runs while the link is on a third release, or there is no link, halts the rollback with exit 76 `state_invalid`: no call, the record kept. Catches a rollback that restarts a server it cannot name the release of."""
    for i in range(2):
        var rig = after_cutover()
        var record = rig.record().value().copy()
        if i == 0:
            rig.fakes().link_target = Optional[String](rig.path("releases/3.0.0"))
        else:
            rig.fakes().link_target = None
        var done = rig.run(Step.ROLLBACK)
        assert_ends(done, Outcome.HALT, Reason.STATE_INVALID, Class.RELEASE)
        assert_equal(
            done.report.detail.value(),
            String(UNIT)
            + " is not down, and "
            + rig.path("link/current")
            + " is on neither release of the update",
        )
        assert_equal(len(rig.calls()), 0)
        assert_true(rig.record().value() == record)


def test_rollback_without_a_previous_release_keeps_the_record_and_touches_nothing() raises:
    """A first install past its link move cannot be rolled back: exit 1 `no_previous_release`, no call, no probe, the record kept; one stopped but whose link never moved just deletes the record."""
    var rig = Rig.first_install()
    var record = Record(rig.params, None)
    record.stop_begun = True
    record.link_moved = True
    rig.put(record)
    var done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.NO_PREVIOUS_RELEASE, Class.RELEASE)
    assert_false(done.report.reversible)
    assert_equal(
        done.report.detail.value(),
        "a first install has no previous release to restore: nothing was changed",
    )
    assert_equal(len(rig.calls()), 0)
    assert_equal(rig.env.ports.probed, 0)
    assert_true(rig.record().value() == record)
    record.link_moved = False
    rig.put(record)
    assert_success(rig.run(Step.ROLLBACK))
    assert_false(Bool(rig.record()))
    assert_equal(len(rig.calls()), 0)


def test_rollback_with_the_unit_down_on_the_staged_link_relinks_and_starts() raises:
    """A unit down while the link is on the staged release is not stopped: the link goes back and the unit starts; the lock was free before the first act, so any holder proves the previous release."""
    var rig = after_cutover()
    rig.env.ports.set_state("inactive", "dead")
    rig.env.ports.answer([free(), free(), held("old")])
    assert_success(rig.run(Step.ROLLBACK))
    assert_true(calls_are(rig, rig.relink_to(rig.previous()), "start"))
    assert_false(Bool(rig.record()))


def test_rollback_with_the_unit_down_on_the_previous_link_only_starts() raises:
    """A unit down while the link is already on the previous release is just started: no relink."""
    var rig = after_cutover()
    rig.env.ports.set_state("failed", "failed")
    rig.fakes().link_target = Optional[String](rig.previous())
    rig.env.ports.answer([free(), free(), held("old")])
    assert_success(rig.run(Step.ROLLBACK))
    assert_true(calls_are(rig, "start"))


def test_rollback_with_the_unit_up_on_the_previous_release_makes_no_act() raises:
    """A unit up on the previous release is not touched (no call) and the step waits, two pauses, for any holder of the lock."""
    var rig = after_cutover()
    rig.fakes().link_target = Optional[String](rig.previous())
    rig.env.ports.answer([free(), free(), held("whoever")])
    assert_success(rig.run(Step.ROLLBACK))
    assert_equal(len(rig.calls()), 0)
    assert_equal(rig.env.ports.pauses, 2)
    assert_equal(rig.env.ports.probed, 3)
    assert_false(Bool(rig.record()))


def test_rollback_does_not_accept_the_holder_it_saw_before_its_first_act() raises:
    """The previous release showing the holder that `rollback` probed before its first act is not accepted: the step pauses past it and succeeds only at a different holder. Catches a rollback that takes the stopped server's session for the restored one."""
    var rig = after_cutover()
    rig.env.ports.answer([held("new"), free(), held("new"), held("new"), held("prev")])
    assert_success(rig.run(Step.ROLLBACK))
    assert_equal(rig.env.ports.pauses, 2)
    assert_equal(rig.env.ports.probed, 5)


def test_rollback_whose_previous_release_never_takes_the_lock_fails_at_the_serve_bound() raises:
    """A previous release that never takes the lock, or shows only the first probe's holder, fails `rollback_not_serving` (release, irreversible) after the serve bound with the full message; the record is kept with the marks of the acts."""
    for i in range(2):
        var rig = after_cutover()
        var answer = free()
        if i == 1:
            answer = held("new")
        rig.env.ports.answer([held("new"), free(), answer^])
        var done = rig.run(Step.ROLLBACK)
        assert_ends(done, Outcome.FAILURE, Reason.ROLLBACK_NOT_SERVING, Class.RELEASE)
        assert_false(done.report.reversible)
        assert_equal(
            done.report.detail.value(),
            "the previous release did not take the store's writer lock in "
            + String(SERVE_WAIT_SECS)
            + " s",
        )
        assert_true(rig.env.ports.now - START_MS >= SERVE_WAIT_SECS * 1000)
        var record = rig.record().value().copy()
        assert_equal(record.rb_holder.value(), "new")
        assert_true(record.rb.stop_begun and record.rb.link_restored)
        assert_true(record.rb.start_issued)
        assert_false(record.rb.serving_ok)


def test_rollback_reports_environment_when_the_store_is_down_at_the_serve_bound() raises:
    """A store that does not answer at the serve bound fails `store_unreachable`, environment; one that answers again before the bound is not held against the step."""
    var rig = after_cutover()
    rig.env.ports.answer([held("new"), free(), unreachable()])
    var done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.STORE_UNREACHABLE, Class.ENVIRONMENT)
    assert_false(done.report.reversible)
    assert_equal(done.report.detail.value(), "the store could not be reached")
    var other = after_cutover()
    other.env.ports.answer([held("new"), free(), unreachable(), held("prev")])
    assert_success(other.run(Step.ROLLBACK))


def test_rollback_whose_first_probe_fails_does_nothing() raises:
    """A store that cannot be probed before the first act fails `store_unreachable` (environment) with nothing done: no call, the record unchanged."""
    var rig = after_cutover()
    var record = rig.record().value().copy()
    rig.env.ports.answer([unreachable()])
    var done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.STORE_UNREACHABLE, Class.ENVIRONMENT)
    assert_equal(len(rig.calls()), 0)
    assert_true(rig.record().value() == record)


def test_rollback_rerun_after_serving_ok_only_deletes_the_record() raises:
    """A rerun after `rb.serving_ok` only deletes the record: no unit read, no probe, no call."""
    var rig = after_cutover()
    var record = committed(rig)
    record.rb.stop_begun = True
    record.rb.link_restored = True
    record.rb.start_issued = True
    record.rb.serving_ok = True
    rig.put(record)
    rig.fakes().show_fails = True
    assert_success(rig.run(Step.ROLLBACK))
    assert_equal(rig.env.ports.probed, 0)
    assert_equal(len(rig.calls()), 0)
    assert_false(Bool(rig.record()))


def test_rollback_reports_each_failed_act_and_keeps_the_record() raises:
    """A stop that errors is `stop_failed` with the stop the only call; a unit that never stops is `stop_failed`; a lock that stays held is `lock_not_released` (environment, full message); one that cannot be probed is `store_unreachable`; a link that cannot be moved is `link_failed`; a start that errors is `start_failed`; a unit that stays `activating` is `start_failed`."""
    var rig = after_cutover()
    rig.fakes().stop_fails = True
    var done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.STOP_FAILED, Class.RELEASE)
    assert_true(calls_are(rig, "stop"))

    rig = after_cutover()
    rig.fakes().after_stop = Shown("deactivating", "stop-sigterm", 0)
    done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.STOP_FAILED, Class.RELEASE)
    assert_true(done.report.detail.value().endswith("did not stop in 90 s"))

    rig = after_cutover()
    done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.LOCK_NOT_RELEASED, Class.ENVIRONMENT)
    assert_equal(
        done.report.detail.value(),
        "the unit is down and new still holds the store's writer lock after "
        + String(LOCK_WAIT_SECS)
        + " s",
    )
    assert_true(calls_are(rig, "stop"))

    rig = after_cutover()
    rig.env.ports.answer([held("new"), unreachable()])
    done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.STORE_UNREACHABLE, Class.ENVIRONMENT)

    rig = after_cutover()
    rig.env.ports.answer([held("new"), free()])
    rig.fakes().relink_fails = True
    done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.LINK_FAILED, Class.RELEASE)
    assert_true(calls_are(rig, "stop", rig.relink_to(rig.previous())))

    rig = after_cutover()
    rig.env.ports.answer([held("new"), free()])
    rig.fakes().start_fails = True
    done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.START_FAILED, Class.RELEASE)

    rig = after_cutover()
    rig.env.ports.answer([held("new"), free()])
    rig.fakes().after_start = Shown("activating", "start", 1_000_000)
    done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.START_FAILED, Class.RELEASE)
    assert_true(rig.record().value().rb.start_issued)


def test_rollback_refuses_what_it_cannot_read_before_any_act() raises:
    """A rollback past the stop without `--release-link` fails `bad_params` and changes nothing; a unit state that cannot be read, or a link that cannot be read, fails before any act."""
    var rig = after_cutover()
    rig.params.release_link = None
    var done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.BAD_PARAMS, Class.RELEASE)
    assert_false(done.report.reversible)

    rig = after_cutover()
    rig.fakes().show_fails = True
    done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.STOP_FAILED, Class.ENVIRONMENT)

    rig = after_cutover()
    rig.fakes().read_fails = True
    done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.LINK_FAILED, Class.RELEASE)
    assert_equal(len(rig.calls()), 0)


def test_rollback_reports_environment_for_a_unit_that_cannot_be_read_at_any_look() raises:
    """A unit manager that stops answering at the `k`th look of a rollback (the first read, the stop's two, the start's two, the serve wait's) ends the step with the reason of the look it was at, environment; the serve wait's look ends `rollback_not_serving`."""
    for k in range(1, 7):
        var rig = after_cutover()
        rig.env.ports.answer([held("new"), free(), held("prev")])
        rig.fakes().show_from = k
        rig.fakes().show_then_fails = True
        var done = rig.run(Step.ROLLBACK)
        var reason = Reason.STOP_FAILED
        if k == 4 or k == 5:
            reason = Reason.START_FAILED
        elif k == 6:
            reason = Reason.ROLLBACK_NOT_SERVING
        assert_ends(done, Outcome.FAILURE, reason, Class.ENVIRONMENT)
        assert_equal(rig.env.ports.shows, k)


def test_rollback_fails_at_once_when_the_previous_release_dies_during_the_serve_wait() raises:
    """A previous release that dies (down, or waiting to restart) during the serve wait fails `rollback_not_serving` at once, with no pause in the wait, and the full message."""
    for i in range(2):
        var rig = after_cutover()
        rig.env.ports.answer([held("new"), free(), held("prev")])
        rig.fakes().show_from = 6
        rig.fakes().show_then_active = "inactive"
        rig.fakes().show_then_sub = "dead"
        if i == 1:
            rig.fakes().show_then_active = "activating"
            rig.fakes().show_then_sub = "auto-restart"
        var done = rig.run(Step.ROLLBACK)
        assert_ends(done, Outcome.FAILURE, Reason.ROLLBACK_NOT_SERVING, Class.RELEASE)
        assert_equal(
            done.report.detail.value(),
            String(UNIT) + " is not running on the previous release",
        )
        assert_equal(rig.env.ports.pauses, 0)


def test_rollback_fails_link_failed_when_the_link_cannot_be_read_at_the_move() raises:
    """A link that cannot be read at the move (the second read) fails `link_failed` after the stop, with no relink and no start."""
    var rig = after_cutover()
    rig.env.ports.answer([held("new"), free()])
    rig.fakes().reads_fail_from = 2
    var done = rig.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.LINK_FAILED, Class.RELEASE)
    assert_true(calls_are(rig, "stop"))


def test_rollback_fails_link_failed_when_a_path_cannot_be_resolved_in_a_comparison() raises:
    """A path that cannot be resolved while the rollback compares where the link leads (the link's directory, the previous release, the staged release) ends it `link_failed` with no stop. Catches a resolution failure taken as not on this release, which would stop the unit or relink on a guess."""
    for which in range(3):
        var rig = after_cutover()
        rig.env.ports.answer([held("new")])
        var bad = rig.path("link")
        if which == 1:
            bad = rig.previous()
        elif which == 2:
            bad = rig.staged()
        makedirs(rig.path("releases/3.0.0"), exist_ok=True)
        rig.fakes().link_target = Optional[String](rig.path("releases/3.0.0"))
        rig.fakes().real_fails_for = Optional[String](bad)
        var done = rig.run(Step.ROLLBACK)
        assert_ends(done, Outcome.FAILURE, Reason.LINK_FAILED, Class.RELEASE)
        assert_equal(len(rig.calls()), 0)


def test_rollback_killed_at_every_point_finishes_on_rerun_without_repeating_an_act() raises:
    """A rollback killed at any kill point leaves the record, and a clean rerun ends in success with the link on the previous release, the record gone, and over both runs exactly one stop, one relink and one start, in that order. Catches a rerun that repeats an act or cannot finish."""
    var clean = after_cutover()
    clean.fakes().follows = True
    clean.fakes().follow_staged = clean.staged()
    assert_success(clean.run(Step.ROLLBACK))
    var points = clean.env.ports.points
    assert_true(points >= 8, String(points))
    for n in range(1, points + 1):
        var rig = after_cutover()
        rig.fakes().follows = True
        rig.fakes().follow_staged = rig.staged()
        assert_false(Bool(rig.run_killed_at(Step.ROLLBACK, n)), String(n))
        assert_true(Bool(rig.record()), String(n))
        assert_success(rig.run(Step.ROLLBACK))
        assert_false(Bool(rig.record()), String(n))
        assert_equal(rig.env.ports.link_target.value(), rig.previous())
        assert_equal(rig.env.ports.active, "active")
        assert_true(calls_are(rig, "stop", rig.relink_to(rig.previous()), "start"), String(n))


def test_rollback_does_not_take_a_stopping_unit_on_the_previous_release_as_serving() raises:
    """A unit still stopping on the previous release is not taken as the previous release serving: the step stops it, waits for the lock to be free, starts it, and succeeds only once another holder holds the lock; with only the dying holder ever seen it fails. Catches taking the old process's lock, about to be let go, as proof."""
    var rig = after_cutover()
    rig.env.ports.set_state("deactivating", "stop-sigterm")
    rig.fakes().link_target = Optional[String](rig.previous())
    rig.env.ports.answer([held("dying"), free(), held("restarted")])
    assert_success(rig.run(Step.ROLLBACK))
    assert_true(calls_are(rig, "stop", "start"))
    assert_false(Bool(rig.record()))

    var other = after_cutover()
    other.env.ports.set_state("deactivating", "stop-sigterm")
    other.fakes().link_target = Optional[String](other.previous())
    other.env.ports.answer([held("dying"), free(), free(), held("dying")])
    var done = other.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.ROLLBACK_NOT_SERVING, Class.RELEASE)
    assert_true(Bool(other.record()))


def test_rollback_waits_for_the_lock_before_starting_a_unit_that_is_down() raises:
    """A rollback of a unit already down waits for the writer lock to be free before it starts the previous release, and a holder left at the bound fails `lock_not_released`, environment, with nothing started."""
    var rig = after_cutover()
    rig.env.ports.set_state("inactive", "dead")
    rig.fakes().link_target = Optional[String](rig.previous())
    rig.env.ports.answer([held("stale"), held("stale"), free(), free(), held("old")])
    assert_success(rig.run(Step.ROLLBACK))
    assert_true(calls_are(rig, "start"))
    assert_equal(rig.env.ports.pauses, 2)

    var other = after_cutover()
    other.env.ports.set_state("inactive", "dead")
    other.env.ports.answer([held("stale")])
    var done = other.run(Step.ROLLBACK)
    assert_ends(done, Outcome.FAILURE, Reason.LOCK_NOT_RELEASED, Class.ENVIRONMENT)
    assert_equal(len(other.calls()), 0)
    assert_equal(other.env.ports.link_target.value(), other.staged())


def main() raises:
    test_rollback_restores_the_previous_link()
    test_rollback_stops_a_unit_that_is_moving_or_crashed_on_the_staged_release()
    test_rollback_with_the_unit_up_on_the_previous_release_by_another_spelling_makes_no_act()
    test_rollback_with_the_link_on_the_staged_release_by_another_spelling_goes_back()
    test_rollback_before_any_stop_changes_nothing_and_deletes_the_record()
    test_rollback_with_no_record_succeeds()
    test_rollback_with_the_unit_on_an_unknown_release_halts_with_76()
    test_rollback_without_a_previous_release_keeps_the_record_and_touches_nothing()
    test_rollback_with_the_unit_down_on_the_staged_link_relinks_and_starts()
    test_rollback_with_the_unit_down_on_the_previous_link_only_starts()
    test_rollback_with_the_unit_up_on_the_previous_release_makes_no_act()
    test_rollback_does_not_accept_the_holder_it_saw_before_its_first_act()
    test_rollback_whose_previous_release_never_takes_the_lock_fails_at_the_serve_bound()
    test_rollback_reports_environment_when_the_store_is_down_at_the_serve_bound()
    test_rollback_whose_first_probe_fails_does_nothing()
    test_rollback_rerun_after_serving_ok_only_deletes_the_record()
    test_rollback_reports_each_failed_act_and_keeps_the_record()
    test_rollback_refuses_what_it_cannot_read_before_any_act()
    test_rollback_reports_environment_for_a_unit_that_cannot_be_read_at_any_look()
    test_rollback_fails_at_once_when_the_previous_release_dies_during_the_serve_wait()
    test_rollback_fails_link_failed_when_the_link_cannot_be_read_at_the_move()
    test_rollback_fails_link_failed_when_a_path_cannot_be_resolved_in_a_comparison()
    test_rollback_killed_at_every_point_finishes_on_rerun_without_repeating_an_act()
    test_rollback_does_not_take_a_stopping_unit_on_the_previous_release_as_serving()
    test_rollback_waits_for_the_lock_before_starting_a_unit_that_is_down()
    print("test_steps_rollback: PASS")
