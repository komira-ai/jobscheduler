# =============================================================================
# map.mojo: the pure conversions between the server's vocabulary (`js_types`:
# `Shape`, `Resources`, `HostId`) and the scheduler's (`js_sched` and
# `js_types.sched`).
#
# The port of crates/js-sched-placer/src/map.rs (the production code: the
# eighteen inline tests are in tests/test_map.mojo).
#
# The two vocabularies keep different types on purpose, so each conversion says
# what it keeps and what it drops. None reads a clock or does I/O.
#
# Differences from Rust:
#
#   - `MapError` is a tagged struct (`kind`: 0 Report, 1 Needs, 2 GpuClass,
#     3 Host) with a constructor per variant (`from_report`, `from_needs`,
#     `gpu_class`, `from_host`); `Result<_, MapError>` is `raises MapError`.
#   - `FROM_RESOURCES` is the function `from_resources()`, not an array.
#   - The `(key, value)` entries of a node report and of a request's
#     properties are `js_types.CapEntry` values in a `List`; the ordered map
#     of the request's properties is a `TextMap`.
#   - `NodeCaps::from_report` and `Request::parse` are the functions
#     `node_caps_from_report` and `Request.parse` of `js_caps`.
# =============================================================================

from js_caps import (
    ACCEL_MODEL_KEY,
    NodeCaps,
    ReportError,
    Request,
    RequestError,
    node_caps_from_report,
)
from js_types import (
    AcceleratorNeed,
    CapEntry,
    HostId,
    IdError,
    Model,
    Resources,
    Shape,
    TextMap,
    accel_keys,
)
from js_types._debug import debug_quoted
from js_types.accel_vocab import parse_unsigned
from js_types.sched import LeaseId as SchedLeaseId
from js_types.sched import Resources as SchedResources
from js_types.sched import WorkerId

# The driver a shape's node reports: jobs run in containers.
comptime DRIVER = "container"

# The driver of a whole-machine request: a host of a pool serves the pool's
# whole-node requests.
comptime WHOLE_DRIVER = "native-whole-machine"

# The driver of a VM request: a host serves it when its shape reports
# `vm.slots` of 1 or more.
comptime VM_DRIVER = "vm"

# The report key that counts a host's VM slots; the agent reports it and no
# request names it.
comptime VM_SLOTS = "vm.slots"

# The platform key that carries a GPU class.
comptime GPU_KIND = "gpu.kind"


def from_resources() -> List[String]:
    """The report keys a shape's resources decide; a capability of the same
    name is ignored. The `accelerator.*` keys are decided by the shape's
    accelerator (`accel_keys`)."""
    var out = List[String]()
    out.append(String("cpus"))
    out.append(String("mem_gib"))
    out.append(String("gpu"))
    out.append(String(GPU_KIND))
    return out^


