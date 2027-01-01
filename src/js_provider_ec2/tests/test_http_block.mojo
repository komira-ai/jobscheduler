# =============================================================================
# test_http_block.mojo: the Capacity Block calls of the real client over the
# scripted transport: `PurchaseCapacityBlock`, `DescribeCapacityReservations`
# and a `RunInstances` into a block, the request each makes and the records each
# answer is read into.
#
# The port of the six tests of crates/js-provider-ec2/tests/http/block.rs. The
# API these tests assume is that of test_http_wire.mojo (the support module
# js_provider_ec2.script and HttpEc2) and of the records as test_fake.mojo and
# test_ids.mojo state them: CapacityReservation(id, state, end_unix_seconds),
# BlockPurchase(offering, tags), CapacityReservationId.new(text) ->
# Optional[CapacityReservationId], ReservationState (Scheduled(), Active(),
# Expired(), Other(text)), all Equatable.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from aws_core import CredentialHttpRequest

from js_elastic import AcquireId, SchedulerId

from js_provider_ec2.error import ApiError
from js_provider_ec2.http_api import EC2_API_VERSION
from js_provider_ec2.launch import (
    BlockPurchase,
    CapacityReservation,
    CapacityReservationId,
    ClientToken,
    ImageId,
    LaunchPurchase,
    ReservationState,
    RunRequest,
    Tag,
    UserData,
)
from js_provider_ec2.model import InstanceType, Zone
from js_provider_ec2.script import (
    REGION,
    Answer,
    client,
    form,
    has_param,
    param_is,
    url_of,
    xml,
)

comptime _RESERVATION: String = "cr-0123456789abcdef0"
comptime _NAME: String = (
    "CapacityReservationSpecification.CapacityReservationTarget.CapacityReservationId"
)
# The start of the fixed clock's day, 2026-11-05 00:00:00 UTC.
comptime _DAY: UInt64 = 1_793_836_800


def _answers(*items: Answer) -> List[Answer]:
    var out = List[Answer]()
    for item in items:
        out.append(item.copy())
    return out^


def _tag(key: String, value: String) -> Tag:
    return Tag(key, value)


def _reservation_id() raises -> CapacityReservationId:
    return CapacityReservationId.new(_RESERVATION).value()


def _fields(id: String, state: String, end: String) -> String:
    """The `capacityReservation` fields of an answer, with `id`, `state` and
    `end` as given."""
    return (
        "<capacityReservationId>"
        + id
        + "</capacityReservationId><instanceType>p5.48xlarge</instanceType><state>"
        + state
        + "</state><startDate>2026-11-05T00:00:00.000Z</startDate><endDate>"
        + end
        + "</endDate>"
    )


def _purchase_answer(inner: String) -> String:
    return xml("PurchaseCapacityBlockResponse", "<capacityReservation>" + inner + "</capacityReservation>")


def _described(items: List[String], next: String) -> String:
    var rows = String("")
    for inner in items:
        rows += "<item>" + inner + "</item>"
    return xml(
        "DescribeCapacityReservationsResponse",
        "<capacityReservationSet>" + rows + "</capacityReservationSet>" + next,
    )


def _buy(var tags: List[Tag]) -> BlockPurchase:
    return BlockPurchase(offering="cb-0123456789abcdef0", tags=tags^)


def _same_form(request: CredentialHttpRequest, names: List[String], values: List[String]) raises:
    """The form of `request` holds exactly the pairs `names` and `values`, in
    any order."""
    var pairs = form(request)
    assert_equal(len(pairs), len(names))
    for i in range(len(names)):
        var found = False
        for pair in pairs:
            if pair.key == names[i] and pair.value == values[i]:
                found = True
        assert_true(found, names[i] + "=" + values[i])


