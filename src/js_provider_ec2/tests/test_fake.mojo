# =============================================================================
# test_fake.mojo: the in-memory account's launch side: what a launch, a read and
# a terminate do to it, the Capacity Block purchases, and the failures a test can
# script.
#
# The port of the thirteen tests of crates/js-provider-ec2/tests/offline/fake.rs.
#
# The API these tests assume (js_provider_ec2/fake.mojo, api.mojo). `FakeEc2` is
# `Copyable` and `Movable`; a copy shares the account (an `ArcPointer` of the state
# behind a mutex), as `FakeLambda` does, so every method takes `self` and none
# returns the fake (Mojo has no chaining here):
#   FakeEc2()                              an account with nothing in it.
#   add_instance_type(self, var info: InstanceTypeInfo)
#   add_zone_offering(self, instance_type: String, zone: String)
#   add_on_demand_price(self, instance_type: String, usd_per_hour: String)
#   add_spot_price(self, instance_type: String, zone: String, usd_per_hour: String)
#   set_quota(self, family: QuotaFamily, purchase: PurchaseKind, quota: VcpuQuota)
#   add_block_offering(self, var offering: BlockOffering)
#   fail_next(self, action: Action, var error: ApiError)
#   fail_always(self, action: Action, var error: ApiError)
#   fail_next_call(self, var error: ApiError)
#   lose_after_next(self, action: Action, var error: ApiError)
#   fail_read_after_next_terminate(self, var error: ApiError)
#   paginate(self, size: Int)              a size under one is read as one.
#   fail_page(self, page: Int)
#   forget_client_tokens(self)
#   add_instance(self, var instance: Instance)
#   set_state(self, id: InstanceId, state: InstanceState)
#   remove_instance(self, id: InstanceId)
#   buy_blocks_as(self, var state: ReservationState)
#   set_reservation_state(self, id: CapacityReservationId, var state: ReservationState)
#   purchases(self) -> List[BlockPurchase]; reservations(self) ->
#     List[CapacityReservation]; instances(self) -> List[Instance];
#     run_requests(self) -> List[RunRequest]; launched(self) -> Int;
#     terminates(self) -> Int; actions(self) -> List[Action]; calls(self) ->
#     List[Call]; block_hours_asked(self) -> List[UInt32].
#   Call(action: Action, region: Region), Equatable.
# The port `Ec2Api` (the Rust method names, `raises ApiError`):
#   instance_types(self, region: Region) -> List[InstanceTypeInfo]
#   zone_offerings(self, region: Region) -> List[ZoneOffering]
#   on_demand_prices(self, region: Region) -> List[TypePrice]
#   spot_prices(self, region: Region) -> List[ZonePrice]
#   vcpu_quota(self, region: Region, family: QuotaFamily, purchase: PurchaseKind)
#     -> Optional[VcpuQuota]
#   capacity_block_offerings(self, region: Region, hours: UInt32) -> List[BlockOffering]
#   run_instances(self, request: RunRequest) -> List[InstanceId]
#   describe_instances(self, filter: DescribeFilter) -> List[Instance]
#   terminate_instances(self, ids: List[InstanceId])
#   purchase_capacity_block(self, request: BlockPurchase) -> CapacityReservation
#   capacity_reservations(self, tags: List[Tag]) -> List[CapacityReservation]
# The records (launch.mojo): CapacityReservation(id, state, end_unix_seconds: UInt64),
# BlockPurchase(offering: String, tags: List[Tag]), and every record is Equatable
# and Copyable.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, SchedulerId

from js_provider_ec2.api import Action
from js_provider_ec2.error import ApiError
from js_provider_ec2.fake import FakeEc2
from js_provider_ec2.launch import (
    BlockPurchase,
    CapacityReservationId,
    ClientToken,
    DescribeFilter,
    ImageId,
    Instance,
    InstanceId,
    InstanceState,
    LaunchPurchase,
    ReservationState,
    RunRequest,
    Tag,
    UserData,
)
from js_provider_ec2.model import BlockOffering, InstanceType, Region, Zone


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _tag(key: String, value: String) -> Tag:
    return Tag(key, value)


