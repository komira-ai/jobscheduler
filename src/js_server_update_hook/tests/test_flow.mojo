# =============================================================================
# test_flow.mojo: a whole update over the fakes, step after step, as the updater
# runs it.
#
# The ported test of crates/js-lease-server/tests/update_hook/flow.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_hook import Step

from js_server_update_hook.testing import (
    Rig,
    Shown,
    assert_success,
    calls_are,
    free,
    held,
)


def test_an_update_restarts_the_server_in_place() raises:
    """Prepare, cutover, verify and cleanup, run in order on a server that runs 1.0.0 and holds the writer lock, each exit 0; the only acts are the stop, the move of the link to 2.0.0 and the start, in that order; the record is gone at the end."""
    var rig = Rig()
    assert_success(rig.run(Step.PREPARE))
    assert_equal(len(rig.calls()), 0)
    assert_equal(rig.record().value().holder.value(), "old")
    rig.env.ports.answer([held("old"), free()])
    var cut = rig.run(Step.CUTOVER)
    assert_success(cut)
    assert_false(cut.report.reversible)
    assert_true(calls_are(rig, "stop", rig.relink_to(rig.staged()), "start"))
    rig.fakes().after_start = Shown("active", "running", 0)
    rig.env.ports.answer([held("new")])
    assert_success(rig.run(Step.VERIFY))
    assert_true(rig.record().value().verify_ok)
    assert_success(rig.run(Step.CLEANUP))
    assert_false(Bool(rig.record()))
    assert_equal(len(rig.calls()), 0)


def main() raises:
    test_an_update_restarts_the_server_in_place()
    print("test_flow: PASS")
