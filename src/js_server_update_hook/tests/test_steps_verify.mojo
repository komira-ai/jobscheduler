# =============================================================================
# test_steps_verify.mojo: the steps `verify` and `cleanup` over the rig's fakes,
# and the state rules every step here holds to: what each one waits for, what it
# refuses, what it changes and in which order, and how a rerun after a kill goes
# on.
#
# The ported tests of crates/js-lease-server/tests/update_hook/
# steps_verify_rollback.rs (the verify, cleanup and state tests; the rollback
# tests are in test_steps_rollback.mojo). `after_cutover` and `committed` are
# in `js_server_update_hook.testing`.
# =============================================================================

from std.os import remove
from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Outcome, Step

from js_server_update_hook.declaration import VERIFY_MARGIN_SECS
from js_server_update_hook.reason import Reason
from js_server_update_hook.record import Held
from js_server_update_hook.testing import (
    AsRoot,
    Rig,
    START_MS,
    Shown,
    UNIT,
    after_cutover,
    assert_ends,
    assert_success,
    committed,
    free,
    held,
    no_answer,
    status,
    unreachable,
)


def test_verify_waits_for_the_lock() raises:
    """With the unit active and `/healthz` 200, `verify` does not succeed while the lock is free or held by the recorded holder: three looks in vain (three pauses), success at the fourth, which shows a new holder; it sets `verify_ok` and changes neither unit nor link. Catches a verify that takes a free lock or the old holder as proof."""
    var rig = after_cutover()
    rig.env.ports.answer([free(), held("old"), free(), held("new")])
    assert_success(rig.run(Step.VERIFY))
    assert_equal(rig.env.ports.pauses, 3)
    assert_equal(rig.env.ports.probed, 4)
    assert_equal(rig.env.ports.looked, 1)
    assert_true(rig.record().value().verify_ok)
    assert_equal(len(rig.calls()), 0)


def test_verify_does_not_accept_the_old_holder() raises:
    """A lock that stays with the recorded holder fails `no_lock` (release) with the full message, only after the clock has moved by the verify bound; the record stays unverified and `/healthz` was never asked. Catches a verify that accepts the old server as the new one."""
    var rig = after_cutover()
    rig.env.ports.answer([held("old")])
    var done = rig.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.NO_LOCK, Class.RELEASE)
    var secs = rig.env.declaration.timeouts.verify - VERIFY_MARGIN_SECS
    assert_equal(
        done.report.detail.value(),
        "no new process took the store's writer lock in " + String(secs) + " s",
    )
    assert_true(rig.env.ports.now - START_MS >= secs * 1000)
    assert_equal(rig.env.ports.looked, 0)
    assert_false(rig.record().value().verify_ok)


def test_verify_with_no_recorded_holder_takes_any_holder_and_fails_on_a_free_lock() raises:
    """When `prepare` recorded no holder, a lock nobody holds for the whole bound fails `no_lock`, and any holder is another one."""
    var rig = Rig()
    var record = committed(rig)
    record.holder = None
    rig.put(record)
    rig.fakes().link_target = Optional[String](rig.staged())
    rig.env.ports.answer([free()])
    var done = rig.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.NO_LOCK, Class.RELEASE)
    rig.env.ports.answer([held("old")])
    assert_success(rig.run(Step.VERIFY))


def test_verify_of_a_unit_that_stays_activating_fails_no_lock_at_the_bound() raises:
    """A unit stuck `activating` for the whole bound fails `no_lock` without a single probe of the store."""
    var rig = after_cutover()
    rig.env.ports.set_state("activating", "start")
    var done = rig.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.NO_LOCK, Class.RELEASE)
    assert_equal(rig.env.ports.probed, 0)


def test_verify_waits_for_a_unit_that_is_still_activating() raises:
    """A unit `activating` for two looks and then `active` is waited for (two pauses, no probe before it is active) and verified."""
    var rig = after_cutover()
    rig.env.ports.set_state("activating", "start")
    rig.fakes().after_start = Shown("active", "running", 2)
    rig.env.ports.start(String(UNIT))
    _ = rig.calls()
    assert_success(rig.run(Step.VERIFY))
    assert_equal(rig.env.ports.pauses, 2)
    assert_equal(rig.env.ports.probed, 1)


def test_verify_fails_not_serving_when_the_lock_is_held_but_healthz_is_503() raises:
    """A lock held by a new holder while `/healthz` answers 503 fails `not_serving` with the full message; a `/healthz` that cannot be reached fails the same way with the reason in the message."""
    var rig = after_cutover()
    rig.fakes().answers = [status(503)]
    var done = rig.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.NOT_SERVING, Class.RELEASE)
    assert_equal(
        done.report.detail.value(),
        "a new process holds the store's writer lock and is not serving: /healthz answered 503",
    )
    assert_false(rig.record().value().verify_ok)
    rig.fakes().answers = [no_answer("connection refused")]
    done = rig.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.NOT_SERVING, Class.RELEASE)
    assert_equal(
        done.report.detail.value(),
        "a new process holds the store's writer lock and is not serving: connection refused",
    )


