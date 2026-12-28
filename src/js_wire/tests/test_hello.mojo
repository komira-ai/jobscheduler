# =============================================================================
# test_hello.mojo: the checks of a hello (`Hello.validate`, `negotiate`,
# `InstanceIdentity`, the held list) and the shape and accelerator facts a
# hello gives (`to_shape`, `accelerator`): hello.mojo, held.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Os, Resources, Shape, TextMap, TypeError

from js_wire.check import At
from js_wire.error import Rule, ValidationError
from js_wire.held import HeldRun, check_held
from js_wire.hello import Hello, InstanceIdentity
from js_wire.identity import SignedIdentity
from js_wire.limits import (
    MAX_CAPABILITIES,
    MAX_CAPABILITY_KEY_LEN,
    MAX_CAPABILITY_VALUE_LEN,
    MAX_CPU_MILLIS,
    MAX_GPUS,
    MAX_GPU_TEXT_LEN,
    MAX_HELD,
    MAX_ID_LEN,
    MAX_IDENTITY_DOCUMENT_LEN,
    MAX_IDENTITY_SIGNATURE_LEN,
    MAX_LABELS,
    MAX_LEASE_CAP,
    MAX_MEMORY_BYTES,
    MAX_PORTS,
    MAX_VERSION_LEN,
    capability_value_max,
)
from js_wire.protocol import ProtocolRange
from js_wire.refusal import INVALID_HEARTBEAT, INVALID_HELLO, RESERVED_LABEL, UNSUPPORTED_PROTOCOL
from js_wire.shape import GpuDevice, WireAccelerator, WireShape
from js_wire.vocab import HeldState, Phase


def long(n: Int) -> String:
    return String("a") * n


def one(key: String, value: String) -> TextMap:
    var m = TextMap()
    _ = m.insert(key.copy(), value.copy())
    return m^


def device(index: UInt32) -> GpuDevice:
    return GpuDevice(index, String("GPU-") + String(index), "A100", UInt64(1) << 36)


def held(id: String) -> HeldRun:
    return HeldRun(id.copy(), HeldState.Running)


def hello() -> Hello:
    var devices = List[GpuDevice]()
    devices.append(GpuDevice(0, "GPU-1", "A100", UInt64(1) << 36))
    var runs = List[HeldRun]()
    runs.append(held("run-1"))
    return Hello(
        ProtocolRange(1, 1),
        "mac-01",
        "builders",
        "0.1.0",
        None,
        WireShape(8000, UInt64(1) << 34, 1, 0, Optional[String]("nvidia-a100"), Optional[UInt64](4), None),
        one("os", "macos"),
        devices^,
        one("rack", "r1"),
        Phase.Serving,
        runs^,
        None,
        None,
        None,
        None,
        None,
        None,
    )


def raised(h: Hello) -> ValidationError:
    try:
        h.validate()
    except e:
        return e
    return ValidationError("", Rule.Empty, "accepted")


def expect(h: Hello, field: String, rule: Rule, code: StaticString = INVALID_HELLO) raises:
    var e = raised(h)
    assert_equal(String(e.field), field)
    assert_true(e.rule == rule, field + ": " + String(e.rule))
    assert_equal(e.code, code)


def with_caps(pairs: List[String]) -> Hello:
    var h = hello()
    var m = TextMap()
    for i in range(0, len(pairs), 2):
        _ = m.insert(pairs[i].copy(), pairs[i + 1].copy())
    h.capabilities = m^
    return h^


def test_host_id_is_bounded_and_plain() raises:
    """A host id that is empty, upper case, a path, holds NUL or a space, is 64
    bytes or a megabyte is refused with the generic hello code, and 63 bytes
    pass."""
    var _l1: List[String] = ["", "Upper", "../x", "a/b", "a" + chr(0), "a b", ".x"]
    for id in _l1:
        var h = hello()
        h.host_id = String(id)
        var e = raised(h)
        assert_equal(String(e.field), "host_id")
        assert_equal(e.code, INVALID_HELLO)
    var h = hello()
    h.host_id = long(64)
    expect(h, "host_id", Rule.BadChars)
    h.host_id = long(MAX_ID_LEN + 1)
    expect(h, "host_id", Rule.TooLong)
    h.host_id = long(1 << 20)
    expect(h, "host_id", Rule.TooLong)
    h.host_id = long(63)
    h.validate()


