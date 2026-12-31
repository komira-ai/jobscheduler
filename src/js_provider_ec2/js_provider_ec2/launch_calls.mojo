# =============================================================================
# launch_calls.mojo: the launch side over EC2: `RunInstances`,
# `DescribeInstances`, `TerminateInstances`, `PurchaseCapacityBlock` and
# `DescribeCapacityReservations`. The cloud's XML is read into the records of
# `launch.mojo`.
#
# The port of `http/launch_calls.rs` of the Rust crate js-provider-ec2.
# =============================================================================

from aws_core import AwsClock, AwsHttpTransport
from encoding import base64_encode
from xml import XmlNode

from .catalog_calls import unix_seconds
from .error import ApiError
from .exchange import Exchange, Form, Pager, next_token
from .launch import (
    BlockPurchase,
    CapacityReservation,
    CapacityReservationId,
    DescribeFilter,
    ImageId,
    Instance,
    InstanceId,
    InstanceState,
    ReservationState,
    RunRequest,
    Tag,
)
from .model import InstanceType, Zone
from .reading import at, items, required, text_at, unreadable

# The page size asked of `DescribeInstances` by tag (it may not be given with
# ids).
comptime _INSTANCES_PAGE: StaticString = "500"

# The page size asked of `DescribeCapacityReservations`.
comptime _RESERVATIONS_PAGE: StaticString = "500"


def _instance_id(text: String) raises ApiError -> InstanceId:
    """The instance id `text`."""
    var id = InstanceId.new(text)
    if not id:
        raise unreadable("instanceId is not an instance id")
    return id.take()


def _reservation(item: XmlNode) raises ApiError -> CapacityReservation:
    """The reservation a `capacityReservation` element, or an `item` of
    `capacityReservationSet`, describes. An unknown state is read as it is
    spelled."""
    var id = CapacityReservationId.new(required(item, "capacityReservationId"))
    if not id:
        raise unreadable("capacityReservationId is not a capacity reservation id")
    var state = ReservationState.parse(required(item, "state"))
    var end = unix_seconds(required(item, "endDate"), "endDate")
    return CapacityReservation(id.take(), state^, end)


def _tag(item: XmlNode) raises ApiError -> Tag:
    """The tag an `item` of `tagSet` holds. A tag with no value has an empty
    one."""
    var key = required(item, "key")
    var value = text_at(item, "value")
    if not value:
        return Tag(key, String())
    return Tag(key, value.take())


def _instance(item: XmlNode) raises ApiError -> Instance:
    """The instance an `item` of `instancesSet` describes."""
    var id = _instance_id(required(item, "instanceId"))
    var state = InstanceState.parse(required(item, "instanceState/name"))
    if not state:
        raise unreadable("instanceState/name is not a state")
    var tags = List[Tag]()
    for each in items(item, "tagSet"):
        tags.append(_tag(each))
    var kind = InstanceType(required(item, "instanceType"))
    var zone = Zone(required(item, "placement/availabilityZone"))
    var image = ImageId.new(required(item, "imageId"))
    if not image:
        raise unreadable("imageId is not an image id")
    return Instance(id^, state.take(), tags^, kind^, zone^, image.take())


def _numbered(prefix: String, n: Int, suffix: String) -> String:
    return prefix + String(n) + suffix


def _tag_specification(mut form: Form, tags: List[Tag]):
    """The tags of a tag specification of the form."""
    for i in range(len(tags)):
        form.add(_numbered("TagSpecification.1.Tag.", i + 1, ".Key"), tags[i].key)
        form.add(_numbered("TagSpecification.1.Tag.", i + 1, ".Value"), tags[i].value)


def _tag_filters(mut form: Form, tags: List[Tag]):
    """A filter of the form for each tag."""
    for i in range(len(tags)):
        form.add(_numbered("Filter.", i + 1, ".Name"), "tag:" + tags[i].key)
        form.add(_numbered("Filter.", i + 1, ".Value.1"), tags[i].value)


