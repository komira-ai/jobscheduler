# Ported from crates/js-sched-placer/src/map.rs (its inline `mod tests`, 18 tests, all ported).
#
# Rust `js_sched::Request::runnable_on` is not in the Mojo `js_sched`: the tests call
# `js_placer.testing.runnable_on(request, caps, capacity)`, which is the same three-part test
# (the lease kind is served by a driver of the node, the needs match the node, the capacity fits
# the demand). `map::host` is imported as `map_host`, since `js_placer.testing` has a `host` of
# its own.

from std.testing import assert_equal, assert_false, assert_true

from js_caps import Consumable, NodeCaps, ReportError
from js_placer.map import MapError, booking, host_id, lease_text, needs_of, worker
from js_placer.map import host as map_host
from js_placer.testing import runnable_on
from js_sched import Request as SchedRequest
from js_types import ClassId, FormFactor, HostId, LeaseId, Request, Resources, Shape, TextMap
from js_types.sched import LeaseKind, Qos, WorkKey, WorkerId
from js_types.sched import LeaseId as SchedLeaseId
from js_types.sched import Resources as SchedResources

comptime GIB: UInt64 = 1 << 30


# What a test reads of a host: its capacity and its node's capabilities.
@fieldwise_init
struct _Node(Copyable, Movable):
    var capacity: SchedResources
    var caps: NodeCaps


def _pairs() -> List[Tuple[String, String]]:
    return List[Tuple[String, String]]()


def _with(var pairs: List[Tuple[String, String]], key: String, value: String) -> List[Tuple[String, String]]:
    pairs.append((key, value))
    return pairs^


def _repeat(text: String, count: Int) -> String:
    var out = String("")
    for _ in range(count):
        out += text
    return out^


def _res(cpu: UInt64, mem: UInt64, gpus: UInt64) raises -> Resources:
    return Resources.new(cpu, mem, gpus, None)


def _res_class(cpu: UInt64, mem: UInt64, gpus: UInt64, class_: String) raises -> Resources:
    return Resources.new(cpu, mem, gpus, Optional[String](class_))


def _caps_of(pairs: List[Tuple[String, String]]) -> TextMap:
    var caps = TextMap()
    for pair in pairs:
        _ = caps.insert(pair[0].copy(), pair[1].copy())
    return caps^


# The request for `resources` of the class `gpu-host`, 600 s, naming `pairs`.
def _request(var resources: Resources, pairs: List[Tuple[String, String]]) raises -> Request:
    return Request(
        class_=ClassId.new("gpu-host"),
        resources=resources^,
        capabilities=_caps_of(pairs),
        max_wall_ns=600 * 1_000_000_000,
        labels=TextMap(),
        validation_run=None,
        probe_host=None,
    )


# Every test shape names an arch unless it says another.
def _shape(var resources: Resources, pairs: List[Tuple[String, String]]) -> Shape:
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    for pair in pairs:
        _ = caps.insert(pair[0].copy(), pair[1].copy())
    return Shape.new(resources^, caps^)


# The scheduler's request for `request` as a job named `dedup`: an `action` lease at `batch`
# urgency, not hermetic and not cacheable, pinned to the worker of a probe's host.
def _job(request: Request, dedup: String) raises MapError -> SchedRequest:
    var pin = Optional[WorkerId]()
    if request.probe_host:
        pin = Optional[WorkerId](worker(request.probe_host.value()))
    return SchedRequest(
        key=WorkKey.new(request.class_.as_str(), dedup),
        qos=Qos.Batch(),
        kind=LeaseKind.Action,
        resources=booking(request.resources),
        needs=needs_of(request.capabilities, request.resources),
        hermetic=False,
        do_not_cache=True,
        whole_worker=False,
        pin=pin^,
    )


def _node(var shape: Shape) raises -> _Node:
    var got = map_host(shape)
    return _Node(got[0].copy(), got[1].copy())


def _host_err(shape: Shape) raises -> MapError:
    try:
        _ = map_host(shape)
    except e:
        return e.copy()
    raise Error("expected host to refuse the shape")


def _needs_err(request: Request) raises -> MapError:
    try:
        _ = needs_of(request.capabilities, request.resources)
    except e:
        return e.copy()
    raise Error("expected needs_of to refuse the request")


def _needs_ok(request: Request) raises -> Bool:
    try:
        _ = needs_of(request.capabilities, request.resources)
    except:
        return False
    return True


