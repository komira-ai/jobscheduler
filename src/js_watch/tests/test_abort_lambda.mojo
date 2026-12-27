# =============================================================================
# test_abort_lambda.mojo: the abort over the provider's code and its account in
# memory.
#
# The port of `the_lambda_dry_run_lists_ours_in_every_region_and_calls_no_terminate`,
# `the_lambda_apply_terminates_exactly_the_tagged_running_ones`,
# `a_stop_is_a_success_only_when_the_provider_confirms` and
# `a_failed_list_stops_the_abort_and_a_failed_catalog_only_loses_prices` of
# crates/js-watch/tests/abort.rs. Nothing here dials anything.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, HostName, HostStatus, SchedulerId
from js_provider_lambdalabs import (
    ACQUIRE_TAG,
    SCHEDULER_TAG,
    Aborter,
    ApiError,
    Architecture,
    Call,
    FakeLambda,
    Instance,
    InstanceId,
    InstanceTypeOffer,
    Region,
    Tag,
    TerminateEffect,
)
from js_watch import LambdaTarget, abort

comptime _SCHEDULER: String = "sched-one"


def _tag(key: String, value: String) -> Tag:
    return Tag(key.copy(), value.copy())


def _instance(
    id: String, name: Optional[String], region: String, status: HostStatus, var tags: List[Tag]
) raises -> Instance:
    return Instance(
        InstanceId.new(id),
        name.copy(),
        status.copy(),
        region.copy(),
        "gpu_1x_sample",
        None,
        None,
        None,
        None,
        tags^,
    )


def _launched(scheduler: String, acquire: String, id: String, region: String, status: HostStatus) raises -> Instance:
    """An instance as `GET /instances` shows it, launched by `scheduler` for
    `acquire`."""
    var name = HostName.derive(SchedulerId.new(scheduler), AcquireId.new(acquire))
    var tags = List[Tag]()
    tags.append(_tag(String(SCHEDULER_TAG), scheduler))
    tags.append(_tag(String(ACQUIRE_TAG), acquire))
    return _instance(id, Optional[String](name.as_str()), region, status, tags^)


def _account() raises -> FakeLambda:
    """An account with two of the scheduler's instances in two regions, one
    already terminating, one terminated, another scheduler's, a half-marked one
    and a stranger's."""
    var fake = FakeLambda()
    var regions = List[Region]()
    regions.append(Region("region-a", ""))
    var offers = List[InstanceTypeOffer]()
    offers.append(
        InstanceTypeOffer(
            "gpu_1x_sample", "", "", UInt64(75), 8, 64, 100, 1, Architecture.X86_64(), regions^
        )
    )
    fake.set_offers(offers^)
    fake.add_instance(_launched(_SCHEDULER, "a", "ours-a", "region-a", HostStatus.Active()))
    fake.add_instance(_launched(_SCHEDULER, "b", "ours-b", "region-z", HostStatus.Booting()))
    fake.add_instance(_launched(_SCHEDULER, "c", "ending", "region-a", HostStatus.Terminating()))
    fake.add_instance(_launched(_SCHEDULER, "d", "done", "region-a", HostStatus.Terminated()))
    fake.add_instance(_launched("other-sched", "e", "theirs", "region-a", HostStatus.Active()))
    var half = List[Tag]()
    half.append(_tag(String(SCHEDULER_TAG), _SCHEDULER))
    fake.add_instance(_instance("half", Optional[String]("renamed"), "region-a", HostStatus.Active(), half^))
    fake.add_instance(_instance("plain", None, "region-a", HostStatus.Active(), List[Tag]()))
    return fake^


def _target(fake: FakeLambda) raises -> LambdaTarget[FakeLambda]:
    return LambdaTarget(Aborter(fake.copy(), SchedulerId.new(_SCHEDULER)))


def _status_of(fake: FakeLambda, id: String) raises -> HostStatus:
    var wanted = InstanceId.new(id)
    var all = fake.instances()
    for i in range(len(all)):
        if all[i].id == wanted:
            return all[i].status.copy()
    raise Error(String(id, " is not in the account"))


def _joined(lines: List[String]) -> String:
    var text = String()
    for i in range(len(lines)):
        text += lines[i]
        text += "\n"
    return text^


def _stop_error(mut target: LambdaTarget[FakeLambda], id: String) -> Optional[String]:
    """The words a stop of `id` fails with, or none when it succeeds."""
    try:
        target.stop(id)
    except e:
        return Optional[String](String(e))
    return None