def test_pool_and_agent_version_are_bounded() raises:
    """A pool and an agent version that are empty, too long or hold control
    characters are refused; the caps pass."""
    var _l2: List[String] = ["", "a/b", "a" + chr(0), "-p"]
    for pool in _l2:
        var h = hello()
        h.pool = String(pool)
        assert_equal(String(raised(h).field), "pool")
    var h = hello()
    h.pool = long(MAX_ID_LEN + 1)
    expect(h, "pool", Rule.TooLong)
    h = hello()
    h.agent_version = String()
    expect(h, "agent_version", Rule.Empty)
    h.agent_version = long(MAX_VERSION_LEN + 1)
    expect(h, "agent_version", Rule.TooLong)
    var _l3: List[String] = ["1\n2", "1\x7f", "a" + chr(0)]
    for version in _l3:
        h.agent_version = String(version)
        expect(h, "agent_version", Rule.BadChars)
    h = hello()
    h.agent_version = long(MAX_VERSION_LEN)
    h.pool = long(MAX_ID_LEN)
    h.validate()


def test_shape_is_bounded_and_consistent() raises:
    """Shape numbers above their caps, a GPU class that is not an id, GPUs
    without a class or a class without GPUs, and a lease cap of zero or above
    its cap are refused; the caps pass."""
    var h = hello()
    h.shape.cpu_millis = MAX_CPU_MILLIS + 1
    expect(h, "shape.cpu_millis", Rule.OutOfRange)
    h = hello()
    h.shape.memory_bytes = UInt64.MAX
    expect(h, "shape.memory_bytes", Rule.OutOfRange)
    h = hello()
    h.shape.gpus = MAX_GPUS + 1
    expect(h, "shape.gpus", Rule.OutOfRange)
    h = hello()
    h.shape.gpu_class = Optional[String]("a b")
    expect(h, "shape.gpu_class", Rule.BadChars)
    h = hello()
    h.shape.gpu_class = None
    expect(h, "shape.gpu_class", Rule.Inconsistent)
    h = hello()
    h.shape.gpus = 0
    h.gpu_devices = List[GpuDevice]()
    expect(h, "shape.gpu_class", Rule.Inconsistent)
    h = hello()
    h.shape.max_leases = Optional[UInt64](0)
    expect(h, "shape.max_leases", Rule.OutOfRange)
    h.shape.max_leases = Optional[UInt64](MAX_LEASE_CAP + 1)
    expect(h, "shape.max_leases", Rule.OutOfRange)
    h = hello()
    h.shape.disk_bytes = UInt64.MAX
    expect(h, "shape.disk_bytes", Rule.OutOfRange)
    h = hello()
    h.shape.cpu_millis = MAX_CPU_MILLIS
    h.shape.memory_bytes = MAX_MEMORY_BYTES
    h.shape.max_leases = Optional[UInt64](MAX_LEASE_CAP)
    h.validate()
    h.shape.max_leases = None
    h.shape.cpu_millis = 0
    h.shape.memory_bytes = 0
    h.validate()


def test_gpu_devices_match_the_shape() raises:
    """Listed GPU devices must number `shape.gpus`; an index twice, too many
    devices, and a uuid, model or memory out of bounds are refused; the cap
    passes and devices may be left unlisted."""
    var h = hello()
    h.gpu_devices.append(device(1))
    expect(h, "gpu_devices", Rule.Inconsistent)
    h = hello()
    h.shape.gpus = 2
    h.gpu_devices = List[GpuDevice]()
    h.gpu_devices.append(device(3))
    h.gpu_devices.append(device(3))
    expect(h, "gpu_devices", Rule.Duplicate)
    h = hello()
    h.shape.gpus = MAX_GPUS
    h.gpu_devices = List[GpuDevice]()
    for i in range(Int(MAX_GPUS) + 1):
        h.gpu_devices.append(device(UInt32(i)))
    expect(h, "gpu_devices", Rule.TooMany)
    h = hello()
    h.gpu_devices[0].index = UInt32(MAX_GPUS)
    expect(h, "gpu_devices.index", Rule.OutOfRange)
    h = hello()
    h.gpu_devices[0].uuid = String()
    expect(h, "gpu_devices.uuid", Rule.Empty)
    h = hello()
    h.gpu_devices[0].model = long(MAX_GPU_TEXT_LEN + 1)
    expect(h, "gpu_devices.model", Rule.TooLong)
    h = hello()
    h.gpu_devices[0].memory_bytes = MAX_MEMORY_BYTES + 1
    expect(h, "gpu_devices.memory_bytes", Rule.OutOfRange)
    h = hello()
    h.shape.gpus = MAX_GPUS
    h.gpu_devices = List[GpuDevice]()
    for i in range(Int(MAX_GPUS)):
        h.gpu_devices.append(device(UInt32(i)))
    h.validate()
    h.gpu_devices = List[GpuDevice]()
    h.validate()