def _none() -> List[Tag]:
    return List[Tag]()


def _one(key: String, value: String) -> List[Tag]:
    var out = List[Tag]()
    out.append(Tag(key, value))
    return out^


def _two(k1: String, v1: String, k2: String, v2: String) -> List[Tag]:
    var out = _one(k1, v1)
    out.append(Tag(k2, v2))
    return out^


def _request(acquire: String, tags: List[Tag]) raises -> RunRequest:
    return RunRequest(
        image=ImageId.new("ami-0123456789abcdef0").value(),
        instance_type=InstanceType("m7.large"),
        zone=Zone("zone-a1"),
        purchase=LaunchPurchase.OnDemand(),
        user_data=UserData.new(_bytes("boot")),
        tags=tags.copy(),
        client_token=ClientToken.derive(AcquireId.new(acquire), SchedulerId.new("one")),
    )


def _foreign(id: String, tags: List[Tag]) raises -> Instance:
    return Instance(
        id=InstanceId.new(id).value(),
        state=InstanceState.Running,
        tags=tags.copy(),
        instance_type=InstanceType("c7.large"),
        zone=Zone("zone-a2"),
        image=ImageId.new("ami-0123456789abcdef1").value(),
    )


def _by_tags(tags: List[Tag]) -> DescribeFilter:
    return DescribeFilter.Tags(tags.copy())


def _launch(fake: FakeEc2, acquire: String) raises -> InstanceId:
    return fake.run_instances(_request(acquire, _one("k", "v")))[0].copy()


def _run_error(fake: FakeEc2, request: RunRequest) -> Optional[ApiError]:
    try:
        _ = fake.run_instances(request)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _read_error(fake: FakeEc2, filter: DescribeFilter) -> Optional[ApiError]:
    try:
        _ = fake.describe_instances(filter)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _terminate_error(fake: FakeEc2, ids: List[InstanceId]) -> Optional[ApiError]:
    try:
        fake.terminate_instances(ids)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _buy_error(fake: FakeEc2, request: BlockPurchase) -> Optional[ApiError]:
    try:
        _ = fake.purchase_capacity_block(request)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _reservations_error(fake: FakeEc2, tags: List[Tag]) -> Optional[ApiError]:
    try:
        _ = fake.capacity_reservations(tags)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _prices_error(fake: FakeEc2, region: Region) -> Optional[ApiError]:
    try:
        _ = fake.on_demand_prices(region)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _is(found: Optional[ApiError], want: ApiError) -> Bool:
    return Bool(found) and found.value() == want


def _ids(fake: FakeEc2, filter: DescribeFilter) raises -> List[String]:
    var out = List[String]()
    for row in fake.describe_instances(filter):
        out.append(String(row.id))
    return out^


def _read_count(fake: FakeEc2) raises -> Int:
    """The number of instances a read of everything answers, or -1 when the
    read fails as incomplete."""
    var found = _read_error(fake, _by_tags(_none()))
    if found:
        assert_true(found.value() == ApiError.Incomplete())
        return -1
    return len(fake.describe_instances(_by_tags(_none())))


def _states(fake: FakeEc2) -> List[InstanceState]:
    var out = List[InstanceState]()
    for row in fake.instances():
        out.append(row.state)
    return out^


def test_a_launch_creates_one_instance_and_a_repeated_token_creates_none() raises:
    """A launch creates one pending instance with the tags, type, zone and
    image of the request and a valid new id; a repeat of the client token
    answers the same id and creates nothing; a forgotten token launches again
    under a new id; and only launches that created an instance are counted and
    recorded. It catches a repeat that launches twice, or a fake that loses
    the request's fields."""
    var fake = FakeEc2()
    var first = _launch(fake, "a")
    var rows = fake.instances()
    assert_equal(len(rows), 1)
    assert_true(rows[0].id == first)
    assert_true(rows[0].state == InstanceState.Pending)
    assert_equal(len(rows[0].tags), 1)
    assert_true(rows[0].tags[0] == _tag("k", "v"))
    assert_true(rows[0].instance_type == InstanceType("m7.large"))
    assert_true(rows[0].zone == Zone("zone-a1"))
    assert_equal(rows[0].image.as_str(), "ami-0123456789abcdef0")
    assert_equal(first.as_str().byte_length(), 19)
    assert_true(_launch(fake, "a") == first)
    assert_equal(fake.launched(), 1)
    var recorded = fake.run_requests()
    assert_equal(len(recorded), 1)
    assert_true(recorded[0] == _request("a", _one("k", "v")))
    fake.forget_client_tokens()
    var again = _launch(fake, "a")
    assert_true(again != first)
    assert_equal(fake.launched(), 2)
    assert_equal(len(fake.instances()), 2)
    var actions = fake.actions()
    assert_equal(len(actions), 3)
    for action in actions:
        assert_true(action == Action.RunInstances())
    assert_equal(len(fake.calls()), 0)


