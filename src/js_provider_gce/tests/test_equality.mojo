"""Two values of the launch records, the catalog settings and the fake's calls
are equal only when every field is: each field that differs, and each list
element that differs, makes them unequal."""

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import AcquireId, SchedulerId

from js_provider_gce.catalog import GceCatalogSettings
from js_provider_gce.error import ErrorReason
from js_provider_gce.fake import Call
from js_types import Model, accelerator_of

from js_provider_gce.gpu import Translated
from js_provider_gce.launch import (
    HostMaintenance,
    ImagePath,
    InsertRequest,
    InstanceId,
    InstanceName,
    InstanceStatus,
    Instance,
    Label,
    NetworkInterface,
    Operation,
    OperationRef,
    OperationStatus,
    Payload,
    ProvisioningModel,
    RequestId,
    Scheduling,
    TerminationAction,
)
from js_provider_gce.method import Method
from js_provider_gce.model import (
    AcceleratorTypeName,
    AttachedAccelerator,
    MachineTypeName,
    Project,
    Region,
    Zone,
)

comptime _IMAGE = "projects/image-project/global/images/js-agent-x86"


def _zone(name: String) raises -> Zone:
    return Zone.new(name)


def _differs[T: Equatable & Copyable](a: T, b: T) raises:
    assert_true(a != b)
    assert_false(a == b)


def _scheduling() -> Scheduling:
    return Scheduling(
        provisioning_model=ProvisioningModel.Spot,
        on_host_maintenance=HostMaintenance.Terminate,
        automatic_restart=False,
        termination_action=Optional[TerminationAction](TerminationAction.Delete),
        max_run_duration_s=Optional[UInt64](UInt64(60)),
    )


def _request() raises -> InsertRequest:
    var labels = List[Label]()
    labels.append(Label(key="a", value="1"))
    labels.append(Label(key="b", value="2"))
    return InsertRequest(
        project=Project.new("sample-project"),
        zone=_zone("region-one-a"),
        name=InstanceName.new("js-host").value().copy(),
        machine_type=MachineTypeName("a2-highgpu-1g"),
        scheduling=_scheduling(),
        image=ImagePath.new(_IMAGE).value().copy(),
        disk_size_gb=Optional[UInt64](UInt64(10)),
        accelerators=Optional[AttachedAccelerator](AttachedAccelerator(AcceleratorTypeName("nvidia-tesla-a100"), 1)),
        labels=labels^,
        payload=Payload("boot"),
        network=NetworkInterface(network="global/networks/default", subnetwork="regions/region-one/subnetworks/default"),
        request_id=RequestId.derive(AcquireId.new("acq-1"), SchedulerId.new("sched-one")),
    )


def test_a_label_orders_by_key_then_value() raises:
    assert_true(Label(key="a", value="1") < Label(key="a", value="2"))
    assert_true(Label(key="a", value="9") < Label(key="b", value="1"))
    assert_false(Label(key="a", value="2") < Label(key="a", value="1"))


def test_an_instance_is_equal_only_when_every_field_is() raises:
    var labels = List[Label]()
    labels.append(Label(key="a", value="1"))
    labels.append(Label(key="b", value="2"))
    var base = Instance(
        id=InstanceId.new("123").value().copy(),
        name="js-host",
        status=InstanceStatus.Running(),
        labels=labels^,
        machine_type=MachineTypeName("n2-standard-2"),
        zone=_zone("region-one-a"),
    )
    assert_true(base == base.copy())
    var other_id = base.copy()
    other_id.id = InstanceId.new("124").value().copy()
    _differs(base, other_id)
    var other_name = base.copy()
    other_name.name = "js-other"
    _differs(base, other_name)
    var other_status = base.copy()
    other_status.status = InstanceStatus.Staging()
    _differs(base, other_status)
    var other_zone = base.copy()
    other_zone.zone = _zone("region-one-b")
    _differs(base, other_zone)
    var fewer = base.copy()
    _ = fewer.labels.pop()
    _differs(base, fewer)
    var other_label = base.copy()
    other_label.labels[1] = Label(key="b", value="3")
    _differs(base, other_label)