def test_capabilities_are_bounded() raises:
    """Capabilities: more than the cap, a key that is not an id, an empty,
    long or control-character value are refused naming `capabilities`; the
    caps pass."""
    var h = hello()
    h.capabilities = TextMap()
    for i in range(MAX_CAPABILITIES + 1):
        _ = h.capabilities.insert(String("k") + String(i), "v")
    expect(h, "capabilities", Rule.TooMany)
    var _l4: List[String] = ["", "a b", "a" + chr(0), "a/b"]
    for key in _l4:
        h = with_caps([String(key), "v"])
        assert_equal(String(raised(h).field), "capabilities")
    h = with_caps([long(MAX_CAPABILITY_KEY_LEN + 1), "v"])
    expect(h, "capabilities", Rule.TooLong)
    var _l5: List[String] = ["", "a\nb", long(MAX_CAPABILITY_VALUE_LEN + 1)]
    for bad in _l5:
        h = with_caps(["os", String(bad)])
        assert_equal(String(raised(h).field), "capabilities")
    h = with_caps([long(MAX_CAPABILITY_KEY_LEN), long(MAX_CAPABILITY_VALUE_LEN)])
    h.validate()
    h = with_caps(["toolchain", ""])
    expect(h, "capabilities", Rule.Empty)


def test_hello_labels_are_bounded_and_not_reserved() raises:
    """Labels on a hello: the reserved prefix is refused with its own code,
    and count, key and value bounds apply."""
    var h = hello()
    h.labels = one("jobscheduler.dev/tenant", "x")
    expect(h, "labels", Rule.Reserved, RESERVED_LABEL)
    h.labels = one("", "x")
    expect(h, "labels", Rule.Empty)
    h.labels = one("rack", "UPPER")
    expect(h, "labels", Rule.BadChars)
    h.labels = TextMap()
    for i in range(MAX_LABELS + 1):
        _ = h.labels.insert(String("k") + String(i), "v")
    expect(h, "labels", Rule.TooMany)


def test_held_runs_are_bounded_and_distinct() raises:
    """The held list: more than the cap, a bad run id and a run id twice are
    refused; the cap passes."""
    var h = hello()
    h.held = List[HeldRun]()
    for i in range(MAX_HELD + 1):
        h.held.append(held(String("r") + String(i)))
    expect(h, "held", Rule.TooMany)
    var _l6: List[String] = ["", "../../etc/cron.d/x", "a" + chr(0), long(MAX_ID_LEN + 1)]
    for id in _l6:
        h = hello()
        h.held = List[HeldRun]()
        h.held.append(held(String(id)))
        var e = raised(h)
        assert_equal(String(e.field), "held.run_id")
        assert_equal(e.code, INVALID_HELLO)
    h = hello()
    h.held = List[HeldRun]()
    h.held.append(held("a"))
    h.held.append(held("b"))
    h.held.append(held("a"))
    expect(h, "held", Rule.Duplicate)
    h = hello()
    h.held = List[HeldRun]()
    for i in range(MAX_HELD):
        h.held.append(held(String("r") + String(i)))
    h.validate()


