# =============================================================================
# http_launch.mojo: the launch side over Compute Engine: `instances.insert`,
# `instances.get`, `instances.delete`, `instances.aggregatedList` and
# `zoneOperations.get`. The cloud's JSON is read into the records of
# `launch.mojo`.
#
# The port of `http/launch_calls.rs` of the Rust crate js-provider-gce. What
# differs: the list of instances is not asked for a partial answer (komira's
# Compute Engine message has no `returnPartialSuccess`); an answer that names
# an unreachable scope is still a page marked `unreachable`.
# =============================================================================

from json import JsonValue

from .error import ApiError, ErrorReason
from .http_call import Cloud, pct_encode
from .http_error import last_segment
from .http_json import elements, member, next_token, non_empty_list, text, text_of, unreadable
from .launch import (
    PAYLOAD_KEY,
    InsertRequest,
    Instance,
    InstanceId,
    InstanceRef,
    InstanceStatus,
    Label,
    ListFilter,
    InstancePage,
    Operation,
    OperationRef,
    OperationStatus,
)
from .model import MachineTypeName, Project, Zone


def _zone_url(project: Project, zone: Zone) -> String:
    return String("/compute/v1/projects/", project.as_str(), "/zones/", zone.as_str())


def _instance_path(instance: InstanceRef) -> String:
    return String(_zone_url(instance.project, instance.zone), "/instances/", instance.instance.as_str())


def _text_value(text: String) -> JsonValue:
    return JsonValue.from_string(text)


def insert_body(request: InsertRequest) raises -> String:
    """The body of `instances.insert`, as JSON. The instance has a boot disk
    that is deleted with it, one network interface with no external address,
    and the labels and metadata of the request; the boot payload is written
    into the body byte for byte."""
    var zone = request.zone.as_str()
    var disk = JsonValue.empty_object()
    disk.set_member("sourceImage", _text_value(request.image.as_str()))
    if request.disk_size_gb:
        disk.set_member("diskSizeGb", _text_value(String(request.disk_size_gb.value())))
    var scheduling = request.scheduling.copy()
    var schedule = JsonValue.empty_object()
    schedule.set_member("provisioningModel", _text_value(scheduling.provisioning_model.name()))
    schedule.set_member("onHostMaintenance", _text_value(scheduling.on_host_maintenance.name()))
    schedule.set_member("automaticRestart", JsonValue.from_bool(scheduling.automatic_restart))
    if scheduling.termination_action:
        schedule.set_member("instanceTerminationAction", _text_value(scheduling.termination_action.value().name()))
    if scheduling.max_run_duration_s:
        var limit = JsonValue.empty_object()
        limit.set_member("seconds", _text_value(String(scheduling.max_run_duration_s.value())))
        schedule.set_member("maxRunDuration", limit^)
    var labels = JsonValue.empty_object()
    for label in request.labels:
        labels.set_member(label.key, _text_value(label.value))
    var boot = JsonValue.empty_object()
    boot.set_member("boot", JsonValue.from_bool(True))
    boot.set_member("autoDelete", JsonValue.from_bool(True))
    boot.set_member("initializeParams", disk^)
    var disks = JsonValue.empty_array()
    disks.push(boot^)
    var interface = JsonValue.empty_object()
    interface.set_member("network", _text_value(request.network.network))
    interface.set_member("subnetwork", _text_value(request.network.subnetwork))
    var interfaces = JsonValue.empty_array()
    interfaces.push(interface^)
    var item = JsonValue.empty_object()
    item.set_member("key", _text_value(String(PAYLOAD_KEY)))
    item.set_member("value", _text_value(request.payload.expose()))
    var items = JsonValue.empty_array()
    items.push(item^)
    var metadata = JsonValue.empty_object()
    metadata.set_member("items", items^)
    var body = JsonValue.empty_object()
    body.set_member("name", _text_value(request.name.as_str()))
    body.set_member(
        "machineType", _text_value(String("zones/", zone, "/machineTypes/", request.machine_type.as_str()))
    )
    body.set_member("disks", disks^)
    body.set_member("networkInterfaces", interfaces^)
    if request.accelerators:
        var accelerator = JsonValue.empty_object()
        accelerator.set_member(
            "acceleratorType",
            _text_value(String("zones/", zone, "/acceleratorTypes/", request.accelerators.value().type_name.as_str())),
        )
        accelerator.set_member("acceleratorCount", JsonValue.from_u64(UInt64(request.accelerators.value().count)))
        var accelerators = JsonValue.empty_array()
        accelerators.push(accelerator^)
        body.set_member("guestAccelerators", accelerators^)
    body.set_member("scheduling", schedule^)
    body.set_member("labels", labels^)
    body.set_member("metadata", metadata^)
    return body.serialize()


def _zone_of(url: String) raises ApiError -> Zone:
    """The zone a URL of the cloud names (`.../zones/<zone>`)."""
    try:
        return Zone.new(last_segment(url))
    except:
        raise unreadable("zone is not a zone name")


def _labels_of(value: JsonValue) raises ApiError -> List[Label]:
    """The labels of an instance, sorted by key; none when it has none."""
    var out = List[Label]()
    var found = member(value, "labels")
    if not found:
        return out^
    if not found.value().is_object():
        raise unreadable("labels is not an object")
    var bad = False
    try:
        for i in range(found.value().num_members()):
            var label = text_of(found.value().value_at(i))
            if not label:
                bad = True
                break
            out.append(Label(key=found.value().key_at(i), value=label.take()))
    except:
        bad = True
    if bad:
        raise unreadable("a label is not text")
    # By key, as the cloud's map is read.
    for i in range(1, len(out)):
        var at = i
        while at > 0 and out[at].key < out[at - 1].key:
            var held = out[at].copy()
            out[at] = out[at - 1].copy()
            out[at - 1] = held^
            at -= 1
    return out^