def _serves(kind: LeaseKind, caps: NodeCaps) -> Bool:
    for driver in kind.drivers():
        if caps.drivers.contains(driver):
            return True
    return False


def _count(caps: NodeCaps, what: Consumable) -> UInt64:
    return caps.consumables.get(what).value()


# The standard conformance host (8000 millis, 1 GiB, one `conformance-gpu`) books
# exactly `Resources::new(8000, 1 << 30).with_gpus(1)`, and its node reports the
# GPU, its class, the cores and the memory. Catches swapped or dropped axes.
def test_the_standard_host_maps_to_its_capacity_and_caps() raises:
    var id = HostId.new("h1")
    var host_shape = _shape(_res_class(8000, GIB, 1, "conformance-gpu"), _pairs())
    var node = _node(host_shape^)
    assert_true(node.capacity == SchedResources.new(8000, GIB).with_gpus(1))
    assert_equal(_count(node.caps, Consumable.Cpus), 8)
    assert_equal(_count(node.caps, Consumable.MemGib), 1)
    assert_equal(_count(node.caps, Consumable.Gpus), 1)
    assert_equal(node.caps.exact.get("gpu.kind").value(), "conformance-gpu")
    assert_true(_serves(LeaseKind.Action, node.caps))
    assert_true(_serves(LeaseKind.WholeMachine, node.caps))
    assert_equal(worker(id).as_str(), "h1")


# The booking keeps cpu and memory in their own axes: unequal values land where
# they belong. Catches the CPU and the memory swapped, or one written over the other.
def test_booking_keeps_each_axis() raises:
    var got = booking(_res_class(1500, 7 * GIB, 2, "a100"))
    assert_equal(got.cpu_millis, 1500)
    assert_equal(got.memory_bytes, 7 * GIB)
    assert_equal(got.gpus, 2)
    assert_equal(got.vms, 0)


# Disk reaches the scheduler's ledger on both sides: a request's `disk_bytes` lands
# in its booking, a shape's lands in the host's capacity, and a request larger than
# the host's disk is not runnable on it though cpu and memory fit. Catches a mapping
# that copies cpu, memory and GPUs only, which leaves disk 0 on request and capacity,
# so nothing is ever refused for disk.
def test_lease_disk_reaches_ledger() raises:
    var got = booking(_res(1, 2, 0).with_disk_bytes(9 * GIB))
    assert_equal(got.disk_bytes, 9 * GIB)
    assert_equal(got.cpu_millis, 1)
    assert_equal(got.memory_bytes, 2)
    var node = _node(_shape(_res(8000, GIB, 0).with_disk_bytes(100 * GIB), _pairs()))
    assert_equal(node.capacity.disk_bytes, 100 * GIB)
    var fits = _job(_request(_res(1000, 1, 0).with_disk_bytes(100 * GIB), _pairs()), "j")
    assert_equal(fits.resources.disk_bytes, 100 * GIB)
    assert_true(runnable_on(fits, node.caps, node.capacity))
    var too_big = _job(_request(_res(1000, 1, 0).with_disk_bytes(100 * GIB + 1), _pairs()), "j")
    assert_false(runnable_on(too_big, node.caps, node.capacity))


# A request that needs the standard host's class is runnable on that host; one that
# needs another class is not, though the host has the count. Catches a GPU class
# that maps to nothing.
def test_a_class_the_host_lacks_is_not_runnable() raises:
    var node = _node(_shape(_res_class(8000, GIB, 1, "conformance-gpu"), _pairs()))
    var fits = _job(_request(_res_class(1000, 1, 1, "conformance-gpu"), _pairs()), "j")
    assert_true(runnable_on(fits, node.caps, node.capacity))
    var wrong = _job(_request(_res_class(1000, 1, 1, "h100"), _pairs()), "j")
    assert_equal(wrong.resources.gpus, 1)
    assert_false(runnable_on(wrong, node.caps, node.capacity))
    var cpu_only = _job(_request(_res(1000, 1, 0), _pairs()), "j")
    assert_true(runnable_on(cpu_only, node.caps, node.capacity))


def _ask(pairs: List[Tuple[String, String]]) raises -> SchedRequest:
    return _job(_request(_res(1000, 1, 0), pairs), "j")