def _same_optional[T: Equatable & Copyable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether both are None, or both hold equal values."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()


struct MapError(Copyable, Equatable, Movable, Writable):
    """Why a conversion was refused: the shape's capabilities are not a node
    report (`kind` 0, `report`), the request's capabilities are not platform
    requirements (1, `needs`), the request names its GPU class twice,
    differently (2, `class_` and `capability`), or a worker name is not a host
    id (3, `host`)."""

    # 0 Report, 1 Needs, 2 GpuClass, 3 Host.
    var kind: UInt8
    # The refusal of kind 0.
    var report: Optional[ReportError]
    # The refusal of kind 1.
    var needs: Optional[RequestError]
    # The class in the resources, of kind 2.
    var class_: String
    # The value of the `gpu.kind` capability, of kind 2.
    var capability: String
    # The refusal of kind 3.
    var host: Optional[IdError]

    def __init__(
        out self,
        kind: UInt8,
        var report: Optional[ReportError],
        var needs: Optional[RequestError],
        var class_: String,
        var capability: String,
        var host: Optional[IdError],
    ):
        self.kind = kind
        self.report = report^
        self.needs = needs^
        self.class_ = class_^
        self.capability = capability^
        self.host = host^

    @staticmethod
    def from_report(var error: ReportError) -> Self:
        """The shape's capabilities are not a node report."""
        return Self(
            UInt8(0), Optional[ReportError](error^), None, String(""), String(""), None
        )

    @staticmethod
    def from_needs(var error: RequestError) -> Self:
        """The request's capabilities are not platform requirements."""
        return Self(
            UInt8(1), None, Optional[RequestError](error^), String(""), String(""), None
        )

    @staticmethod
    def gpu_class(var class_: String, var capability: String) -> Self:
        """The request names its GPU class twice, differently: `class_` is
        the class in the resources, `capability` the value of `gpu.kind`."""
        return Self(UInt8(2), None, None, class_^, capability^, None)

    @staticmethod
    def from_host(var error: IdError) -> Self:
        """A worker name is not a host id."""
        return Self(
            UInt8(3), None, None, String(""), String(""), Optional[IdError](error^)
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and _same_optional(self.report, other.report)
            and _same_optional(self.needs, other.needs)
            and self.class_ == other.class_
            and self.capability == other.capability
            and _same_optional(self.host, other.host)
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == 0:
            writer.write("shape does not describe a node: ", self.report.value())
        elif self.kind == 1:
            writer.write(
                "request capabilities are not platform requirements: ",
                self.needs.value(),
            )
        elif self.kind == 2:
            writer.write(
                "gpu class ",
                debug_quoted(self.class_),
                " conflicts with capability ",
                GPU_KIND,
                "=",
                debug_quoted(self.capability),
            )
        else:
            writer.write(self.host.value())


def booking(resources: Resources) -> SchedResources:
    """The booking vector of `resources`: CPU, memory, GPU count and disk. The
    GPU class has no place in it; see `needs_of` and `host`."""
    return (
        SchedResources.new(resources.cpu_millis(), resources.memory_bytes())
        .with_gpus(resources.gpus())
        .with_disk_bytes(resources.disk_bytes())
    )


def _is_accel_key(key: String) -> Bool:
    """Whether `key` is one of the `accelerator.*` keys."""
    for known in accel_keys():
        if known == key:
            return True
    return False


def _is_resource_key(key: String) -> Bool:
    """Whether `key` is a report key the shape's resources decide."""
    for known in from_resources():
        if known == key:
            return True
    return False


def host(shape: Shape) raises MapError -> Tuple[SchedResources, NodeCaps]:
    """What a host of `shape` offers the scheduler: its capacity, and the
    capabilities its node report would carry.

    The report is rendered from the shape: `cpus` (whole cores, rounded
    down), `mem_gib` (whole GiB, rounded down), `gpu` from its resources,
    `gpu.kind` and the `accelerator.*` entries from its accelerator (the
    canonical family, the count and whatever the alias table or the shape's
    own `accelerator.*` capabilities state of the variant; a class that is not
    a model name is reported as `gpu.kind` as written), the `container` driver
    and the whole-machine one, the `vm` driver when the shape's `vm.slots`
    capability is 1 or more (its capacity then holds that many VM slots; absent
    or 0 it holds none and the host serves no VM lease), and every capability
    entry the scheduler reads. A capability named like one the resources or
    the accelerator decide is ignored. A shape must name its `arch`. Raises
    `MapError` of kind Report when a capability is not a valid report entry."""
    var resources = shape.resources()
    var accelerator = shape.accelerator()
    var entries = List[CapEntry]()
    var capabilities = shape.capabilities()
    var keys = capabilities.keys()
    var values = capabilities.values()
    for i in range(len(keys)):
        if _is_resource_key(keys[i]) or _is_accel_key(keys[i]):
            continue
        entries.append(CapEntry(keys[i].copy(), values[i].copy()))
    entries.append(CapEntry(String("drivers"), String(DRIVER)))
    entries.append(CapEntry(String("drivers"), String(WHOLE_DRIVER)))
    var slots = vm_slots(shape)
    if slots >= 1:
        entries.append(CapEntry(String("drivers"), String(VM_DRIVER)))
    entries.append(CapEntry(String("cpus"), String(resources.cpu_millis() // 1000)))
    entries.append(CapEntry(String("mem_gib"), String(resources.memory_bytes() >> 30)))
    entries.append(CapEntry(String("gpu"), String(resources.gpus())))
    var gpu_class = resources.gpu_class()
    if accelerator:
        for entry in accelerator.value().to_capabilities():
            entries.append(entry.copy())
        entries.append(CapEntry(String(GPU_KIND), String(accelerator.value().model)))
    elif gpu_class:
        entries.append(CapEntry(String(GPU_KIND), gpu_class.value().copy()))
    try:
        var caps = node_caps_from_report(entries)
        return Tuple(booking(resources).with_vms(slots), caps^)
    except e:
        raise MapError.from_report(e^)


def vm_slots(shape: Shape) -> UInt64:
    """How many VM slots `shape` reports (`vm.slots`): 0 when it reports none
    or text that is not a count (which `host` refuses as a report entry)."""
    var text = shape.capabilities().get(String(VM_SLOTS))
    if not text:
        return UInt64(0)
    var count = parse_unsigned(text.value(), UInt64.MAX)
    if not count:
        return UInt64(0)
    return count.value()


def family_of(text: String) -> String:
    """The canonical family of a GPU class or model through the alias table,
    or the text as written when it is not a model name."""
    try:
        return String(Model.parse(text).canonical().model)
    except:
        return text.copy()


def needs_of(capabilities: TextMap, resources: Resources) raises MapError -> Request:
    """What a run asking for `capabilities` and `resources` requires of a
    node: its capabilities as platform requirements, its accelerator need as
    the `accelerator.*` keys of `AcceleratorNeed.requested` (its own keys over
    the need its booked GPUs state, so a booked full spelling pins its variant
    here too, without any key being stored with the request), and its GPU
    class as `gpu.kind`: the family of its `accelerator.model` when it states
    one, else of the class.

    Raises `MapError` of kind Needs when a capability is not a platform key,
    and of kind GpuClass when a `gpu.kind` capability names another family
    than the request's model or class."""
    var model = capabilities.get(String(ACCEL_MODEL_KEY))
    if not model:
        model = resources.gpu_class()
    var kind = Optional[String]()
    if model:
        kind = Optional[String](family_of(model.value()))
    var need = Optional[AcceleratorNeed]()
    try:
        need = AcceleratorNeed.requested(capabilities, resources)
    except e:
        raise MapError.from_needs(RequestError.Accelerator(e^))
    var pairs = TextMap()
    var keys = capabilities.keys()
    var values = capabilities.values()
    for i in range(len(keys)):
        if _is_accel_key(keys[i]):
            continue
        _ = pairs.insert(keys[i].copy(), values[i].copy())
    if need:
        for entry in need.value().to_capabilities():
            _ = pairs.insert(entry.key.copy(), entry.value.copy())
    if kind:
        var other = pairs.insert(String(GPU_KIND), kind.value().copy())
        if other and family_of(other.value()) != kind.value():
            raise MapError.gpu_class(kind.value().copy(), other.value().copy())
    var properties = List[CapEntry]()
    var pair_keys = pairs.keys()
    var pair_values = pairs.values()
    for i in range(len(pair_keys)):
        properties.append(CapEntry(pair_keys[i].copy(), pair_values[i].copy()))
    try:
        return Request.parse(properties)
    except e:
        raise MapError.from_needs(e^)


def worker(host: HostId) -> WorkerId:
    """The scheduler's name for `host`: the same text."""
    return WorkerId.new(host.as_str())


def host_id(worker: WorkerId) raises MapError -> HostId:
    """The host a worker names. Raises `MapError` of kind Host when the
    worker's name is not a host id."""
    try:
        return HostId.new(worker.as_str())
    except e:
        raise MapError.from_host(e^)


def lease_text(lease: SchedLeaseId) -> String:
    """The text of `lease` in the API: `<term>-<seq>`."""
    return String(lease.term) + "-" + String(lease.seq)
