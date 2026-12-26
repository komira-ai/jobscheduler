# =============================================================================
# test_values.mojo: the value types behind the matcher, and the messages and
# comparisons of its errors. These are cases the ported Rust tests never
# reach, because Rust derives them: equality and display of every variant,
# the ordered containers, and the byte of a hex digit in either case.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import (
    AccelError,
    AcceleratorMiss,
    AcceleratorRequest,
    Amounts,
    Arch,
    Consumable,
    CpuCaps,
    DeviceTable,
    MemberSets,
    PciFunction,
    TextSet,
    UnknownArch,
    gpus_from_linux_pci,
)

from js_caps import (
    CapEntry,
    FromPlatformError,
    NodeCaps,
    ReportError,
    Request,
    RequestError,
    TextMap,
    Unmet,
    detected_keys,
    node_caps_from_report,
    request_from_platform,
)


def _pairs(items: List[String]) -> List[CapEntry]:
    """The properties `items` spell: key, value, key, value, ..."""
    var out = List[CapEntry]()
    var i = 0
    while i + 1 < len(items):
        out.append(CapEntry(items[i].copy(), items[i + 1].copy()))
        i += 2
    return out^


def _map(items: List[String]) -> TextMap:
    """The map `items` spell: key, value, key, value, ..."""
    var out = TextMap()
    var i = 0
    while i + 1 < len(items):
        _ = out.insert(items[i].copy(), items[i + 1].copy())
        i += 2
    return out^


def _req(items: List[String]) raises RequestError -> Request:
    """The request `items` make."""
    return Request.parse(_pairs(items))


def _request_error(items: List[String]) -> Optional[RequestError]:
    """The error `Request.parse` raises for `items`, or None."""
    try:
        _ = Request.parse(_pairs(items))
    except e:
        return Optional[RequestError](e^)
    return None


def _report(entries: List[String]) raises ReportError -> NodeCaps:
    """The node a report of exactly `entries` describes."""
    return node_caps_from_report(_pairs(entries))


def _node(entries: List[String]) raises ReportError -> NodeCaps:
    """A node reporting `entries` beside an `x86_64` arch."""
    var report = _pairs(["arch", "x86_64"])
    report.extend(_pairs(entries))
    return node_caps_from_report(report)


def _report_error(entries: List[String]) -> Optional[ReportError]:
    """The error a report of exactly `entries` raises, or None."""
    try:
        _ = node_caps_from_report(_pairs(entries))
    except e:
        return Optional[ReportError](e^)
    return None


def _node_error(entries: List[String]) -> Optional[ReportError]:
    """The error a report of `entries` beside an `x86_64` arch raises, or
    None."""
    var report = _pairs(["arch", "x86_64"])
    report.extend(_pairs(entries))
    try:
        _ = node_caps_from_report(report)
    except e:
        return Optional[ReportError](e^)
    return None


def _from(items: List[String]) raises FromPlatformError -> Request:
    """The request the platform `items` make."""
    return request_from_platform(_pairs(items))


def _from_error(items: List[String]) -> Optional[FromPlatformError]:
    """The error `request_from_platform` raises for `items`, or None."""
    try:
        _ = request_from_platform(_pairs(items))
    except e:
        return Optional[FromPlatformError](e^)
    return None


def _only(unmet: List[Unmet], want: Unmet) -> Bool:
    """Whether `unmet` is exactly the one requirement `want`."""
    return len(unmet) == 1 and unmet[0] == want


def _shown(unmet: List[Unmet]) -> List[String]:
    """Each requirement of `unmet` as it reads in request syntax."""
    var out = List[String]()
    for i in range(len(unmet)):
        out.append(String(unmet[i]))
    return out^


def _is(err: Optional[RequestError], want: RequestError) -> Bool:
    """Whether `err` holds the error `want`."""
    return Bool(err) and err.value() == want


def _is_report(err: Optional[ReportError], want: ReportError) -> Bool:
    """Whether `err` holds the error `want`."""
    return Bool(err) and err.value() == want


