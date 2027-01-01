# =============================================================================
# test_steps_prepare.mojo: the `prepare` step over the rig's fakes, and the
# refusals `prepare` and `cutover` share: what they read, what they refuse and
# what they record.
#
# The ported tests of crates/js-lease-server/tests/update_hook/
# steps_prepare_cutover.rs (the helpers `LimitedUnits` and `ScriptedLink` are
# settings of `FakePorts`).
#
# Differences from the Rust tests: a test loops over its cases in one function
# where Rust loops too; a rig removes its directory when it is dropped.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Outcome, Step

from js_server_update_hook.done import Done
from js_server_update_hook.reason import Reason
from js_server_update_hook.record import Held
from js_server_update_hook.testing import (
    AsRoot,
    RETRY_AFTER_SECS,
    Rig,
    assert_ends,
    assert_success,
    calls_are,
    cut_rig,
    free,
    held,
    unreachable,
)
from js_server_update_hook.ports import Schema


def _no_calls(mut rig: Rig) -> Bool:
    return len(rig.calls()) == 0


def test_prepare_refuses_when_the_store_is_unreachable() raises:
    """With the lock probe unanswered, `prepare` ends 75 environment `store_unreachable` with the retry hint, calls nothing, leaves the link and writes no record."""
    var rig = Rig()
    rig.env.ports.answer([unreachable()])
    var done = rig.run(Step.PREPARE)
    assert_ends(done, Outcome.DEFERRED, Reason.STORE_UNREACHABLE, Class.ENVIRONMENT)
    assert_equal(done.outcome.code(), 75)
    assert_equal(done.report.retry_after_secs.value(), RETRY_AFTER_SECS)
    assert_equal(done.report.detail.value(), "the store could not be reached")
    assert_true(done.report.reversible)
    assert_true(_no_calls(rig))
    assert_equal(rig.env.ports.link_target.value(), rig.previous())
    assert_false(Bool(rig.record()))


def test_prepare_defers_when_the_schema_read_does_not_answer() raises:
    """With the schema read unanswered, `prepare` defers the same way before it probes the lock, and writes no record."""
    var rig = Rig()
    rig.fakes().schema_unreachable = True
    var done = rig.run(Step.PREPARE)
    assert_ends(done, Outcome.DEFERRED, Reason.STORE_UNREACHABLE, Class.ENVIRONMENT)
    assert_equal(done.report.retry_after_secs.value(), RETRY_AFTER_SECS)
    assert_equal(rig.env.ports.probed, 0)
    assert_false(Bool(rig.record()))


def test_prepare_records_the_holder_and_stops_nothing() raises:
    """`prepare` on a running server exits 0 with a clean report, records the holder, the previous link target and the schema with no mark, and calls nothing."""
    var rig = Rig()
    rig.env.ports.answer([held("h-1")])
    var done = rig.run(Step.PREPARE)
    assert_success(done)
    assert_false(Bool(done.report.detail))
    var record = rig.record().value().copy()
    assert_equal(record.holder.value(), "h-1")
    assert_equal(record.previous_target.value(), rig.previous())
    assert_equal(record.store_schema.value(), 2)
    assert_true(record == rig.prepared(Optional[String]("h-1")))
    assert_true(_no_calls(rig))


def test_prepare_with_no_server_running_is_not_a_failure() raises:
    """`prepare` finding nobody holding the lock succeeds and records no holder."""
    var rig = Rig()
    rig.env.ports.answer([free()])
    rig.env.ports.set_state("inactive", "dead")
    assert_success(rig.run(Step.PREPARE))
    assert_false(Bool(rig.record().value().holder))
    assert_true(_no_calls(rig))


def test_prepare_on_a_first_install_records_no_previous_target() raises:
    """A first install (no previous release, no link) prepares: exit 0, the record holds no previous target."""
    var rig = Rig.first_install()
    assert_success(rig.run(Step.PREPARE))
    var record = rig.record().value().copy()
    assert_false(Bool(record.previous_target))
    assert_false(Bool(record.previous))


def test_prepare_halts_when_the_link_is_not_a_symlink() raises:
    """A release link that cannot be read as a symbolic link halts the step (76, `state_invalid`, release) naming the link, and writes no record."""
    var rig = Rig()
    rig.fakes().read_fails = True
    var done = rig.run(Step.PREPARE)
    assert_ends(done, Outcome.HALT, Reason.STATE_INVALID, Class.RELEASE)
    assert_equal(done.outcome.code(), 76)
    assert_equal(
        done.report.detail.value(),
        rig.path("link/current")
        + " cannot be read as a symbolic link: Invalid argument (os error 22)",
    )
    assert_false(Bool(rig.record()))


