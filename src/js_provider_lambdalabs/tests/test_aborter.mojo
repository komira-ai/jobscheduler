# =============================================================================
# test_aborter.mojo: stopping everything one scheduler launched: the release
# of an instance, the sweep of an account, and the `Aborter` that holds both.
#
# The port of the tests of crates/js-provider-lambdalabs/tests/offline/release.rs
# for the release and the sweep (releasing_ours_terminates_one_id_and_reports_
# what_the_read_back_showed, gone_is_only_a_read_by_id_that_says_the_instance_
# does_not_exist, a_404_is_trusted_only_after_a_list_has_worked_once,
# a_404_with_any_other_code_is_not_gone, a_terminated_status_is_not_gone,
# a_200_that_terminated_nothing_is_not_gone_and_not_terminating,
# a_terminate_whose_answer_was_lost_is_judged_by_the_read_back,
# a_failed_read_back_claims_nothing, a_preempted_instance_of_ours_is_terminated,
# what_is_not_entirely_ours_is_never_terminated,
# a_failed_first_read_sends_no_terminate, the_sweep_reports_orphans_suspects_
# and_the_ending_and_terminates_nothing, a_reference_that_is_no_instance_id_is_
# foreign_and_asks_the_api_nothing). In Rust a provider launches the instances
# first; here they are added to the account with the marks a launch gives them,
# the one difference being that a terminate whose answer was lost is made by
# failing the terminate and setting the status the lost one would have set.
# The tests of `Aborter.plan` and `Aborter.stop` are those of
# crates/js-watch/tests/abort.rs for the Lambda target, on the account of that
# test, which the js_watch package ports.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, Claim, Held, HostName, HostRef, HostStatus, Released, SchedulerId

from js_provider_lambdalabs import (
    ACQUIRE_TAG,
    Aborter,
    ApiError,
    Architecture,
    Call,
    ErrorCode,
    FakeLambda,
    Instance,
    InstanceId,
    InstanceTypeOffer,
    Owner,
    Region,
    SCHEDULER_TAG,
    StopError,
    Tag,
    TerminateEffect,
    release,
    sweep,
)

comptime _SCHEDULER = "sched-one"


def _tag(key: String, value: String) -> Tag:
    return Tag(key, value)


def _row(id: String, name: Optional[String], status: HostStatus, var tags: List[Tag]) raises -> Instance:
    return Instance(
        id=InstanceId.new(id),
        name=name,
        status=status.copy(),
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ip=Optional[String](),
        private_ip=Optional[String](),
        hostname=Optional[String](),
        first_healthy=Optional[Int64](),
        tags=tags^,
    )


def _launched(fake: FakeLambda, id: String, acquire: String, status: HostStatus) raises:
    """Adds the instance a launch for `acquire` would have made."""
    var name = HostName.derive(SchedulerId.new(_SCHEDULER), AcquireId.new(acquire)).as_str()
    var tags = List[Tag]()
    tags.append(_tag(SCHEDULER_TAG, _SCHEDULER))
    tags.append(_tag(ACQUIRE_TAG, acquire))
    fake.add_instance(_row(id, Optional[String](name), status, tags^))


def _account() raises -> FakeLambda:
    """An account with one launched instance, `fake0001`, booting."""
    var fake = FakeLambda()
    _launched(fake, "fake0001", "a", HostStatus.Booting())
    return fake^


def _owner() raises -> Owner:
    return Owner.new(SchedulerId.new(_SCHEDULER))


def _released(fake: FakeLambda, id: String) raises -> Released:
    var probed = False
    return release(fake, _owner(), probed, HostRef(id))


def _status_of(fake: FakeLambda, id: String) raises -> HostStatus:
    for instance in fake.instances():
        if instance.id.as_str() == id:
            return instance.status.copy()
    raise Error("no instance " + id)


def _api(status: Int, code: ErrorCode) -> ApiError:
    return ApiError.Api(status, code.copy(), Optional[String]())


def test_releasing_ours_terminates_one_id_and_reports_what_the_read_back_showed() raises:
    """A release of one of ours reads it, terminates it, and reads it back: one
    terminate and two reads, and the answer is the status the read showed."""
    var fake = _account()
    assert_true(_released(fake, "fake0001") == Released.Terminating(HostStatus.Terminating()))
    assert_equal(fake.count(Call.Terminate), 1)
    assert_equal(fake.count(Call.GetInstance), 2)


def test_gone_is_only_a_read_by_id_that_says_the_instance_does_not_exist() raises:
    """An instance that the read-back says is not there is gone, and so is one
    that was never there: releasing a gone instance is a release."""
    var fake = _account()
    fake.set_terminate_effect(TerminateEffect.Removed)
    assert_true(_released(fake, "fake0001") == Released.Gone())
    assert_true(_released(fake, "fake0009") == Released.Gone())