def instance_of(value: JsonValue) raises ApiError -> Instance:
    """The instance an `instances.get` answer or an `instances` row of an
    aggregated list holds. An instance with no `labels` has none."""
    var labels = _labels_of(value)
    var id = InstanceId.new(text(value, "id"))
    if not id:
        raise unreadable("id is not an id")
    var name = text(value, "name")
    var status = InstanceStatus.parse(text(value, "status"))
    var machine_type = MachineTypeName(last_segment(text(value, "machineType")))
    return Instance(
        id=id.take(),
        name=name^,
        status=status^,
        labels=labels^,
        machine_type=machine_type^,
        zone=_zone_of(text(value, "zone")),
    )


def _error_codes(error: JsonValue) raises ApiError -> List[ErrorReason]:
    """The reasons an operation's `error.errors` lists, in order."""
    var listed = member(error, "errors")
    if not listed or not listed.value().is_array():
        raise unreadable("error.errors is missing")
    var out = List[ErrorReason]()
    for entry in elements(listed.value()):
        out.append(ErrorReason.new(text(entry, "code")))
    return out^


def operation_of(project: Project, value: JsonValue) raises ApiError -> Operation:
    """The operation of `project` an answer describes."""
    var status = OperationStatus.parse(text(value, "status"))
    if not status:
        raise unreadable("status is not an operation status")
    var target = Optional[InstanceId]()
    var target_text = member(value, "targetId")
    if target_text:
        var id = Optional[InstanceId]()
        var spelled = text_of(target_text.value())
        if spelled:
            id = InstanceId.new(spelled.value())
        if not id:
            raise unreadable("targetId is not an id")
        target = id^
    var codes = List[ErrorReason]()
    var error = member(value, "error")
    if error:
        codes = _error_codes(error.value())
    var zone = _zone_of(text(value, "zone"))
    var name = text(value, "name")
    return Operation(
        reference=OperationRef(project=project.copy(), zone=zone^, name=name^),
        status=status.value(),
        target_id=target^,
        error_codes=codes^,
    )


def insert(cloud: Cloud, request: InsertRequest) raises ApiError -> Operation:
    """`instances.insert` for one instance: the operation the cloud answers
    with. The request id is the `requestId` query parameter, so a repeat is the
    same insert. The boot payload is written into the body byte for byte and is
    logged nowhere."""
    var body: String
    try:
        body = insert_body(request)
    except e:
        raise unreadable(String(e))
    var answer = cloud.send(
        String("POST"),
        False,
        String(_zone_url(request.project, request.zone), "/instances"),
        String("requestId=", pct_encode(request.request_id.as_str())),
        Optional[String](body^),
    )
    return operation_of(request.project, answer)


def read_instance(cloud: Cloud, instance: InstanceRef) raises ApiError -> Instance:
    """`instances.get` for one instance."""
    return instance_of(cloud.get_compute(_instance_path(instance), String()))


def delete(cloud: Cloud, instance: InstanceRef) raises ApiError -> Operation:
    """`instances.delete` for one instance: the operation the cloud answers
    with."""
    var answer = cloud.send(String("DELETE"), False, _instance_path(instance), String(), Optional[String]())
    return operation_of(instance.project, answer)


def list_instances(cloud: Cloud, filter: ListFilter) raises ApiError -> InstancePage:
    """One page of `instances.aggregatedList` for the instances `filter`
    selects."""
    var terms = String()
    for i in range(len(filter.labels)):
        if i > 0:
            terms += " AND "
        terms += String("labels.", filter.labels[i].key, " = \"", filter.labels[i].value, "\"")
    var query = String()
    if terms.byte_length() > 0:
        query = String("filter=", pct_encode(terms))
    if filter.page_token:
        if query.byte_length() > 0:
            query += "&"
        query += String("pageToken=", pct_encode(filter.page_token.value()))
    var answer = cloud.get_compute(
        String("/compute/v1/projects/", filter.project.as_str(), "/aggregated/instances"), query
    )
    var items = List[Instance]()
    var scopes = member(answer, "items")
    if scopes:
        if not scopes.value().is_object():
            raise unreadable("items is not an object")
        var rows = List[JsonValue]()
        var bad = False
        try:
            for i in range(scopes.value().num_members()):
                var listed = member(scopes.value().value_at(i), "instances")
                if not listed:
                    continue
                if not listed.value().is_array():
                    bad = True
                    break
                rows.extend(elements(listed.value()))
        except:
            bad = True
        if bad:
            raise unreadable("instances is not a list")
        for row in rows:
            items.append(instance_of(row))
    return InstancePage(
        items=items^, next_page_token=next_token(answer), unreachable=non_empty_list(answer, "unreachables")
    )


def read_operation(cloud: Cloud, reference: OperationRef) raises ApiError -> Operation:
    """`zoneOperations.get` for one operation."""
    var path = String(_zone_url(reference.project, reference.zone), "/operations/", pct_encode(reference.name))
    return operation_of(reference.project, cloud.get_compute(path, String()))
