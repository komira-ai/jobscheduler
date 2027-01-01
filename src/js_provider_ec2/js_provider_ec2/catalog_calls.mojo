# =============================================================================
# catalog_calls.mojo: the EC2 reads of the catalog: instance types, the zones
# that offer them, spot prices and Capacity Block offerings. Each answer is read
# into the records of `model.mojo`.
#
# The port of `http/catalog_calls.rs` of the Rust crate js-provider-ec2.
# =============================================================================

from aws_core import AwsClock, AwsHttpTransport
from xml import XmlNode

from .error import ApiError
from .exchange import Exchange, Form, Pager, next_token
from .model import (
    ArchName,
    BlockOffering,
    GpuInfo,
    InstanceType,
    InstanceTypeInfo,
    Region,
    Zone,
    ZoneOffering,
    ZonePrice,
)
from .reading import items, number, required, text_at, unreadable
from .timefmt import parse_rfc3339, stamp

# The page size asked of `DescribeInstanceTypes` (its largest).
comptime _TYPES_PAGE: StaticString = "100"

# The page size asked of `DescribeInstanceTypeOfferings` and
# `DescribeSpotPriceHistory`.
comptime _LARGE_PAGE: StaticString = "1000"

# The page size asked of `DescribeCapacityBlockOfferings`.
comptime _BLOCKS_PAGE: StaticString = "100"

comptime _U32: UInt64 = 4_294_967_295
comptime _U64: UInt64 = 18_446_744_073_709_551_615


def unix_seconds(text: String, field: String) raises ApiError -> UInt64:
    """The seconds since the Unix epoch of the RFC 3339 time `text`, which the
    element `field` holds. Raises `Unreadable` for a text that is not a time or
    is before the epoch."""
    var parsed = parse_rfc3339(text)
    if not parsed or parsed.value() < 0:
        raise unreadable(field + " is not a time since the epoch")
    return UInt64(parsed.value())


def _type_info(item: XmlNode) raises ApiError -> InstanceTypeInfo:
    """The instance type an `item` of `instanceTypeSet` describes."""
    var storage = String("instanceStorageInfo/totalSizeInGB")
    var name = required(item, "instanceType")
    var vcpus = UInt32(number(item, "vCpuInfo/defaultVCpus", _U32))
    var memory = number(item, "memoryInfo/sizeInMiB", _U64)
    var architectures = List[ArchName]()
    for arch in items(item, "processorInfo/supportedArchitectures"):
        architectures.append(ArchName(arch.trimmed_text()))
    var gpus = List[GpuInfo]()
    for each in items(item, "gpuInfo/gpus"):
        gpus.append(_gpu(each))
    var local = Optional[UInt64]()
    if text_at(item, storage):
        local = Optional[UInt64](number(item, storage, _U64))
    var bare = text_at(item, "bareMetal")
    return InstanceTypeInfo(
        InstanceType(name), vcpus, memory, architectures^, gpus^, local, Bool(bare) and bare.value() == "true"
    )


def _gpu(item: XmlNode) raises ApiError -> GpuInfo:
    """The GPU an `item` of `gpuInfo/gpus` describes."""
    var name = required(item, "name")
    var maker = required(item, "manufacturer")
    var count = UInt32(number(item, "count", _U32))
    var memory = number(item, "memoryInfo/sizeInMiB", _U64)
    return GpuInfo(name, maker, count, memory)


def _zone_offering(item: XmlNode) raises ApiError -> ZoneOffering:
    """The pair an `item` of `instanceTypeOfferingSet` names."""
    return ZoneOffering(InstanceType(required(item, "instanceType")), Zone(required(item, "location")))


def _zone_price(item: XmlNode) raises ApiError -> ZonePrice:
    """The price an `item` of `spotPriceHistorySet` states."""
    var name = required(item, "instanceType")
    var zone = required(item, "availabilityZone")
    var price = required(item, "spotPrice")
    return ZonePrice(InstanceType(name), Zone(zone), price)


