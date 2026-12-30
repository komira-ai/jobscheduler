# =============================================================================
# test_first_launch_limits.mojo: the boot deadline, the wall-clock cap and the
# spend cap, each forcing teardown on the injected clock, and the bounded
# termination.
#
# The port of crates/js-provider-lambdalabs/tests/first_launch/limits.rs, all
# eight tests by name. The clock moves only in the rig's sleep (it advances the
# `ManualClock` by the pause); `r.clock_secs()` reads it and `r.sleeps_ms()` is
# the log of the pauses, in milliseconds. See test_first_launch_args.mojo for
# the rig.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import HostStatus

from js_provider_lambdalabs import ApiError, Call, TerminateEffect
from js_provider_lambdalabs.first_launch_rig import FIRST, Outcome, Rig


def _never_active(r: Rig, extra: List[String]) raises -> Outcome:
    var args = r.go_args(extra)
    return r.exec(args)


def test_the_boot_deadline_forces_teardown() raises:
    """An instance that is never active is torn down when the boot deadline
    passes, at 60 s of the injected clock."""
    var r = Rig()
    var run = _never_active(r, ["--boot-deadline-secs", "60"])
    assert_equal(run.status, 1, run.out)
    assert_true("teardown forced: the boot deadline passed" in run.out, run.out)
    assert_equal(r.clock_secs(), UInt64(60))
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())
    assert_true("STOP: the run did not reach active; the instance is terminated" in run.out, run.out)


def test_the_wall_clock_cap_forces_teardown_before_a_later_boot_deadline() raises:
    """A wall-clock cap of 30 s tears down at 30 s, before the boot deadline of
    15 minutes."""
    var r = Rig()
    var run = _never_active(r, ["--wall-cap-secs", "30"])
    assert_equal(run.status, 1, run.out)
    assert_true("teardown forced: the wall-clock cap is reached" in run.out, run.out)
    assert_equal(r.clock_secs(), UInt64(30))
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())


def test_the_spend_cap_from_the_api_price_forces_teardown() raises:
    """At 75 cents an hour one cent is reached after 48 s; the poll that sees
    it is the one at 50 s, and the run tears down there."""
    var r = Rig()
    var run = _never_active(r, ["--spend-cap-cents", "1"])
    assert_equal(run.status, 1, run.out)
    assert_true("teardown forced: the spend cap is reached" in run.out, run.out)
    assert_equal(r.clock_secs(), UInt64(50))
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())


def test_the_spend_cap_is_named_when_both_caps_are_reached() raises:
    """When both caps are reached at one poll the wall-clock cap is named if
    it is the earlier (40 s against 48 s) and the spend cap when the poll at
    50 s sees both."""
    var first = Rig()
    var run = _never_active(first, ["--spend-cap-cents", "1", "--wall-cap-secs", "40"])
    assert_true("teardown forced: the wall-clock cap is reached" in run.out, run.out)
    var second = Rig()
    run = _never_active(second, ["--spend-cap-cents", "1", "--wall-cap-secs", "50"])
    assert_true("teardown forced: the spend cap is reached" in run.out, run.out)


def test_a_cap_reached_by_the_time_the_instance_is_active_still_forces_teardown() raises:
    """An instance that is active only after the wall-clock cap is torn down
    for the cap, not left running."""
    var r = Rig()
    var args = r.go_args(["--wall-cap-secs", "5"])
    var run = r.exec_active(args, 1)
    assert_equal(run.status, 1, run.out)
    assert_true("teardown forced: the wall-clock cap is reached" in run.out, run.out)
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())


def test_a_termination_that_never_shows_is_tried_a_bounded_number_of_times() raises:
    """A terminate that has no effect is tried five times with a pause of 10 s
    between tries, and the run says termination is not confirmed and that an
    instance may still bill."""
    var r = Rig()
    r.fake.set_terminate_effect(TerminateEffect.Nothing)
    var run = _never_active(r, ["--boot-deadline-secs", "10"])
    assert_equal(run.status, 1, run.out)
    assert_equal(r.fake.count(Call.Terminate), 5)
    assert_true("result: TERMINATION NOT CONFIRMED" in run.out, run.out)
    assert_true("STOP: AN INSTANCE MAY STILL BE RUNNING AND BILLING" in run.out, run.out)
    var pauses = 0
    for ms in r.sleeps_ms():
        if ms == UInt64(10_000):
            pauses += 1
    # One poll pause before the deadline, then four pauses between five tries.
    assert_equal(pauses, 1 + 4)
    assert_true(r.status_of(FIRST) != HostStatus.Terminating())


def test_a_termination_that_fails_twice_is_retried_and_confirmed_on_the_third_try() raises:
    """Two failed terminate calls are retried and the third confirms."""
    var r = Rig()
    r.fake.fail_next(Call.Terminate, ApiError.Transport("down"))
    r.fake.fail_next(Call.Terminate, ApiError.Transport("down"))
    var run = r.exec_active(r.go_args(List[String]()), 1)
    assert_equal(run.status, 0, run.out)
    assert_equal(r.fake.count(Call.Terminate), 3)
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())


def test_an_instance_the_api_reads_as_gone_counts_as_terminated() raises:
    """An instance the API no longer holds after the terminate counts as
    terminated, after one terminate call."""
    var r = Rig()
    r.fake.set_terminate_effect(TerminateEffect.Removed)
    var run = r.exec_active(r.go_args(List[String]()), 1)
    assert_equal(run.status, 0, run.out)
    assert_equal(r.fake.count(Call.Terminate), 1)
    assert_true("Gone" in run.out, run.out)


def main() raises:
    test_the_boot_deadline_forces_teardown()
    test_the_wall_clock_cap_forces_teardown_before_a_later_boot_deadline()
    test_the_spend_cap_from_the_api_price_forces_teardown()
    test_the_spend_cap_is_named_when_both_caps_are_reached()
    test_a_cap_reached_by_the_time_the_instance_is_active_still_forces_teardown()
    test_a_termination_that_never_shows_is_tried_a_bounded_number_of_times()
    test_a_termination_that_fails_twice_is_retried_and_confirmed_on_the_third_try()
    test_an_instance_the_api_reads_as_gone_counts_as_terminated()
    print("test_first_launch_limits: PASS")