def _same_pairs(got: List[CapEntry], want: List[String]) -> Bool:
    """Whether the properties `got` are exactly the pairs `want` spell."""
    var expected = _pairs(want)
    if len(got) != len(expected):
        return False
    for i in range(len(expected)):
        if not (got[i] == expected[i]):
            return False
    return True


def _detected(key: String) -> Bool:
    """Whether `key` is one of the detected keys."""
    var keys = detected_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def test_a_text_set_orders_grows_and_compares() raises:
    var a = TextSet()
    for word in ["e", "b", "d", "a", "c", "b"]:
        _ = a.insert(String(word))
    assert_equal(len(a), 5)
    assert_false(a.is_empty())
    var members = a.to_list()
    assert_equal(members[0], "a")
    assert_equal(members[4], "e")
    var b = a.copy()
    assert_true(a == b)
    assert_false(a != b)
    _ = b.insert(String("f"))
    assert_true(a != b)
    var c = TextSet()
    for word in ["a", "b", "c", "d", "z"]:
        _ = c.insert(String(word))
    assert_equal(len(c), len(a))
    assert_true(a != c)
    assert_false(a.insert(String("a")))
    assert_true(a.contains(String("c")))
    assert_false(a.contains(String("q")))


def test_amounts_compare_and_name_what_they_hold() raises:
    var a = Amounts()
    assert_true(a.is_empty())
    assert_equal(len(a.whats()), 0)
    _ = a.insert(Consumable.Cpus, UInt64(4))
    _ = a.insert(Consumable.Gpus, UInt64(1))
    assert_false(a.is_empty())
    var whats = a.whats()
    assert_equal(len(whats), 2)
    var b = a.copy()
    assert_true(a == b)
    _ = b.insert(Consumable.Gpus, UInt64(2))
    assert_true(a != b)
    var old = b.insert(Consumable.Gpus, UInt64(3))
    assert_equal(old.value(), UInt64(2))
    assert_true(Consumable.Cpus < Consumable.Gpus or Consumable.Gpus < Consumable.Cpus)


def test_member_sets_compare_by_key_and_members() raises:
    var a = MemberSets()
    assert_false(Bool(a.get(String("xcode"))))
    assert_true(a.insert(String("xcode"), String("16E140")))
    assert_false(a.insert(String("xcode"), String("16E140")))
    assert_true(a.contains(String("xcode"), String("16E140")))
    assert_false(a.contains(String("xcode"), String("other")))
    assert_false(a.contains(String("vm.image"), String("16E140")))
    var b = a.copy()
    assert_true(a == b)
    _ = b.insert(String("xcode"), String("15F31d"))
    assert_true(a != b)
    var c = MemberSets()
    _ = c.insert(String("vm.image"), String("16E140"))
    assert_true(a != c)
    var d = MemberSets()
    d.ensure(String("a"))
    d.ensure(String("a"))
    assert_equal(d.__len__(), 1)
    assert_true(d.get(String("a")).value().is_empty())
    var e = MemberSets()
    assert_true(a != e)


def test_a_device_table_replaces_and_compares() raises:
    var table = DeviceTable()
    assert_false(Bool(table.get(String("x"))))
    var first = TextMap()
    _ = first.insert(String("class"), String("iPhone"))
    table.insert(String("dev-b"), first.copy())
    var second = TextMap()
    _ = second.insert(String("class"), String("iPad"))
    table.insert(String("dev-a"), second.copy())
    assert_equal(table.__len__(), 2)
    assert_equal(table.ids()[0], "dev-a")
    var other = table.copy()
    assert_true(table == other)
    var replacement = TextMap()
    _ = replacement.insert(String("class"), String("iPod"))
    other.insert(String("dev-b"), replacement^)
    assert_equal(other.__len__(), 2)
    assert_true(table != other)
    var fewer = DeviceTable()
    fewer.insert(String("dev-a"), second^)
    assert_true(table != fewer)
    assert_true(table.contains(String("dev-b")))
    assert_equal(other.get(String("dev-b")).value().get(String("class")).value(), "iPod")


