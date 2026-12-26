# =============================================================================
# test_shape.mojo: the wire shape of a host, its accelerator and its GPU
# devices (`WireShape`, `WireAccelerator`, `GpuDevice`) and the hello-level
# checks of them (`check_accelerator`, `check_gpu_devices`).
#
# The port of the shape parts of crates/js-agent-wire/tests/wire_accelerator.rs,
# disk.rs, hostile_hello.rs, golden.rs, round_trip.rs, wire.rs and
# previous_reader.rs. The Rust tests reach the checks through `Hello`, which is
# not ported here; the same tables run through the checks directly, with the
# fixture hello's shape (one A100 of 64 GiB) and devices.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Resources
from js_wire.check import At
from js_wire.codec import DecodeError, parse_document, text_of
from js_wire.error import Rule, ValidationError
from js_wire.limits import (
    MAX_CPU_MILLIS,
    MAX_DISK_BYTES,
    MAX_GPUS,
    MAX_GPU_TEXT_LEN,
    MAX_ID_LEN,
    MAX_LEASE_CAP,
    MAX_MEMORY_BYTES,
)
from js_wire.refusal import INVALID_HELLO
from js_wire.shape import (
    GpuDevice,
    WireAccelerator,
    WireShape,
    check_accelerator,
    check_gpu_devices,
)


def _shape() -> WireShape:
    return WireShape(
        8000, UInt64(1) << 34, 1, 0, Optional[String]("nvidia-a100"), Optional[UInt64](4), None
    )


def _device(index: UInt32) -> GpuDevice:
    return GpuDevice(index, String("GPU-") + String(index), "A100", UInt64(1) << 36)


def _devices() -> List[GpuDevice]:
    var out = List[GpuDevice]()
    out.append(_device(0))
    return out^


def _stated() -> WireAccelerator:
    return WireAccelerator("nvidia", "nvidia-a100", None, 1, Optional[UInt64](UInt64(1) << 36))


def _at() -> At:
    return At("hello", INVALID_HELLO)


def _long(n: Int) -> String:
    return String("a") * n


def _shape_fault(shape: WireShape) -> Optional[ValidationError]:
    try:
        shape.check(_at())
    except e:
        return Optional[ValidationError](e)
    return None


def _accel_fault(shape: WireShape, devices: List[GpuDevice]) -> Optional[ValidationError]:
    try:
        check_accelerator(_at(), shape, devices)
    except e:
        return Optional[ValidationError](e)
    return None


def _devices_fault(shape: WireShape, devices: List[GpuDevice]) -> Optional[ValidationError]:
    try:
        check_gpu_devices(At("gpu_devices", INVALID_HELLO), shape, devices)
    except e:
        return Optional[ValidationError](e)
    return None


def _is(fault: Optional[ValidationError], field: StaticString, rule: Rule) raises:
    assert_true(Bool(fault))
    var e = fault.value()
    assert_equal(String(e.field), String(field))
    assert_true(e.rule == rule)
    assert_equal(String(e.code), String(INVALID_HELLO))


def _ok(fault: Optional[ValidationError]) raises:
    assert_false(Bool(fault))


def _with_accelerator(var shape: WireShape, var stated: WireAccelerator) -> WireShape:
    shape.accelerator = Optional[WireAccelerator](stated^)
    return shape^


def _shape_text(shape: WireShape) -> String:
    var buf = List[UInt8]()
    shape.write_json(buf)
    return text_of(buf)


def _accelerator_text(stated: WireAccelerator) -> String:
    var buf = List[UInt8]()
    stated.write_json(buf)
    return text_of(buf)


def _device_text(device: GpuDevice) -> String:
    var buf = List[UInt8]()
    device.write_json(buf)
    return text_of(buf)


def _refuses_shape(text: String) -> Bool:
    try:
        _ = WireShape.from_json(parse_document(text))
    except:
        return True
    return False


# ----- wire_accelerator.rs ---------------------------------------------------


def test_wire_accelerator_states_class_count_and_least_device_memory() raises:
    """A shape with a GPU class states the vendor and model its class names,
    the count of GPUs and the least memory of the listed devices; with no
    devices it states no memory; a shape with no class states nothing."""
    var shape = _shape()
    var stated = shape.wire_accelerator(_devices()).value().copy()
    var derived = shape.derived_accelerator(_devices()).value().copy()
    assert_equal(stated.vendor, derived.vendor.as_str())
    assert_equal(stated.model, derived.model.as_str())
    assert_equal(stated.count, 1)
    assert_true(stated.memory_per_device_bytes.value() == UInt64(1) << 36)
    assert_false(Bool(stated.variant_spelling))

    var bare = shape.wire_accelerator(List[GpuDevice]()).value().copy()
    assert_false(Bool(bare.memory_per_device_bytes))

    var classless = _shape()
    classless.gpu_class = None
    assert_false(Bool(classless.wire_accelerator(_devices())))