def test_a_held_run_validates_alone_and_the_list_under_any_code() raises:
    """A held run checked alone is refused naming `held.run_id` with the
    heartbeat's code, and the held list is checked under the code of whoever
    calls it."""
    var bad = HeldRun("a b", HeldState.Starting)
    var got = False
    try:
        bad.validate()
    except e:
        got = True
        assert_equal(String(e.field), "held.run_id")
        assert_true(e.rule == Rule.BadChars)
        assert_equal(e.code, INVALID_HEARTBEAT)
    assert_true(got)
    HeldRun("a", HeldState.Unknown).validate()
    var list = List[HeldRun]()
    list.append(held("a"))
    list.append(held("a"))
    got = False
    try:
        check_held(At("beat", INVALID_HEARTBEAT), list)
    except e:
        got = True
        assert_equal(String(e.field), "beat")
        assert_true(e.rule == Rule.Duplicate)
        assert_equal(e.code, INVALID_HEARTBEAT)
    assert_true(got)
    assert_true(held("a") == held("a"))
    assert_true(held("a") != held("b"))
    assert_true(HeldRun("a", HeldState.Running) != HeldRun("a", HeldState.Starting))


def test_instance_identity_is_bounded() raises:
    """The provider identity: a provider that is not a provider id and an
    instance id that is not an id are refused; a good one passes."""
    var _l7: List[String] = ["", "AWS", "a/b"]
    for provider in _l7:
        var h = hello()
        h.instance = Optional[InstanceIdentity](InstanceIdentity(String(provider), "i-0abc"))
        assert_equal(String(raised(h).field), "instance.provider")
    var _l8: List[String] = ["", "i 0", "../i", long(MAX_ID_LEN + 1)]
    for instance in _l8:
        var h = hello()
        h.instance = Optional[InstanceIdentity](InstanceIdentity("aws", String(instance)))
        assert_equal(String(raised(h).field), "instance.instance_id")
    var h = hello()
    h.instance = Optional[InstanceIdentity](InstanceIdentity("aws", "i-0abc123"))
    h.validate()


def test_an_instance_identity_validates_alone_as_in_a_hello() raises:
    """An identity checked on its own gives the verdict a hello carrying it
    would get: the same field names and the same pass."""
    InstanceIdentity("aws", "i-0abc123").validate()
    var got = False
    try:
        InstanceIdentity("AWS", "i-0abc").validate()
    except e:
        got = True
        assert_equal(String(e.field), "instance.provider")
        assert_equal(e.code, INVALID_HELLO)
    assert_true(got)
    got = False
    try:
        InstanceIdentity("aws", "i 0").validate()
    except e:
        got = True
        assert_equal(String(e.field), "instance.instance_id")
    assert_true(got)
    assert_true(InstanceIdentity("a", "b") == InstanceIdentity("a", "b"))
    assert_true(InstanceIdentity("a", "b") != InstanceIdentity("a", "c"))
    assert_true(InstanceIdentity("a", "b") != InstanceIdentity("c", "b"))


def test_protocol_range_is_checked() raises:
    """A protocol range that is empty or starts at zero is refused as a bad
    hello; one with no major in common with this package is refused with the
    protocol code; a wider range that includes major 1 is answered with 1."""
    var _l9: List[ProtocolRange] = [ProtocolRange(0, 1), ProtocolRange(3, 2)]
    for range_ in _l9:
        var h = hello()
        h.protocol = range_
        expect(h, "protocol", Rule.OutOfRange)
    var h = hello()
    h.protocol = ProtocolRange(2, 3)
    expect(h, "protocol", Rule.UnsupportedProtocol, UNSUPPORTED_PROTOCOL)
    h.protocol = ProtocolRange(0, 0)
    assert_equal(raised(h).code, INVALID_HELLO)
    h.protocol = ProtocolRange(1, 9)
    h.validate()
    assert_equal(h.negotiate(), 1)
    h.protocol = ProtocolRange(1, 4)
    assert_equal(h.negotiate(), 1)
    h.protocol = ProtocolRange(2, 4)
    var got = False
    try:
        _ = h.negotiate()
    except e:
        got = True
        assert_equal(String(e.field), "protocol")
        assert_true(e.rule == Rule.UnsupportedProtocol)
        assert_equal(e.code, UNSUPPORTED_PROTOCOL)
    assert_true(got)


def stated() -> WireAccelerator:
    return WireAccelerator("nvidia", "nvidia-a100", None, 1, Optional[UInt64](UInt64(1) << 36))


