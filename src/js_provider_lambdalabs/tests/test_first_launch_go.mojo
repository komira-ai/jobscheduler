# =============================================================================
# test_first_launch_go.mojo: the launch of the first-launch runner: its guards,
# the state file, the wait and the result.
#
# The port of crates/js-provider-lambdalabs/tests/first_launch/go.rs, all
# fifteen tests by name. The rig is `js_provider_lambdalabs.first_launch_rig`
# (see test_first_launch_args.mojo). The Rust tests hand `exec_with` a closure
# called after the n-th sleep; here the rig takes `on_sleep(n, action)` with a
# `SleepAction` (`Activate`, `Observe`, `ClearTags`, `FailNextList`, `Preempt`,
# `Stop`, `StopFromRead(n)`), `n` counted from 1 and 0 meaning every sleep;
# `Observe` records the number of directory syncs and the text of the state
# file at that moment (`seen_synced`, `seen_state`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import HostStatus

from js_provider_lambdalabs import ACQUIRE_TAG, SCHEDULER_TAG, ApiError, Call, ErrorCode
from js_provider_lambdalabs.first_launch_rig import (
    FIRST,
    Rig,
    SleepAction,
    exists,
    make_dir,
    mode_of,
    offers,
    read_file,
    write_file,
)


def _none() -> List[String]:
    return List[String]()


def _line_value(text: String, key: String) raises -> String:
    for line in text.split("\n"):
        var l = String(line)
        if l.startswith(key):
            return String(l.removeprefix(key))
    raise Error("no line " + key + " in:\n" + text)


def test_go_without_a_plan_hash_or_with_another_launches_nothing() raises:
    """`--go` without `--plan-hash` shows the plan and refuses; with another
    hash it says it does not match; nothing is launched and no state file is
    made."""
    var r = Rig()
    var run = r.exec(r.args(["--go"]))
    assert_equal(run.status, 1, run.out)
    assert_true("--go needs --plan-hash" in run.out, run.out)
    assert_true("plan hash: " in run.out, "the plan is shown so the hash can be compared")
    run = r.exec(r.args(["--go", "--plan-hash", "0123456789abcdef"]))
    assert_equal(run.status, 1, run.out)
    assert_true("does not match, so nothing was launched" in run.out, run.out)
    assert_equal(r.fake.count(Call.Launch), 0)
    assert_false(exists(r.state))


def test_a_hash_of_a_plan_with_other_flags_is_refused() raises:
    """The hash of the plan for another instance type does not launch this
    one."""
    var r = Rig()
    var hash = r.hash(["--instance-type", "gpu_8x_h100_sxm5"])
    var run = r.exec(r.args(["--go", "--plan-hash", hash]))
    assert_equal(run.status, 1)
    assert_equal(r.fake.count(Call.Launch), 0)


def test_a_price_that_moved_since_the_dry_run_refuses_the_launch() raises:
    """A price that changed after the dry run changes the plan, so its hash no
    longer matches: the new plan is shown and nothing is launched."""
    var r = Rig()
    var hash = r.hash(_none())
    var moved = offers()
    moved[0].price_cents_per_hour = 76
    moved[5].price_cents_per_hour = 76
    r.fake.set_offers(moved^)
    var run = r.exec(r.args(["--go", "--plan-hash", hash]))
    assert_equal(run.status, 1, run.out)
    assert_true("76 cents per hour" in run.out, "the new plan is shown:\n" + run.out)
    assert_equal(r.fake.count(Call.Launch), 0)


def test_the_state_file_exists_with_the_instance_before_the_first_wait() raises:
    """At the first pause of the wait the state file holds the instance, the
    wall-clock time of the launch, the acquire id, the key name and the
    price."""
    var r = Rig()
    var args = r.go_args(_none())
    r.on_sleep(1, SleepAction.Observe())
    r.on_sleep(1, SleepAction.Activate())
    var run = r.exec(args)
    assert_equal(run.status, 0, run.out)
    var seen = r.seen_state()
    assert_equal(len(seen), 1)
    var text = seen[0]
    assert_true(("instances=" + String(FIRST) + "\n") in text, text)
    assert_true("launched_unix=1000\n" in text, text)
    assert_true("acquire=first-launch-" in text, text)
    assert_true("key_name=my-key\n" in text, text)
    assert_true("price_cents_per_hour=75\n" in text, text)


