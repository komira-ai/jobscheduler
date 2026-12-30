# =============================================================================
# http_catalog.mojo: the reads of the catalog: machine types and accelerator
# types by zone, and the quotas of a region. Each answer is read into the
# records of `model.mojo`.
#
# The port of `http/catalog_calls.rs` of the Rust crate js-provider-gce (the
# SKU reads are `http_skus.mojo`). What differs: the aggregated lists are not
# asked for a partial answer (komira's Compute Engine message has no
# `returnPartialSuccess`), so a scope the cloud cannot reach fails the call as
# the cloud answers it; an answer that names an unreachable scope is still
# `Incomplete`.
# =============================================================================

from json import JsonValue

from .error import ApiError
from .http_call import Cloud, pct_encode
from .http_error import last_segment
from .http_json import (
    EXACT,
    PageWalk,
    count,
    elements,
    field,
    member,
    next_token,
    non_empty_list,
    text,
    text_of,
    unreadable,
    whole_of,
)
from .model import (
    AcceleratorTypeInfo,
    AcceleratorTypeName,
    ArchName,
    AttachedAccelerator,
    MachineTypeInfo,
    MachineTypeName,
    Project,
    QuotaMetric,
    Region,
    Zone,
)

# The page size asked of an aggregated list (its largest).
comptime _AGGREGATED_PAGE = "maxResults=500"


def _zone_of(item: JsonValue) raises ApiError -> Zone:
    """The zone the member `zone` of `item` names, as a name or a URL."""
    var name = last_segment(text(item, "zone"))
    try:
        return Zone.new(name)
    except:
        raise unreadable("zone is not a zone name")


def _built_in(item: JsonValue) raises ApiError -> AttachedAccelerator:
    """The accelerator an element of a machine type's `accelerators`
    describes."""
    return AttachedAccelerator(
        type_name=AcceleratorTypeName(text(item, "guestAcceleratorType")),
        count=count(item, "guestAcceleratorCount"),
    )


def _attached(item: JsonValue) raises ApiError -> List[AttachedAccelerator]:
    """The accelerators built into the machine type `item`; none when it lists
    none."""
    var out = List[AttachedAccelerator]()
    var found = member(item, "accelerators")
    if not found:
        return out^
    if not found.value().is_array():
        raise unreadable("accelerators is not a list")
    for element in elements(found.value()):
        out.append(_built_in(element))
    return out^


def _machine_type(item: JsonValue) raises ApiError -> MachineTypeInfo:
    """The machine type an element of `machineTypes` describes."""
    var name = MachineTypeName(text(item, "name"))
    var zone = _zone_of(item)
    var vcpus = count(item, "guestCpus")
    var memory = whole_of(field(item, "memoryMb"))
    if not memory:
        raise unreadable("memoryMb is not a count")
    var accelerators = _attached(item)
    var arch = Optional[ArchName]()
    var found = member(item, "architecture")
    if found:
        var spelled = text_of(found.value())
        if not spelled:
            raise unreadable("architecture is not text")
        arch = Optional[ArchName](ArchName(spelled.take()))
    return MachineTypeInfo(
        name=name^, zone=zone^, vcpus=vcpus, memory_mib=memory.value(), accelerators=accelerators^, arch=arch^
    )


def _accelerator_type(item: JsonValue) raises ApiError -> AcceleratorTypeInfo:
    """The accelerator type an element of `acceleratorTypes` describes."""
    return AcceleratorTypeInfo(
        name=AcceleratorTypeName(text(item, "name")),
        zone=_zone_of(item),
        max_per_instance=count(item, "maximumCardsPerInstance"),
    )


def _asked(scope: String, zones: List[Zone]) -> Bool:
    """Whether `scope` (`zones/<name>`) is the scope of a zone of `zones`."""
    if not scope.startswith("zones/"):
        return False
    var name = String(scope[byte = 6 : scope.byte_length()])
    for zone in zones:
        if zone.as_str() == name:
            return True
    return False