def lie(
    vendor: String = "nvidia",
    model: String = "nvidia-a100",
    variant: Optional[String] = None,
    count: UInt32 = 1,
    memory: Optional[UInt64] = Optional[UInt64](UInt64(1) << 36),
) -> WireAccelerator:
    return WireAccelerator(vendor.copy(), model.copy(), variant.copy(), count, memory)


def with_accelerator(a: WireAccelerator) -> Hello:
    var h = hello()
    h.shape.accelerator = Optional[WireAccelerator](a.copy())
    return h^


def test_a_hello_whose_accelerator_disagrees_with_its_devices_is_refused() raises:
    """A `shape.accelerator` that agrees with the class, the count and the
    devices is accepted, memory included (the least of the devices, and absent
    when none is listed); one whose model, variant, count, memory or vendor
    disagrees, or that has no `gpu_class` to derive from, is refused naming
    `shape.accelerator`; an over-long or bad-character string is refused at
    its own field."""
    var ok = with_accelerator(stated())
    ok.validate()
    ok.gpu_devices = List[GpuDevice]()
    ok.shape.accelerator = Optional[WireAccelerator](lie(memory=None))
    ok.validate()
    var two = hello()
    two.gpu_devices[0].memory_bytes = UInt64(1) << 37
    two.shape.gpus = 2
    two.gpu_devices.append(GpuDevice(1, "GPU-2", "A100", UInt64(1) << 36))
    two.shape.accelerator = Optional[WireAccelerator](lie(count=2))
    two.validate()
    two.shape.accelerator = Optional[WireAccelerator](lie(count=2, memory=Optional[UInt64](UInt64(1) << 37)))
    expect(two, "shape.accelerator", Rule.Inconsistent)

    var lies = List[WireAccelerator]()
    lies.append(lie(model="nvidia-h100"))
    lies.append(lie(variant=Optional[String]("nvidia-a100-sxm4-80gb")))
    lies.append(lie(count=2))
    lies.append(lie(memory=Optional[UInt64](1)))
    lies.append(lie(memory=Optional[UInt64](UInt64(1) << 37)))
    lies.append(lie(memory=None))
    lies.append(lie(vendor="apple"))
    for one_lie in lies:
        expect(with_accelerator(one_lie), "shape.accelerator", Rule.Inconsistent)

    var h = with_accelerator(stated())
    h.gpu_devices = List[GpuDevice]()
    expect(h, "shape.accelerator", Rule.Inconsistent)
    h = with_accelerator(stated())
    h.shape.gpu_class = Optional[String]("nvidia-a100-sxm4-80gb")
    expect(h, "shape.accelerator", Rule.Inconsistent)
    h = with_accelerator(stated())
    h.shape.gpus = 0
    h.shape.gpu_class = None
    h.gpu_devices = List[GpuDevice]()
    expect(h, "shape.accelerator", Rule.Inconsistent)
    expect(with_accelerator(lie(model=long(MAX_ID_LEN + 1))), "shape.accelerator.model", Rule.TooLong)
    expect(with_accelerator(lie(vendor="nv idia")), "shape.accelerator.vendor", Rule.BadChars)
    expect(
        with_accelerator(lie(variant=Optional[String]("a\nb"))),
        "shape.accelerator.variant_spelling",
        Rule.BadChars,
    )
    expect(
        with_accelerator(lie(memory=Optional[UInt64](MAX_MEMORY_BYTES + 1))),
        "shape.accelerator.memory_per_device_bytes",
        Rule.OutOfRange,
    )
    expect(with_accelerator(lie(count=UInt32(MAX_GPUS) + 1)), "shape.accelerator.count", Rule.OutOfRange)


def alias_verdict(class_: String, model: String, variant: Optional[String], vendor: String) -> ValidationError:
    var h = hello()
    h.shape.gpu_class = Optional[String](class_.copy())
    h.shape.accelerator = Optional[WireAccelerator](lie(vendor=vendor, model=model, variant=variant))
    return raised(h)