def _purchase_error(answer: Answer) raises -> Optional[ApiError]:
    var c = client(_answers(answer))
    try:
        _ = c.api.purchase_capacity_block(_buy(List[Tag]()))
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def test_a_purchase_is_one_purchase_capacity_block_with_its_tags() raises:
    """A purchase sends one `PurchaseCapacityBlock` with the offering, the Linux
    platform and every tag under the capacity reservation resource type, and no
    client token, and reads the reservation it answers: its id, its state as
    spelled and its end in seconds since the epoch. It catches a purchase that
    leaves a tag off or tags the wrong resource."""
    var c = client(_answers(Answer.ok(_purchase_answer(_fields(_RESERVATION, "scheduled", "2026-11-06T00:00:00.000Z")))))
    var tags = List[Tag]()
    tags.append(_tag("js-scheduler", "scheduler-1"))
    tags.append(_tag("js-acquire-id", "a b&c"))
    var bought = c.api.purchase_capacity_block(_buy(tags^))
    assert_true(bought == CapacityReservation(_reservation_id(), ReservationState.Scheduled(), _DAY + 86_400))
    var sent = c.script.sent()
    assert_equal(len(sent), 1)
    assert_equal(url_of(sent[0]), "https://ec2." + REGION + ".amazonaws.com/")
    var names: List[String] = [
        "Action",
        "CapacityBlockOfferingId",
        "InstancePlatform",
        "TagSpecification.1.ResourceType",
        "TagSpecification.1.Tag.1.Key",
        "TagSpecification.1.Tag.1.Value",
        "TagSpecification.1.Tag.2.Key",
        "TagSpecification.1.Tag.2.Value",
        "Version",
    ]
    var values: List[String] = [
        "PurchaseCapacityBlock",
        "cb-0123456789abcdef0",
        "Linux/UNIX",
        "capacity-reservation",
        "js-scheduler",
        "scheduler-1",
        "js-acquire-id",
        "a b&c",
        EC2_API_VERSION,
    ]
    _same_form(sent[0], names, values)
    assert_false(has_param(sent[0], "ClientToken"))


def test_a_purchase_answer_that_cannot_be_read_says_which_field() raises:
    """A purchase answer is read field by field with the exact words of what is
    wrong: no reservation, no id, an id that is not a reservation id, no state,
    no end and an end that is not a time; and a state this release does not know
    is read as it is spelled."""
    var end = String("2026-11-06T00:00:00Z")
    var bodies = List[String]()
    bodies.append(xml("PurchaseCapacityBlockResponse", ""))
    bodies.append(_purchase_answer(_fields("", "active", end)))
    bodies.append(_purchase_answer(_fields("i-0123456789abcdef0", "active", end)))
    bodies.append(_purchase_answer(_fields(_RESERVATION, "", end)))
    bodies.append(_purchase_answer(_fields(_RESERVATION, "active", "")))
    bodies.append(_purchase_answer(_fields(_RESERVATION, "active", "tomorrow")))
    var words: List[String] = [
        "capacityReservation is missing",
        "capacityReservationId is missing",
        "capacityReservationId is not a capacity reservation id",
        "state is missing",
        "endDate is missing",
        "endDate is not a time since the epoch",
    ]
    for i in range(len(words)):
        var found = _purchase_error(Answer.ok(bodies[i]))
        assert_true(Bool(found), words[i])
        assert_true(found.value() == ApiError.Unreadable(words[i]), words[i])
    var c = client(_answers(Answer.ok(_purchase_answer(_fields(_RESERVATION, "brand-new", end)))))
    var odd = c.api.purchase_capacity_block(_buy(List[Tag]()))
    assert_true(odd.state == ReservationState.Other("brand-new"))


def test_a_refused_purchase_is_the_cloud_code() raises:
    """A purchase the cloud refuses is the cloud's error code without its
    message."""
    var body = String(
        "<Response><Errors><Error><Code>Unsupported</Code>"
        "<Message>no block for tag secret-tag</Message></Error></Errors>"
        "<RequestID>0000</RequestID></Response>"
    )
    var found = _purchase_error(Answer.status(400, body))
    assert_true(found.value() == ApiError.answered("Unsupported"))
    assert_false(String(found.value()).find("secret-tag").or_else(-1) >= 0)