def test_wire_accelerator_of_a_variant_class_states_the_spelling() raises:
    """A class the alias table knows as a variant is stated as its family with
    the class as the variant spelling."""
    var shape = _shape()
    shape.gpu_class = Optional[String]("nvidia-a100-sxm4-80gb")
    var stated = shape.wire_accelerator(_devices()).value().copy()
    assert_equal(stated.model, "nvidia-a100")
    assert_equal(stated.variant_spelling.value(), "nvidia-a100-sxm4-80gb")


def test_the_least_memory_of_several_devices_is_stated() raises:
    """The memory a shape states is the least of its devices, in any order."""
    var shape = _shape()
    shape.gpus = 3
    var devices = List[GpuDevice]()
    devices.append(GpuDevice(0, "GPU-0", "A100", UInt64(1) << 37))
    devices.append(GpuDevice(1, "GPU-1", "A100", UInt64(1) << 36))
    devices.append(GpuDevice(2, "GPU-2", "A100", UInt64(1) << 38))
    var stated = shape.wire_accelerator(devices).value().copy()
    assert_equal(stated.count, 3)
    assert_true(stated.memory_per_device_bytes.value() == UInt64(1) << 36)


def test_a_class_that_is_not_a_model_derives_no_accelerator() raises:
    """A `gpu_class` that is not lower-case words joined by `-` derives no
    accelerator, and states none."""
    var shape = _shape()
    shape.gpu_class = Optional[String]("A100")
    assert_false(Bool(shape.derived_accelerator(_devices())))
    assert_false(Bool(shape.wire_accelerator(_devices())))


def test_a_gpu_count_above_u32_derives_the_largest_count() raises:
    """A GPU count that does not fit a `u32` derives the largest `u32`, as
    Rust's `unwrap_or(u32::MAX)` does."""
    var shape = _shape()
    shape.gpus = UInt64(1) << 33
    assert_equal(shape.derived_accelerator(List[GpuDevice]()).value().count, UInt32.MAX)
    shape.gpus = UInt64(UInt32.MAX)
    assert_equal(shape.derived_accelerator(List[GpuDevice]()).value().count, UInt32.MAX)
    shape.gpus = 5
    assert_equal(shape.derived_accelerator(List[GpuDevice]()).value().count, 5)


# ----- disk.rs, wire.rs ------------------------------------------------------


def test_a_shape_without_disk_reads_as_zero_and_round_trips() raises:
    """A shape from a host that predates `disk_bytes` decodes with zero disk, a
    shape with no disk is written without the key, and a shape with disk
    round-trips; the resource vector carries disk both ways."""
    var plain = _shape()
    var text = _shape_text(plain)
    assert_false("disk_bytes" in text)
    var back = WireShape.from_json(parse_document(text))
    assert_equal(back.disk_bytes, 0)
    assert_true(back == plain)
    var sized = WireShape.from_json(
        parse_document(
            '{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":1,"disk_bytes":7,'
            + '"gpu_class":"nvidia-a100","max_leases":4}'
        )
    )
    assert_equal(sized.disk_bytes, 7)
    assert_true(WireShape.from_json(parse_document(_shape_text(sized))) == sized)

    var resources = Resources.new(1, 2, 0, None).with_disk_bytes(9)
    var wire = WireShape.from_resources(resources)
    assert_equal(wire.disk_bytes, 9)
    assert_true(wire.to_resources() == resources)


def test_a_shape_converts_to_resources_and_back() raises:
    """`from_resources` has no lease cap and no accelerator and reads the
    class; `to_resources` of a shape with a class and GPUs gives the same
    vector; a CPU-only shape has no class."""
    var resources = Resources.new(8000, UInt64(1) << 34, 1, Optional[String]("nvidia-a100"))
    var wire = WireShape.from_resources(resources)
    var expected = _shape()
    expected.max_leases = None
    assert_true(wire == expected)
    assert_true(wire.to_resources() == resources)
    var cpu_only = WireShape.from_resources(Resources.new(1000, 2, 0, None))
    assert_false(Bool(cpu_only.gpu_class))
    assert_equal(cpu_only.to_resources().cpu_millis(), 1000)