# Capabilities travel both ways: a host's `os` satisfies a request for it and not a
# request for another; an `arch` in the shape decides what `arch` requests match.
# Catches a capability dropped on either side, so any host would serve any request.
def test_capabilities_are_matched() raises:
    var node = _node(_shape(_res(4000, GIB, 0), _with(_with(_pairs(), "os", "linux"), "arch", "arm64")))
    var caps = node.caps.copy()
    var capacity = node.capacity.copy()
    assert_true(runnable_on(_ask(_with(_with(_pairs(), "os", "linux"), "arch", "arm64")), caps, capacity))
    assert_false(runnable_on(_ask(_with(_pairs(), "os", "macos")), caps, capacity))
    assert_false(runnable_on(_ask(_with(_pairs(), "arch", "x86_64")), caps, capacity))
    var plain = _node(_shape(_res(4000, GIB, 0), _pairs()))
    assert_true(runnable_on(_ask(_with(_pairs(), "arch", "x86_64")), plain.caps, capacity))
    assert_false(runnable_on(_ask(_with(_pairs(), "arch", "arm64")), plain.caps, capacity))


def _arm(arch: String) raises -> _Node:
    return _node(_shape(_res(4000, GIB, 0), _with(_with(_pairs(), "os", "linux"), "arch", arch)))


# Asserts that a pool shape or static host that writes `arch = "aarch64"` is read as
# the node `arm64`: a job asking for `arch=arm64`, or for `arch=aarch64`, runs on it, an
# `x86_64` job does not, and it is the node a shape writing `arm64` gives. Catches a
# shape refused as an unknown architecture, or kept apart from `arm64` work.
def test_a_shape_that_writes_aarch64_is_an_arm64_node() raises:
    var node = _arm("aarch64")
    assert_true(node.caps == _arm("arm64").caps)
    assert_true(runnable_on(_ask(_with(_pairs(), "arch", "arm64")), node.caps, node.capacity))
    assert_true(runnable_on(_ask(_with(_pairs(), "arch", "aarch64")), node.caps, node.capacity))
    assert_false(runnable_on(_ask(_with(_pairs(), "arch", "x86_64")), node.caps, node.capacity))


# Bad capabilities are refused with a typed error, not dropped: a shape with an
# unknown arch or a non-numeric countable, a request with an unknown key, and a
# request whose `gpu.kind` capability contradicts its class. Catches a bad key or value
# skipped quietly, so a job lands on a host that cannot run it.
def test_bad_capabilities_are_refused() raises:
    var none = _res(1000, GIB, 0)
    var unknown_arch = _host_err(_shape(none.copy(), _with(_pairs(), "arch", "sparc")))
    assert_true(unknown_arch.kind == 0)
    assert_true(unknown_arch.report.value().is_unknown_arch())
    var not_a_number = _host_err(_shape(none.copy(), _with(_pairs(), "vm.slots", "many")))
    assert_true(not_a_number.kind == 0)
    assert_true(not_a_number.report.value().is_not_a_number())
    var unknown_key = _needs_err(_request(none^, _with(_pairs(), "flavour", "x")))
    assert_true(unknown_key.kind == 1)
    assert_true(unknown_key.needs.value().is_unknown_key())
    var gpu = _res_class(1000, 1, 1, "a100")
    var clash = _needs_err(_request(gpu.copy(), _with(_pairs(), "gpu.kind", "h100")))
    assert_true(clash == MapError.gpu_class("a100", "h100"))
    assert_true(_needs_ok(_request(gpu^, _with(_pairs(), "gpu.kind", "a100"))))


# A shape that names no `arch` is refused, naming the key, rather than advertised
# as some architecture. Catches a default architecture filled in for a shape that has none.
def test_a_shape_without_arch_is_refused() raises:
    var bare = Shape.new(_res(1000, GIB, 0), TextMap())
    var err = _host_err(bare)
    assert_true(err == MapError.from_report(ReportError.NoArch()))
    assert_true("\"arch\"" in String(err), String(err))


# Cores and memory are reported in whole units, rounded down: 1500 millis is one
# core and 1.5 GiB is one GiB. Catches a report rounded up past what the host has.
def test_partial_cores_and_gib_round_down() raises:
    var node = _node(_shape(_res(1500, UInt64(3) << 29, 0), _pairs()))
    assert_equal(_count(node.caps, Consumable.Cpus), 1)
    assert_equal(_count(node.caps, Consumable.MemGib), 1)
    assert_equal(node.capacity.cpu_millis, 1500)
    assert_equal(node.capacity.memory_bytes, UInt64(3) << 29)


