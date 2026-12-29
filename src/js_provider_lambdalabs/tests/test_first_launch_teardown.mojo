# =============================================================================
# test_first_launch_teardown.mojo: `--teardown-only` from a state file, after a
# crash or a kill.
#
# The port of crates/js-provider-lambdalabs/tests/first_launch/teardown.rs, all
# eight tests by name. See test_first_launch_args.mojo for the rig.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import HostStatus

from js_provider_lambdalabs import ApiError, Call, TerminateEffect
from js_provider_lambdalabs.first_launch_rig import BASE, FIRST, Outcome, Rig, write_file

comptime _GOOD = (
    "first-launch-state=1\n"
    "acquire=first-launch-abc\n"
    "launched_unix=5\n"
    "key_name=k\n"
    "instance_type=gpu_1x_a10\n"
    "region=r\n"
    "price_cents_per_hour=75\n"
    "instances=fake0001\n"
)


def _left_behind(r: Rig) raises:
    """A run that leaves its instance behind, as a killed process does: the
    instance exists and the state file names it."""
    r.fake.set_terminate_effect(TerminateEffect.Nothing)
    var args = r.go_args(["--boot-deadline-secs", "10"])
    var run = r.exec(args)
    assert_equal(run.status, 1)
    assert_true(r.status_of(FIRST) != HostStatus.Terminating())
    r.fake.set_terminate_effect(TerminateEffect.Terminating)


def _teardown(r: Rig) raises -> Outcome:
    var extra = List[String]()
    extra.append("--teardown-only")
    extra.append(r.state)
    return r.exec(r.args_without_plan(extra))


def test_teardown_only_terminates_what_the_state_file_names() raises:
    """`--teardown-only` terminates the instance the state file names, says
    so, and launches nothing."""
    var r = Rig()
    _left_behind(r)
    var run = _teardown(r)
    assert_equal(run.status, 0, run.out)
    assert_true("tearing down: fake0001" in run.out, run.out)
    assert_true("result: terminated" in run.out, run.out)
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())
    assert_equal(r.fake.launched(), 1, "nothing is launched")


def test_teardown_only_finds_an_instance_a_crash_left_out_of_the_state_file() raises:
    """A launch whose answer was lost and whose finding list failed leaves a
    state file with no instance; teardown finds the instance by its acquire id
    and terminates it."""
    var r = Rig()
    # The launch lands, its answer is lost, and the list that would find it
    # fails: the run stops with the state file holding no instance.
    r.fake.lose_response(Call.Launch, ApiError.Transport("timeout"))
    var args = r.go_args(List[String]())
    r.fake.pass_next(Call.ListInstances)
    r.fake.pass_next(Call.ListInstances)
    r.fake.fail_next(Call.ListInstances, ApiError.Transport("down"))
    # The first list is the check for instances already there, the second the
    # launch guard's; the fault falls on the one after the lost answer.
    var run = r.exec(args)
    assert_equal(run.status, 1, run.out)
    assert_true("instances=\n" in r.state_text())
    assert_equal(r.fake.launched(), 1)
    run = _teardown(r)
    assert_equal(run.status, 0, run.out)
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())


def test_teardown_only_goes_on_when_the_list_fails_and_the_file_names_the_instance() raises:
    """A list that fails during teardown is reported and the instance the
    state file names is still terminated."""
    var r = Rig()
    _left_behind(r)
    r.fake.fail_next(Call.ListInstances, ApiError.Transport("down"))
    var run = _teardown(r)
    assert_equal(run.status, 0, run.out)
    assert_true("the instances could not be listed" in run.out, run.out)
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())


def test_teardown_only_with_nothing_to_find_says_so_and_fails() raises:
    """A state file that names no instance, with none found by its acquire id,
    makes teardown say so, send the operator to the console, and fail."""
    var r = Rig()
    r.fake.fail_next(Call.Launch, ApiError.Transport("timeout"))
    var first = r.exec(r.go_args(List[String]()))
    assert_equal(first.status, 1)
    var run = _teardown(r)
    assert_equal(run.status, 1, run.out)
    assert_true("no instance of this state file was found" in run.out, run.out)
    assert_true("STOP: check the provider console" in run.out, run.out)