def test_a_shape_whose_class_does_not_match_its_gpus_is_not_resources() raises:
    """A shape with GPUs and no class, or a class and no GPUs, does not convert
    to resources (`GpuClassMismatch`)."""
    var no_class = _shape()
    no_class.gpu_class = None
    var raised = False
    try:
        _ = no_class.to_resources()
    except e:
        raised = e.is_gpu_class_mismatch()
    assert_true(raised)
    var no_gpus = _shape()
    no_gpus.gpus = 0
    raised = False
    try:
        _ = no_gpus.to_resources()
    except e:
        raised = e.is_gpu_class_mismatch()
    assert_true(raised)


def test_a_shape_disk_above_the_maximum_is_refused() raises:
    """A shape whose disk is above the maximum is refused out of range under
    `shape.disk_bytes`; the maximum and zero pass."""
    var shape = _shape()
    shape.disk_bytes = MAX_DISK_BYTES + 1
    _is(_shape_fault(shape), "shape.disk_bytes", Rule.OutOfRange)
    shape.disk_bytes = MAX_DISK_BYTES
    _ok(_shape_fault(shape))
    shape.disk_bytes = 0
    _ok(_shape_fault(shape))


# ----- hostile_hello.rs ------------------------------------------------------


def test_shape_is_bounded_and_consistent() raises:
    """Shape numbers above their caps, a GPU class that is not an id, GPUs
    without a class or a class without GPUs, and a lease cap of zero or above
    its cap are refused; the caps pass."""
    var shape = _shape()
    shape.cpu_millis = MAX_CPU_MILLIS + 1
    _is(_shape_fault(shape), "shape.cpu_millis", Rule.OutOfRange)
    shape = _shape()
    shape.memory_bytes = UInt64.MAX
    _is(_shape_fault(shape), "shape.memory_bytes", Rule.OutOfRange)
    shape = _shape()
    shape.gpus = MAX_GPUS + 1
    _is(_shape_fault(shape), "shape.gpus", Rule.OutOfRange)
    shape = _shape()
    shape.gpu_class = Optional[String]("a b")
    _is(_shape_fault(shape), "shape.gpu_class", Rule.BadChars)
    shape = _shape()
    shape.gpu_class = None
    _is(_shape_fault(shape), "shape.gpu_class", Rule.Inconsistent)
    shape = _shape()
    shape.gpus = 0
    _is(_shape_fault(shape), "shape.gpu_class", Rule.Inconsistent)
    for cap in [UInt64(0), MAX_LEASE_CAP + 1]:
        shape = _shape()
        shape.max_leases = Optional[UInt64](cap)
        _is(_shape_fault(shape), "shape.max_leases", Rule.OutOfRange)

    var ok = _shape()
    ok.cpu_millis = MAX_CPU_MILLIS
    ok.memory_bytes = MAX_MEMORY_BYTES
    ok.max_leases = Optional[UInt64](MAX_LEASE_CAP)
    _ok(_shape_fault(ok))
    ok.max_leases = Optional[UInt64](1)
    _ok(_shape_fault(ok))
    ok.max_leases = None
    ok.cpu_millis = 0
    ok.memory_bytes = 0
    _ok(_shape_fault(ok))


def test_a_shape_with_no_gpu_and_no_class_passes() raises:
    """A CPU-only shape (no GPUs, no class) is consistent."""
    var shape = _shape()
    shape.gpus = 0
    shape.gpu_class = None
    _ok(_shape_fault(shape))
    shape.gpus = MAX_GPUS
    shape.gpu_class = Optional[String]("nvidia-a100")
    _ok(_shape_fault(shape))