# A capability that names a key the resources decide does not override them. Catches a
# host that reports more cores or memory than it has through its capabilities.
def test_resources_decide_their_own_report_keys() raises:
    var pairs = _with(_with(_with(_pairs(), "cpus", "64"), "gpu", "8"), "gpu.kind", "x")
    var node = _node(_shape(_res(2000, 2 * GIB, 0), pairs))
    assert_equal(_count(node.caps, Consumable.Cpus), 2)
    assert_equal(_count(node.caps, Consumable.Gpus), 0)
    assert_false(node.caps.exact.contains("gpu.kind"))


def _host_id_err(w: WorkerId) raises -> MapError:
    try:
        _ = host_id(w)
    except e:
        return e.copy()
    raise Error("expected host_id to refuse the worker")


# A host id becomes a worker with the same text and back; a worker name that is not
# a host id is refused. Catches a worker name taken as a host without checking it.
def test_host_and_worker_ids_round_trip() raises:
    var good = List[String]()
    good.append("h1")
    good.append("gpu-01.a_b")
    good.append(_repeat("a", 63))
    for name in good:
        var id = HostId.new(name)
        var w = worker(id)
        assert_equal(w.as_str(), name)
        assert_true(host_id(w) == id)
    var bad = List[String]()
    bad.append("")
    bad.append("Upper")
    bad.append("has space")
    bad.append(_repeat("a", 64))
    for name in bad:
        var err = _host_id_err(WorkerId.new(name))
        assert_true(err.kind == 3)


# A lease prints as `<term>-<seq>`, the text of `js_types::LeaseId`, at the extremes too.
# Catches a lease text in another order or form than the API's, or one that wraps at the maximum.
def test_a_lease_prints_as_term_and_seq() raises:
    var terms = List[UInt64]()
    var seqs = List[UInt64]()
    terms.append(0)
    seqs.append(0)
    terms.append(1)
    seqs.append(9)
    terms.append(3)
    seqs.append(12)
    terms.append(UInt64.MAX)
    seqs.append(UInt64.MAX)
    for i in range(len(terms)):
        var term = terms[i]
        var seq = seqs[i]
        var text = lease_text(SchedLeaseId.new(term, seq))
        assert_equal(text, String(term) + "-" + String(seq))
        assert_equal(text, String(LeaseId.new(term, seq)))


# Asserts that a host whose class is a full spelling reports the canonical family as
# `gpu.kind` and states its accelerator (the family, the count, the variant's memory
# and form factor), and that a class that is not a model name stays as written.
# Catches a report that keeps the raw spelling, which a family request would miss.
def test_a_hosts_accelerator_is_reported_with_its_family_as_gpu_kind() raises:
    var full = _res_class(8000, GIB, 8, "nvidia-a100-sxm4-80gb")
    var node = _node(_shape(full^, _pairs()))
    assert_equal(node.caps.exact.get("gpu.kind").value(), "nvidia-a100")
    assert_true(Bool(node.caps.accelerator))
    var accelerator = node.caps.accelerator.value().copy()
    assert_equal(accelerator.model.as_str(), "nvidia-a100")
    assert_equal(accelerator.count, 8)
    assert_true(Bool(accelerator.memory_per_device))
    assert_equal(accelerator.memory_per_device.value(), 80 * GIB)
    assert_true(Bool(accelerator.form_factor))
    assert_true(accelerator.form_factor.value() == FormFactor.Sxm)
    var odd = _res_class(8000, GIB, 1, "Not A Model")
    var other = _node(_shape(odd^, _pairs()))
    assert_equal(other.caps.exact.get("gpu.kind").value(), "Not A Model")
    assert_false(Bool(other.caps.accelerator))


# Asserts that a shape's own `accelerator.*` capabilities do not override what its
# accelerator reports: a shape of eight 80 GiB devices that also writes
# `accelerator.count=1` is reported with eight. Catches a capability that shadows the
# booked count.
def test_a_shapes_accelerator_keys_are_decided_by_its_accelerator() raises:
    var full = _res_class(8000, GIB, 8, "nvidia-a100-sxm4-80gb")
    var node = _node(_shape(full^, _with(_pairs(), "accelerator.count", "1")))
    assert_equal(node.caps.accelerator.value().count, 8)