def test_verify_recovers_from_a_failed_look() raises:
    """A `/healthz` that fails at first and answers 200 later is a success, and so is a store that does not answer at first and shows the new holder later: only the last look counts."""
    var rig = after_cutover()
    rig.fakes().answers = [status(503), no_answer("reset"), status(200)]
    assert_success(rig.run(Step.VERIFY))
    assert_equal(rig.env.ports.pauses, 2)
    var other = after_cutover()
    other.env.ports.answer([unreachable(), held("new")])
    assert_success(other.run(Step.VERIFY))
    assert_equal(other.env.ports.pauses, 1)


def test_verify_reports_environment_when_the_store_cannot_be_probed_at_the_bound() raises:
    """A store that does not answer at the last look fails `store_unreachable`, environment, with a message that says no more than that the store could not be reached."""
    var rig = after_cutover()
    rig.env.ports.answer([unreachable()])
    var done = rig.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.STORE_UNREACHABLE, Class.ENVIRONMENT)
    assert_equal(done.report.detail.value(), "the store could not be reached")


def test_verify_ends_at_once_when_the_unit_failed() raises:
    """A unit that is `failed`, `inactive` or `auto-restart` at the first look ends `verify` at once as `start_failed` (release): no pause, no probe. Catches a verify that waits out its bound for a server that already died."""
    for i in range(3):
        var rig = after_cutover()
        if i == 0:
            rig.env.ports.set_state("failed", "failed")
        elif i == 1:
            rig.env.ports.set_state("inactive", "dead")
        else:
            rig.env.ports.set_state("activating", "auto-restart")
        var done = rig.run(Step.VERIFY)
        assert_ends(done, Outcome.FAILURE, Reason.START_FAILED, Class.RELEASE)
        assert_equal(
            done.report.detail.value(),
            String(UNIT) + " is not running during verify",
        )
        assert_equal(rig.env.ports.pauses, 0)
        assert_equal(rig.env.ports.probed, 0)


def test_verify_reports_environment_when_the_unit_cannot_be_read() raises:
    """A unit whose state cannot be read fails `verify` as `start_failed`, environment."""
    var rig = after_cutover()
    rig.fakes().show_fails = True
    var done = rig.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.START_FAILED, Class.ENVIRONMENT)


def test_verify_rerun_with_verify_ok_succeeds_without_a_look() raises:
    """A rerun of a verified record succeeds with no look at all: no unit read, no probe, no `/healthz`, and the record is unchanged."""
    var rig = after_cutover()
    var record = committed(rig)
    record.verify_ok = True
    rig.put(record)
    rig.fakes().show_fails = True
    assert_success(rig.run(Step.VERIFY))
    assert_equal(rig.env.ports.probed, 0)
    assert_equal(rig.env.ports.looked, 0)
    assert_true(rig.record().value() == record)


def test_verify_without_start_issued_is_state_invalid() raises:
    """`verify` refuses a record that does not say cutover started the unit (`state_invalid`) and looks at nothing."""
    var rig = after_cutover()
    var record = committed(rig)
    record.start_issued = False
    rig.put(record)
    var done = rig.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)
    assert_equal(
        done.report.detail.value(),
        "the record does not say that cutover started the unit",
    )
    assert_equal(rig.env.ports.probed, 0)


def test_verify_with_the_link_on_the_staged_release_by_another_spelling_succeeds() raises:
    """A link whose target is the staged release spelt through a symbolic link on the way is on it: verify succeeds. Catches a comparison by name."""
    var rig = after_cutover()
    rig.fakes().link_target = Optional[String](rig.aliased("2.0.0"))
    assert_success(rig.run(Step.VERIFY))
    assert_true(rig.record().value().verify_ok)


def test_verify_with_the_link_off_the_staged_release_is_state_invalid() raises:
    """`verify` refuses a release link that is not on the staged release as `state_invalid`, and a link that cannot be read as `link_failed`."""
    var rig = after_cutover()
    rig.fakes().link_target = Optional[String](rig.previous())
    var done = rig.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)
    assert_equal(done.report.detail.value(), "the release link is not on the staged release")
    rig.fakes().link_target = None
    done = rig.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)
    rig.fakes().read_fails = True
    done = rig.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.LINK_FAILED, Class.RELEASE)
    assert_equal(rig.env.ports.probed, 0)


def test_verify_needs_the_link_param_and_a_record() raises:
    """`verify` without `--release-link` fails `bad_params`, and with no record fails `state_invalid` saying prepare has not run."""
    var rig = after_cutover()
    rig.params.release_link = None
    var done = rig.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.BAD_PARAMS, Class.RELEASE)
    var bare = Rig()
    done = bare.run(Step.VERIFY)
    assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)
    assert_equal(done.report.detail.value(), "there is no record: prepare has not run")


