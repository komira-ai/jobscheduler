# =============================================================================
# test_lambda_view.mojo: the Lambda view of the watcher over the account in
# memory: what it keeps, and that it only reads.
#
# The port of `the_instances_are_the_running_ones_of_the_scheduler_in_every_region`
# and `the_strays_are_the_half_marked_instances_priced_when_the_catalog_answers`
# of crates/js-watch/tests/lambda_view.rs. Nothing here dials anything.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, HostName, HostStatus, SchedulerId
from js_provider_lambdalabs import (
    ACQUIRE_TAG,
    SCHEDULER_TAG,
    ApiError,
    Architecture,
    Call,
    FakeLambda,
    Instance,
    InstanceId,
    InstanceTypeOffer,
    Reader,
    Region,
    Tag,
)
from js_watch import LambdaView, StrayKind

comptime _SCHEDULER: String = "sched-one"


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


def _ours(acquire: String, id: String, region: String, status: HostStatus) raises -> Instance:
    var name = HostName.derive(SchedulerId.new(_SCHEDULER), AcquireId.new(acquire))
    var tags = List[Tag]()
    tags.append(Tag(String(SCHEDULER_TAG), _SCHEDULER))
    tags.append(Tag(String(ACQUIRE_TAG), acquire))
    return _instance(id, Optional[String](name.as_str()), region, status, tags^)


def _account() raises -> FakeLambda:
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
    fake.add_instance(_ours("a", "run-a", "region-a", HostStatus.Active()))
    fake.add_instance(_ours("b", "run-b", "region-z", HostStatus.Booting()))
    fake.add_instance(_ours("c", "ending", "region-a", HostStatus.Terminating()))
    var half = List[Tag]()
    half.append(Tag(String(SCHEDULER_TAG), _SCHEDULER))
    fake.add_instance(_instance("half", Optional[String]("renamed"), "region-y", HostStatus.Active(), half^))
    return fake^


def _view(fake: FakeLambda) raises -> LambdaView[FakeLambda]:
    return LambdaView(Reader(fake.copy(), SchedulerId.new(_SCHEDULER)))


def _down() -> ApiError:
    return ApiError.Transport("down")


def test_the_instances_are_the_running_ones_of_the_scheduler_in_every_region() raises:
    var fake = _account()
    var view = _view(fake)
    assert_equal(view.cloud(), "lambda")
    var seen = view.instances()
    assert_equal(len(seen), 2)
    assert_equal(seen[0].id, "run-a")
    assert_equal(seen[1].id, "run-b")
    assert_equal(seen[1].region, "region-z")
    assert_true(seen[0].name.value().startswith("js-"))


def test_the_strays_are_the_half_marked_instances_priced_when_the_catalog_answers() raises:
    var fake = _account()
    var view = _view(fake)
    var strays = view.strays()
    assert_equal(len(strays), 1)
    assert_true(strays[0].kind == StrayKind.Instance)
    assert_equal(strays[0].id, "half")
    assert_equal(strays[0].region, "region-y")
    assert_equal(strays[0].cents_per_hour.value(), 75)

    fake.fail_next(Call.InstanceTypes, _down())
    assert_false(view.strays()[0].cents_per_hour)

    var strays_failed = False
    fake.fail_next(Call.ListInstances, _down())
    try:
        _ = view.strays()
    except e:
        strays_failed = True
    assert_true(strays_failed)
    var instances_failed = False
    fake.fail_next(Call.ListInstances, _down())
    try:
        _ = view.instances()
    except e:
        instances_failed = True
    assert_true(instances_failed)
    # Everything the view did was a read.
    assert_equal(fake.count(Call.Launch) + fake.count(Call.Terminate), 0)


def test_a_failure_of_the_list_is_worded_as_the_provider_words_it() raises:
    var fake = _account()
    var view = _view(fake)
    fake.fail_next(Call.ListInstances, _down())
    var said = String()
    try:
        _ = view.instances()
    except e:
        said = String(e)
    assert_equal(said, "cannot talk to the API: down")


def main() raises:
    test_the_instances_are_the_running_ones_of_the_scheduler_in_every_region()
    test_the_strays_are_the_half_marked_instances_priced_when_the_catalog_answers()
    test_a_failure_of_the_list_is_worded_as_the_provider_words_it()
    print("test_lambda_view: PASS")