def _block_offering(item: XmlNode) raises ApiError -> BlockOffering:
    """The offering an `item` of `capacityBlockOfferingSet` describes. Its length
    is the hours and the minutes it states (the minutes may be absent)."""
    var minutes = String("capacityBlockDurationMinutes")
    var hours = number(item, "capacityBlockDurationHours", _U64)
    var extra: UInt64 = 0
    if text_at(item, minutes):
        extra = number(item, minutes, _U64)
    var id = required(item, "capacityBlockOfferingId")
    var kind = InstanceType(required(item, "instanceType"))
    var zone = Zone(required(item, "availabilityZone"))
    var count = UInt32(number(item, "instanceCount", _U32))
    var start = unix_seconds(required(item, "startDate"), "startDate")
    var fee = required(item, "upfrontFee")
    var currency = required(item, "currencyCode")
    return BlockOffering(id, kind^, zone^, count, start, hours * 60 + extra, fee, currency)


def read_instance_types[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](ex: Exchange[X, K], region: Region) raises ApiError -> List[InstanceTypeInfo]:
    """`DescribeInstanceTypes`, every page."""
    var base = Form("DescribeInstanceTypes")
    base.add("MaxResults", String(_TYPES_PAGE))
    var rows = List[InstanceTypeInfo]()
    var pager = Pager()
    while True:
        var form = base.copy()
        form.add_if("NextToken", pager.token.copy())
        var answer = ex.query(region.as_str(), form)
        for item in items(answer, "instanceTypeSet"):
            rows.append(_type_info(item))
        if not pager.next(next_token(answer)):
            break
    return rows^


def read_zone_offerings[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](ex: Exchange[X, K], region: Region) raises ApiError -> List[ZoneOffering]:
    """`DescribeInstanceTypeOfferings` by availability zone, every page."""
    var base = Form("DescribeInstanceTypeOfferings")
    base.add("LocationType", "availability-zone")
    base.add("MaxResults", String(_LARGE_PAGE))
    var rows = List[ZoneOffering]()
    var pager = Pager()
    while True:
        var form = base.copy()
        form.add_if("NextToken", pager.token.copy())
        var answer = ex.query(region.as_str(), form)
        for item in items(answer, "instanceTypeOfferingSet"):
            rows.append(_zone_offering(item))
        if not pager.next(next_token(answer)):
            break
    return rows^


def read_spot_prices[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](ex: Exchange[X, K], region: Region) raises ApiError -> List[ZonePrice]:
    """`DescribeSpotPriceHistory` for `Linux/UNIX` from now, every page."""
    var base = Form("DescribeSpotPriceHistory")
    base.add("ProductDescription.1", "Linux/UNIX")
    base.add("StartTime", stamp(ex.now_seconds()))
    base.add("MaxResults", String(_LARGE_PAGE))
    var rows = List[ZonePrice]()
    var pager = Pager()
    while True:
        var form = base.copy()
        form.add_if("NextToken", pager.token.copy())
        var answer = ex.query(region.as_str(), form)
        for item in items(answer, "spotPriceHistorySet"):
            rows.append(_zone_price(item))
        if not pager.next(next_token(answer)):
            break
    return rows^


def read_capacity_blocks[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](ex: Exchange[X, K], region: Region, hours: UInt32) raises ApiError -> List[BlockOffering]:
    """`DescribeCapacityBlockOfferings` for blocks of `hours`, every page."""
    var base = Form("DescribeCapacityBlockOfferings")
    base.add("CapacityDurationHours", String(hours))
    base.add("MaxResults", String(_BLOCKS_PAGE))
    var rows = List[BlockOffering]()
    var pager = Pager()
    while True:
        var form = base.copy()
        form.add_if("NextToken", pager.token.copy())
        var answer = ex.query(region.as_str(), form)
        for item in items(answer, "capacityBlockOfferingSet"):
            rows.append(_block_offering(item))
        if not pager.next(next_token(answer)):
            break
    return rows^
