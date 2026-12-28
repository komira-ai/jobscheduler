# =============================================================================
# test_read.mojo: the read-only view: what it keeps of an account and what it
# cannot do.
#
# The port of crates/js-provider-lambdalabs/tests/offline/read.rs (the two
# tests). The view is a `Reader` over any `LambdaRead`; the account here is the
# in-memory `FakeLambda`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, Held, HostName, HostStatus, SchedulerId

from js_provider_lambdalabs import (
    ACQUIRE_TAG,
    ApiError,
    Architecture,
    Call,
    FakeLambda,
    Instance,
    InstanceId,
    InstanceTypeOffer,
    Reader,
    Region,
    SCHEDULER_TAG,
    Tag,
    Tagged,
)

comptime _SCHEDULER = "sched-one"


def _tag(key: String, value: String) -> Tag:
    return Tag(key, value)


def _row(id: String, name: Optional[String], status: HostStatus, var tags: List[Tag]) raises -> Instance:
    """An instance of the account with these tags and name, as `GET /instances` shows it."""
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


def _marks(scheduler: String, acquire: String, mut tags: List[Tag]) raises -> String:
    """The name of an instance launched by `scheduler` for `acquire`, and its
    two tags appended to `tags`."""
    var name = HostName.derive(SchedulerId.new(scheduler), AcquireId.new(acquire))
    tags.append(_tag(SCHEDULER_TAG, scheduler))
    tags.append(_tag(ACQUIRE_TAG, acquire))
    return name.as_str()


def _ids(held: List[Held]) -> List[String]:
    var out = List[String]()
    for h in held:
        out.append(h.id.as_str())
    return out^


def test_the_view_keeps_ours_and_suspects_in_every_region_and_nothing_else() raises:
    """The view keeps the scheduler's whole instances in every region, the
    half-marked ones as suspects, and neither another scheduler's nor a
    terminated one nor an unmarked one."""
    var fake = FakeLambda()
    var tags_a = List[Tag]()
    var name_a = _marks(_SCHEDULER, "a", tags_a)
    fake.add_instance(_row("ours-a", Optional[String](name_a), HostStatus.Active(), tags_a^))
    var tags_b = List[Tag]()
    var name_b = _marks(_SCHEDULER, "b", tags_b)
    var elsewhere = _row("ours-b", Optional[String](name_b), HostStatus.Booting(), tags_b^)
    elsewhere.region = "region-z"
    fake.add_instance(elsewhere^)
    var tags_c = List[Tag]()
    var name_c = _marks(_SCHEDULER, "c", tags_c)
    fake.add_instance(_row("done", Optional[String](name_c), HostStatus.Terminated(), tags_c^))
    var tags_d = List[Tag]()
    var name_d = _marks("other-sched", "d", tags_d)
    fake.add_instance(_row("theirs", Optional[String](name_d), HostStatus.Active(), tags_d^))
    var half = List[Tag]()
    half.append(_tag(SCHEDULER_TAG, _SCHEDULER))
    fake.add_instance(_row("half", Optional[String]("renamed"), HostStatus.Active(), half^))
    fake.add_instance(_row("plain", Optional[String](), HostStatus.Active(), List[Tag]()))

    var view = Reader(fake.copy(), SchedulerId.new(_SCHEDULER))
    var found = view.tagged()
    var ours = _ids(found.ours)
    assert_equal(len(ours), 2)
    assert_equal(ours[0], "ours-a")
    assert_equal(ours[1], "ours-b")
    assert_equal(found.ours[1].zone.value(), "region-z")
    assert_equal(found.ours[0].acquire, "a")
    assert_equal(found.ours[0].name.value(), name_a)
    assert_equal(found.ours[0].offer, "gpu_1x_h100_sxm5")
    assert_true(found.ours[1].status == HostStatus.Booting())
    var suspects = _ids(found.suspects)
    assert_equal(len(suspects), 1)
    assert_equal(suspects[0], "half")
    assert_equal(found.suspects[0].acquire, "")


def _offer(name: String, price: UInt64) -> InstanceTypeOffer:
    var regions = List[Region]()
    regions.append(Region("region-a", ""))
    return InstanceTypeOffer(
        name=name,
        description="",
        gpu_description="",
        price_cents_per_hour=price,
        vcpus=8,
        memory_gib=64,
        storage_gib=100,
        gpus=1,
        architecture=Architecture.X86_64(),
        regions=regions^,
    )


def test_a_failed_list_is_an_error_and_prices_come_by_type() raises:
    """A failed list is an error and never an empty view; the prices come by
    type name; a failed read of the types is an error too; reading is all the
    view did."""
    var fake = FakeLambda()
    var offers = List[InstanceTypeOffer]()
    offers.append(_offer("gpu_1x_h100_sxm5", UInt64(75)))
    offers.append(_offer("gpu_8x_h100_sxm5", UInt64(1200)))
    fake.set_offers(offers^)
    var view = Reader(fake.copy(), SchedulerId.new(_SCHEDULER))
    fake.fail_next(Call.ListInstances, ApiError.Transport("down"))
    var list_failed = Optional[ApiError]()
    try:
        _ = view.tagged()
    except e:
        list_failed = e^
    assert_true(Bool(list_failed))
    assert_true(list_failed.take() == ApiError.Transport("down"))
    var prices = view.prices()
    assert_equal(len(prices), 2)
    assert_equal(prices["gpu_1x_h100_sxm5"], UInt64(75))
    assert_equal(prices["gpu_8x_h100_sxm5"], UInt64(1200))
    fake.fail_next(Call.InstanceTypes, ApiError.Transport("down"))
    var types_failed = Optional[ApiError]()
    try:
        _ = view.prices()
    except e:
        types_failed = e^
    assert_true(Bool(types_failed))
    # Reading is all the view did.
    assert_equal(fake.count(Call.Terminate) + fake.count(Call.Launch), 0)


def test_an_empty_account_is_an_empty_view() raises:
    """An account with no instance has nothing ours and no suspect, and no
    price."""
    var fake = FakeLambda()
    var view = Reader(fake.copy(), SchedulerId.new(_SCHEDULER))
    var found = view.tagged()
    assert_equal(len(found.ours), 0)
    assert_equal(len(found.suspects), 0)
    assert_equal(len(view.prices()), 0)
    assert_equal(len(Tagged().ours), 0)


def main() raises:
    test_the_view_keeps_ours_and_suspects_in_every_region_and_nothing_else()
    test_a_failed_list_is_an_error_and_prices_come_by_type()
    test_an_empty_account_is_an_empty_view()
    print("test_read: PASS")