def test_a_launch_can_fail_before_or_lose_its_answer_after() raises:
    """A failure scripted before a launch leaves nothing behind and is spent
    by one call; an answer lost after a launch leaves the instance and still
    answers the error; the retry of a lost launch finds its instance by the
    client token. It catches a failed launch that lands, a lost answer that
    does not land, or a retry that launches again."""
    var fake = FakeEc2()
    fake.fail_next(Action.RunInstances(), ApiError.Timeout())
    assert_true(_is(_run_error(fake, _request("a", _none())), ApiError.Timeout()))
    assert_equal(fake.launched(), 0)
    assert_equal(len(fake.instances()), 0)
    fake.lose_after_next(Action.RunInstances(), ApiError.Timeout())
    assert_true(_is(_run_error(fake, _request("a", _none())), ApiError.Timeout()))
    assert_equal(fake.launched(), 1)
    assert_equal(len(fake.instances()), 1)
    var found = fake.run_instances(_request("a", _none()))
    assert_equal(len(found), 1)
    assert_true(found[0] == fake.instances()[0].id)
    assert_equal(fake.launched(), 1)


def test_the_next_call_of_any_kind_can_be_failed() raises:
    """`fail_next_call` fails whichever call comes next, a read or a launch,
    and only that one; several queue in order; and the call it failed did
    nothing. It catches a failure bound to one action, a failure that is not
    spent, or a failed launch that still lands."""
    var fake = FakeEc2()
    fake.fail_next_call(ApiError.Timeout())
    fake.fail_next_call(ApiError.Incomplete())
    assert_true(_is(_read_error(fake, _by_tags(_none())), ApiError.Timeout()))
    assert_true(_is(_run_error(fake, _request("a", _none())), ApiError.Incomplete()))
    assert_equal(fake.launched(), 0)
    assert_equal(len(fake.describe_instances(_by_tags(_none()))), 0)
    var actions = fake.actions()
    assert_equal(len(actions), 3)
    assert_true(actions[0] == Action.DescribeInstances())
    assert_true(actions[1] == Action.RunInstances())
    assert_true(actions[2] == Action.DescribeInstances())


def test_a_lost_answer_applies_to_reads_too() raises:
    """A lost answer works for a read of the catalog and for a read of
    instances as well: the error comes once and the next call answers. It
    catches a lost answer that only a launch honours."""
    var fake = FakeEc2()
    var region = Region.new("region-a")
    fake.lose_after_next(Action.GetProducts(), ApiError.Timeout())
    assert_true(_is(_prices_error(fake, region), ApiError.Timeout()))
    assert_equal(len(fake.on_demand_prices(region)), 0)
    fake.lose_after_next(Action.DescribeInstances(), ApiError.Timeout())
    assert_true(_is(_read_error(fake, _by_tags(_none())), ApiError.Timeout()))
    assert_equal(len(fake.describe_instances(_by_tags(_none()))), 0)
    assert_equal(len(fake.calls()), 2)
    assert_equal(len(fake.actions()), 4)