def test_the_state_file_is_owner_only_and_names_the_acquire_the_instance_is_tagged_with() raises:
    """The state file is mode 0600; its acquire id is the one the instance is
    tagged with; the instance carries the runner's scheduler tag and a name
    that starts with `js-`."""
    var r = Rig()
    var args = r.go_args(_none())
    var run = r.exec_active(args, 1)
    assert_equal(run.status, 0)
    assert_equal(mode_of(r.state), 0o600)
    var acquire = _line_value(r.state_text(), "acquire=")
    var tagged = r.fake.instances()[0].copy()
    var has_acquire = False
    var has_scheduler = False
    for tag in tagged.tags:
        if tag.key == String(ACQUIRE_TAG) and tag.value == acquire:
            has_acquire = True
        if tag.key == String(SCHEDULER_TAG) and tag.value == "first-launch":
            has_scheduler = True
    assert_true(has_acquire)
    assert_true(has_scheduler)
    assert_true(tagged.name.value().startswith("js-"))


def test_a_launch_goes_active_and_terminates() raises:
    """A launch that goes active at the third pause is terminated once, the
    output gives the time, the spend bound at the API's price and the stop
    line, and names no ssh check."""
    var r = Rig()
    var args = r.go_args(_none())
    var run = r.exec_active(args, 3)
    assert_equal(run.status, 0, run.out)
    assert_equal(r.fake.launched(), 1)
    assert_true("result: terminated after 30 s" in run.out, run.out)
    assert_true("at most 1 cents spent at 75 cents per hour" in run.out, run.out)
    assert_true("STOP: paste back everything printed above" in run.out, run.out)
    assert_false("ssh check" in run.out, run.out)
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())
    assert_equal(r.fake.count(Call.Terminate), 1)


def test_an_instance_that_is_not_ours_by_the_time_of_release_is_not_terminated() raises:
    """An instance whose marks are gone by the time of release is not
    terminated: the run says termination is not confirmed and names the state
    file."""
    var r = Rig()
    var args = r.go_args(_none())
    r.on_sleep(0, SleepAction.ClearTags())
    var run = r.exec(args)
    assert_equal(run.status, 1, run.out)
    assert_equal(r.fake.count(Call.Terminate), 0)
    assert_true("TERMINATION NOT CONFIRMED" in run.out, run.out)
    assert_true("STOP: AN INSTANCE MAY STILL BE RUNNING AND BILLING" in run.out, run.out)
    assert_true(r.state in run.out, run.out)


def test_a_launch_that_answers_with_several_instances_terminates_all_of_them() raises:
    """A launch that answers with two instances writes both ids and
    terminates both."""
    var r = Rig()
    var args = r.go_args(_none())
    r.fake.launch_creates(2)
    var run = r.exec_active(args, 1)
    assert_equal(run.status, 0, run.out)
    assert_true("launched: fake0001 fake0002" in run.out, run.out)
    assert_true("instances=fake0001,fake0002\n" in r.state_text())
    for instance in r.fake.instances():
        assert_true(instance.status == HostStatus.Terminating(), instance.id.as_str())


def test_a_refused_launch_leaves_no_state_file_and_no_instance() raises:
    """A launch the API refuses leaves no state file and no instance and says
    nothing was launched."""
    var r = Rig()
    var args = r.go_args(_none())
    r.fake.fail_next(Call.Launch, ApiError.Api(400, ErrorCode.InsufficientCapacity(), Optional[String]()))
    var run = r.exec(args)
    assert_equal(run.status, 1, run.out)
    assert_true("nothing was launched" in run.out, run.out)
    assert_false(exists(r.state))
    assert_equal(r.fake.launched(), 0)


def test_an_existing_state_file_stops_the_run_before_anything_is_launched() raises:
    """A state file that already exists is not overwritten: the run stops
    before the launch."""
    var r = Rig()
    var args = r.go_args(_none())
    write_file(r.state, "earlier", 0o600)
    var run = r.exec(args)
    assert_equal(run.status, 1, run.out)
    assert_equal(r.fake.count(Call.Launch), 0)
    assert_equal(read_file(r.state), "earlier")
    assert_true("nothing was launched" in run.out)