def launch[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](ex: Exchange[X, K], request: RunRequest) raises ApiError -> List[InstanceId]:
    """`RunInstances` for one instance: the ids the answer names. The user data
    is sent in base64 and only when there is some."""
    var form = Form("RunInstances")
    form.add("ImageId", request.image.as_str())
    form.add("InstanceType", request.instance_type.as_str())
    form.add("MinCount", "1")
    form.add("MaxCount", "1")
    form.add("Placement.AvailabilityZone", request.zone.as_str())
    form.add("ClientToken", request.client_token.as_str())
    form.add("TagSpecification.1.ResourceType", "instance")
    _tag_specification(form, request.tags)
    if not request.user_data.is_empty():
        form.add("UserData", base64_encode(Span(request.user_data.expose())))
    if request.purchase.is_spot():
        form.add("InstanceMarketOptions.MarketType", "spot")
    elif request.purchase.is_capacity_block():
        form.add("InstanceMarketOptions.MarketType", "capacity-block")
        form.add(
            "CapacityReservationSpecification.CapacityReservationTarget.CapacityReservationId",
            request.purchase.reservation.value().as_str(),
        )
    var answer = ex.query(ex.region.as_str(), form)
    var ids = List[InstanceId]()
    for item in items(answer, "instancesSet"):
        ids.append(_instance_id(required(item, "instanceId")))
    return ids^


def read_instances[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](ex: Exchange[X, K], filter: DescribeFilter) raises ApiError -> List[Instance]:
    """`DescribeInstances` for the instances `filter` selects, every page."""
    var base = Form("DescribeInstances")
    if filter.by_ids:
        for i in range(len(filter.ids)):
            base.add(_numbered("InstanceId.", i + 1, ""), filter.ids[i].as_str())
    else:
        base.add("MaxResults", String(_INSTANCES_PAGE))
        _tag_filters(base, filter.tags)
    var rows = List[Instance]()
    var pager = Pager()
    while True:
        var form = base.copy()
        form.add_if("NextToken", pager.token.copy())
        var answer = ex.query(ex.region.as_str(), form)
        for reservation in items(answer, "reservationSet"):
            for item in items(reservation, "instancesSet"):
                rows.append(_instance(item))
        if not pager.next(next_token(answer)):
            break
    return rows^


def purchase_block[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](ex: Exchange[X, K], request: BlockPurchase) raises ApiError -> CapacityReservation:
    """`PurchaseCapacityBlock` for a Linux block, tagged as the request says:
    the reservation the answer holds. The call has no client token."""
    var form = Form("PurchaseCapacityBlock")
    form.add("CapacityBlockOfferingId", request.offering)
    form.add("InstancePlatform", "Linux/UNIX")
    form.add("TagSpecification.1.ResourceType", "capacity-reservation")
    _tag_specification(form, request.tags)
    var answer = ex.query(ex.region.as_str(), form)
    var reserved = at(answer, "capacityReservation")
    if not reserved:
        raise unreadable("capacityReservation is missing")
    return _reservation(reserved.value())


def read_reservations[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](ex: Exchange[X, K], tags: List[Tag]) raises ApiError -> List[CapacityReservation]:
    """`DescribeCapacityReservations` for the reservations that carry `tags`,
    every page."""
    var base = Form("DescribeCapacityReservations")
    base.add("MaxResults", String(_RESERVATIONS_PAGE))
    _tag_filters(base, tags)
    var rows = List[CapacityReservation]()
    var pager = Pager()
    while True:
        var form = base.copy()
        form.add_if("NextToken", pager.token.copy())
        var answer = ex.query(ex.region.as_str(), form)
        for item in items(answer, "capacityReservationSet"):
            rows.append(_reservation(item))
        if not pager.next(next_token(answer)):
            break
    return rows^


def terminate[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](ex: Exchange[X, K], ids: List[InstanceId]) raises ApiError:
    """`TerminateInstances` for `ids`. The answer is not read: a success is all
    it says."""
    var form = Form("TerminateInstances")
    for i in range(len(ids)):
        form.add(_numbered("InstanceId.", i + 1, ""), ids[i].as_str())
    _ = ex.ec2(ex.region.as_str(), form)