def test_prepare_halts_when_the_link_points_outside_the_releases_directory() raises:
    """A link pointing outside the releases directory halts (76, `state_invalid`)."""
    var rig = Rig()
    rig.fakes().link_target = Optional[String](rig.path("link/elsewhere"))
    var done = rig.run(Step.PREPARE)
    assert_ends(done, Outcome.HALT, Reason.STATE_INVALID, Class.RELEASE)
    assert_equal(
        done.report.detail.value(),
        rig.path("link/current")
        + " points outside the release directory "
        + rig.path("releases"),
    )
    assert_false(Bool(rig.record()))


def test_prepare_halts_when_the_link_points_at_another_release() raises:
    """A link pointing at a release other than the params' previous one halts and the message names both."""
    var rig = Rig()
    rig.fakes().link_target = Optional[String](rig.path("releases/3.0.0"))
    var done = rig.run(Step.PREPARE)
    assert_ends(done, Outcome.HALT, Reason.STATE_INVALID, Class.RELEASE)
    assert_equal(
        done.report.detail.value(),
        rig.path("link/current")
        + " points at "
        + rig.path("releases/3.0.0")
        + ", not at the previous release the params name ("
        + rig.previous()
        + ")",
    )
    assert_false(Bool(rig.record()))


def test_prepare_halts_when_a_first_install_finds_a_link() raises:
    """A link present on a first install halts (76, `state_invalid`)."""
    var rig = Rig.first_install()
    rig.fakes().link_target = Optional[String](rig.previous())
    var done = rig.run(Step.PREPARE)
    assert_ends(done, Outcome.HALT, Reason.STATE_INVALID, Class.RELEASE)
    assert_equal(
        done.report.detail.value(),
        rig.path("link/current")
        + " points at "
        + rig.previous()
        + ", not at the previous release the params name (nothing)",
    )
    assert_false(Bool(rig.record()))


def test_prepare_halts_when_the_link_is_missing_but_a_previous_release_is_named() raises:
    """No link while the params name a previous release halts and the message says the link points at nothing."""
    var rig = Rig()
    rig.fakes().link_target = None
    var done = rig.run(Step.PREPARE)
    assert_ends(done, Outcome.HALT, Reason.STATE_INVALID, Class.RELEASE)
    assert_equal(
        done.report.detail.value(),
        rig.path("link/current")
        + " points at nothing, not at the previous release the params name ("
        + rig.previous()
        + ")",
    )
    assert_false(Bool(rig.record()))


def test_prepare_refuses_a_staged_release_outside_the_declared_release_directories() raises:
    """A staged release not directly inside a declared directory (outside every one, in the link's directory, or in the state directory) is `bad_params` and nothing is written."""
    var cases = List[String]()
    cases.append("elsewhere/2.0.0")
    cases.append("link/2.0.0")
    cases.append("state/2.0.0")
    for staged in cases:
        var rig = Rig()
        rig.params.staged_release = rig.path(staged)
        var done = rig.run(Step.PREPARE)
        assert_ends(done, Outcome.FAILURE, Reason.BAD_PARAMS, Class.RELEASE)
        assert_equal(
            done.report.detail.value(),
            "the staged release "
            + rig.path(staged)
            + " is not directly inside a declared release directory",
        )
        assert_false(Bool(rig.record()))
        assert_true(_no_calls(rig))


def test_prepare_fails_when_the_store_holds_no_schema() raises:
    """A store with no schema fails `prepare` with `schema_unsupported` before the lock is probed, and nothing is written."""
    var rig = Rig()
    rig.fakes().schema_answer = Schema.missing()
    var done = rig.run(Step.PREPARE)
    assert_ends(done, Outcome.FAILURE, Reason.SCHEMA_UNSUPPORTED, Class.RELEASE)
    assert_equal(done.report.detail.value(), "the store holds no schema")
    assert_equal(rig.env.ports.probed, 0)
    assert_false(Bool(rig.record()))