def test_a_read_by_tags_answers_every_instance_with_all_of_them() raises:
    """A read by tags answers the instances that carry every tag asked for,
    in order, of any state (a terminated one included) and of any launcher,
    and none when one tag is missing or has another value; a read with no tag
    answers all. It catches a filter that matches any tag, or skips a
    terminated instance."""
    var fake = FakeEc2()
    var mine = _launch(fake, "a")
    fake.add_instance(_foreign("i-0123456789abcdef9", _two("k", "v", "x", "y")))
    fake.add_instance(_foreign("i-0123456789abcdef8", _one("x", "y")))
    fake.set_state(mine, InstanceState.Terminated)
    var both = _ids(fake, _by_tags(_one("k", "v")))
    assert_equal(len(both), 2)
    assert_equal(both[0], String(mine))
    assert_equal(both[1], "i-0123456789abcdef9")
    assert_equal(len(_ids(fake, _by_tags(_two("k", "v", "x", "y")))), 1)
    assert_equal(len(_ids(fake, _by_tags(_one("k", "other")))), 0)
    assert_equal(len(_ids(fake, _by_tags(_none()))), 3)
    assert_equal(fake.launched(), 1)


def test_a_read_by_ids_fails_not_found_for_an_instance_not_held() raises:
    """A read by ids answers the instances held, and fails with the cloud's
    not-found code when any id is not held, one removed from the cloud
    included. It catches a short answer in place of the not-found error."""
    var fake = FakeEc2()
    var one = _launch(fake, "a")
    var two = _launch(fake, "b")
    var only_one = List[InstanceId]()
    only_one.append(one.copy())
    var rows = fake.describe_instances(DescribeFilter.Ids(only_one^))
    assert_equal(len(rows), 1)
    assert_true(rows[0].id == one)
    var reversed = List[InstanceId]()
    reversed.append(two.copy())
    reversed.append(one.copy())
    assert_equal(len(fake.describe_instances(DescribeFilter.Ids(reversed^))), 2)
    fake.remove_instance(two)
    var missing = List[InstanceId]()
    missing.append(one.copy())
    missing.append(two.copy())
    var error = _read_error(fake, DescribeFilter.Ids(missing^))
    assert_true(Bool(error))
    assert_true(error.value().is_not_found())
    assert_equal(len(fake.instances()), 1)


def test_a_terminate_takes_effect_unless_it_fails_before_or_names_an_unknown_id() raises:
    """A terminate moves the instances to shutting-down and counts one call;
    an unknown id fails not-found and changes and counts nothing even beside
    a known id; a terminate that failed before it was sent is not counted; one
    whose answer was lost took effect and is. It catches a partial terminate,
    or a count that includes a call that never landed."""
    var fake = FakeEc2()
    var one = _launch(fake, "a")
    var two = _launch(fake, "b")
    var unknown = InstanceId.new("i-0123456789abcdef7").value()
    var mixed = List[InstanceId]()
    mixed.append(one.copy())
    mixed.append(unknown^)
    var error = _terminate_error(fake, mixed)
    assert_true(Bool(error))
    assert_true(error.value().is_not_found())
    assert_equal(fake.terminates(), 0)
    assert_true(fake.instances()[0].state == InstanceState.Pending)
    var just_one = List[InstanceId]()
    just_one.append(one.copy())
    fake.fail_next(Action.TerminateInstances(), ApiError.Timeout())
    assert_true(_is(_terminate_error(fake, just_one), ApiError.Timeout()))
    assert_equal(fake.terminates(), 0)
    assert_true(fake.instances()[0].state == InstanceState.Pending)
    fake.terminate_instances(just_one)
    assert_equal(fake.terminates(), 1)
    assert_true(fake.instances()[0].state == InstanceState.ShuttingDown)
    assert_true(fake.instances()[1].state == InstanceState.Pending)
    fake.lose_after_next(Action.TerminateInstances(), ApiError.Timeout())
    var just_two = List[InstanceId]()
    just_two.append(two.copy())
    assert_true(_is(_terminate_error(fake, just_two), ApiError.Timeout()))
    assert_equal(fake.terminates(), 2)
    assert_true(fake.instances()[1].state == InstanceState.ShuttingDown)