def test_a_hello_from_an_agent_with_another_alias_table_is_accepted() raises:
    """A hello is not refused for the alias table the agent was built with: an
    agent of a newer release that names a class this table does not know, with
    its own family and the class as the variant spelling, is accepted, and so
    is an agent of an older release that passes a class this table knows as
    its own model; a vendor or family that contradicts this table for a class
    it knows is still refused."""
    var newer = "nvidia-b300-sxm6-288gb"
    assert_equal(alias_verdict(newer, "nvidia-b300", Optional[String](newer), "nvidia").code, "accepted")
    var known = "nvidia-a100-sxm4-80gb"
    assert_equal(alias_verdict(known, known, None, "nvidia").code, "accepted")
    assert_equal(alias_verdict(known, "nvidia-a100", Optional[String](known), "nvidia").code, "accepted")
    var refused = List[ValidationError]()
    refused.append(alias_verdict(known, "nvidia-h100", Optional[String](known), "nvidia"))
    refused.append(alias_verdict(known, "nvidia-a100", Optional[String](known), "amd"))
    refused.append(alias_verdict(known, "nvidia-a100", None, "nvidia"))
    refused.append(alias_verdict(newer, "nvidia-b300", Optional[String]("nvidia-b300-other"), "nvidia"))
    for e in refused:
        assert_equal(String(e.field), "shape.accelerator")
        assert_true(e.rule == Rule.Inconsistent)
        assert_equal(e.code, INVALID_HELLO)


def test_reported_accelerator_capabilities_are_replaced_by_the_validated_facts() raises:
    """A hello of one A100 of 64 GiB that also reports accelerator vendor,
    model, count, memory and form factor of its own as plain capabilities is
    shaped with the facts its class, count and devices state, and every other
    capability is kept."""
    var h = hello()
    for pair in [
        ("accelerator.vendor", "amd"),
        ("accelerator.model", "nvidia-h100"),
        ("accelerator.count", "8"),
        ("accelerator.memory-gib", "999"),
        ("accelerator.form-factor", "sxm"),
        ("accelerator.interconnect", "nvlink>=900"),
    ]:
        _ = h.capabilities.insert(String(pair[0]), String(pair[1]))
    h.validate()
    var shape = h.to_shape()
    var wanted = one("os", "macos")
    _ = wanted.insert("accelerator.vendor", "nvidia")
    _ = wanted.insert("accelerator.model", "nvidia-a100")
    _ = wanted.insert("accelerator.count", "1")
    _ = wanted.insert("accelerator.memory-gib", "64")
    assert_true(shape.capabilities() == wanted)
    assert_equal(shape.resources().cpu_millis(), 8000)


def test_the_shape_of_a_hello_without_a_gpu_class_has_no_accelerator() raises:
    """A hello with no GPU class gives no accelerator and a shape whose
    capabilities are the hello's own, `accelerator.*` claims dropped."""
    var h = hello()
    h.shape.gpus = 0
    h.shape.gpu_class = None
    h.gpu_devices = List[GpuDevice]()
    _ = h.capabilities.insert("accelerator.model", "nvidia-h100")
    assert_false(Bool(h.accelerator()))
    assert_true(h.to_shape().capabilities() == one("os", "macos"))


def test_shape_converts_and_a_class_that_does_not_match_the_count_is_the_error() raises:
    """The shape of the hello carries the resource vector (with its disk) and
    a GPU class that does not match the count is the conversion's error."""
    var h = hello()
    h.shape.disk_bytes = 5
    var shape = h.to_shape()
    assert_equal(shape.resources().gpus(), 1)
    assert_equal(shape.resources().disk_bytes(), 5)
    assert_equal(shape.resources().memory_bytes(), UInt64(1) << 34)
    h.shape.gpu_class = None
    var got = False
    try:
        _ = h.to_shape()
    except e:
        got = True
    assert_true(got)