def test_gpu_devices_match_the_shape() raises:
    """Listed GPU devices must number `shape.gpus`; an index twice, too many
    devices, and a uuid, model or memory out of bounds are refused; devices may
    be left unlisted."""
    var shape = _shape()
    var two = _devices()
    two.append(_device(1))
    _is(_devices_fault(shape, two), "gpu_devices", Rule.Inconsistent)

    shape.gpus = 2
    var twice = List[GpuDevice]()
    twice.append(_device(3))
    twice.append(_device(3))
    _is(_devices_fault(shape, twice), "gpu_devices", Rule.Duplicate)

    shape.gpus = MAX_GPUS
    var many = List[GpuDevice]()
    for i in range(Int(MAX_GPUS) + 1):
        many.append(_device(UInt32(i)))
    _is(_devices_fault(shape, many), "gpu_devices", Rule.TooMany)

    shape = _shape()
    var bad = _devices()
    bad[0].index = UInt32(MAX_GPUS)
    _is(_devices_fault(shape, bad), "gpu_devices.index", Rule.OutOfRange)
    bad = _devices()
    bad[0].uuid = ""
    _is(_devices_fault(shape, bad), "gpu_devices.uuid", Rule.Empty)
    bad = _devices()
    bad[0].model = _long(MAX_GPU_TEXT_LEN + 1)
    _is(_devices_fault(shape, bad), "gpu_devices.model", Rule.TooLong)
    bad = _devices()
    bad[0].model = "A\n100"
    _is(_devices_fault(shape, bad), "gpu_devices.model", Rule.BadChars)
    bad = _devices()
    bad[0].memory_bytes = MAX_MEMORY_BYTES + 1
    _is(_devices_fault(shape, bad), "gpu_devices.memory_bytes", Rule.OutOfRange)

    _ok(_devices_fault(_shape(), _devices()))
    var full = _shape()
    full.gpus = MAX_GPUS
    var all = List[GpuDevice]()
    for i in range(Int(MAX_GPUS)):
        all.append(_device(UInt32(i)))
    _ok(_devices_fault(full, all))
    _ok(_devices_fault(full, List[GpuDevice]()))
    var at_cap = _device(UInt32(MAX_GPUS) - 1)
    at_cap.memory_bytes = MAX_MEMORY_BYTES
    at_cap.uuid = _long(MAX_GPU_TEXT_LEN)
    var one = List[GpuDevice]()
    one.append(at_cap^)
    var single = _shape()
    _ok(_devices_fault(single, one))


def _lie(
    vendor: String,
    model: String,
    spelling: Optional[String],
    count: UInt32,
    memory: Optional[UInt64],
) -> WireAccelerator:
    return WireAccelerator(vendor, model, spelling, count, memory)


def test_a_hello_whose_accelerator_disagrees_with_its_devices_is_refused() raises:
    """A stated accelerator that agrees with the class, the count and the
    devices is accepted, memory included (the least of the devices, and absent
    when none is listed); one whose model, variant, count, memory or vendor
    disagrees, or that has no class to derive from, is refused naming
    `shape.accelerator`; an over-long or bad-character string is refused at its
    own field."""
    var memory = Optional[UInt64](UInt64(1) << 36)
    _ok(_accel_fault(_with_accelerator(_shape(), _stated()), _devices()))
    # No accelerator stated passes.
    _ok(_accel_fault(_shape(), _devices()))
    # No devices: memory is absent.
    _ok(
        _accel_fault(
            _with_accelerator(_shape(), _lie("nvidia", "nvidia-a100", None, 1, None)),
            List[GpuDevice](),
        )
    )

    var two_shape = _shape()
    two_shape.gpus = 2
    var two = List[GpuDevice]()
    two.append(GpuDevice(0, "GPU-1", "A100", UInt64(1) << 37))
    two.append(GpuDevice(1, "GPU-2", "A100", UInt64(1) << 36))
    _ok(
        _accel_fault(
            _with_accelerator(two_shape.copy(), _lie("nvidia", "nvidia-a100", None, 2, memory)),
            two,
        )
    )
    _is(
        _accel_fault(
            _with_accelerator(
                two_shape.copy(),
                _lie("nvidia", "nvidia-a100", None, 2, Optional[UInt64](UInt64(1) << 37)),
            ),
            two,
        ),
        "shape.accelerator",
        Rule.Inconsistent,
    )

    var lies = List[WireAccelerator]()
    lies.append(_lie("nvidia", "nvidia-h100", None, 1, memory))
    lies.append(_lie("nvidia", "nvidia-a100", Optional[String]("nvidia-a100-sxm4-80gb"), 1, memory))
    lies.append(_lie("nvidia", "nvidia-a100", None, 2, memory))
    lies.append(_lie("nvidia", "nvidia-a100", None, 1, Optional[UInt64](1)))
    lies.append(_lie("nvidia", "nvidia-a100", None, 1, Optional[UInt64](UInt64(1) << 37)))
    lies.append(_lie("nvidia", "nvidia-a100", None, 1, None))
    lies.append(_lie("apple", "nvidia-a100", None, 1, memory))
    for lie in lies:
        _is(
            _accel_fault(_with_accelerator(_shape(), lie.copy()), _devices()),
            "shape.accelerator",
            Rule.Inconsistent,
        )

    # Devices gone: the stated memory has nothing to match.
    _is(
        _accel_fault(_with_accelerator(_shape(), _stated()), List[GpuDevice]()),
        "shape.accelerator",
        Rule.Inconsistent,
    )
    # A class that is a variant, stated as a family with no spelling.
    var variant_class = _with_accelerator(_shape(), _stated())
    variant_class.gpu_class = Optional[String]("nvidia-a100-sxm4-80gb")
    _is(_accel_fault(variant_class, _devices()), "shape.accelerator", Rule.Inconsistent)
    # No class to derive from.
    var classless = _with_accelerator(_shape(), _stated())
    classless.gpus = 0
    classless.gpu_class = None
    _is(_accel_fault(classless, List[GpuDevice]()), "shape.accelerator", Rule.Inconsistent)
    # A class that is not a model name.
    var not_model = _with_accelerator(_shape(), _stated())
    not_model.gpu_class = Optional[String]("A100")
    _is(_accel_fault(not_model, _devices()), "shape.accelerator", Rule.Inconsistent)