def test_set_state_changes_only_the_instance_named() raises:
    """`set_state` changes the instance named and no other, and does nothing
    for an id the fake does not hold. It catches a state set on every
    instance, or a panic on an unknown id."""
    var fake = FakeEc2()
    var one = _launch(fake, "a")
    var two = _launch(fake, "b")
    fake.set_state(one, InstanceState.Running)
    fake.set_state(InstanceId.new("i-0123456789abcdef7").value(), InstanceState.Stopped)
    var states = _states(fake)
    assert_equal(len(states), 2)
    assert_true(states[0] == InstanceState.Running)
    assert_true(states[1] == InstanceState.Pending)
    assert_true(fake.instances()[1].id == two)


def test_a_read_after_the_next_terminate_can_be_failed() raises:
    """A read failing after the next terminate lets reads before the
    terminate answer, fails the first read after it, and only that one; a
    second terminate with nothing queued arms nothing. It catches a failure
    that fires early, that repeats, or that is armed by every terminate."""
    var fake = FakeEc2()
    var one = _launch(fake, "a")
    var ids = List[InstanceId]()
    ids.append(one.copy())
    fake.fail_read_after_next_terminate(ApiError.Timeout())
    assert_false(Bool(_read_error(fake, _by_tags(_none()))))
    fake.terminate_instances(ids)
    assert_true(_is(_read_error(fake, _by_tags(_none())), ApiError.Timeout()))
    assert_false(Bool(_read_error(fake, _by_tags(_none()))))
    fake.terminate_instances(ids)
    assert_false(Bool(_read_error(fake, _by_tags(_none()))))


def test_a_failed_page_fails_the_whole_read() raises:
    """A page failure fails the whole read with an incomplete answer, never a
    short list: the page must exist in the walk (the third of three, the fifth
    of five with a page size of zero read as one, the first of an unpaginated
    walk), a page past the walk or before the first fails nothing, and one
    scripted failure fails one walk. It catches a short list in place of the
    incomplete error."""
    var fake = FakeEc2()
    var acquires: List[String] = ["a", "b", "c", "d", "e"]
    for acquire in acquires:
        _ = _launch(fake, acquire)
    fake.fail_page(1)
    assert_equal(_read_count(fake), -1)
    fake.fail_page(2)
    assert_equal(_read_count(fake), 5)
    fake.paginate(2)
    fake.fail_page(4)
    assert_equal(_read_count(fake), 5)
    fake.fail_page(0)
    assert_equal(_read_count(fake), 5)
    fake.fail_page(3)
    assert_equal(_read_count(fake), -1)
    assert_equal(_read_count(fake), 5)
    fake.paginate(0)
    fake.fail_page(5)
    assert_equal(_read_count(fake), -1)
    assert_equal(_read_count(fake), 5)


def test_an_empty_read_is_one_page() raises:
    """An empty account is read in one page, so a page failure of the first
    page fails it, and a read that follows it answers an empty list. It
    catches an empty walk of no page at all."""
    var fake = FakeEc2()
    fake.paginate(3)
    fake.fail_page(1)
    assert_true(_is(_read_error(fake, _by_tags(_none())), ApiError.Incomplete()))
    assert_equal(len(fake.describe_instances(_by_tags(_none()))), 0)


def _offering(start_unix_seconds: UInt64, duration_minutes: UInt64) -> BlockOffering:
    return BlockOffering(
        id="cb-0123456789abcdef0",
        instance_type=InstanceType("p5.48xlarge"),
        zone=Zone("zone-a1"),
        instance_count=1,
        start_unix_seconds=start_unix_seconds,
        duration_minutes=duration_minutes,
        upfront_fee="1.00",
        currency="USD",
    )


def _purchase(tags: List[Tag]) -> BlockPurchase:
    return BlockPurchase(offering="cb-0123456789abcdef0", tags=tags.copy())