def test_a_scheduling_is_equal_only_when_every_field_is() raises:
    var base = _scheduling()
    assert_true(base == _scheduling())
    var model = _scheduling()
    model.provisioning_model = ProvisioningModel.Standard
    _differs(base, model)
    var restart = _scheduling()
    restart.automatic_restart = True
    _differs(base, restart)
    var no_action = _scheduling()
    no_action.termination_action = Optional[TerminationAction]()
    _differs(base, no_action)
    var no_limit = _scheduling()
    no_limit.max_run_duration_s = Optional[UInt64]()
    _differs(base, no_limit)
    var limit = _scheduling()
    limit.max_run_duration_s = Optional[UInt64](UInt64(61))
    _differs(base, limit)


def test_an_insert_request_is_equal_only_when_every_field_is() raises:
    var base = _request()
    assert_true(base == _request())
    var name = _request()
    name.name = InstanceName.new("js-other").value().copy()
    _differs(base, name)
    var size = _request()
    size.disk_size_gb = Optional[UInt64](UInt64(11))
    _differs(base, size)
    var no_size = _request()
    no_size.disk_size_gb = Optional[UInt64]()
    _differs(base, no_size)
    var no_accelerator = _request()
    no_accelerator.accelerators = Optional[AttachedAccelerator]()
    _differs(base, no_accelerator)
    var accelerator = _request()
    accelerator.accelerators = Optional[AttachedAccelerator](
        AttachedAccelerator(AcceleratorTypeName("nvidia-tesla-a100"), 2)
    )
    _differs(base, accelerator)
    var fewer = _request()
    _ = fewer.labels.pop()
    _differs(base, fewer)
    var label = _request()
    label.labels[0] = Label(key="a", value="2")
    _differs(base, label)
    var payload = _request()
    payload.payload = Payload("other")
    _differs(base, payload)
    var network = _request()
    network.network = NetworkInterface(network="global/networks/other", subnetwork="regions/region-one/subnetworks/default")
    _differs(base, network)
    var request_id = _request()
    request_id.request_id = RequestId.derive(AcquireId.new("acq-2"), SchedulerId.new("sched-one"))
    _differs(base, request_id)


def _operation(status: OperationStatus, codes: List[String], target: Optional[InstanceId]) raises -> Operation:
    var errors = List[ErrorReason]()
    for code in codes:
        errors.append(ErrorReason.new(code))
    return Operation(
        reference=OperationRef(project=Project.new("sample-project"), zone=_zone("region-one-a"), name="operation-1"),
        status=status,
        target_id=target.copy(),
        error_codes=errors^,
    )


def test_an_operation_is_equal_only_when_every_field_is() raises:
    var two = List[String]()
    two.append("QUOTA_EXCEEDED")
    two.append("RESOURCE_NOT_FOUND")
    var target = Optional[InstanceId](InstanceId.new("123").value().copy())
    var base = _operation(OperationStatus.Done, two, target)
    assert_true(base == _operation(OperationStatus.Done, two, target))
    _differs(base, _operation(OperationStatus.Running, two, target))
    _differs(base, _operation(OperationStatus.Done, two, Optional[InstanceId]()))
    _differs(
        base,
        _operation(OperationStatus.Done, two, Optional[InstanceId](InstanceId.new("124").value().copy())),
    )
    var one = List[String]()
    one.append("QUOTA_EXCEEDED")
    _differs(base, _operation(OperationStatus.Done, one, target))
    var changed = List[String]()
    changed.append("QUOTA_EXCEEDED")
    changed.append("RATE_LIMIT_EXCEEDED")
    _differs(base, _operation(OperationStatus.Done, changed, target))


def _settings(
    project: String, zones: List[String], purchase: List[String], allowed: Optional[List[String]]
) raises -> GceCatalogSettings:
    return GceCatalogSettings.new(project, zones, purchase, allowed)