def test_a_stated_accelerator_is_checked_field_by_field() raises:
    """An over-long model or spelling, a vendor or spelling with bad
    characters, a count above the maximum and a memory above the maximum are
    refused at their own `shape.accelerator.*` field; the largest accepted
    values pass."""
    var shape = _with_accelerator(_shape(), _lie("nvidia", _long(MAX_ID_LEN + 1), None, 1, None))
    _is(_shape_fault(shape), "shape.accelerator.model", Rule.TooLong)
    shape = _with_accelerator(_shape(), _lie("nv idia", "nvidia-a100", None, 1, None))
    _is(_shape_fault(shape), "shape.accelerator.vendor", Rule.BadChars)
    shape = _with_accelerator(_shape(), _lie("", "nvidia-a100", None, 1, None))
    _is(_shape_fault(shape), "shape.accelerator.vendor", Rule.Empty)
    shape = _with_accelerator(
        _shape(), _lie("nvidia", "nvidia-a100", Optional[String]("a\nb"), 1, None)
    )
    _is(_shape_fault(shape), "shape.accelerator.variant_spelling", Rule.BadChars)
    shape = _with_accelerator(_shape(), _lie("nvidia", "nvidia-a100", None, UInt32(MAX_GPUS) + 1, None))
    _is(_shape_fault(shape), "shape.accelerator.count", Rule.OutOfRange)
    shape = _with_accelerator(
        _shape(),
        _lie("nvidia", "nvidia-a100", None, 1, Optional[UInt64](MAX_MEMORY_BYTES + 1)),
    )
    _is(_shape_fault(shape), "shape.accelerator.memory_per_device_bytes", Rule.OutOfRange)
    shape = _with_accelerator(
        _shape(),
        _lie(
            "nvidia",
            "nvidia-a100",
            Optional[String]("nvidia-a100-sxm4-80gb"),
            UInt32(MAX_GPUS),
            Optional[UInt64](MAX_MEMORY_BYTES),
        ),
    )
    _ok(_shape_fault(shape))


def with_class(
    klass: String, model: String, variant: Optional[String], vendor: String
) -> Optional[ValidationError]:
    var shape = _shape()
    shape.gpu_class = Optional[String](klass)
    var memory = Optional[UInt64](UInt64(1) << 36)
    shape.accelerator = Optional[WireAccelerator](WireAccelerator(vendor, model, variant, 1, memory))
    return _accel_fault(shape, _devices())


def test_a_hello_from_an_agent_with_another_alias_table_is_accepted() raises:
    """A class this server's table does not know, stated with the family the
    agent's table gives and the class as the variant spelling, is accepted; so
    is a known variant passed through as the agent's own model; a vendor or
    family that contradicts the table for a class it knows is refused."""
    var newer = "nvidia-b300-sxm6-288gb"
    var known = "nvidia-a100-sxm4-80gb"

    _ok(with_class(newer, "nvidia-b300", Optional[String](newer), "nvidia"))
    _ok(with_class(known, known, None, "nvidia"))
    _ok(with_class(known, "nvidia-a100", Optional[String](known), "nvidia"))
    _is(
        with_class(known, "nvidia-h100", Optional[String](known), "nvidia"),
        "shape.accelerator",
        Rule.Inconsistent,
    )
    _is(
        with_class(known, "nvidia-a100", Optional[String](known), "amd"),
        "shape.accelerator",
        Rule.Inconsistent,
    )
    _is(with_class(known, "nvidia-a100", None, "nvidia"), "shape.accelerator", Rule.Inconsistent)
    _is(
        with_class(newer, "nvidia-b300", Optional[String]("nvidia-b300-other"), "nvidia"),
        "shape.accelerator",
        Rule.Inconsistent,
    )
    # An unknown class is not held to the table's vendor.
    _ok(with_class(newer, "nvidia-b300", Optional[String](newer), "someone-else"))