def test_the_lambda_dry_run_lists_ours_in_every_region_and_calls_no_terminate() raises:
    var fake = _account()
    var target = _target(fake)
    var outcome = abort(target, _SCHEDULER, False)
    assert_equal(fake.count(Call.Terminate), 0)
    assert_equal(fake.count(Call.Launch), 0)
    assert_equal(
        _joined(outcome.lines),
        (
            "abort (dry run): cloud lambda, scheduler sched-one\n"
            "would stop ours-a gpu_1x_sample region-a 0.75 USD/h\n"
            "would stop ours-b gpu_1x_sample region-z 0.75 USD/h\n"
            "left alone (some marks, not all; never touched): half gpu_1x_sample region-a 0.75 USD/h\n"
            "total: 2 instance(s), 1.50 USD/hour (0 without a price)\n"
            "dry run: nothing was stopped; run again with --apply to stop them\n"
        ),
    )


def test_the_lambda_apply_terminates_exactly_the_tagged_running_ones() raises:
    var fake = _account()
    var target = _target(fake)
    var outcome = abort(target, _SCHEDULER, True)
    assert_equal(outcome.stopped, 2)
    assert_equal(outcome.failed, 0)
    assert_equal(fake.count(Call.Terminate), 2)
    assert_true(_status_of(fake, "ours-a") == HostStatus.Terminating())
    assert_true(_status_of(fake, "ours-b") == HostStatus.Terminating())
    var untouched: List[String] = ["theirs", "half", "plain"]
    for i in range(len(untouched)):
        assert_true(_status_of(fake, untouched[i]) == HostStatus.Active(), untouched[i])
    assert_true(_status_of(fake, "done") == HostStatus.Terminated())


def test_a_stop_is_a_success_only_when_the_provider_confirms() raises:
    var fake = _account()
    var lambda_target = _target(fake)
    assert_false(_stop_error(lambda_target, "ours-a"))
    fake.set_terminate_effect(TerminateEffect.Removed)
    assert_false(_stop_error(lambda_target, "ours-b"))
    var refused = _stop_error(lambda_target, "plain")
    assert_true(refused)
    assert_true(refused.value().startswith("refused:"), refused.value())
    assert_true(_stop_error(lambda_target, "not an id!"))

    var other = _account()
    other.set_terminate_effect(TerminateEffect.Nothing)
    var silent = _target(other)
    var unknown = _stop_error(silent, "ours-a")
    assert_true(unknown)
    assert_equal(unknown.value(), "no answer; run the abort again")
    assert_true(_status_of(other, "ours-a") == HostStatus.Active())


def test_a_stop_of_an_instance_that_is_not_wholly_ours_names_the_claim() raises:
    var fake = _account()
    var target = _target(fake)
    assert_equal(
        _stop_error(target, "theirs").value(),
        "refused: the instance is not wholly the scheduler's (Foreign)",
    )
    assert_equal(
        _stop_error(target, "half").value(),
        "refused: the instance is not wholly the scheduler's (Suspect)",
    )
    assert_equal(fake.count(Call.Terminate), 0)


def test_a_failed_list_stops_the_abort_and_a_failed_catalog_only_loses_prices() raises:
    var fake = _account()
    fake.fail_next(Call.ListInstances, ApiError.Transport("down"))
    var target = _target(fake)
    var failed = False
    try:
        _ = abort(target, _SCHEDULER, True)
    except e:
        failed = True
    assert_true(failed)
    assert_equal(fake.count(Call.Terminate), 0)

    fake.fail_next(Call.InstanceTypes, ApiError.Transport("down"))
    var outcome = abort(target, _SCHEDULER, False)
    assert_true(outcome.lines[1].endswith("region-a price unknown"), outcome.lines[1])
    assert_equal(outcome.lines[4], "total: 2 instance(s), 0.00 USD/hour (2 without a price)")


def main() raises:
    test_the_lambda_dry_run_lists_ours_in_every_region_and_calls_no_terminate()
    test_the_lambda_apply_terminates_exactly_the_tagged_running_ones()
    test_a_stop_is_a_success_only_when_the_provider_confirms()
    test_a_stop_of_an_instance_that_is_not_wholly_ours_names_the_claim()
    test_a_failed_list_stops_the_abort_and_a_failed_catalog_only_loses_prices()
    print("test_abort_lambda: PASS")
