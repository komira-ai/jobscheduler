# =============================================================================
# test_restart_hold.mojo: a restarted shell over records that hold a machine, with
# a request waiting that the machine would serve.
#
# The port of crates/js-lease-server/tests/scaler/restart_hold.rs (eight tests)
# over the recording fake of `js_scaler_shell.testing`. The registry has no live
# session for the machine until its agent says hello again, so the view does not
# count it; the step still counts it as covering a request its stored offer fits,
# for `boot_timeout` from the restart or its hello. Time is a `ManualClock`;
# nothing sleeps.
#
# Catches: a view that counts a restored machine as covering nothing until its
# hello (which launches a second machine for the same request), a hold with no end
# and one that ends early, a hold that stops the whole pool, a pool-wide hold, a
# shell that holds only for a machine the registry does not show, a hold that fires
# without a restored machine, a hold that awaits draining machines, and a hold that
# looks at one dimension of the offer.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_scaler import NS_PER_MS, Phase, Records
from js_scaler_shell.testing import (
    StdRig,
    allocation,
    count_prefix,
    job,
    joined,
    live,
    record,
    records_of,
    rig,
    secs,
    view,
)
from js_types import HostState


def _restarted() raises -> StdRig:
    """A rig just restarted over the records of one registered machine,
    `js-restored`, with the registry showing no host and one request waiting that
    the machine's offer fits."""
    var r = rig(records_of(record("js-restored", Phase.Registered)), live())
    r.world[].queued = [job("r1")]
    return r^


def _launched(r: StdRig) -> Bool:
    """Whether the log holds a launch (an acquire)."""
    return count_prefix(r.log(), "acquire:") > 0


def test_nothing_is_launched_for_a_request_a_restored_machine_fits_until_it_says_hello() raises:
    """(ported) No machine is launched for a request the restored machine fits, on
    the first tick or the ticks after, while the registry has not heard it; and
    when it says hello the live host covers the request and still nothing is
    launched."""
    var r = _restarted()
    r.tick()
    r.advance(secs(60))
    r.tick()
    assert_false(_launched(r), joined(r.log()))
    assert_equal(len(r.scaler.state().records.instances), 1)

    r.world[].hosts = [view("js-restored")]
    r.advance(secs(60))
    r.tick()
    assert_false(_launched(r), joined(r.log()))
    assert_equal(len(r.scaler.state().records.instances), 1)


def test_a_machine_that_never_says_hello_holds_the_launch_until_boot_timeout() raises:
    """(ported) A machine that never says hello holds the launch for `boot_timeout`
    from the restart, to the millisecond: nothing is launched 1 ms before, a machine
    is launched at it, and the restored machine is still held as registered (the
    lost-machine rules apply to it, and they wait for `unknown_hold`)."""
    var r = _restarted()
    var boot_timeout = live().boot_timeout
    r.tick()
    r.advance(boot_timeout - NS_PER_MS)
    r.tick()
    assert_false(_launched(r), joined(r.log()))

    r.advance(NS_PER_MS)
    r.tick()
    assert_true(_launched(r), joined(r.log()))
    var state = r.scaler.state()
    assert_equal(len(state.records.instances), 2)
    assert_true(state.records.instances[0].phase == Phase.Registered)


def test_a_request_the_restored_machine_does_not_fit_is_launched_for_at_once() raises:
    """(ported) The hold is scoped by fit: a request the restored machine's offer
    does not fit (it has no gpu) is launched for on the first tick, while a request
    it fits waits."""
    var machine = record("js-restored", Phase.Registered)
    machine.offer.gpus = 0
    machine.offer.gpu_class = None
    var r = rig(records_of(machine^), live())
    r.world[].queued = [job("r1")]
    r.tick()
    assert_true(_launched(r), joined(r.log()))
    assert_equal(len(r.scaler.state().records.instances), 2)


def test_a_restored_machine_holds_the_launch_for_one_request_only() raises:
    """(ported) A restored machine covers one request, not all: with two requests it
    fits, one machine is launched for the other."""
    var r = _restarted()
    r.world[].queued = [job("r1"), job("r2")]
    r.tick()
    assert_equal(count_prefix(r.log(), "acquire:"), 1, joined(r.log()))


def test_an_awaiting_host_holds_the_launch_the_same_way() raises:
    """(ported) A machine whose host the registry shows silent (waiting to say hello
    again, a job allocation on it) covers a request its offer fits the same way."""
    var r = _restarted()
    var awaiting = view("js-restored")
    awaiting.state = HostState.Awaiting
    awaiting.claim = None
    r.world[].hosts = [awaiting^]
    r.world[].live = [allocation("j-restored", "js-restored")]
    r.tick()
    assert_false(_launched(r), joined(r.log()))


def test_without_restored_records_a_waiting_request_is_launched_for() raises:
    """(ported) With no restored records a waiting request is launched for on the
    first tick, as before the hold."""
    var r = rig(Records(), live())
    r.world[].queued = [job("r1")]
    r.tick()
    assert_true(_launched(r), joined(r.log()))
    assert_equal(len(r.scaler.state().records.instances), 1)


def test_a_restored_draining_machine_does_not_hold_the_launch() raises:
    """(ported) A restored machine that is draining holds nothing: the step had
    decided to take it out and the registry places no new lease on it, so a machine
    is launched for the request on the first tick instead of after `boot_timeout`."""
    var r = rig(records_of(record("js-restored", Phase.Draining)), live())
    r.world[].queued = [job("r1")]
    r.tick()
    assert_true(_launched(r), joined(r.log()))


def test_a_restored_machine_that_fits_part_of_a_request_does_not_hold_the_launch() raises:
    """(ported) A restored machine whose offer fits only part of the request
    (enough cpu, too little memory) holds nothing: a machine is launched on the
    first tick."""
    var machine = record("js-restored", Phase.Registered)
    machine.offer.memory_bytes = 1 << 29
    var r = rig(records_of(machine^), live())
    r.world[].queued = [job("r1")]
    r.tick()
    assert_true(_launched(r), joined(r.log()))


def main() raises:
    test_nothing_is_launched_for_a_request_a_restored_machine_fits_until_it_says_hello()
    print("test_nothing_is_launched_for_a_request_a_restored_machine_fits_until_it_says_hello: PASS")
    test_a_machine_that_never_says_hello_holds_the_launch_until_boot_timeout()
    print("test_a_machine_that_never_says_hello_holds_the_launch_until_boot_timeout: PASS")
    test_a_request_the_restored_machine_does_not_fit_is_launched_for_at_once()
    print("test_a_request_the_restored_machine_does_not_fit_is_launched_for_at_once: PASS")
    test_a_restored_machine_holds_the_launch_for_one_request_only()
    print("test_a_restored_machine_holds_the_launch_for_one_request_only: PASS")
    test_an_awaiting_host_holds_the_launch_the_same_way()
    print("test_an_awaiting_host_holds_the_launch_the_same_way: PASS")
    test_without_restored_records_a_waiting_request_is_launched_for()
    print("test_without_restored_records_a_waiting_request_is_launched_for: PASS")
    test_a_restored_draining_machine_does_not_hold_the_launch()
    print("test_a_restored_draining_machine_does_not_hold_the_launch: PASS")
    test_a_restored_machine_that_fits_part_of_a_request_does_not_hold_the_launch()
    print("test_a_restored_machine_that_fits_part_of_a_request_does_not_hold_the_launch: PASS")