# ----- golden.rs, round_trip.rs, previous_reader.rs --------------------------


def test_the_accelerator_wire_form() raises:
    """The exact JSON of a shape's accelerator with the variant and the
    measured memory; one with neither leaves both fields out."""
    var full = WireAccelerator(
        "nvidia",
        "nvidia-a100",
        Optional[String]("nvidia-a100-sxm4-80gb"),
        1,
        Optional[UInt64](85899345920),
    )
    assert_equal(
        _accelerator_text(full),
        '{"vendor":"nvidia","model":"nvidia-a100","variant_spelling":"nvidia-a100-sxm4-80gb","count":1,'
        + '"memory_per_device_bytes":85899345920}',
    )
    var bare = WireAccelerator("apple", "apple-m", None, 1, None)
    assert_equal(_accelerator_text(bare), '{"vendor":"apple","model":"apple-m","count":1}')


def test_the_shape_wire_form() raises:
    """The exact JSON of a shape: members in declaration order, a zero disk, a
    missing class, cap and accelerator left out, and the accelerator written
    last."""
    assert_equal(
        _shape_text(_shape()),
        '{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":1,"gpu_class":"nvidia-a100","max_leases":4}',
    )
    var cpu_only = WireShape(1, 1, 0, 0, None, None, None)
    assert_equal(_shape_text(cpu_only), '{"cpu_millis":1,"memory_bytes":1,"gpus":0}')
    var full = _with_accelerator(_shape(), _stated())
    full.disk_bytes = 1 << 30
    assert_equal(
        _shape_text(full),
        '{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":1,"disk_bytes":1073741824,'
        + '"gpu_class":"nvidia-a100","max_leases":4,"accelerator":{"vendor":"nvidia",'
        + '"model":"nvidia-a100","count":1,"memory_per_device_bytes":68719476736}}',
    )


def test_a_gpu_device_wire_form() raises:
    """The exact JSON of a GPU device, and a device read back from it."""
    var device = _device(0)
    assert_equal(
        _device_text(device),
        '{"index":0,"uuid":"GPU-0","model":"A100","memory_bytes":68719476736}',
    )
    assert_true(GpuDevice.from_json(parse_document(_device_text(device))) == device)


def test_a_shape_round_trips_with_every_field() raises:
    """A shape with every field set reads back equal to what was written."""
    var full = _with_accelerator(
        _shape(),
        WireAccelerator(
            "nvidia",
            "nvidia-a100",
            Optional[String]("nvidia-a100-sxm4-80gb"),
            1,
            Optional[UInt64](UInt64(1) << 36),
        ),
    )
    full.disk_bytes = 5
    assert_true(WireShape.from_json(parse_document(_shape_text(full))) == full)
    var cpu_only = WireShape(1, 1, 0, 0, None, None, None)
    var back = WireShape.from_json(parse_document(_shape_text(cpu_only)))
    assert_true(back == cpu_only)
    assert_false("gpu_class" in _shape_text(cpu_only))
    assert_false("max_leases" in _shape_text(cpu_only))


def test_a_new_shape_reads_by_its_legacy_fields() raises:
    """A shape written with an accelerator still holds every legacy field as
    sent, and a shape from before the accelerator decodes with none."""
    var sent = _with_accelerator(_shape(), _stated())
    sent.disk_bytes = 1 << 30
    var read = WireShape.from_json(parse_document(_shape_text(sent)))
    assert_equal(read.cpu_millis, 8000)
    assert_equal(read.memory_bytes, UInt64(1) << 34)
    assert_equal(read.gpus, 1)
    assert_equal(read.disk_bytes, UInt64(1) << 30)
    assert_equal(read.gpu_class.value(), "nvidia-a100")
    assert_equal(read.max_leases.value(), 4)
    assert_true(Bool(read.accelerator))
    var old = WireShape.from_json(
        parse_document('{"cpu_millis":1,"memory_bytes":2,"gpus":0}')
    )
    assert_false(Bool(old.accelerator))
    assert_equal(old.disk_bytes, 0)