def test_a_lost_launch_answer_is_resolved_by_listing_and_the_run_goes_on() raises:
    """A launch whose answer was lost is found by listing, the run goes on to
    active and terminates the one instance."""
    var r = Rig()
    var args = r.go_args(_none())
    r.fake.lose_response(Call.Launch, ApiError.Transport("timeout"))
    var run = r.exec_active(args, 1)
    assert_equal(run.status, 0, run.out)
    assert_true("the launch got no answer; looking for the instance" in run.out, run.out)
    assert_equal(r.fake.launched(), 1)
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())


def test_a_launch_with_no_answer_and_no_instance_keeps_the_state_file() raises:
    """A launch that failed unseen with no instance found keeps the state
    file, with no instance in it, for the teardown to look by acquire id."""
    var r = Rig()
    var args = r.go_args(_none())
    r.fake.fail_next(Call.Launch, ApiError.Transport("timeout"))
    var run = r.exec(args)
    assert_equal(run.status, 1, run.out)
    assert_true("the state file is kept" in run.out, run.out)
    var text = r.state_text()
    assert_true("instances=\n" in text, text)
    assert_true("acquire=first-launch-" in text, text)


def test_a_state_file_that_cannot_be_updated_tears_the_instance_down_at_once() raises:
    """When the staging file cannot be made (a directory is in its place) the
    instance is torn down at once and no wait happened."""
    var r = Rig()
    var args = r.go_args(_none())
    make_dir(r.dir + "/state.new")
    var run = r.exec(args)
    assert_equal(run.status, 1, run.out)
    assert_true("teardown forced: the state file could not be updated" in run.out, run.out)
    assert_true(r.status_of(FIRST) == HostStatus.Terminating())
    assert_equal(len(r.sleeps_ms()), 0)


def test_a_failing_list_while_booting_is_reported_and_the_wait_goes_on() raises:
    """A list that fails during the wait is reported with the time, and the
    wait goes on to active."""
    var r = Rig()
    var args = r.go_args(_none())
    r.on_sleep(1, SleepAction.FailNextList())
    r.on_sleep(2, SleepAction.Activate())
    var run = r.exec(args)
    assert_equal(run.status, 0, run.out)
    assert_true("t+10 s: list failed" in run.out, run.out)


def test_an_instance_that_ends_by_itself_forces_teardown() raises:
    """An instance the account shows as preempted forces the teardown and the
    run says it ended on its own."""
    var r = Rig()
    var args = r.go_args(_none())
    r.on_sleep(0, SleepAction.Preempt())
    var run = r.exec(args)
    assert_equal(run.status, 1, run.out)
    assert_true("teardown forced: the instance ended on its own" in run.out, run.out)


def main() raises:
    test_go_without_a_plan_hash_or_with_another_launches_nothing()
    test_a_hash_of_a_plan_with_other_flags_is_refused()
    test_a_price_that_moved_since_the_dry_run_refuses_the_launch()
    test_the_state_file_exists_with_the_instance_before_the_first_wait()
    test_the_state_file_is_owner_only_and_names_the_acquire_the_instance_is_tagged_with()
    test_a_launch_goes_active_and_terminates()
    test_an_instance_that_is_not_ours_by_the_time_of_release_is_not_terminated()
    test_a_launch_that_answers_with_several_instances_terminates_all_of_them()
    test_a_refused_launch_leaves_no_state_file_and_no_instance()
    test_an_existing_state_file_stops_the_run_before_anything_is_launched()
    test_a_lost_launch_answer_is_resolved_by_listing_and_the_run_goes_on()
    test_a_launch_with_no_answer_and_no_instance_keeps_the_state_file()
    test_a_state_file_that_cannot_be_updated_tears_the_instance_down_at_once()
    test_a_failing_list_while_booting_is_reported_and_the_wait_goes_on()
    test_an_instance_that_ends_by_itself_forces_teardown()
    print("test_first_launch_go: PASS")
