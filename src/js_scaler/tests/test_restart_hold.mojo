# =============================================================================
# test_restart_hold.mojo: a machine the records restored as registered whose host
# the registry does not show yet still covers the request it fits, until
# `boot_timeout` has passed since the scaler started.
#
# The port of the thirteen tests of crates/js-scaler/tests/restart_hold.rs (the
# restored machine that is waited for), and a test of the Mojo port itself that
# restarts through the records file. All run on the rig of the step.
#
# Catches: a restored machine that covers nothing at once and gets a second
# machine launched beside it, one that covers its request for ever, a hold that
# stops the whole pool, a machine that covers every request, a condemned, drained
# or foreign machine that holds a request, a machine counted twice, and a pool
# absent for a step that ends the hold.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Offer
from js_scaler import Phase, Records, State
from js_scaler.fixtures import (
    GIB,
    MINUTE,
    SECOND,
    accel,
    at,
    host,
    offer,
    record,
    request,
    settings,
)
from js_scaler.input import HostFacts, Waiting
from js_scaler.testing import Rig, acquires, registered, restart
from js_types import AcceleratorNeed, HostState, Resources


def _restarted() raises -> Rig:
    """A scaler that has just started from records holding one registered
    machine, `js-made-0-60` (an a10 machine), with one request waiting that its
    offer fits and no host shown."""
    var rig = Rig(settings("gpu"))
    var records = Records()
    records.instances.append(record(Phase.Registered, 60, 0))
    rig.state = State.new(records^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    return rig^


def _hello() raises -> HostFacts:
    """The host of the machine of `_restarted`, live."""
    return host("js-made-0-60", "gpu")


def _none(mut rig: Rig, millis: UInt64) -> Bool:
    return len(acquires(rig.tick(at(millis)))) == 0


# (ported)
def test_a_request_a_restored_machine_fits_launches_nothing_before_its_hello() raises:
    var rig = _restarted()
    assert_true(_none(rig, 0))
    assert_true(_none(rig, 5 * MINUTE))
    assert_true(_none(rig, 15 * MINUTE - 1))
    assert_equal(len(rig.state.records.instances), 1)


# (ported)
def test_an_awaiting_host_does_not_make_the_stored_offer_stop_covering() raises:
    var rig = _restarted()
    var silent = _hello()
    silent.state = HostState.Awaiting
    silent.shape = Optional[Offer]()
    rig.input.hosts.append(silent^)
    assert_true(_none(rig, 0))
    assert_true(_none(rig, 15 * MINUTE - 1))


# (ported)
def test_the_hold_ends_at_boot_timeout_from_the_restart() raises:
    var rig = _restarted()
    var back = 40 * MINUTE
    assert_true(_none(rig, back))
    assert_true(_none(rig, back + 15 * MINUTE - 1))
    var launched = acquires(rig.tick(at(back + 15 * MINUTE)))
    assert_equal(len(launched), 1)
    assert_equal(len(rig.state.records.instances), 2)
    assert_equal(rig.phase(0), Phase.Registered)
    # The launched machine now covers the request: later steps launch no more.
    assert_true(_none(rig, back + 16 * MINUTE))


# (ported)
def test_a_hello_ends_the_hold_for_good() raises:
    var rig = _restarted()
    assert_true(_none(rig, 0))
    rig.input.hosts.append(_hello())
    assert_true(_none(rig, MINUTE))

    rig.input.hosts[0].state = HostState.Lost
    assert_equal(len(acquires(rig.tick(at(2 * MINUTE)))), 1)


# (ported)
def test_a_request_the_restored_machine_does_not_fit_is_launched_for_at_once() raises:
    var rig = _restarted()
    rig.state.records.instances[0].offer.gpus = 0
    rig.state.records.instances[0].offer.gpu_class = Optional[String]()
    assert_equal(len(acquires(rig.tick(at(0)))), 1)


# (ported)
def test_a_restored_machine_covers_one_request() raises:
    var rig = _restarted()
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    rig.input.waiting.append(request("r2"))
    assert_equal(len(acquires(rig.tick(at(0)))), 1)


# (ported)
def test_a_condemned_or_released_machine_covers_nothing() raises:
    var rig = _restarted()
    rig.state.records.instances[0].condemned = True
    assert_equal(len(acquires(rig.tick(at(0)))), 1)

    var other = _restarted()
    assert_true(_none(other, 0))
    # The provider says the machine is gone: it is gone.
    other.input.not_found.append(String("js-made-0-60"))
    var actions = other.tick(at(MINUTE))
    assert_equal(other.phase(0), Phase.Gone)
    assert_equal(len(acquires(actions)), 1)


# (ported)
def test_without_a_restart_a_machine_with_no_host_covers_nothing() raises:
    var rig = Rig(settings("gpu"))
    rig.state.records.instances.append(record(Phase.Registered, 60, 0))
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    assert_equal(len(acquires(rig.tick(at(0)))), 1)


# (ported)
def test_a_restored_machine_of_another_pool_does_not_hold_this_one() raises:
    var rig = _restarted()
    rig.state.records.instances[0].pool = String("other")
    assert_equal(len(acquires(rig.tick(at(0)))), 1)


# (ported)
def test_a_restored_draining_machine_does_not_hold_a_request_it_fits() raises:
    var rig = _restarted()
    rig.state.records.instances[0].phase = Phase.Draining
    assert_equal(len(acquires(rig.tick(at(0)))), 1)


# (ported)
def test_a_restored_machine_that_fits_part_of_a_request_does_not_hold_it() raises:
    var rig = _restarted()
    # The request wants 16 GiB; the machine's offer has 8000 millis of cpu (enough, the
    # request wants 4000) and 8 GiB.
    rig.state.records.instances[0].offer.memory_bytes = 8 * GIB
    assert_equal(len(acquires(rig.tick(at(0)))), 1)

    var two = _restarted()
    # The request wants two a10s; the machine's offer has one. The catalog has a two-gpu
    # offer, which is what the launch asks for.
    var pair = offer("a10x2", 120)
    pair.accelerator = accel("nvidia-a10", 2)
    two.input.pools[0].offers.append(pair^)
    two.input.waiting[0].demand.resources = Resources.new(
        4000, 16 * GIB, 2, Optional[String]("nvidia-a10")
    )
    two.input.waiting[0].demand.accelerator = AcceleratorNeed.booked(
        two.input.waiting[0].demand.resources
    )
    assert_equal(len(acquires(two.tick(at(0)))), 1)


# (ported)
def test_a_machine_that_said_hello_and_is_then_condemned_is_not_counted_twice() raises:
    var rig = _restarted()
    assert_true(_none(rig, 0))
    rig.input.hosts.append(_hello())
    assert_true(_none(rig, MINUTE))

    rig.state.records.instances[0].condemned = True
    assert_equal(len(acquires(rig.tick(at(2 * MINUTE)))), 1)
    assert_true(_none(rig, 3 * MINUTE))


# (ported)
def test_a_pool_absent_for_a_step_does_not_end_the_hold() raises:
    var rig = _restarted()
    assert_true(_none(rig, 0))

    var pool = rig.input.pools.pop(0)
    assert_true(_none(rig, MINUTE))

    rig.input.pools.append(pool^)
    assert_true(_none(rig, 2 * MINUTE))
    assert_true(_none(rig, 15 * MINUTE - 1))
    assert_equal(len(acquires(rig.tick(at(15 * MINUTE)))), 1)


# (new)
def test_a_restored_machine_with_no_host_yet_covers_its_request_for_the_boot_timeout() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts = List[HostFacts]()
    var again = restart(made.rig, settings("gpu"))
    again.input.waiting = List[Waiting]()
    again.input.waiting.append(request("r1"))
    var back = 3 * SECOND
    assert_equal(len(acquires(again.tick(at(back)))), 0)
    assert_equal(len(acquires(again.tick(at(back + SECOND)))), 0)
    var late = acquires(again.tick(at(back + 40 * MINUTE)))
    assert_equal(len(late), 1)


def main() raises:
    test_a_request_a_restored_machine_fits_launches_nothing_before_its_hello()
    print("test_a_request_a_restored_machine_fits_launches_nothing_before_its_hello: PASS")
    test_an_awaiting_host_does_not_make_the_stored_offer_stop_covering()
    print("test_an_awaiting_host_does_not_make_the_stored_offer_stop_covering: PASS")
    test_the_hold_ends_at_boot_timeout_from_the_restart()
    print("test_the_hold_ends_at_boot_timeout_from_the_restart: PASS")
    test_a_hello_ends_the_hold_for_good()
    print("test_a_hello_ends_the_hold_for_good: PASS")
    test_a_request_the_restored_machine_does_not_fit_is_launched_for_at_once()
    print("test_a_request_the_restored_machine_does_not_fit_is_launched_for_at_once: PASS")
    test_a_restored_machine_covers_one_request()
    print("test_a_restored_machine_covers_one_request: PASS")
    test_a_condemned_or_released_machine_covers_nothing()
    print("test_a_condemned_or_released_machine_covers_nothing: PASS")
    test_without_a_restart_a_machine_with_no_host_covers_nothing()
    print("test_without_a_restart_a_machine_with_no_host_covers_nothing: PASS")
    test_a_restored_machine_of_another_pool_does_not_hold_this_one()
    print("test_a_restored_machine_of_another_pool_does_not_hold_this_one: PASS")
    test_a_restored_draining_machine_does_not_hold_a_request_it_fits()
    print("test_a_restored_draining_machine_does_not_hold_a_request_it_fits: PASS")
    test_a_restored_machine_that_fits_part_of_a_request_does_not_hold_it()
    print("test_a_restored_machine_that_fits_part_of_a_request_does_not_hold_it: PASS")
    test_a_machine_that_said_hello_and_is_then_condemned_is_not_counted_twice()
    print("test_a_machine_that_said_hello_and_is_then_condemned_is_not_counted_twice: PASS")
    test_a_pool_absent_for_a_step_does_not_end_the_hold()
    print("test_a_pool_absent_for_a_step_does_not_end_the_hold: PASS")
    test_a_restored_machine_with_no_host_yet_covers_its_request_for_the_boot_timeout()
    print("test_a_restored_machine_with_no_host_yet_covers_its_request_for_the_boot_timeout: PASS")
