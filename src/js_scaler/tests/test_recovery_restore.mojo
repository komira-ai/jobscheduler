# =============================================================================
# test_recovery_restore.mojo: a machine launched for a request that asks for an
# ISA level or an accelerator the catalog states, after the scaler restarts from
# its records file before the machine's hello.
#
# The port of the other five tests of crates/js-scaler/tests/recovery.rs. The
# restarts of a failed or a just launched record, and the lists and the answers,
# are in test_recovery_lists.mojo and test_recovery_answers.mojo.
#
# Catches: a restart that forgets the level or the measured memory and launches
# a second machine for the one request, a pending offer rebuilt without its
# memory, and a level or facts taken from whatever the catalog holds and not
# from the offer of the same id.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Offer
from js_scaler.fixtures import SECOND, at, gb300_offer, gb300_request, offer, request, settings
from js_scaler.input import Waiting
from js_scaler.testing import Rig, acquires, restart
from js_types import IsaLevel


def _launched_for_a_level() raises -> Rig:
    """A rig whose catalog holds the one offer `a10`, stating `x86-64-v3`, with
    the request `r1` for that level waiting, after the step that launched for
    it."""
    var rig = Rig(settings("gpu"))
    var stated = offer("a10", 60)
    stated.isa_level = Optional[IsaLevel](IsaLevel.parse("x86-64-v3"))
    rig.input.pools[0].offers = List[Offer]()
    rig.input.pools[0].offers.append(stated^)
    var wanting = request("r1")
    wanting.demand.isa_level = Optional[IsaLevel](IsaLevel.parse("x86-64-v3"))
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(wanting^)
    assert_equal(len(acquires(rig.tick(at(0)))), 1)
    return rig^


# (ported)
def test_a_restart_before_hello_keeps_a_launch_for_a_level_covering_its_request() raises:
    var rig = _launched_for_a_level()
    var fresh = restart(rig, settings("gpu"))
    assert_false(Bool(fresh.record(0).offer.isa_level))
    for step_at in range(5, 20, 5):
        assert_equal(len(acquires(fresh.tick(at(UInt64(step_at) * SECOND)))), 0)
    assert_equal(len(fresh.state.records.instances), 1)


# (ported)
def test_a_restored_record_takes_the_level_of_its_own_offer_only() raises:
    var rig = _launched_for_a_level()
    var fresh = restart(rig, settings("gpu"))
    var other = offer("b10", 60)
    other.isa_level = Optional[IsaLevel](IsaLevel.parse("x86-64-v3"))
    fresh.input.pools[0].offers = List[Offer]()
    fresh.input.pools[0].offers.append(other^)
    var plans = acquires(fresh.tick(at(5 * SECOND)))
    assert_equal(len(plans), 1)
    assert_equal(plans[0].offer.id, "b10")


def _launched_for_unknown_model() raises -> Rig:
    """A rig whose catalog holds the one offer `gb` for an unknown model with a
    measured memory, with the request `r1` for 80 GiB of nvidia memory waiting,
    after the step that launched for it."""
    var rig = Rig(settings("gpu"))
    rig.input.pools[0].offers = List[Offer]()
    rig.input.pools[0].offers.append(gb300_offer("gb", 60))
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(gb300_request("r1"))
    assert_equal(len(acquires(rig.tick(at(0)))), 1)
    return rig^


# (ported)
def test_a_pending_machine_of_an_unknown_model_keeps_covering_its_request() raises:
    var rig = _launched_for_unknown_model()
    for step_at in range(5, 20, 5):
        assert_equal(len(acquires(rig.tick(at(UInt64(step_at) * SECOND)))), 0)
    assert_equal(len(rig.state.records.instances), 1)
    assert_true(Bool(rig.record(0).offer.accelerator_facts))


# (ported)
def test_a_restart_restores_the_accelerator_facts_from_the_catalog() raises:
    var rig = _launched_for_unknown_model()
    var fresh = restart(rig, settings("gpu"))
    assert_false(Bool(fresh.record(0).offer.accelerator_facts))
    for step_at in range(5, 20, 5):
        assert_equal(len(acquires(fresh.tick(at(UInt64(step_at) * SECOND)))), 0)
    assert_equal(len(fresh.state.records.instances), 1)


# (ported)
def test_restored_facts_come_from_the_offer_of_the_same_id_only() raises:
    var rig = _launched_for_unknown_model()
    var fresh = restart(rig, settings("gpu"))
    fresh.input.pools[0].offers = List[Offer]()
    fresh.input.pools[0].offers.append(gb300_offer("other", 60))
    var plans = acquires(fresh.tick(at(5 * SECOND)))
    assert_equal(len(plans), 1)
    assert_equal(plans[0].offer.id, "other")


def main() raises:
    test_a_restart_before_hello_keeps_a_launch_for_a_level_covering_its_request()
    print("test_a_restart_before_hello_keeps_a_launch_for_a_level_covering_its_request: PASS")
    test_a_restored_record_takes_the_level_of_its_own_offer_only()
    print("test_a_restored_record_takes_the_level_of_its_own_offer_only: PASS")
    test_a_pending_machine_of_an_unknown_model_keeps_covering_its_request()
    print("test_a_pending_machine_of_an_unknown_model_keeps_covering_its_request: PASS")
    test_a_restart_restores_the_accelerator_facts_from_the_catalog()
    print("test_a_restart_restores_the_accelerator_facts_from_the_catalog: PASS")
    test_restored_facts_come_from_the_offer_of_the_same_id_only()
    print("test_restored_facts_come_from_the_offer_of_the_same_id_only: PASS")