# ----- decoding --------------------------------------------------------------


def test_a_shape_decodes_as_serde_reads_it() raises:
    """A `null` optional member reads as none, an unknown member is ignored,
    and a missing required member, a `null` or wrong-type number, a negative
    number and a non-object are refused."""
    var nulls = WireShape.from_json(
        parse_document(
            '{"cpu_millis":1,"memory_bytes":2,"gpus":0,"gpu_class":null,"max_leases":null,'
            + '"accelerator":null,"extra":[1]}'
        )
    )
    assert_false(Bool(nulls.gpu_class))
    assert_false(Bool(nulls.max_leases))
    assert_false(Bool(nulls.accelerator))
    assert_true(_refuses_shape('{"memory_bytes":2,"gpus":0}'))
    assert_true(_refuses_shape('{"cpu_millis":1,"gpus":0}'))
    assert_true(_refuses_shape('{"cpu_millis":1,"memory_bytes":2}'))
    assert_true(_refuses_shape('{"cpu_millis":null,"memory_bytes":2,"gpus":0}'))
    assert_true(_refuses_shape('{"cpu_millis":"1","memory_bytes":2,"gpus":0}'))
    assert_true(_refuses_shape('{"cpu_millis":-1,"memory_bytes":2,"gpus":0}'))
    assert_true(_refuses_shape('{"cpu_millis":1.5,"memory_bytes":2,"gpus":0}'))
    assert_true(_refuses_shape('{"cpu_millis":1,"memory_bytes":2,"gpus":0,"disk_bytes":null}'))
    assert_true(_refuses_shape('{"cpu_millis":1,"memory_bytes":2,"gpus":0,"gpu_class":3}'))
    assert_true(_refuses_shape('{"cpu_millis":1,"memory_bytes":2,"gpus":0,"max_leases":"4"}'))
    assert_true(_refuses_shape('{"cpu_millis":1,"memory_bytes":2,"gpus":0,"accelerator":3}'))
    assert_true(_refuses_shape('{"cpu_millis":1,"memory_bytes":2,"gpus":0,"accelerator":{}}'))
    assert_true(_refuses_shape('{"cpu_millis":1,"cpu_millis":1,"memory_bytes":2,"gpus":0}'))
    assert_true(_refuses_shape("[1,2,3]"))
    assert_true(_refuses_shape("null"))


def test_an_accelerator_decodes_as_serde_reads_it() raises:
    """An accelerator needs `vendor`, `model` and `count`; its spelling and
    memory read as none when absent or `null`; a count above `u32` is
    refused."""
    var read = WireAccelerator.from_json(
        parse_document(
            '{"vendor":"nvidia","model":"nvidia-a100","variant_spelling":null,"count":2,'
            + '"memory_per_device_bytes":null,"extra":true}'
        )
    )
    assert_equal(read.count, 2)
    assert_false(Bool(read.variant_spelling))
    assert_false(Bool(read.memory_per_device_bytes))
    var spelled = WireAccelerator.from_json(
        parse_document(
            '{"vendor":"nvidia","model":"nvidia-a100","variant_spelling":"x","count":1,'
            + '"memory_per_device_bytes":9}'
        )
    )
    assert_equal(spelled.variant_spelling.value(), "x")
    assert_equal(spelled.memory_per_device_bytes.value(), 9)
    var bad = List[String]()
    bad.append('{"model":"m","count":1}')
    bad.append('{"vendor":"v","count":1}')
    bad.append('{"vendor":"v","model":"m"}')
    bad.append('{"vendor":"v","model":"m","count":4294967296}')
    bad.append('{"vendor":1,"model":"m","count":1}')
    bad.append('{"vendor":"v","model":"m","count":1,"variant_spelling":2}')
    bad.append('{"vendor":"v","model":"m","count":1,"memory_per_device_bytes":"2"}')
    bad.append("[]")
    for text in bad:
        var raised = False
        try:
            _ = WireAccelerator.from_json(parse_document(text))
        except:
            raised = True
        assert_true(raised)