def test_the_shape_lists_the_swap_facts_the_hello_reported() raises:
    """Swap size, zswap and compressor become the capabilities `swap-bytes`
    (whole bytes), `zswap` (only when true) and `compressor` (`true` or
    `false`); absent fields give none; the agent's other capabilities are kept
    and its claims of the three keys are replaced by the fields."""
    var h = hello()
    var none_shape = h.to_shape().capabilities()
    assert_false(none_shape.contains("swap-bytes") or none_shape.contains("zswap") or none_shape.contains("compressor"))
    h.swap_bytes = Optional[UInt64](UInt64(64) << 30)
    h.zswap = Optional[Bool](True)
    var caps = h.to_shape().capabilities()
    assert_equal(caps.get("swap-bytes").value(), "68719476736")
    assert_equal(caps.get("zswap").value(), "true")
    assert_equal(caps.get("os").value(), "macos")
    h.zswap = Optional[Bool](False)
    h.swap_bytes = Optional[UInt64](0)
    caps = h.to_shape().capabilities()
    assert_equal(caps.get("swap-bytes").value(), "0")
    assert_false(caps.contains("zswap"))
    h.compressor = Optional[Bool](True)
    assert_equal(h.to_shape().capabilities().get("compressor").value(), "true")
    h.compressor = Optional[Bool](False)
    caps = h.to_shape().capabilities()
    assert_equal(caps.get("compressor").value(), "false")
    assert_equal(caps.get("os").value(), "macos")


def test_an_agent_cannot_claim_the_swap_facts_through_its_capabilities() raises:
    """A hello whose capabilities claim `swap-bytes`, `zswap` and `compressor`
    while its fields are absent gives a shape with none of them; when the
    fields are sent they replace the claims."""
    var h = with_caps(["os", "linux", "swap-bytes", "1", "zswap", "true", "compressor", "true"])
    var caps = h.to_shape().capabilities()
    assert_false(caps.contains("swap-bytes") or caps.contains("zswap") or caps.contains("compressor"))
    assert_equal(caps.get("os").value(), "linux")
    h.swap_bytes = Optional[UInt64](2)
    h.zswap = Optional[Bool](False)
    h.compressor = Optional[Bool](False)
    caps = h.to_shape().capabilities()
    assert_equal(caps.get("swap-bytes").value(), "2")
    assert_false(caps.contains("zswap"))
    assert_equal(caps.get("compressor").value(), "false")


def test_the_swap_size_is_bounded() raises:
    """A swap size at `MAX_MEMORY_BYTES` validates, one above is refused as out
    of range on `swap_bytes`, and an absent size validates."""
    var h = hello()
    h.validate()
    h.swap_bytes = Optional[UInt64](MAX_MEMORY_BYTES)
    h.validate()
    h.swap_bytes = Optional[UInt64](MAX_MEMORY_BYTES + 1)
    expect(h, "swap_bytes", Rule.OutOfRange)


def test_an_agent_process_is_an_id() raises:
    """An agent process id is held to the id alphabet and cap; an absent one
    and a good one pass; the start time is not checked."""
    var h = hello()
    h.agent_process = Optional[String]("proc-0a1b2c3d")
    h.agent_start_secs = Optional[UInt64](UInt64.MAX)
    h.validate()
    var _l10: List[String] = ["", "a b", "-a", long(MAX_ID_LEN + 1)]
    for bad in _l10:
        h.agent_process = Optional[String](String(bad))
        assert_equal(String(raised(h).field), "agent_process")


def signed(document: String, signature: String) -> Hello:
    var h = hello()
    h.identity = Optional[SignedIdentity](SignedIdentity(document.copy(), signature.copy()))
    return h^


def test_an_identity_is_held_to_its_bounds() raises:
    """A document of one byte and one at `MAX_IDENTITY_DOCUMENT_LEN`, an empty
    signature and one at `MAX_IDENTITY_SIGNATURE_LEN`, and texts with line
    breaks are accepted; an empty document and either text one byte over its
    cap are refused as an invalid hello naming the field."""
    var document = String("d") * MAX_IDENTITY_DOCUMENT_LEN
    var signature = String("s") * MAX_IDENTITY_SIGNATURE_LEN
    signed("d", "").validate()
    signed(document, signature).validate()
    signed('{\n\t"a": 1\n}\n', "c2ln\nbmF0dXJl\n").validate()
    expect(signed("", ""), "identity.document", Rule.Empty)
    expect(signed(document + "d", ""), "identity.document", Rule.TooLong)
    expect(signed("d", signature + "s"), "identity.signature", Rule.TooLong)