def test_a_reservation_read_filters_by_tag_and_walks_the_pages() raises:
    """A read of reservations by tags sends `DescribeCapacityReservations` with
    one name and value filter per tag and the page size, reads every item of
    every page in order (the second request carries the token of the first
    answer), and sends no filter for no tags."""
    var first = _fields(_RESERVATION, "active", "2026-11-06T00:00:00Z")
    var second = _fields("cr-0123456789abcdef1", "expired", "2026-11-07T00:00:00Z")
    var c = client(
        _answers(
            Answer.ok(_described([first], "<nextToken>page-2</nextToken>")),
            Answer.ok(_described([second], "")),
        )
    )
    var tags = List[Tag]()
    tags.append(_tag("js-scheduler", "s 1"))
    tags.append(_tag("js-acquire-id", "a1"))
    var read = c.api.capacity_reservations(tags)
    assert_equal(len(read), 2)
    assert_true(read[0] == CapacityReservation(_reservation_id(), ReservationState.Active(), _DAY + 86_400))
    assert_true(
        read[1]
        == CapacityReservation(
            CapacityReservationId.new("cr-0123456789abcdef1").value(),
            ReservationState.Expired(),
            _DAY + 2 * 86_400,
        )
    )
    var sent = c.script.sent()
    assert_equal(len(sent), 2)
    var names: List[String] = [
        "Action",
        "Version",
        "MaxResults",
        "Filter.1.Name",
        "Filter.1.Value.1",
        "Filter.2.Name",
        "Filter.2.Value.1",
    ]
    var values: List[String] = [
        "DescribeCapacityReservations",
        EC2_API_VERSION,
        "500",
        "tag:js-scheduler",
        "s 1",
        "tag:js-acquire-id",
        "a1",
    ]
    _same_form(sent[0], names, values)
    assert_true(param_is(sent[1], "NextToken", "page-2"))
    names.append("NextToken")
    values.append("page-2")
    _same_form(sent[1], names, values)

    var empty = client(_answers(Answer.ok(_described(List[String](), ""))))
    assert_equal(len(empty.api.capacity_reservations(List[Tag]())), 0)
    assert_false(has_param(empty.script.sent()[0], "Filter.1.Name"))


def test_a_reservation_list_with_an_unreadable_item_fails() raises:
    """An item of a reservation list is read with the same words as a purchase:
    an unreadable id fails the whole read."""
    var bad = _fields("not-an-id", "active", "2026-11-06T00:00:00Z")
    var c = client(_answers(Answer.ok(_described([bad], ""))))
    var failed = Optional[ApiError]()
    try:
        _ = c.api.capacity_reservations(List[Tag]())
    except e:
        failed = e^
    assert_true(failed.value() == ApiError.Unreadable("capacityReservationId is not a capacity reservation id"))


def _run(var purchase: LaunchPurchase) raises -> RunRequest:
    return RunRequest(
        image=ImageId.new("ami-0123456789abcdef0").value(),
        instance_type=InstanceType("p5.48xlarge"),
        zone=Zone("zone-a1"),
        purchase=purchase^,
        user_data=UserData.new(List[UInt8]()),
        tags=List[Tag](),
        client_token=ClientToken.derive(AcquireId.new("acquire-1"), SchedulerId.new("scheduler-1")),
    )


def test_a_launch_into_a_block_names_the_market_and_the_reservation() raises:
    """A launch into a block names the capacity-block market type and the
    reservation as the target, and the other purchases name neither. It catches a
    launch into a block that is bought as on demand."""
    var reply = xml(
        "RunInstancesResponse",
        "<instancesSet><item><instanceId>i-0123456789abcdef0</instanceId></item></instancesSet>",
    )
    var c = client(_answers(Answer.ok(reply)))
    var ids = c.api.run_instances(_run(LaunchPurchase.CapacityBlock(_reservation_id())))
    assert_equal(len(ids), 1)
    assert_equal(ids[0].as_str(), "i-0123456789abcdef0")
    var sent = c.script.sent()
    assert_true(param_is(sent[0], "InstanceMarketOptions.MarketType", "capacity-block"))
    assert_true(param_is(sent[0], _NAME, _RESERVATION))

    var on_demand = client(_answers(Answer.ok(reply)))
    _ = on_demand.api.run_instances(_run(LaunchPurchase.OnDemand()))
    var plain = on_demand.script.sent()[0].copy()
    assert_false(has_param(plain, "InstanceMarketOptions.MarketType"))
    assert_false(has_param(plain, _NAME))


def main() raises:
    test_a_purchase_is_one_purchase_capacity_block_with_its_tags()
    test_a_purchase_answer_that_cannot_be_read_says_which_field()
    test_a_refused_purchase_is_the_cloud_code()
    test_a_reservation_read_filters_by_tag_and_walks_the_pages()
    test_a_reservation_list_with_an_unreadable_item_fails()
    test_a_launch_into_a_block_names_the_market_and_the_reservation()
    print("test_http_block: PASS")