def _page_query(walk: PageWalk) -> String:
    """The query of the page `walk` asks for."""
    var query = String(_AGGREGATED_PAGE)
    if walk.token:
        query += String("&pageToken=", pct_encode(walk.token.value()))
    return query^


def _scopes_of(answer: JsonValue, zones: List[Zone], kind: String) raises ApiError -> List[JsonValue]:
    """The elements of the lists named `kind` that the scopes of `zones` hold,
    in the order of the answer. A scope holds a list named `kind`, or a warning
    in its place (the zone has none); scopes of other zones are not read. An
    answer that names an unreachable scope is `Incomplete`."""
    if non_empty_list(answer, "unreachables"):
        raise ApiError.Incomplete()
    var scopes = member(answer, "items")
    if not scopes or not scopes.value().is_object():
        raise unreadable("items is missing")
    var rows = List[JsonValue]()
    var bad = False
    try:
        for i in range(scopes.value().num_members()):
            if not _asked(scopes.value().key_at(i), zones):
                continue
            var list = member(scopes.value().value_at(i), kind)
            if not list:
                continue
            if not list.value().is_array():
                bad = True
                break
            rows.extend(elements(list.value()))
    except:
        bad = True
    if bad:
        raise unreadable(String(kind, " is not a list"))
    return rows^


def read_machine_types(cloud: Cloud, project: Project, zones: List[Zone]) raises ApiError -> List[MachineTypeInfo]:
    """`machineTypes.aggregatedList`, every page, for the machine types of
    `zones`."""
    var out = List[MachineTypeInfo]()
    var path = String("/compute/v1/projects/", project.as_str(), "/aggregated/machineTypes")
    var walk = PageWalk()
    while True:
        var answer = cloud.get_compute(path, _page_query(walk))
        for row in _scopes_of(answer, zones, "machineTypes"):
            out.append(_machine_type(row))
        if walk.advance(next_token(answer)):
            return out^


def read_accelerator_types(
    cloud: Cloud, project: Project, zones: List[Zone]
) raises ApiError -> List[AcceleratorTypeInfo]:
    """`acceleratorTypes.aggregatedList`, every page, for the accelerator types
    of `zones`."""
    var out = List[AcceleratorTypeInfo]()
    var path = String("/compute/v1/projects/", project.as_str(), "/aggregated/acceleratorTypes")
    var walk = PageWalk()
    while True:
        var answer = cloud.get_compute(path, _page_query(walk))
        for row in _scopes_of(answer, zones, "acceleratorTypes"):
            out.append(_accelerator_type(row))
        if walk.advance(next_token(answer)):
            return out^


def _whole(value: JsonValue, name: String) raises ApiError -> UInt64:
    """The number `value` as a whole number that is not negative. A quota is a
    JSON number that may be written with a fraction of zero (`24.0`)."""
    try:
        if value.is_number():
            var number = value.as_float64()
            if number >= 0.0 and number <= EXACT and number == Float64(Int(number)):
                return UInt64(Int(number))
    except:
        pass
    raise unreadable(String(name, " is not a whole number that is not negative"))


def _quota(item: JsonValue) raises ApiError -> QuotaMetric:
    """The quota an element of a region's `quotas` describes."""
    var metric = text(item, "metric")
    var limit = _whole(field(item, "limit"), "limit")
    var usage = Optional[UInt64]()
    var found = member(item, "usage")
    if found:
        usage = Optional[UInt64](_whole(found.value(), "usage"))
    return QuotaMetric(metric=metric^, limit=limit, usage=usage^)


def read_region_quotas(cloud: Cloud, project: Project, region: Region) raises ApiError -> List[QuotaMetric]:
    """`regions.get`, the `quotas` of `region`."""
    var answer = cloud.get_compute(
        String("/compute/v1/projects/", project.as_str(), "/regions/", region.as_str()), String()
    )
    var quotas = member(answer, "quotas")
    if not quotas or not quotas.value().is_array():
        raise unreadable("quotas is missing")
    var out = List[QuotaMetric]()
    for item in elements(quotas.value()):
        out.append(_quota(item))
    return out^
