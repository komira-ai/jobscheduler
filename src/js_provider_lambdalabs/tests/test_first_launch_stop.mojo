# =============================================================================
# test_first_launch_stop.mojo: a stop request before the launch, during the
# boot wait and just after the instance is active, and the teardown command
# printed up front.
#
# The port of crates/js-provider-lambdalabs/tests/first_launch/stop.rs, all
# seven tests by name. No signal is sent: the rig's stop flag (`set_stop`)
# stands in for the handler's, and its read counter (`stop_reads`,
# `set_stop_from_read(n)`) places a request between two reads the runner makes.
# The reads of a run that launches, in order: 1 before the launch, then per wait
# iteration one at the top and one before the pause; after the instance is
# active, one more. The Rust closure that runs after the n-th sleep is
# `r.on_sleep(n, SleepAction.Stop())` and `SleepAction.StopFromRead(read)`.
# See test_first_launch_args.mojo for the rig.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import HostStatus

from js_provider_lambdalabs import Call, TerminateEffect
from js_provider_lambdalabs.first_launch_rig import BASE, FIRST, Rig, SleepAction, exists

comptime _PRINTED = "teardown command (run it if this process dies): first_launch "


def _lines(text: String) -> List[String]:
    var found = List[String]()
    for line in text.split("\n"):
        found.append(String(line))
    return found^


def _printed_flags(text: String) raises -> String:
    for line in _lines(text):
        if line.startswith(_PRINTED):
            return String(line.removeprefix(_PRINTED))
    raise Error("no teardown line:\n" + text)


def _assert_interrupted_and_terminated(r: Rig, status: Int, text: String) raises:
    assert_equal(status, 1, text)
    assert_true("teardown forced: interrupted" in text, text)
    assert_true("STOP: the run did not reach active; the instance is terminated" in text, text)
    assert_true("result: terminated" in text, text)
    assert_equal(r.fake.count(Call.Launch), 1)
    assert_equal(r.fake.count(Call.Terminate), 1)
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())


def test_a_stop_during_the_boot_wait_terminates_the_instance_and_says_interrupted() raises:
    """A stop that comes during the second pause tears the instance down and
    says interrupted; the next look is the next iteration's first, so there is
    no third pause."""
    var r = Rig()
    var args = r.go_args(List[String]())
    r.on_sleep(2, SleepAction.Stop())
    var run = r.exec(args)
    _assert_interrupted_and_terminated(r, run.status, run.out)
    assert_equal(len(r.sleeps_ms()), 2, run.out)
    assert_equal(r.clock_secs(), UInt64(20))


def test_a_stop_is_honoured_within_one_poll_step() raises:
    """A request that came during the list (read 3) is honoured without
    sleeping at all; one that came during the launch (read 2) is honoured at
    the first iteration's top, with one list fewer."""
    var r = Rig()
    var args = r.go_args(List[String]())
    r.set_stop_from_read(3)
    var run = r.exec(args)
    _assert_interrupted_and_terminated(r, run.status, run.out)
    assert_equal(len(r.sleeps_ms()), 0, run.out)
    assert_equal(r.clock_secs(), UInt64(0))
    var lists_with_one_look = r.fake.count(Call.ListInstances)

    var again = Rig()
    var args_again = again.go_args(List[String]())
    again.set_stop_from_read(2)
    run = again.exec(args_again)
    _assert_interrupted_and_terminated(again, run.status, run.out)
    assert_equal(len(again.sleeps_ms()), 0, run.out)
    assert_equal(again.fake.count(Call.ListInstances) + 1, lists_with_one_look, run.out)


def test_a_stop_just_after_active_terminates_the_instance_and_says_interrupted() raises:
    """A stop read right after the instance showed active still tears it down
    and says interrupted (reads 1 to 3 are the launch and the first iteration,
    4 the top of the second, 5 the one after active)."""
    var r = Rig()
    var args = r.go_args(List[String]())
    r.on_sleep(1, SleepAction.Activate())
    r.on_sleep(1, SleepAction.StopFromRead(5))
    var run = r.exec(args)
    _assert_interrupted_and_terminated(r, run.status, run.out)