def test_a_purchase_makes_a_reservation_that_ends_with_the_block() raises:
    """A purchase of an offered block makes a reservation with a new id,
    lasting from the offering's start for its length, active unless purchases
    are set to another state; it is recorded in order with its tags; a repeat
    buys another; and a purchase of an offering the account does not offer is
    refused with `InvalidParameterValue` and records nothing. It catches an end
    time in the wrong unit, a repeat that reuses the reservation, or a
    purchase of an unknown offering that succeeds."""
    var fake = FakeEc2()
    fake.add_block_offering(_offering(1000, 2))
    var buy = _purchase(_one("k", "v"))
    var first = fake.purchase_capacity_block(buy)
    assert_true(first.state == ReservationState.Active())
    assert_equal(first.end_unix_seconds, UInt64(1120))
    fake.buy_blocks_as(ReservationState.Scheduled())
    var second = fake.purchase_capacity_block(buy)
    assert_true(first.id != second.id)
    assert_true(second.state == ReservationState.Scheduled())
    var held = fake.reservations()
    assert_equal(len(held), 2)
    assert_true(held[0] == first)
    assert_true(held[1] == second)
    var bought = fake.purchases()
    assert_equal(len(bought), 2)
    assert_true(bought[0] == buy)
    assert_true(bought[1] == buy)
    var unknown = BlockPurchase(offering="cb-0000000000000000f", tags=_none())
    assert_true(_is(_buy_error(fake, unknown), ApiError.answered("InvalidParameterValue")))
    assert_equal(len(fake.purchases()), 2)


def test_reservations_are_read_by_tags_and_failures_are_scripted() raises:
    """A read of reservations answers those that carry every tag asked for,
    all of them for no tags; a state set by id shows in the next read and an
    unknown id changes nothing; a scripted failure of either call is answered
    before it takes effect while a lost answer to a purchase leaves the
    reservation made. It catches a tag filter that matches any tag, a state
    set on the wrong reservation, or a failure that lands."""
    var fake = FakeEc2()
    fake.add_block_offering(_offering(0, 60))
    var one = fake.purchase_capacity_block(_purchase(_two("a", "1", "b", "2")))
    var two = fake.purchase_capacity_block(_purchase(_one("a", "2")))
    var by_one = fake.capacity_reservations(_one("a", "1"))
    assert_equal(len(by_one), 1)
    assert_true(by_one[0] == one)
    assert_equal(len(fake.capacity_reservations(_two("a", "1", "a", "2"))), 0)
    var all = fake.capacity_reservations(_none())
    assert_equal(len(all), 2)
    assert_true(all[0] == one)
    assert_true(all[1] == two)

    fake.set_reservation_state(two.id, ReservationState.Expired())
    fake.set_reservation_state(CapacityReservationId.new("cr-0000000000000ffff").value(), ReservationState.Failed())
    var held = fake.reservations()
    assert_equal(len(held), 2)
    assert_true(held[0].state == ReservationState.Active())
    assert_true(held[1].state == ReservationState.Expired())

    fake.fail_next(Action.DescribeCapacityReservations(), ApiError.Timeout())
    assert_true(_is(_reservations_error(fake, _none()), ApiError.Timeout()))
    fake.fail_next(Action.PurchaseCapacityBlock(), ApiError.Timeout())
    assert_true(_is(_buy_error(fake, _purchase(_none())), ApiError.Timeout()))
    assert_equal(len(fake.reservations()), 2)
    fake.lose_after_next(Action.PurchaseCapacityBlock(), ApiError.Timeout())
    assert_true(_is(_buy_error(fake, _purchase(_none())), ApiError.Timeout()))
    assert_equal(len(fake.reservations()), 3)


def main() raises:
    test_a_launch_creates_one_instance_and_a_repeated_token_creates_none()
    test_a_launch_can_fail_before_or_lose_its_answer_after()
    test_the_next_call_of_any_kind_can_be_failed()
    test_a_lost_answer_applies_to_reads_too()
    test_a_read_by_tags_answers_every_instance_with_all_of_them()
    test_a_read_by_ids_fails_not_found_for_an_instance_not_held()
    test_a_terminate_takes_effect_unless_it_fails_before_or_names_an_unknown_id()
    test_set_state_changes_only_the_instance_named()
    test_a_read_after_the_next_terminate_can_be_failed()
    test_a_failed_page_fails_the_whole_read()
    test_an_empty_read_is_one_page()
    test_a_purchase_makes_a_reservation_that_ends_with_the_block()
    test_reservations_are_read_by_tags_and_failures_are_scripted()
    print("test_fake: PASS")