def test_teardown_only_that_cannot_confirm_says_the_instance_may_still_bill() raises:
    """A teardown whose terminate has no effect gives up after its five tries
    (ten calls in all with the first run's) and says an instance may still
    bill."""
    var r = Rig()
    _left_behind(r)
    r.fake.set_terminate_effect(TerminateEffect.Nothing)
    var run = _teardown(r)
    assert_equal(run.status, 1, run.out)
    assert_equal(r.fake.count(Call.Terminate), 10, "the first run tried five times too")
    assert_true("STOP: AN INSTANCE MAY STILL BE RUNNING AND BILLING" in run.out, run.out)


def test_teardown_only_does_not_need_the_launch_flags() raises:
    """Only the base URL, the key file and the state file are needed: no
    instance type is read."""
    var r = Rig()
    _left_behind(r)
    var args = List[String]()
    args.append("--base-url")
    args.append(BASE)
    args.append("--key-file")
    args.append(r.key)
    args.append("--teardown-only")
    args.append(r.state)
    var before = r.fake.count(Call.InstanceTypes)
    var run = r.exec(args)
    assert_equal(run.status, 0, run.out)
    assert_equal(r.fake.count(Call.InstanceTypes), before, "no type is read")


def test_a_state_file_that_is_missing_or_not_ours_is_refused() raises:
    """A missing state file, a file cut after any line, a file with a wrong
    version, a bad acquire id, a bad number or a bad instance id is refused
    with status 1 and makes no call."""
    var r = Rig()
    var run = _teardown(r)
    assert_equal(run.status, 1)
    assert_true("state: " in run.out, run.out)
    assert_equal(len(r.fake.calls()), 0)
    var lines = String(_GOOD).split("\n")
    # Cut after each line: every field is required.
    for keep in range(len(lines) - 1):
        var cut = String("")
        for i in range(keep):
            if i > 0:
                cut += "\n"
            cut += lines[i]
        write_file(r.state, cut, 0o600)
        run = _teardown(r)
        assert_equal(run.status, 1, String(keep) + ": " + run.out)
        assert_true("is not a state file of this runner" in run.out, String(keep) + ": " + run.out)
    var edits: List[List[String]] = [
        ["first-launch-state=1", "first-launch-state=2"],
        ["acquire=first-launch-abc", "acquire=a b"],
        ["acquire=first-launch-abc", "acquire first-launch-abc"],
        ["launched_unix=5", "launched_unix=soon"],
        ["price_cents_per_hour=75", "price_cents_per_hour=-1"],
        ["instances=fake0001", "instances=fake 1"],
        ["key_name=k", "region=r"],
    ]
    for edit in edits:
        write_file(r.state, String(_GOOD).replace(edit[0], edit[1]), 0o600)
        run = _teardown(r)
        assert_equal(run.status, 1, edit[1] + ": " + run.out)
        assert_true("is not a state file of this runner" in run.out, edit[1] + ": " + run.out)
    assert_equal(len(r.fake.calls()), 0)


def test_a_state_file_whose_key_name_or_type_is_unusable_is_refused() raises:
    """A state file with an empty key name, or an instance type that is not a
    valid name, is refused and terminates nothing."""
    var r = Rig()
    var replaced: List[List[String]] = [
        ["key_name=k", "key_name="],
        ["instance_type=gpu_1x_a10", "instance_type=Not Valid"],
    ]
    for edit in replaced:
        write_file(r.state, String(_GOOD).replace(edit[0], edit[1]), 0o600)
        var run = _teardown(r)
        assert_equal(run.status, 1, run.out)
        assert_equal(r.fake.count(Call.Terminate), 0)


def main() raises:
    test_teardown_only_terminates_what_the_state_file_names()
    test_teardown_only_finds_an_instance_a_crash_left_out_of_the_state_file()
    test_teardown_only_goes_on_when_the_list_fails_and_the_file_names_the_instance()
    test_teardown_only_with_nothing_to_find_says_so_and_fails()
    test_teardown_only_that_cannot_confirm_says_the_instance_may_still_bill()
    test_teardown_only_does_not_need_the_launch_flags()
    test_a_state_file_that_is_missing_or_not_ours_is_refused()
    test_a_state_file_whose_key_name_or_type_is_unusable_is_refused()
    print("test_first_launch_teardown: PASS")