# Whether a request of `class_` (4 GPUs, `accelerator.model` and `accelerator.count` stated)
# is runnable on a host of eight GPUs of class `host_class`.
def _class_runs_on(host_class: String, class_: String) raises -> Bool:
    var node = _node(_shape(_res_class(8000, GIB, 8, host_class), _pairs()))
    var keys = _with(_with(_pairs(), "accelerator.model", class_), "accelerator.count", "4")
    var wanted = _request(_res_class(1000, 1, 4, class_), keys)
    return runnable_on(_job(wanted, "j"), node.caps, node.capacity)


# Asserts that requests for a family and for the host's own full spelling are placed
# on a host of eight `nvidia-a100-sxm4-80gb`, that another family and a variant with
# more memory than the host's (the 80 GiB variant on a host of 40 GiB devices) are not,
# and that a request with no `accelerator.*` keys is held to the need its booked class
# states: the full spelling runs on its variant and not on the 40 GiB one, the family
# on any. Catches a family request that is not placed, and a variant that is placed on
# a smaller one.
def test_requests_resolve_family_and_variant_against_the_hosts_class() raises:
    var a80 = String("nvidia-a100-sxm4-80gb")
    var a40 = String("nvidia-a100-sxm4-40gb")
    assert_true(_class_runs_on(a80, "nvidia-a100"))
    assert_true(_class_runs_on(a80, a80))
    assert_false(_class_runs_on(a80, "nvidia-h100"))
    assert_false(_class_runs_on(a40, a80))
    var node = _node(_shape(_res_class(8000, GIB, 8, a80), _pairs()))
    var bare = _request(_res_class(1000, 1, 4, a80), _pairs())
    assert_true(runnable_on(_job(bare, "j"), node.caps, node.capacity))
    var bare_family = _request(_res_class(1000, 1, 4, "nvidia-a100"), _pairs())
    assert_true(runnable_on(_job(bare_family, "j"), node.caps, node.capacity))
    var small = _node(_shape(_res_class(8000, GIB, 8, a40), _pairs()))
    assert_false(
        runnable_on(_job(bare, "j"), small.caps, small.capacity),
        "a booked full spelling pins its variant without stored keys",
    )
    var vendor = _request(_res_class(1000, 1, 4, a80), _with(_pairs(), "accelerator.vendor", "nvidia"))
    assert_false(
        runnable_on(_job(vendor, "j"), small.caps, small.capacity),
        "a vendor key beside a booked full spelling keeps its pin",
    )
    var odd = _node(_shape(_res_class(8000, GIB, 8, "Not A Model"), _pairs()))
    var same = _request(_res_class(1000, 1, 1, "Not A Model"), _pairs())
    assert_true(runnable_on(_job(same, "j"), odd.caps, odd.capacity))
    var other = _request(_res_class(1000, 1, 1, "Not B Model"), _pairs())
    assert_false(
        runnable_on(_job(other, "j"), odd.caps, odd.capacity),
        "a class that is not a model name is matched as written",
    )


# Asserts that a `gpu.kind` capability that resolves to the family of the request's
# class or of its `accelerator.model` is taken, and one that resolves to another
# family is `MapError::GpuClass` naming the family and the capability. Catches a
# request whose class and capability disagree being placed on either.
def test_a_gpu_kind_capability_must_name_the_requests_family() raises:
    var full = _res_class(1000, 1, 1, "nvidia-a100-sxm4-80gb")
    assert_true(_needs_ok(_request(full.copy(), _with(_pairs(), "gpu.kind", "nvidia-a100"))))
    var wrong = _needs_err(_request(full^, _with(_pairs(), "gpu.kind", "nvidia-h100")))
    assert_true(wrong == MapError.gpu_class("nvidia-a100", "nvidia-h100"))
    var none = _res(1000, 1, 0)
    var by_model = _with(_with(_pairs(), "accelerator.model", "nvidia-h100-80gb-hbm3"), "gpu.kind", "nvidia-a100")
    var by_model_err = _needs_err(_request(none^, by_model))
    assert_true(by_model_err == MapError.gpu_class("nvidia-h100", "nvidia-a100"))


# The `vm` driver and the VM slots of a host's capacity.
def _vm_node(slots: List[Tuple[String, String]]) raises -> _Node:
    return _node(_shape(_res(8000, 16 * GIB, 0), slots))