def test_an_unmet_requirement_compares_by_variant_and_fields() raises:
    var a = Unmet.of_arch(Arch.Arm64)
    assert_true(a == Unmet.of_arch(Arch.Arm64))
    assert_true(a != Unmet.of_arch(Arch.X86_64))
    assert_true(a != Unmet.of_feature(String("avx2")))
    assert_true(Unmet.of_feature(String("a")) == Unmet.of_feature(String("a")))
    assert_true(Unmet.of_feature(String("a")) != Unmet.of_feature(String("b")))
    assert_true(Unmet.of_exact(String("k"), String("v")) == Unmet.of_exact(String("k"), String("v")))
    assert_true(Unmet.of_exact(String("k"), String("v")) != Unmet.of_exact(String("k"), String("w")))
    assert_true(Unmet.of_member(String("k"), String("v")) != Unmet.of_exact(String("k"), String("v")))
    assert_true(Unmet.no_device() == Unmet.no_device())
    assert_equal(String(Unmet.no_device()), "ios.device=1")
    var miss = Unmet.of_accelerator(AcceleratorMiss.Vendor)
    assert_true(miss == Unmet.of_accelerator(AcceleratorMiss.Vendor))
    assert_true(miss != Unmet.of_accelerator(AcceleratorMiss.Model))
    var d = Unmet.of_device(String("os_version"), String("26.0"), String("dev-a"), String("18.6"))
    assert_true(d == d.copy())
    assert_true(d != Unmet.of_device(String("os_version"), String("26.0"), String("dev-b"), String("18.6")))
    assert_true(d != Unmet.of_device(String("os_version"), String("26.0"), String("dev-a"), None))
    assert_true(d != Unmet.of_device(String("os_version"), String("27.0"), String("dev-a"), String("18.6")))
    assert_true(d != Unmet.of_device(String("os_build"), String("26.0"), String("dev-a"), String("18.6")))
    assert_equal(String(d), "ios.device.os_version=26.0 (device dev-a has 18.6)")
    var c = Unmet.of_consumable(Consumable.Gpus, UInt64(2), UInt64(1))
    assert_true(c == c.copy())
    assert_true(c != Unmet.of_consumable(Consumable.Gpus, UInt64(3), UInt64(1)))
    assert_true(c != Unmet.of_consumable(Consumable.Gpus, UInt64(2), UInt64(0)))
    assert_true(c != Unmet.of_consumable(Consumable.Cpus, UInt64(2), UInt64(1)))


def test_every_report_error_writes_its_message() raises:
    assert_equal(String(ReportError.NoArch()), 'the node report has no "arch" entry')
    assert_equal(
        String(ReportError.UnknownArch(UnknownArch(String("riscv64")))),
        String(UnknownArch(String("riscv64"))),
    )
    assert_equal(
        String(ReportError.Repeated(String("os"))),
        'node report entry "os" appears more than once',
    )
    assert_equal(
        String(ReportError.NoImageDigest(String("x"))),
        'node report entry vm.image="x" names no digest; the form is <name>@sha256:<64 lowercase hex digits>',
    )
    assert_equal(
        String(ReportError.BadDevice(String("x"))),
        'node report entry ios.device="x" is not a comma-separated list of k=v fields with an id',
    )
    assert_equal(
        String(ReportError.RepeatedDevice(String("dev-a"))),
        'node report names iOS device "dev-a" twice',
    )
    var accel = AccelError.BadVendor(String("X"))
    assert_equal(String(ReportError.Accelerator(accel.copy())), String(accel))
    assert_equal(
        String(ReportError.NotANumber(String("gpu"), String("one"))),
        'node report entry gpu="one" is not a whole number',
    )
    assert_true(ReportError.NoArch() == ReportError.NoArch())
    assert_true(ReportError.NoArch() != ReportError.Repeated(String("os")))
    assert_true(ReportError.BadDevice(String("a")) != ReportError.BadDevice(String("b")))
    assert_true(
        ReportError.Accelerator(accel.copy()) == ReportError.Accelerator(accel.copy())
    )
    assert_true(
        ReportError.NotANumber(String("a"), String("b"))
        != ReportError.NotANumber(String("a"), String("c"))
    )