def test_prepare_fails_when_the_schema_is_too_old() raises:
    """A schema older than the release's oldest fails `prepare` with `schema_unsupported` and says both versions."""
    var rig = Rig()
    rig.fakes().schema_answer = Schema.too_old(1, 2)
    var done = rig.run(Step.PREPARE)
    assert_ends(done, Outcome.FAILURE, Reason.SCHEMA_UNSUPPORTED, Class.RELEASE)
    assert_equal(
        done.report.detail.value(),
        "the store's schema is version 1, older than this release's 2",
    )
    assert_false(Bool(rig.record()))


def test_prepare_records_no_schema_when_the_backend_cannot_be_read() raises:
    """A backend that cannot be read without the lock (`Unchecked`) prepares with `store_schema` recorded as none."""
    var rig = Rig()
    rig.fakes().schema_answer = Schema.unchecked()
    assert_success(rig.run(Step.PREPARE))
    assert_false(Bool(rig.record().value().store_schema))


def test_prepare_rerun_keeps_the_record_it_found() raises:
    """A rerun of `prepare` with the update's record there probes the store again but keeps the record as it was; it exits 0 and says the record is kept."""
    var rig = Rig()
    rig.put(rig.prepared(Optional[String]("old")))
    rig.env.ports.answer([held("new")])
    var done = rig.run(Step.PREPARE)
    assert_success(done)
    assert_equal(
        done.report.detail.value(),
        "the record of this update is there already and is kept",
    )
    assert_equal(rig.env.ports.probed, 1)
    assert_equal(rig.record().value().holder.value(), "old")


def test_prepare_refuses_a_unit_other_than_the_declared_one() raises:
    """A `--unit` other than the declared unit is refused before anything is read or written."""
    var rig = Rig()
    rig.params.unit = "other.service"
    var done = rig.run(Step.PREPARE)
    assert_ends(done, Outcome.FAILURE, Reason.BAD_PARAMS, Class.RELEASE)
    assert_equal(
        done.report.detail.value(),
        "--unit other.service is not the declared unit js-lease-server.service",
    )
    assert_false(Bool(rig.record()))
    assert_equal(rig.env.ports.probed, 0)


def test_prepare_refuses_a_record_whose_stop_is_begun() raises:
    """A rerun of `prepare` against a record whose stop is begun is `state_invalid` with the advice to roll back, and the record is not touched."""
    var rig = Rig()
    var record = rig.prepared(Optional[String]("old"))
    record.stop_begun = True
    rig.put(record)
    var done = rig.run(Step.PREPARE)
    assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)
    assert_equal(
        done.report.detail.value(),
        "the record says cutover has begun: run rollback",
    )
    assert_true(rig.record().value() == record)


def test_a_record_of_another_update_or_unit_is_state_invalid() raises:
    """A record of another update, or of another unit, is `state_invalid` for both `prepare` and `cutover`, and nothing is changed."""
    for step in [Step.PREPARE, Step.CUTOVER]:
        var rig = cut_rig()
        var record = rig.prepared(Optional[String]("old"))
        record.staged = rig.path("releases/9.9.9")
        rig.put(record)
        var done = rig.run(step)
        assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)
        assert_equal(
            done.report.detail.value(),
            "the record is not valid: the record is of another update than the params table's",
        )
        assert_true(rig.record().value() == record)
        assert_true(_no_calls(rig))

        var other = rig.prepared(Optional[String]("old"))
        other.unit = "other.service"
        rig.put(other)
        done = rig.run(step)
        assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)
        assert_equal(
            done.report.detail.value(),
            'the record is not valid: the record\'s unit "other.service" is not the declared unit named by --unit',
        )
        assert_true(_no_calls(rig))


def test_an_unreadable_record_is_state_invalid() raises:
    """A record file that is not a record ends both steps `state_invalid`."""
    for step in [Step.PREPARE, Step.CUTOVER]:
        var rig = cut_rig()
        with open(rig.path("state/record.json"), "w") as f:
            f.write("this is not a record")
        var done = rig.run(step)
        assert_ends(done, Outcome.FAILURE, Reason.STATE_INVALID, Class.RELEASE)
        assert_true(_no_calls(rig))