def test_a_ceiling_that_cannot_be_read_is_refused_naming_the_key() raises:
    """A hello whose network ceiling cannot be read is refused `invalid-hello`
    naming the key: a level this version does not know, a bad or too long port
    list, and ports with the level `none`."""
    expect(with_caps(["egress", "wide"]), "capabilities.egress", Rule.BadChars)
    var _l11: List[String] = ["0", "65536", "80-70", "+80", " 80", "80-", "-80", "1-2-3", "80,,81", "x"]
    for bad in _l11:
        expect(with_caps(["egress", "open", "egress-ports", String(bad)]), "capabilities.egress-ports", Rule.BadChars)
    var many = String()
    for n in range(1, 18):
        if n > 1:
            many += ","
        many += String(n)
    expect(with_caps(["egress", "open", "egress-ports", many]), "capabilities.egress-ports", Rule.TooMany)
    expect(with_caps(["egress-ports", "80"]), "capabilities.egress-ports", Rule.Inconsistent)
    expect(with_caps(["egress", "none", "egress-ports", "80"]), "capabilities.egress-ports", Rule.Inconsistent)


def test_a_ceiling_value_the_text_rules_refuse_names_its_key() raises:
    """An empty value, one with a control character and one a byte over the
    key's cap, under `egress` or `egress-ports`, are each refused naming
    `capabilities.egress` or `capabilities.egress-ports` with the rule that
    failed."""
    var keys: List[String] = ["egress", "egress-ports"]
    var fields: List[String] = ["capabilities.egress", "capabilities.egress-ports"]
    for k in range(2):
        var over = String("1") * (capability_value_max(keys[k]) + 1)
        expect(with_caps(["egress", "open", keys[k], ""]), fields[k], Rule.Empty)
        expect(with_caps(["egress", "open", keys[k], "open\x07"]), fields[k], Rule.BadChars)
        expect(with_caps(["egress", "open", keys[k], over]), fields[k], Rule.TooLong)


def test_a_hello_with_a_ceiling_and_an_old_hello_validate() raises:
    """A hello with no egress keys (an older agent's) validates, a hello with
    the widest port list the limit allows validates, and the other
    capabilities are kept."""
    hello().validate()
    var widest = String()
    for n in range(MAX_PORTS):
        if n > 0:
            widest += ","
        widest += String(65000 + n) + "-65535"
    with_caps(["egress", "open", "egress-ports", widest]).validate()
    with_caps(["egress", "allow-list", "egress-ports", "80,8000-8010"]).validate()


def test_the_full_disk_access_capability_is_one_more_entry() raises:
    """A native hello carrying `full-disk-access` in each of its three states
    validates."""
    var _l12: List[String] = ["granted", "not-granted", "undetermined"]
    for state in _l12:
        with_caps(["os", "macos", "full-disk-access", String(state)]).validate()


def main() raises:
    test_host_id_is_bounded_and_plain()
    test_pool_and_agent_version_are_bounded()
    test_shape_is_bounded_and_consistent()
    test_gpu_devices_match_the_shape()
    test_capabilities_are_bounded()
    test_hello_labels_are_bounded_and_not_reserved()
    test_held_runs_are_bounded_and_distinct()
    test_a_held_run_validates_alone_and_the_list_under_any_code()
    test_instance_identity_is_bounded()
    test_an_instance_identity_validates_alone_as_in_a_hello()
    test_protocol_range_is_checked()
    test_a_hello_whose_accelerator_disagrees_with_its_devices_is_refused()
    test_a_hello_from_an_agent_with_another_alias_table_is_accepted()
    test_reported_accelerator_capabilities_are_replaced_by_the_validated_facts()
    test_the_shape_of_a_hello_without_a_gpu_class_has_no_accelerator()
    test_shape_converts_and_a_class_that_does_not_match_the_count_is_the_error()
    test_the_shape_lists_the_swap_facts_the_hello_reported()
    test_an_agent_cannot_claim_the_swap_facts_through_its_capabilities()
    test_the_swap_size_is_bounded()
    test_an_agent_process_is_an_id()
    test_an_identity_is_held_to_its_bounds()
    test_a_ceiling_that_cannot_be_read_is_refused_naming_the_key()
    test_a_ceiling_value_the_text_rules_refuse_names_its_key()
    test_a_hello_with_a_ceiling_and_an_old_hello_validate()
    test_the_full_disk_access_capability_is_one_more_entry()
    print("test_hello: PASS")