def test_a_gpu_device_decodes_as_serde_reads_it() raises:
    """A device needs all four members; a missing, wrong-type or out-of-range
    one is refused, an unknown member is ignored."""
    var read = GpuDevice.from_json(
        parse_document('{"index":3,"uuid":"u","model":"m","memory_bytes":5,"x":1}')
    )
    assert_equal(read.index, 3)
    assert_equal(read.uuid, "u")
    assert_equal(read.model, "m")
    assert_equal(read.memory_bytes, 5)
    var bad = List[String]()
    bad.append('{"uuid":"u","model":"m","memory_bytes":5}')
    bad.append('{"index":3,"model":"m","memory_bytes":5}')
    bad.append('{"index":3,"uuid":"u","memory_bytes":5}')
    bad.append('{"index":3,"uuid":"u","model":"m"}')
    bad.append('{"index":4294967296,"uuid":"u","model":"m","memory_bytes":5}')
    bad.append('{"index":3,"uuid":1,"model":"m","memory_bytes":5}')
    bad.append('{"index":3,"uuid":"u","model":"m","memory_bytes":null}')
    bad.append("3")
    for text in bad:
        var raised = False
        try:
            _ = GpuDevice.from_json(parse_document(text))
        except:
            raised = True
        assert_true(raised)


# ----- equality --------------------------------------------------------------


def test_equality_reads_every_field() raises:
    """Two shapes, accelerators and devices are equal only when every field is,
    an absent optional counting as different from a present one."""
    assert_true(_shape() == _shape())
    var s = _shape()
    s.cpu_millis += 1
    assert_false(s == _shape())
    s = _shape()
    s.memory_bytes += 1
    assert_false(s == _shape())
    s = _shape()
    s.gpus += 1
    assert_false(s == _shape())
    s = _shape()
    s.disk_bytes = 1
    assert_false(s == _shape())
    s = _shape()
    s.gpu_class = Optional[String]("nvidia-h100")
    assert_false(s == _shape())
    s = _shape()
    s.max_leases = Optional[UInt64](5)
    assert_false(s == _shape())
    s = _with_accelerator(_shape(), _stated())
    assert_false(s == _shape())
    assert_true(s == _with_accelerator(_shape(), _stated()))

    assert_true(_stated() == _stated())
    var a = _stated()
    a.vendor = "amd"
    assert_false(a == _stated())
    a = _stated()
    a.model = "nvidia-h100"
    assert_false(a == _stated())
    a = _stated()
    a.variant_spelling = Optional[String]("x")
    assert_false(a == _stated())
    a = _stated()
    a.count = 2
    assert_false(a == _stated())
    a = _stated()
    a.memory_per_device_bytes = None
    assert_false(a == _stated())

    assert_true(_device(0) == _device(0))
    var d = _device(0)
    d.index = 1
    assert_false(d == _device(0))
    d = _device(0)
    d.uuid = "x"
    assert_false(d == _device(0))
    d = _device(0)
    d.model = "x"
    assert_false(d == _device(0))
    d = _device(0)
    d.memory_bytes = 1
    assert_false(d == _device(0))


def main() raises:
    test_wire_accelerator_states_class_count_and_least_device_memory()
    test_wire_accelerator_of_a_variant_class_states_the_spelling()
    test_the_least_memory_of_several_devices_is_stated()
    test_a_class_that_is_not_a_model_derives_no_accelerator()
    test_a_gpu_count_above_u32_derives_the_largest_count()
    test_a_shape_without_disk_reads_as_zero_and_round_trips()
    test_a_shape_converts_to_resources_and_back()
    test_a_shape_whose_class_does_not_match_its_gpus_is_not_resources()
    test_a_shape_disk_above_the_maximum_is_refused()
    test_shape_is_bounded_and_consistent()
    test_a_shape_with_no_gpu_and_no_class_passes()
    test_gpu_devices_match_the_shape()
    test_a_hello_whose_accelerator_disagrees_with_its_devices_is_refused()
    test_a_stated_accelerator_is_checked_field_by_field()
    test_a_hello_from_an_agent_with_another_alias_table_is_accepted()
    test_the_accelerator_wire_form()
    test_the_shape_wire_form()
    test_a_gpu_device_wire_form()
    test_a_shape_round_trips_with_every_field()
    test_a_new_shape_reads_by_its_legacy_fields()
    test_a_shape_decodes_as_serde_reads_it()
    test_an_accelerator_decodes_as_serde_reads_it()
    test_a_gpu_device_decodes_as_serde_reads_it()
    test_equality_reads_every_field()
    print("test_shape: PASS")