def test_a_locked_state_directory_ends_the_step_locked() raises:
    """A state directory another step holds the lock of ends both steps `locked`, and the holder's lock is untouched."""
    for step in [Step.PREPARE, Step.CUTOVER]:
        var rig = cut_rig()
        var stat = AsRoot()
        var holder = Held.open(rig.env.declaration.state_dir, stat)
        var done = rig.run(step)
        assert_ends(done, Outcome.FAILURE, Reason.LOCKED, Class.RELEASE)
        assert_true(_no_calls(rig))
        _ = holder.load()
        var again = rig.run(Step.PREPARE)
        assert_false(
            Bool(again.report.reason)
            and again.report.reason.value() == Reason.LOCKED
        )


def test_a_missing_release_link_is_bad_params() raises:
    """A missing `--release-link` is `bad_params` for both steps and nothing is changed."""
    for step in [Step.PREPARE, Step.CUTOVER]:
        var rig = cut_rig()
        rig.params.release_link = None
        var done = rig.run(step)
        assert_ends(done, Outcome.FAILURE, Reason.BAD_PARAMS, Class.RELEASE)
        assert_equal(done.report.detail.value(), "--release-link is required")
        assert_true(_no_calls(rig))


def test_a_release_link_out_of_bounds_is_bad_params() raises:
    """A release link outside every declared directory, a declared directory itself, with no parent, in the state directory, relative, or inside the staged or previous release is `bad_params` for both steps, and nothing is changed."""
    for step in [Step.PREPARE, Step.CUTOVER]:
        for which in range(7):
            var rig = cut_rig()
            var link: String
            if which == 0:
                link = rig.path("elsewhere/current")
            elif which == 1:
                link = rig.path("link")
            elif which == 2:
                link = "/"
            elif which == 3:
                link = rig.path("state/current")
            elif which == 4:
                link = "link/current"
            elif which == 5:
                rig.env.declaration.write_paths.append(rig.path("releases/2.0.0"))
                link = rig.path("releases/2.0.0/current")
            else:
                rig.env.declaration.write_paths.append(rig.path("releases/1.0.0"))
                link = rig.path("releases/1.0.0/current")
            rig.params.release_link = Optional[String](link)
            var done = rig.run(step)
            assert_ends(done, Outcome.FAILURE, Reason.BAD_PARAMS, Class.RELEASE)
            assert_equal(
                done.report.detail.value(),
                "the release link "
                + link
                + " is not directly inside a declared directory other than the state directory",
            )
            assert_true(_no_calls(rig), String(which))


def test_prepare_killed_before_its_save_leaves_no_record_and_reruns_clean() raises:
    """A `prepare` killed at its only kill point (before the record is written) leaves no record, and a rerun writes it and exits 0."""
    var rig = Rig()
    assert_false(Bool(rig.run_killed_at(Step.PREPARE, 1)))
    assert_false(Bool(rig.record()))
    assert_success(rig.run(Step.PREPARE))
    assert_true(rig.record().value() == rig.prepared(Optional[String]("old")))


def main() raises:
    test_prepare_refuses_when_the_store_is_unreachable()
    test_prepare_defers_when_the_schema_read_does_not_answer()
    test_prepare_records_the_holder_and_stops_nothing()
    test_prepare_with_no_server_running_is_not_a_failure()
    test_prepare_on_a_first_install_records_no_previous_target()
    test_prepare_halts_when_the_link_is_not_a_symlink()
    test_prepare_halts_when_the_link_points_outside_the_releases_directory()
    test_prepare_halts_when_the_link_points_at_another_release()
    test_prepare_halts_when_a_first_install_finds_a_link()
    test_prepare_halts_when_the_link_is_missing_but_a_previous_release_is_named()
    test_prepare_refuses_a_staged_release_outside_the_declared_release_directories()
    test_prepare_fails_when_the_store_holds_no_schema()
    test_prepare_fails_when_the_schema_is_too_old()
    test_prepare_records_no_schema_when_the_backend_cannot_be_read()
    test_prepare_rerun_keeps_the_record_it_found()
    test_prepare_refuses_a_unit_other_than_the_declared_one()
    test_prepare_refuses_a_record_whose_stop_is_begun()
    test_a_record_of_another_update_or_unit_is_state_invalid()
    test_an_unreadable_record_is_state_invalid()
    test_a_locked_state_directory_ends_the_step_locked()
    test_a_missing_release_link_is_bad_params()
    test_a_release_link_out_of_bounds_is_bad_params()
    test_prepare_killed_before_its_save_leaves_no_record_and_reruns_clean()
    print("test_steps_prepare: PASS")