# A VM lease of `image` booking 2 cores and 4 GiB and one VM slot.
def _vm_job(image: String) raises -> SchedRequest:
    var asked = _request(_res(2000, 4 * GIB, 0), _with(_pairs(), "vm.image", image))
    var lease = _job(asked, "vm")
    lease.kind = LeaseKind.Vm
    lease.resources = booking(asked.resources).with_vms(1)
    return lease^


# Asserts that a host reporting `vm.slots` of 3 serves the `vm` lease kind and has 3 VM
# slots, and that a host reporting 0 or nothing has no `vm` driver and no slot, while it
# still serves actions. Catches a VM host booked with no slot, a host without VM slots
# taken for a VM host, and a `vm.slots` count dropped or clamped to two.
def test_a_host_reports_the_vm_driver_and_its_slots_from_vm_slots() raises:
    var node = _vm_node(_with(_pairs(), "vm.slots", "3"))
    assert_equal(node.capacity.vms, 3)
    assert_true(node.caps.drivers.contains("vm"))
    assert_true(_serves(LeaseKind.Vm, node.caps))
    assert_true(node.caps.drivers.contains("container"))
    var cases = List[List[Tuple[String, String]]]()
    cases.append(_with(_pairs(), "vm.slots", "0"))
    cases.append(_pairs())
    for slots in cases:
        var none = _vm_node(slots)
        assert_equal(none.capacity.vms, 0)
        assert_false(none.caps.drivers.contains("vm"))
        assert_true(none.caps.drivers.contains("container"))
    var one = _vm_node(_with(_pairs(), "vm.slots", "1"))
    assert_true(one.caps.drivers.contains("vm"))


# Whether the lease `lease` runs on a host that reports `caps`.
def _runs_on(lease: SchedRequest, caps: List[Tuple[String, String]]) raises -> Bool:
    var node = _vm_node(caps)
    return runnable_on(lease, node.caps, node.capacity)


# Asserts that a VM lease for an image runs on a host with a VM slot that reports an image
# of the same digest under any name, and on no host that reports another digest, no image,
# no slot (`vm.slots=0` or absent), or a slot count of which none is free. Catches an image
# matched by name, a VM lease served by a host with no VM driver, and one that books no
# slot.
def test_a_vm_lease_runs_only_on_a_host_with_a_slot_and_the_images_digest() raises:
    var wanted = "base@sha256:" + _repeat("ab", 32)
    var other = "base@sha256:" + _repeat("cd", 32)
    var renamed = "renamed@sha256:" + _repeat("ab", 32)
    var lease = _vm_job(wanted)
    assert_true(_runs_on(lease, _with(_with(_pairs(), "vm.slots", "1"), "vm.image", wanted)))
    assert_true(_runs_on(lease, _with(_with(_pairs(), "vm.slots", "1"), "vm.image", renamed)))
    assert_false(_runs_on(lease, _with(_with(_pairs(), "vm.slots", "1"), "vm.image", other)))
    assert_false(_runs_on(lease, _with(_pairs(), "vm.slots", "1")))
    assert_false(_runs_on(lease, _with(_with(_pairs(), "vm.slots", "0"), "vm.image", wanted)))
    assert_false(_runs_on(lease, _with(_pairs(), "vm.image", wanted)))


def main() raises:
    test_the_standard_host_maps_to_its_capacity_and_caps()
    test_booking_keeps_each_axis()
    test_lease_disk_reaches_ledger()
    test_a_class_the_host_lacks_is_not_runnable()
    test_capabilities_are_matched()
    test_a_shape_that_writes_aarch64_is_an_arm64_node()
    test_bad_capabilities_are_refused()
    test_a_shape_without_arch_is_refused()
    test_partial_cores_and_gib_round_down()
    test_resources_decide_their_own_report_keys()
    test_host_and_worker_ids_round_trip()
    test_a_lease_prints_as_term_and_seq()
    test_a_hosts_accelerator_is_reported_with_its_family_as_gpu_kind()
    test_a_shapes_accelerator_keys_are_decided_by_its_accelerator()
    test_requests_resolve_family_and_variant_against_the_hosts_class()
    test_a_gpu_kind_capability_must_name_the_requests_family()
    test_a_host_reports_the_vm_driver_and_its_slots_from_vm_slots()
    test_a_vm_lease_runs_only_on_a_host_with_a_slot_and_the_images_digest()
    print("test_map: PASS")