def test_a_404_is_trusted_only_after_a_list_has_worked_once() raises:
    """A 404 proves nothing while the key has not been seen to list: the
    release is unknown and the probe is tried again; once a list has worked
    the probe is not repeated."""
    var fake = _account()
    var owner = _owner()
    var probed = False
    fake.fail_next(Call.ListInstances, ApiError.Transport("down"))
    var lists = fake.count(Call.ListInstances)
    assert_true(release(fake, owner, probed, HostRef("fake0009")) == Released.Unknown())
    assert_false(probed)
    assert_equal(fake.count(Call.ListInstances), lists + 1)
    assert_true(release(fake, owner, probed, HostRef("fake0009")) == Released.Gone())
    assert_true(probed)
    assert_true(release(fake, owner, probed, HostRef("fake0009")) == Released.Gone())
    assert_equal(fake.count(Call.ListInstances), lists + 2)


def test_a_404_with_any_other_code_is_not_gone() raises:
    """A 404 that is not `object-does-not-exist`, and that code under another
    status, read as unknown and send no terminate."""
    var codes = List[ErrorCode]()
    codes.append(ErrorCode.NotFound())
    codes.append(ErrorCode.Forbidden())
    codes.append(ErrorCode.Unparsed())
    for code in codes:
        var fake = _account()
        fake.fail_next(Call.GetInstance, _api(404, code))
        assert_true(_released(fake, "fake0001") == Released.Unknown(), String(code))
        assert_equal(fake.count(Call.Terminate), 0)
    var wrong_status = _account()
    wrong_status.fail_next(Call.GetInstance, _api(400, ErrorCode.ObjectDoesNotExist()))
    assert_true(_released(wrong_status, "fake0001") == Released.Unknown())


def test_a_terminated_status_is_not_gone() raises:
    """An instance that reads `terminated` is being ended, not gone."""
    var fake = _account()
    fake.set_status(InstanceId.new("fake0001"), HostStatus.Terminated())
    fake.set_terminate_effect(TerminateEffect.Nothing)
    assert_true(_released(fake, "fake0001") == Released.Terminating(HostStatus.Terminated()))


def test_a_200_that_terminated_nothing_is_not_gone_and_not_terminating() raises:
    """A terminate that answers no id and changes nothing leaves the release
    unknown and the instance as it was."""
    var fake = _account()
    fake.set_terminate_effect(TerminateEffect.Nothing)
    assert_true(_released(fake, "fake0001") == Released.Unknown())
    assert_equal(fake.count(Call.Terminate), 1)
    assert_true(_status_of(fake, "fake0001") == HostStatus.Booting())


def test_a_terminate_whose_answer_was_lost_is_judged_by_the_read_back() raises:
    """A terminate that failed is judged by what the read back shows: an
    instance that went on to end is terminating, one still running claims
    nothing."""
    var ending = _account()
    ending.fail_next(Call.Terminate, ApiError.Transport("reset"))
    ending.set_status(InstanceId.new("fake0001"), HostStatus.Terminating())
    assert_true(_released(ending, "fake0001") == Released.Terminating(HostStatus.Terminating()))
    var running = _account()
    running.fail_next(Call.Terminate, ApiError.Transport("reset"))
    assert_true(_released(running, "fake0001") == Released.Unknown())
    assert_true(_status_of(running, "fake0001") == HostStatus.Booting())


def test_a_failed_read_back_claims_nothing() raises:
    """A read-back that fails leaves the release unknown; the terminate did go
    out and only the claim is withheld."""
    var fake = _account()
    fake.pass_next(Call.GetInstance)
    fake.fail_next(Call.GetInstance, ApiError.Transport("down"))
    assert_true(_released(fake, "fake0001") == Released.Unknown())
    assert_equal(fake.count(Call.Terminate), 1)


def test_a_preempted_instance_of_ours_is_terminated() raises:
    """A preempted instance of ours is still terminated."""
    var fake = _account()
    fake.set_status(InstanceId.new("fake0001"), HostStatus.Preempted())
    assert_true(_released(fake, "fake0001") == Released.Terminating(HostStatus.Terminating()))


def test_what_is_not_entirely_ours_is_never_terminated() raises:
    """An instance with none of the marks is refused as foreign and one with
    some of them as a suspect; no terminate is sent for either."""
    var fake = _account()
    var team = List[Tag]()
    team.append(_tag("team", "x"))
    fake.add_instance(_row("theirs", Optional[String]("box"), HostStatus.Active(), team^))
    var half = List[Tag]()
    half.append(_tag(SCHEDULER_TAG, _SCHEDULER))
    half.append(_tag(ACQUIRE_TAG, "z"))
    fake.add_instance(_row("half", Optional[String]("box"), HostStatus.Active(), half^))
    assert_true(_released(fake, "theirs") == Released.Refused(Claim.Foreign))
    assert_true(_released(fake, "half") == Released.Refused(Claim.Suspect))
    assert_equal(fake.count(Call.Terminate), 0)


