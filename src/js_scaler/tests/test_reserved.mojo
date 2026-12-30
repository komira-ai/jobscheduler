# =============================================================================
# test_reserved.mojo: a request set aside for the machine launched for it: the
# step names the request each new launch serves, and a request reserved for a
# machine on its way, or for the host it became, holds that machine or host
# against every other request and against the idle drain.
#
# The port of crates/js-scaler/tests/reserved.rs: all three tests.
#
# Catches: a launch credited to the wrong request, a name kept from one step to
# the next, a reserved machine still counted for another request, and a reserved
# host drained or handed to another request.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_scaler import Action, LaunchMode
from js_scaler.fixtures import HOUR, MINUTE, SECOND, at, request, reserved, settings
from js_scaler.input import Waiting
from js_scaler.testing import Rig, acquires, booting, count, registered
from js_types import RequestId


def _id(text: String) raises -> RequestId:
    return RequestId.new(text)


# (ported)
def test_each_launch_is_named_with_the_request_it_serves() raises:
    var limits = settings("gpu")
    limits.max_step = 2
    var rig = Rig(limits^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    rig.input.waiting.append(request("r2"))
    var plans = acquires(rig.tick(at(0)))
    assert_equal(len(plans), 2)
    assert_equal(len(rig.state.launched), 2)
    assert_true(rig.state.launched.get(plans[0].name).value() == _id("r1"))
    assert_true(rig.state.launched.get(plans[1].name).value() == _id("r2"))

    assert_equal(len(acquires(rig.tick(at(5 * SECOND)))), 0)
    assert_equal(len(rig.state.launched), 0)

    var in_plan = settings("gpu")
    in_plan.launch = LaunchMode.Plan
    var plan = Rig(in_plan^)
    plan.input.waiting = List[Waiting]()
    plan.input.waiting.append(request("r1"))
    _ = plan.tick(at(0))
    assert_equal(len(plan.state.plan), 1)
    assert_equal(len(plan.state.launched), 0)


# (ported)
def test_a_machine_on_its_way_reserved_for_a_request_covers_no_other() raises:
    var made = booting(settings("gpu"), "i-1")
    made.rig.input.waiting = List[Waiting]()
    made.rig.input.waiting.append(reserved("r1", made.plan.name))
    made.rig.input.waiting.append(request("r2"))
    var launched = acquires(made.rig.tick(at(2 * SECOND)))
    assert_equal(len(launched), 1)
    assert_true(made.rig.state.launched.get(launched[0].name).value() == _id("r2"))

    var free = booting(settings("gpu"), "i-1")
    free.rig.input.waiting = List[Waiting]()
    free.rig.input.waiting.append(request("r2"))
    assert_equal(len(acquires(free.rig.tick(at(2 * SECOND)))), 0)


# (ported)
def test_a_host_reserved_for_a_request_is_not_drained_and_covers_no_other() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.waiting = List[Waiting]()
    made.rig.input.waiting.append(reserved("r1", made.plan.name))
    var actions = made.rig.tick(at(HOUR))
    assert_equal(count(actions, "Drain"), 0)

    made.rig.input.waiting = List[Waiting]()
    made.rig.input.waiting.append(reserved("r1", made.plan.name))
    made.rig.input.waiting.append(request("r2"))
    var launched = acquires(made.rig.tick(at(HOUR + SECOND)))
    assert_equal(len(launched), 1)
    assert_true(made.rig.state.launched.get(launched[0].name).value() == _id("r2"))

    made.rig.input.waiting = List[Waiting]()
    _ = made.rig.tick(at(HOUR + 2 * SECOND))
    var drained = made.rig.tick(at(HOUR + 11 * MINUTE))
    var found = False
    for each in drained:
        if each == Action.Drain(made.plan.name):
            found = True
    assert_true(found)


def main() raises:
    test_each_launch_is_named_with_the_request_it_serves()
    test_a_machine_on_its_way_reserved_for_a_request_covers_no_other()
    test_a_host_reserved_for_a_request_is_not_drained_and_covers_no_other()
    print("test_reserved: PASS")
