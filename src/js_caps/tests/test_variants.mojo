# =============================================================================
# test_variants.mojo: the variant predicates of the three error and mismatch
# types, the comparison operators of the value types, and their small
# accessors. Rust matches on an enum, so the ported tests never ask a value
# "which variant are you"; in Mojo the `is_*` predicates are that question.
#
# Each family below builds every variant (the refused ones through the real
# parsing calls that raise them) and checks a full truth table: a predicate is
# true for exactly its own variant and false for all the others. Catches a
# predicate that tests the wrong tag, so a caller branches on the wrong
# refusal, and an operator that answers the same for equal and unequal values.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import (
    AcceleratorMiss,
    Arch,
    CapEntry,
    Consumable,
    CpuCaps,
    DeviceTable,
    IsaLevel,
    MemberSets,
    NodeCaps,
    PciFunction,
    ReportError,
    Request,
    RequestError,
    TextMap,
    Unmet,
    X86Level,
    node_caps_from_report,
)


def _pairs(items: List[String]) -> List[CapEntry]:
    """The properties `items` spell: key, value, key, value, ..."""
    var out = List[CapEntry]()
    var i = 0
    while i + 1 < len(items):
        out.append(CapEntry(items[i].copy(), items[i + 1].copy()))
        i += 2
    return out^


def _report_error(items: List[String]) -> ReportError:
    """The error a node report of exactly `items` raises."""
    try:
        _ = node_caps_from_report(_pairs(items))
    except e:
        return e^
    return ReportError.NoArch()


def _request_error(items: List[String]) -> RequestError:
    """The error `Request.parse` raises for `items`."""
    try:
        _ = Request.parse(_pairs(items))
    except e:
        return e^
    return RequestError.UnknownKey(String("parsed"))


def _one_hot(flags: List[Bool], at: Int) -> Bool:
    """Whether `flags` is true at `at` and false everywhere else."""
    for i in range(len(flags)):
        if flags[i] != (i == at):
            return False
    return True


def _report_flags(e: ReportError) -> List[Bool]:
    """Every `is_*` predicate of `e`, in variant order."""
    return [
        e.is_no_arch(),
        e.is_unknown_arch(),
        e.is_repeated(),
        e.is_no_image_digest(),
        e.is_bad_device(),
        e.is_repeated_device(),
        e.is_accelerator(),
        e.is_not_a_number(),
    ]


def _request_flags(e: RequestError) -> List[Bool]:
    """Every `is_*` predicate of `e`, in variant order."""
    return [
        e.is_unknown_key(),
        e.is_bad_value(),
        e.is_repeated(),
        e.is_no_image_digest(),
        e.is_accelerator(),
        e.is_report_only(),
        e.is_unknown_device_attribute(),
        e.is_device_attribute_alone(),
        e.is_device_not_on_macos(),
    ]


def _unmet_flags(u: Unmet) -> List[Bool]:
    """Every `is_*` predicate of `u`, in variant order."""
    return [
        u.is_arch(),
        u.is_isa_level(),
        u.is_feature(),
        u.is_exact(),
        u.is_member(),
        u.is_consumable(),
        u.is_no_device(),
        u.is_accelerator(),
        u.is_device(),
    ]


def test_each_report_error_answers_true_to_only_its_own_predicate() raises:
    var errors = List[ReportError]()
    errors.append(_report_error([]))
    errors.append(_report_error(["arch", "riscv64"]))
    errors.append(_report_error(["arch", "x86_64", "accelerator.model", "a", "accelerator.model", "b"]))
    errors.append(_report_error(["arch", "arm64", "vm.image", "x"]))
    errors.append(_report_error(["arch", "arm64", "ios.device", "class=iPhone"]))
    errors.append(_report_error(["arch", "arm64", "ios.device", "id=a", "ios.device", "id=a,class=iPad"]))
    errors.append(_report_error(["arch", "x86_64", "accelerator.model", "A100"]))
    errors.append(_report_error(["arch", "x86_64", "gpu", "one"]))
    for i in range(len(errors)):
        assert_true(_one_hot(_report_flags(errors[i]), i))


def test_each_request_error_answers_true_to_only_its_own_predicate() raises:
    var errors = List[RequestError]()
    errors.append(_request_error(["tier", "gold"]))
    errors.append(_request_error(["ios.device", "1", "ios.device.class", ""]))
    errors.append(_request_error(["ios.device", "1", "ios.device", "1"]))
    errors.append(_request_error(["vm.image", "x"]))
    errors.append(_request_error(["accelerator.form-factor", "oam"]))
    errors.append(_request_error(["vm.slots", "2"]))
    errors.append(_request_error(["ios.device", "1", "ios.device.os", "x"]))
    errors.append(_request_error(["ios.device.class", "iPhone"]))
    errors.append(_request_error(["ios.device", "1", "os", "linux"]))
    for i in range(len(errors)):
        assert_true(_one_hot(_request_flags(errors[i]), i))