def test_a_failed_first_read_sends_no_terminate() raises:
    """A first read that fails leaves the release unknown and sends no
    terminate."""
    var fake = _account()
    fake.fail_next(Call.GetInstance, ApiError.Transport("down"))
    assert_true(_released(fake, "fake0001") == Released.Unknown())
    assert_equal(fake.count(Call.Terminate), 0)


def test_a_reference_that_is_no_instance_id_is_foreign_and_asks_the_api_nothing() raises:
    """A reference that no instance id of the API can be is refused as
    foreign, and the API is asked nothing."""
    var fake = _account()
    var calls = len(fake.calls())
    var bad: List[String] = ["", "a b", "a/b", "../x"]
    for text in bad:
        assert_true(_released(fake, text) == Released.Refused(Claim.Foreign), text)
    assert_equal(len(fake.calls()), calls)


def _ids(held: List[Held]) -> List[String]:
    var out = List[String]()
    for h in held:
        out.append(h.id.as_str())
    return out^


def test_the_sweep_reports_orphans_suspects_and_the_ending_and_terminates_nothing() raises:
    """Of the marked instances the sweep names the ones nobody waits for as
    orphans, the preempted and terminating as ending, and the half-marked as
    suspects; booked, terminated and foreign ones are in no list; nothing is
    terminated; a failed list is an error."""
    var fake = FakeLambda()
    _launched(fake, "fake0001", "a", HostStatus.Booting())
    _launched(fake, "fake0002", "b", HostStatus.Terminating())
    _launched(fake, "fake0003", "c", HostStatus.Preempted())
    _launched(fake, "fake0004", "d", HostStatus.Terminated())
    fake.add_instance(_row("theirs", Optional[String]("box"), HostStatus.Active(), List[Tag]()))
    var half = List[Tag]()
    half.append(_tag(SCHEDULER_TAG, _SCHEDULER))
    fake.add_instance(_row("half", Optional[String]("box"), HostStatus.Active(), half.copy()))
    fake.add_instance(_row("half-done", Optional[String]("box"), HostStatus.Terminated(), half^))
    var owner = _owner()
    var booked = List[AcquireId]()
    booked.append(AcquireId.new("a"))
    var found = sweep(fake, owner, booked)
    assert_equal(len(found.orphans), 0)
    var ending = _ids(found.ending)
    assert_equal(len(ending), 2)
    assert_equal(ending[0], "fake0002")
    assert_equal(ending[1], "fake0003")
    var suspects = _ids(found.suspects)
    assert_equal(len(suspects), 1)
    assert_equal(suspects[0], "half")
    # With nobody booked, the working instance is an orphan too.
    var nobody = sweep(fake, owner, List[AcquireId]())
    var orphans = _ids(nobody.orphans)
    assert_equal(len(orphans), 1)
    assert_equal(orphans[0], "fake0001")
    assert_equal(nobody.orphans[0].acquire, "a")
    assert_equal(fake.count(Call.Terminate), 0)
    fake.fail_next(Call.ListInstances, ApiError.Incomplete())
    var failed = Optional[ApiError]()
    try:
        _ = sweep(fake, owner, List[AcquireId]())
    except e:
        failed = e^
    assert_true(Bool(failed))
    assert_true(failed.take() == ApiError.Incomplete())


# The account of the abort tests: the types with their prices, three instances
# of ours of two types in two regions, one half-marked, one foreign.
def _priced(fake: FakeLambda) raises:
    var regions = List[Region]()
    regions.append(Region("region-a", ""))
    var offers = List[InstanceTypeOffer]()
    offers.append(
        InstanceTypeOffer(
            name="gpu_1x_h100_sxm5",
            description="",
            gpu_description="",
            price_cents_per_hour=UInt64(75),
            vcpus=8,
            memory_gib=64,
            storage_gib=100,
            gpus=1,
            architecture=Architecture.X86_64(),
            regions=regions^,
        )
    )
    fake.set_offers(offers^)


def _listed_account() raises -> FakeLambda:
    var fake = FakeLambda()
    _priced(fake)
    _launched(fake, "run-a", "a", HostStatus.Active())
    _launched(fake, "run-b", "b", HostStatus.Booting())
    _launched(fake, "ending", "c", HostStatus.Terminating())
    var odd = _row("odd-type", Optional[String](), HostStatus.Active(), List[Tag]())
    odd.instance_type = "gpu_unpriced"
    var half = List[Tag]()
    half.append(_tag(SCHEDULER_TAG, _SCHEDULER))
    fake.add_instance(_row("half", Optional[String]("renamed"), HostStatus.Active(), half^))
    fake.add_instance(odd^)
    return fake^