def test_every_request_error_writes_its_message() raises:
    assert_equal(
        String(RequestError.NoImageDigest(String("x"))),
        'vm.image "x" names no digest; name an image as <name>@sha256:<64 lowercase hex digits>',
    )
    var accel = AccelError.BadVendor(String("X"))
    assert_equal(String(RequestError.Accelerator(accel.copy())), String(accel))
    assert_equal(
        String(RequestError.ReportOnly(String("vm.slots"))),
        '"vm.slots" is reported by a node and cannot be requested',
    )
    assert_equal(
        String(RequestError.UnknownDeviceAttribute(String("ios.device.os"))),
        '"ios.device.os" is not an iOS device attribute; a request may name ios.device.class,'
        " ios.device.product_type, ios.device.os_version and ios.device.os_build",
    )
    assert_equal(
        String(RequestError.DeviceAttributeAlone(String("ios.device.class"))),
        '"ios.device.class" names an iOS device attribute, but the request has no ios.device=1',
    )
    assert_equal(
        String(RequestError.DeviceNotOnMacos(String("linux"))),
        'ios.device asks for a device attached to a Mac, but the request asks for os "linux"',
    )
    assert_true(RequestError.Repeated(String("a")) == RequestError.Repeated(String("a")))
    assert_true(RequestError.Repeated(String("a")) != RequestError.Repeated(String("b")))


def test_a_platform_error_compares_by_variant() raises:
    var never = FromPlatformError.NeverServed(String("m"))
    assert_true(never == FromPlatformError.NeverServed(String("m")))
    assert_true(never != FromPlatformError.NeverServed(String("n")))
    var invalid = FromPlatformError.Invalid(RequestError.Repeated(String("os")))
    assert_true(invalid == FromPlatformError.Invalid(RequestError.Repeated(String("os"))))
    assert_true(invalid != FromPlatformError.Invalid(RequestError.Repeated(String("arch"))))
    assert_true(invalid != never)


def test_an_accelerator_request_compares_field_by_field() raises:
    var a = AcceleratorRequest.default()
    var b = AcceleratorRequest.default()
    assert_true(a == b)
    a.vendor = String("nvidia")
    assert_true(a != b)
    assert_true(b != a)
    b.vendor = String("nvidia")
    assert_true(a == b)
    b.vendor = String("amd")
    assert_true(a != b)


def test_a_hex_value_is_read_in_either_case() raises:
    var upper = List[PciFunction]()
    upper.append(PciFunction(String("0x03000A\n"), String("0x10DE\n")))
    var lower = List[PciFunction]()
    lower.append(PciFunction(String("0x03000a\n"), String("0x10de\n")))
    assert_equal(gpus_from_linux_pci(upper), gpus_from_linux_pci(lower))


def test_cpu_caps_compare_by_arch_and_features() raises:
    var a = CpuCaps.from_linux_cpuinfo("flags\t: fpu sse2\n")
    var b = CpuCaps.from_linux_cpuinfo("flags\t: fpu sse2\n")
    assert_true(a == b)
    assert_true(a != CpuCaps.from_linux_cpuinfo("flags\t: fpu sse2 lm\n"))
    assert_true(a != CpuCaps.from_linux_cpuinfo("Features\t: fp asimd\n"))


def main() raises:
    test_a_text_set_orders_grows_and_compares()
    test_amounts_compare_and_name_what_they_hold()
    test_member_sets_compare_by_key_and_members()
    test_a_device_table_replaces_and_compares()
    test_an_unmet_requirement_compares_by_variant_and_fields()
    test_every_report_error_writes_its_message()
    test_every_request_error_writes_its_message()
    test_a_platform_error_compares_by_variant()
    test_an_accelerator_request_compares_field_by_field()
    test_a_hex_value_is_read_in_either_case()
    test_cpu_caps_compare_by_arch_and_features()
    print("test_values: PASS")