def test_verify_killed_before_the_mark_succeeds_on_rerun() raises:
    """A `verify` killed at the save of `verify_ok` leaves the record unverified, and a clean rerun succeeds and sets it."""
    var rig = after_cutover()
    assert_false(Bool(rig.run_killed_at(Step.VERIFY, 1)))
    assert_false(rig.record().value().verify_ok)
    assert_success(rig.run(Step.VERIFY))
    assert_true(rig.record().value().verify_ok)


def test_cleanup_deletes_the_record_and_is_idempotent() raises:
    """`cleanup` of a verified record exits 0 and deletes it; a second exits 0 saying there is no record; a record without `verify_ok` is kept with `not_verified`."""
    var rig = after_cutover()
    var record = committed(rig)
    record.verify_ok = True
    rig.put(record)
    var done = rig.run(Step.CLEANUP)
    assert_success(done)
    assert_false(Bool(done.report.detail))
    assert_false(Bool(rig.record()))
    var again = rig.run(Step.CLEANUP)
    assert_success(again)
    assert_equal(again.report.detail.value(), "there is no record: cleanup has finished")
    var unverified = committed(rig)
    rig.put(unverified)
    done = rig.run(Step.CLEANUP)
    assert_ends(done, Outcome.FAILURE, Reason.NOT_VERIFIED, Class.RELEASE)
    assert_equal(done.report.detail.value(), "the record does not say that verify succeeded")
    assert_true(rig.record().value() == unverified)
    assert_equal(len(rig.calls()), 0)


def test_cleanup_killed_before_the_delete_succeeds_on_rerun() raises:
    """A `cleanup` killed before the delete keeps the record and a clean rerun deletes it."""
    var rig = after_cutover()
    var record = committed(rig)
    record.verify_ok = True
    rig.put(record)
    assert_false(Bool(rig.run_killed_at(Step.CLEANUP, 1)))
    assert_true(rig.record().value() == record)
    assert_success(rig.run(Step.CLEANUP))
    assert_false(Bool(rig.record()))


def test_the_steps_refuse_a_state_that_is_not_as_required() raises:
    """For verify, rollback and cleanup, a record of another update, another unit, a corrupt record, a state directory that is not as required, and one another step holds are refused (`state_invalid`, `locked`) and nothing is changed."""
    for i in range(3):
        var step = Step.VERIFY
        if i == 1:
            step = Step.ROLLBACK
        elif i == 2:
            step = Step.CLEANUP
        var rig = after_cutover()
        var record = committed(rig)
        record.target = "9.9.9"
        rig.put(record)
        var done = rig.run(step)
        assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)
        assert_true(rig.record().value() == record)
        var other = committed(rig)
        other.unit = "other.service"
        rig.put(other)
        done = rig.run(step)
        assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)

        with open(rig.env.declaration.state_dir + "/record.json", "w") as f:
            f.write("{ not json")
        done = rig.run(step)
        assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)

        # `put` goes through the lock's `save`, which refuses to replace a
        # record it cannot read: the corrupt one is removed first.
        remove(rig.env.declaration.state_dir + "/record.json")
        rig.put(committed(rig))
        rig.env.stat.mode = 0o777
        done = rig.run(step)
        assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)
        rig.env.stat.mode = 0o700

        var stat = AsRoot()
        var holder = Held.open(rig.env.declaration.state_dir, stat)
        done = rig.run(step)
        assert_ends(done, Outcome.FAILURE, Reason.LOCKED, Class.RELEASE)
        _ = holder.load()
        assert_equal(len(rig.calls()), 0)


def main() raises:
    test_verify_waits_for_the_lock()
    test_verify_does_not_accept_the_old_holder()
    test_verify_with_no_recorded_holder_takes_any_holder_and_fails_on_a_free_lock()
    test_verify_of_a_unit_that_stays_activating_fails_no_lock_at_the_bound()
    test_verify_waits_for_a_unit_that_is_still_activating()
    test_verify_fails_not_serving_when_the_lock_is_held_but_healthz_is_503()
    test_verify_recovers_from_a_failed_look()
    test_verify_reports_environment_when_the_store_cannot_be_probed_at_the_bound()
    test_verify_ends_at_once_when_the_unit_failed()
    test_verify_reports_environment_when_the_unit_cannot_be_read()
    test_verify_rerun_with_verify_ok_succeeds_without_a_look()
    test_verify_without_start_issued_is_state_invalid()
    test_verify_with_the_link_on_the_staged_release_by_another_spelling_succeeds()
    test_verify_with_the_link_off_the_staged_release_is_state_invalid()
    test_verify_needs_the_link_param_and_a_record()
    test_verify_killed_before_the_mark_succeeds_on_rerun()
    test_cleanup_deletes_the_record_and_is_idempotent()
    test_cleanup_killed_before_the_delete_succeeds_on_rerun()
    test_the_steps_refuse_a_state_that_is_not_as_required()
    print("test_steps_verify: PASS")