def _list(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def test_catalog_settings_are_equal_only_when_every_key_is() raises:
    var zones = _list("region-one-a", "region-one-b")
    var both = _list("on-demand", "spot")
    var allowed = Optional[List[String]](_list("a2-highgpu-1g", "n2-standard-2"))
    var base = _settings("sample-project", zones, both, allowed)
    assert_true(base == _settings("sample-project", zones, both, allowed))
    _differs(base, _settings("other-project", zones, both, allowed))
    _differs(base, _settings("sample-project", _list("region-one-a"), both, allowed))
    _differs(base, _settings("sample-project", _list("region-one-a", "region-one-c"), both, allowed))
    _differs(base, _settings("sample-project", zones, _list("on-demand"), allowed))
    _differs(base, _settings("sample-project", zones, _list("spot", "on-demand"), allowed))
    _differs(base, _settings("sample-project", zones, both, Optional[List[String]]()))
    _differs(base, _settings("sample-project", zones, both, Optional[List[String]](_list("a2-highgpu-1g"))))
    _differs(
        base,
        _settings("sample-project", zones, both, Optional[List[String]](_list("a2-highgpu-1g", "n2-standard-4"))),
    )


def test_a_fake_call_is_equal_only_when_every_field_is() raises:
    var project = Optional[Project](Project.new("sample-project"))
    var region = Optional[Region](_zone("region-one-a").region())
    var zones = List[Zone]()
    zones.append(_zone("region-one-a"))
    var base = Call(method=Method.Prices, project=project.copy(), region=region.copy(), zones=zones.copy())
    assert_true(base == Call(method=Method.Prices, project=project.copy(), region=region.copy(), zones=zones.copy()))
    _differs(base, Call(method=Method.MachineTypes, project=project.copy(), region=region.copy(), zones=zones.copy()))
    _differs(base, Call(method=Method.Prices, project=Optional[Project](), region=region.copy(), zones=zones.copy()))
    _differs(
        base,
        Call(
            method=Method.Prices,
            project=Optional[Project](Project.new("other-project")),
            region=region.copy(),
            zones=zones.copy(),
        ),
    )
    _differs(base, Call(method=Method.Prices, project=project.copy(), region=Optional[Region](), zones=zones.copy()))
    _differs(
        base,
        Call(
            method=Method.Prices,
            project=project.copy(),
            region=Optional[Region](_zone("region-two-a").region()),
            zones=zones.copy(),
        ),
    )
    _differs(base, Call(method=Method.Prices, project=project.copy(), region=region.copy(), zones=List[Zone]()))
    var other = List[Zone]()
    other.append(_zone("region-one-b"))
    _differs(base, Call(method=Method.Prices, project=project.copy(), region=region.copy(), zones=other^))
    var none = Call(method=Method.Prices, project=Optional[Project](), region=Optional[Region](), zones=List[Zone]())
    assert_true(none == Call(method=Method.Prices, project=Optional[Project](), region=Optional[Region](), zones=List[Zone]()))


def test_a_translation_is_equal_only_when_its_kind_and_accelerator_are() raises:
    var model = Model.parse("a100")
    var known = Translated.Known(accelerator_of(model, UInt32(1), Optional[UInt64]()))
    _differs(known, Translated.Unknown(accelerator_of(model, UInt32(1), Optional[UInt64]())))
    _differs(known, Translated.Known(accelerator_of(model, UInt32(2), Optional[UInt64]())))
    _differs(known, Translated.Unnamed())
    assert_true(Translated.Unnamed() == Translated.Unnamed())
    assert_equal(Translated.Unnamed().accelerator().count, UInt32(0))


def main() raises:
    test_a_label_orders_by_key_then_value()
    test_an_instance_is_equal_only_when_every_field_is()
    test_a_scheduling_is_equal_only_when_every_field_is()
    test_an_insert_request_is_equal_only_when_every_field_is()
    test_an_operation_is_equal_only_when_every_field_is()
    test_catalog_settings_are_equal_only_when_every_key_is()
    test_a_fake_call_is_equal_only_when_every_field_is()
    test_a_translation_is_equal_only_when_its_kind_and_accelerator_are()