def test_each_unmet_requirement_answers_true_to_only_its_own_predicate() raises:
    var unmet = List[Unmet]()
    unmet.append(Unmet.of_arch(Arch.Arm64))
    unmet.append(Unmet.of_isa_level(IsaLevel.X86_64(X86Level.V4)))
    unmet.append(Unmet.of_feature(String("avx2")))
    unmet.append(Unmet.of_exact(String("os"), String("macos")))
    unmet.append(Unmet.of_member(String("xcode"), String("16E140")))
    unmet.append(Unmet.of_consumable(Consumable.Cpus, UInt64(8), UInt64(4)))
    unmet.append(Unmet.no_device())
    unmet.append(Unmet.of_accelerator(AcceleratorMiss.Vendor))
    unmet.append(Unmet.of_device(String("os_version"), String("26.0"), String("dev-a"), None))
    for i in range(len(unmet)):
        assert_true(_one_hot(_unmet_flags(unmet[i]), i))


def test_an_unmet_requirement_found_by_matching_answers_its_own_predicate() raises:
    var node = NodeCaps(CpuCaps.from_linux_cpuinfo("flags\t: fpu sse2\n"))
    _ = node.consumables.insert(Consumable.Cpus, UInt64(4))
    var by_arch = Request.parse(_pairs(["arch", "arm64"])).unmet(node)
    assert_equal(len(by_arch), 1)
    assert_true(_one_hot(_unmet_flags(by_arch[0]), 0))
    var by_cpus = Request.parse(_pairs(["cpus", "8"])).unmet(node)
    assert_equal(len(by_cpus), 1)
    assert_true(_one_hot(_unmet_flags(by_cpus[0]), 5))
    var by_device = Request.parse(_pairs(["ios.device", "1"])).unmet(node)
    assert_equal(len(by_device), 1)
    assert_true(_one_hot(_unmet_flags(by_device[0]), 6))


def test_consumables_order_and_compare_by_position() raises:
    var cpus = Consumable.Cpus
    var gpus = Consumable.Gpus
    assert_true(cpus != gpus)
    assert_false(cpus != Consumable.Cpus)
    assert_true(cpus <= gpus)
    assert_true(cpus <= Consumable.Cpus)
    assert_false(gpus <= cpus)
    assert_true(gpus > cpus)
    assert_false(cpus > gpus)
    assert_false(cpus > Consumable.Cpus)
    assert_true(gpus >= cpus)
    assert_true(gpus >= Consumable.Gpus)
    assert_false(cpus >= gpus)


def test_member_sets_name_their_keys_in_ascending_order() raises:
    var sets = MemberSets()
    assert_equal(len(sets.keys()), 0)
    _ = sets.insert(String("xcode"), String("16E140"))
    _ = sets.insert(String("vm.image"), String("a"))
    var keys = sets.keys()
    assert_equal(len(keys), 2)
    assert_equal(keys[0], "vm.image")
    assert_equal(keys[1], "xcode")


def test_a_device_table_is_empty_until_a_device_is_added() raises:
    var table = DeviceTable()
    assert_true(table.is_empty())
    var attrs = TextMap()
    _ = attrs.insert(String("class"), String("iPhone"))
    table.insert(String("dev-a"), attrs^)
    assert_false(table.is_empty())


def test_node_caps_differ_when_any_part_differs() raises:
    var a = NodeCaps(CpuCaps.from_linux_cpuinfo("flags\t: fpu sse2\n"))
    var b = a.copy()
    assert_true(a == b)
    assert_false(a != b)
    _ = b.consumables.insert(Consumable.Cpus, UInt64(2))
    assert_true(a != b)
    assert_false(a == b)
    var c = NodeCaps(CpuCaps.from_linux_cpuinfo("Features\t: fp asimd\n"))
    assert_true(a != c)


def test_pci_functions_compare_by_class_and_vendor() raises:
    var a = PciFunction(String("0x030000"), String("0x10de"))
    assert_true(a == PciFunction(String("0x030000"), String("0x10de")))
    assert_false(a == PciFunction(String("0x030200"), String("0x10de")))
    assert_false(a == PciFunction(String("0x030000"), String("0x1002")))


def main() raises:
    test_each_report_error_answers_true_to_only_its_own_predicate()
    test_each_request_error_answers_true_to_only_its_own_predicate()
    test_each_unmet_requirement_answers_true_to_only_its_own_predicate()
    test_an_unmet_requirement_found_by_matching_answers_its_own_predicate()
    test_consumables_order_and_compare_by_position()
    test_member_sets_name_their_keys_in_ascending_order()
    test_a_device_table_is_empty_until_a_device_is_added()
    test_node_caps_differ_when_any_part_differs()
    test_pci_functions_compare_by_class_and_vendor()
    print("test_variants: PASS")