def test_the_plan_lists_what_is_running_and_what_is_partial_with_prices() raises:
    """The plan names the running ones of ours (not the ending) with their type,
    region and price, and the half-marked as partial."""
    var fake = _listed_account()
    var aborter = Aborter(fake.copy(), SchedulerId.new(_SCHEDULER))
    var plan = aborter.plan()
    assert_equal(len(plan.running), 2)
    assert_equal(plan.running[0].id, "run-a")
    assert_equal(plan.running[0].kind, "gpu_1x_h100_sxm5")
    assert_equal(plan.running[0].region, "region-a")
    assert_equal(plan.running[0].cents_per_hour.value(), UInt64(75))
    assert_equal(plan.running[1].id, "run-b")
    assert_equal(len(plan.partial), 1)
    assert_equal(plan.partial[0].id, "half")
    assert_equal(fake.count(Call.Terminate), 0)
    assert_equal(fake.count(Call.Launch), 0)
    var plain = Aborter(FakeLambda(), SchedulerId.new(_SCHEDULER))
    assert_equal(len(plain.plan().running), 0)


def test_a_plan_without_prices_still_lists_and_a_failed_list_is_an_error() raises:
    """A failed read of the types leaves the prices unknown without failing
    the plan; a failed list fails it and terminates nothing."""
    var fake = _listed_account()
    var aborter = Aborter(fake.copy(), SchedulerId.new(_SCHEDULER))
    fake.fail_next(Call.InstanceTypes, ApiError.Transport("down"))
    var plan = aborter.plan()
    assert_equal(len(plan.running), 2)
    assert_false(Bool(plan.running[0].cents_per_hour))
    fake.fail_next(Call.ListInstances, ApiError.Transport("down"))
    var failed = Optional[ApiError]()
    try:
        _ = aborter.plan()
    except e:
        failed = e^
    assert_true(Bool(failed))
    assert_equal(fake.count(Call.Terminate), 0)


def _stopped(mut aborter: Aborter[FakeLambda], id: String) raises -> Optional[StopError]:
    try:
        aborter.stop(id)
    except e:
        return Optional[StopError](e^)
    return Optional[StopError]()


def test_stop_ends_what_is_ours_and_says_why_it_cannot_end_the_rest() raises:
    """A stop of one of ours, and of one already gone, is accepted; one that is
    not wholly ours is refused naming the claim; a terminate that changed
    nothing asks for another run."""
    var fake = _listed_account()
    var aborter = Aborter(fake.copy(), SchedulerId.new(_SCHEDULER))
    assert_false(Bool(_stopped(aborter, "run-a")))
    assert_true(_status_of(fake, "run-a") == HostStatus.Terminating())
    assert_false(Bool(_stopped(aborter, "ending")))
    assert_false(Bool(_stopped(aborter, "never-there")))
    var half = _stopped(aborter, "half")
    assert_equal(
        String(half.value()),
        "refused: the instance is not wholly the scheduler's (Suspect)",
    )
    var foreign = _stopped(aborter, "odd-type")
    assert_equal(
        String(foreign.value()),
        "refused: the instance is not wholly the scheduler's (Foreign)",
    )
    fake.set_terminate_effect(TerminateEffect.Nothing)
    var nothing = _stopped(aborter, "run-b")
    assert_equal(String(nothing.value()), "no answer; run the abort again")
    assert_equal(fake.count(Call.Terminate), 3)


def main() raises:
    test_releasing_ours_terminates_one_id_and_reports_what_the_read_back_showed()
    test_gone_is_only_a_read_by_id_that_says_the_instance_does_not_exist()
    test_a_404_is_trusted_only_after_a_list_has_worked_once()
    test_a_404_with_any_other_code_is_not_gone()
    test_a_terminated_status_is_not_gone()
    test_a_200_that_terminated_nothing_is_not_gone_and_not_terminating()
    test_a_terminate_whose_answer_was_lost_is_judged_by_the_read_back()
    test_a_failed_read_back_claims_nothing()
    test_a_preempted_instance_of_ours_is_terminated()
    test_what_is_not_entirely_ours_is_never_terminated()
    test_a_failed_first_read_sends_no_terminate()
    test_a_reference_that_is_no_instance_id_is_foreign_and_asks_the_api_nothing()
    test_the_sweep_reports_orphans_suspects_and_the_ending_and_terminates_nothing()
    test_the_plan_lists_what_is_running_and_what_is_partial_with_prices()
    test_a_plan_without_prices_still_lists_and_a_failed_list_is_an_error()
    test_stop_ends_what_is_ours_and_says_why_it_cannot_end_the_rest()
    print("test_aborter: PASS")