def test_a_stop_before_the_launch_launches_nothing_and_leaves_no_state_file() raises:
    """A stop requested before the launch is refused with the interrupted
    sentence, launches and terminates nothing, leaves no state file and prints
    no `launched:` line."""
    var r = Rig()
    var args = r.go_args(List[String]())
    r.set_stop(True)
    var run = r.exec(args)
    assert_equal(run.status, 1, run.out)
    assert_true(
        "error: interrupted: a stop was requested (SIGINT, SIGTERM or SIGHUP); nothing was launched" in run.out,
        run.out,
    )
    assert_true("STOP: nothing was launched; paste back this output." in run.out, run.out)
    assert_equal(r.fake.count(Call.Launch), 0)
    assert_equal(r.fake.count(Call.Terminate), 0)
    assert_equal(len(r.fake.instances()), 0)
    assert_false(exists(r.state), "the state file was left behind")
    for line in _lines(run.out):
        assert_false(line.startswith("launched:"), run.out)


def test_a_dry_run_ignores_a_stop_request() raises:
    """A dry run succeeds with a stop requested and never reads it."""
    var r = Rig()
    r.set_stop(True)
    var run = r.exec(r.args(List[String]()))
    assert_equal(run.status, 0, run.out)
    assert_equal(r.stop_reads(), 0)


def test_the_teardown_command_is_printed_right_after_the_state_file_is_written() raises:
    """The teardown command, with the base URL, key file and state file, is
    printed before the launch is announced and before any wait line."""
    var r = Rig()
    var args = r.go_args(List[String]())
    var run = r.exec_active(args, 1)
    assert_equal(run.status, 0, run.out)
    var line = (
        _PRINTED + "--base-url " + String(BASE) + " --key-file " + r.key + " --teardown-only " + r.state
    )
    var lines = _lines(run.out)
    var at = -1
    var launched = -1
    var waiting = -1
    for i in range(len(lines)):
        if lines[i] == line and at < 0:
            at = i
        if lines[i].startswith("launched:") and launched < 0:
            launched = i
        if ": status " in lines[i] and waiting < 0:
            waiting = i
    assert_true(at >= 0, "no teardown line:\n" + run.out)
    assert_true(launched >= 0 and waiting >= 0, run.out)
    assert_true(at < launched and at < waiting, run.out)


def test_the_printed_teardown_command_works_and_carries_a_ca_bundle() raises:
    """The printed flags carry `--ca-bundle`, and run as a command line against
    an instance left behind the way a kill leaves one they terminate it."""
    var r = Rig()
    var args = r.go_args(["--ca-bundle", "/roots.pem"])
    var run = r.exec_active(args, 1)
    assert_equal(run.status, 0, run.out)
    var printed = _printed_flags(run.out)
    assert_true(" --ca-bundle /roots.pem " in printed, printed)

    # Run the printed flags against an instance left behind the way a kill
    # leaves one.
    var left = Rig()
    left.fake.set_terminate_effect(TerminateEffect.Nothing)
    var go = left.go_args(["--boot-deadline-secs", "10"])
    run = left.exec(go)
    assert_equal(run.status, 1, run.out)
    left.fake.set_terminate_effect(TerminateEffect.Terminating)
    var words = List[String]()
    for word in _printed_flags(run.out).split(" "):
        words.append(String(word))
    run = left.exec(words)
    assert_equal(run.status, 0, run.out)
    assert_true("tearing down: fake0001" in run.out, run.out)
    assert_true(left.status_of(FIRST) == HostStatus.Terminating())


def main() raises:
    test_a_stop_during_the_boot_wait_terminates_the_instance_and_says_interrupted()
    test_a_stop_is_honoured_within_one_poll_step()
    test_a_stop_just_after_active_terminates_the_instance_and_says_interrupted()
    test_a_stop_before_the_launch_launches_nothing_and_leaves_no_state_file()
    test_a_dry_run_ignores_a_stop_request()
    test_the_teardown_command_is_printed_right_after_the_state_file_is_written()
    test_the_printed_teardown_command_works_and_carries_a_ca_bundle()
    print("test_first_launch_stop: PASS")
