# =============================================================================
# test_first_launch_existing.mojo: `--go` refuses while instances with this
# runner's ownership marks exist.
#
# The port of crates/js-provider-lambdalabs/tests/first_launch/existing.rs, all
# eight tests by name. The rig is `js_provider_lambdalabs.first_launch_rig` (see
# test_first_launch_args.mojo for what it holds).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import HostStatus

from js_provider_lambdalabs import ACQUIRE_TAG, SCHEDULER_TAG, ApiError, Call, Instance, Tag, TerminateEffect
from js_provider_lambdalabs.first_launch_rig import FIRST, Rig, exists, hash_of
from js_provider_lambdalabs.rig import id


def _tag(key: String, value: String) -> Tag:
    return Tag(key, value)


def _row(id_text: String, name: Optional[String], var tags: List[Tag], var status: HostStatus) raises -> Instance:
    return Instance(
        id=id(id_text),
        name=name,
        status=status^,
        region="region-a",
        instance_type="gpu_1x_a10",
        ip=Optional[String](),
        private_ip=Optional[String](),
        hostname=Optional[String](),
        first_healthy=Optional[Int64](),
        tags=tags^,
    )


def _half_marked(var status: HostStatus) raises -> Instance:
    """An instance with the scheduler tag and nothing else: half the marks."""
    var tags = List[Tag]()
    tags.append(_tag(SCHEDULER_TAG, "first-launch"))
    return _row("other001", Optional[String]("renamed-by-hand"), tags^, status^)


def _has_line_starting(text: String, prefix: String) -> Bool:
    for line in text.split("\n"):
        if String(line).startswith(prefix):
            return True
    return False


def _assert_refused(r: Rig, status: Int, text: String) raises:
    assert_equal(status, 1, text)
    assert_true("nothing was launched" in text, text)
    assert_true(_has_line_starting(text, "STOP: run teardown"), text)
    assert_equal(r.fake.count(Call.Launch), 0, text)
    assert_false(exists(r.state), "no state file is made")


def test_a_half_marked_instance_refuses_go() raises:
    """An instance with the scheduler tag alone refuses `--go`, is listed as
    a suspect, and leaves no state file."""
    var r = Rig()
    var args = r.go_args(List[String]())
    r.fake.add_instance(_half_marked(HostStatus.Active()))
    var run = r.exec(args)
    _assert_refused(r, run.status, run.out)
    assert_true("other001 name=renamed-by-hand status=Active marks=suspect" in run.out, run.out)


def test_an_instance_with_an_acquire_tag_alone_is_half_marked_too() raises:
    """An instance with the acquire tag alone, and no name, also refuses
    `--go`."""
    var r = Rig()
    var args = r.go_args(List[String]())
    var tags = List[Tag]()
    tags.append(_tag(ACQUIRE_TAG, "x"))
    r.fake.add_instance(_row("other001", Optional[String](), tags^, HostStatus.Booting()))
    var run = r.exec(args)
    _assert_refused(r, run.status, run.out)
    assert_true("other001 name=- status=Booting" in run.out, run.out)


def test_an_instance_this_runner_launched_refuses_a_second_go() raises:
    """After a run whose instance stays (its terminate had no effect), a
    second `--go` refuses, lists the instance as ours, launches nothing and
    leaves the state file as it was."""
    var r = Rig()
    r.fake.set_terminate_effect(TerminateEffect.Nothing)
    var first = r.exec(r.go_args(["--boot-deadline-secs", "10"]))
    assert_equal(first.status, 1)
    var kept = r.state_text()
    var run = r.exec(r.go_args(["--boot-deadline-secs", "10"]))
    assert_equal(run.status, 1, run.out)
    assert_true("nothing was launched" in run.out, run.out)
    assert_true((String(FIRST) + " name=js-") in run.out, run.out)
    assert_true("marks=ours" in run.out, run.out)
    assert_true("STOP: run teardown" in run.out, run.out)
    assert_equal(r.fake.count(Call.Launch), 1, "only the first run launched")
    assert_equal(r.state_text(), kept, "the state file is not touched")


def test_a_list_that_fails_refuses_go() raises:
    """A list of instances that fails refuses `--go`: none can be ruled out."""
    var r = Rig()
    var args = r.go_args(List[String]())
    r.fake.fail_next(Call.ListInstances, ApiError.Transport("down"))
    var run = r.exec(args)
    _assert_refused(r, run.status, run.out)
    assert_true("the instances cannot be listed, so none can be ruled out" in run.out, run.out)


def test_a_foreign_instance_does_not_refuse() raises:
    """An instance with another tag and name is not this runner's: the launch
    goes on."""
    var r = Rig()
    var args = r.go_args(List[String]())
    var tags = List[Tag]()
    tags.append(_tag("team", "x"))
    r.fake.add_instance(_row("other001", Optional[String]("someone-elses"), tags^, HostStatus.Active()))
    var run = r.exec_active(args, 1)
    assert_equal(run.status, 0, run.out)
    assert_false("already exist" in run.out, run.out)
    assert_equal(r.fake.count(Call.Launch), 1)


def test_a_terminated_instance_with_our_marks_does_not_count() raises:
    """A terminated instance with this runner's marks is no finding: a dry run
    over it warns of nothing."""
    var r = Rig()
    var run = r.exec(r.args(List[String]()))
    assert_equal(run.status, 0, run.out)
    r.fake.add_instance(_half_marked(HostStatus.Terminated()))
    run = r.exec(r.args(List[String]()))
    assert_equal(run.status, 0, run.out)
    assert_false("warning" in run.out, run.out)


def test_a_dry_run_shows_the_same_finding_as_a_warning_and_still_succeeds() raises:
    """A dry run over a marked instance warns with the same finding, exits 0,
    launches nothing, and prints the plan hash it printed without the
    instance."""
    var r = Rig()
    var clean = r.hash(List[String]())
    r.fake.add_instance(_half_marked(HostStatus.Active()))
    var run = r.exec(r.args(List[String]()))
    assert_equal(run.status, 0, run.out)
    assert_true(
        "warning: instances with this runner's ownership marks already exist; --go would refuse" in run.out,
        run.out,
    )
    assert_true("other001 name=renamed-by-hand" in run.out, run.out)
    assert_true("dry run: nothing was launched." in run.out, run.out)
    assert_equal(hash_of(run.out), clean, "the finding is not part of the plan")
    assert_equal(r.fake.count(Call.Launch), 0)


def test_a_dry_run_whose_list_fails_warns() raises:
    """A dry run whose list of instances fails warns that none can be ruled
    out and still exits 0."""
    var r = Rig()
    r.fake.fail_next(Call.ListInstances, ApiError.Transport("down"))
    var run = r.exec(r.args(List[String]()))
    assert_equal(run.status, 0, run.out)
    assert_true("warning: the instances cannot be listed, so none can be ruled out" in run.out, run.out)


def main() raises:
    test_a_half_marked_instance_refuses_go()
    test_an_instance_with_an_acquire_tag_alone_is_half_marked_too()
    test_an_instance_this_runner_launched_refuses_a_second_go()
    test_a_list_that_fails_refuses_go()
    test_a_foreign_instance_does_not_refuse()
    test_a_terminated_instance_with_our_marks_does_not_count()
    test_a_dry_run_shows_the_same_finding_as_a_warning_and_still_succeeds()
    test_a_dry_run_whose_list_fails_warns()
    print("test_first_launch_existing: PASS")
