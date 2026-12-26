# =============================================================================
# test_gpu.mojo: GPU counts from each node class's fixture, and `gpu` requests
# against them.
#
# The ported tests of crates/js-caps/tests/gpu.rs:
# a_gpu_server_counts_its_gpus_and_not_its_management_vga,
# a_workstation_counts_its_card_once, malformed_pci_values_are_named,
# an_apple_silicon_mac_has_one_gpu, a_macs_gpu_core_count_is_the_registry_line,
# a_chips_metal_family_follows_its_generation, gpu_is_a_count,
# gpu_takes_one_count, gpu_kind_is_an_exact_key_only_a_native_gpu_reports.
#
# The Rust test reads the PCI fixtures from a directory that mirrors
# `/sys/bus/pci/devices`; here the `(class, vendor)` file text of each node
# class's functions, as sysfs prints it, is in the test (`_pci`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import (
    Consumable,
    CpuCaps,
    ParseError,
    PciFunction,
    gpu_cores_from_macos_ioreg,
    gpus_from_linux_pci,
    gpus_from_macos_sysctl,
    metal_family_of_apple_chip,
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
# The fixture apple_m3_ultra.sysctl of the Rust crate, as the text the OS prints.
comptime SYSCTL: StaticString = """hw.optional.arm.FEAT_FlagM: 1
hw.optional.arm.FEAT_FlagM2: 1
hw.optional.arm.FEAT_FHM: 1
hw.optional.arm.FEAT_DotProd: 1
hw.optional.arm.FEAT_SHA3: 1
hw.optional.arm.FEAT_RDM: 1
hw.optional.arm.FEAT_LSE: 1
hw.optional.arm.FEAT_SHA256: 1
hw.optional.arm.FEAT_SHA512: 1
hw.optional.arm.FEAT_SHA1: 1
hw.optional.arm.FEAT_AES: 1
hw.optional.arm.FEAT_PMULL: 1
hw.optional.arm.FEAT_SPECRES: 0
hw.optional.arm.FEAT_SB: 1
hw.optional.arm.FEAT_FRINTTS: 1
hw.optional.arm.FEAT_LRCPC: 1
hw.optional.arm.FEAT_LRCPC2: 1
hw.optional.arm.FEAT_FCMA: 1
hw.optional.arm.FEAT_JSCVT: 1
hw.optional.arm.FEAT_PAuth: 1
hw.optional.arm.FEAT_PAuth2: 1
hw.optional.arm.FEAT_FPAC: 1
hw.optional.arm.FEAT_DPB: 1
hw.optional.arm.FEAT_DPB2: 1
hw.optional.arm.FEAT_BF16: 1
hw.optional.arm.FEAT_I8MM: 1
hw.optional.arm.FEAT_WFxT: 0
hw.optional.arm.FEAT_RPRES: 1
hw.optional.arm.FEAT_ECV: 1
hw.optional.arm.FEAT_AFP: 1
hw.optional.arm.FEAT_LSE2: 1
hw.optional.arm.FEAT_CSV2: 1
hw.optional.arm.FEAT_CSV3: 1
hw.optional.arm.FEAT_DIT: 1
hw.optional.arm.FEAT_FP16: 1
hw.optional.arm.FEAT_SSBS: 1
hw.optional.arm.FEAT_BTI: 1
hw.optional.arm.FEAT_SME: 0
hw.optional.arm.FEAT_SME2: 0
hw.optional.arm.SME_F32F32: 0
hw.optional.arm.SME_BI32I32: 0
hw.optional.arm.SME_B16F32: 0
hw.optional.arm.SME_F16F32: 0
hw.optional.arm.SME_I8I32: 0
hw.optional.arm.SME_I16I32: 0
hw.optional.arm.FEAT_SME_F64F64: 0
hw.optional.arm.FEAT_SME_I16I64: 0
hw.optional.arm.FP_SyncExceptions: 1
hw.optional.arm.FEAT_CRC32: 1
hw.optional.floatingpoint: 1
hw.optional.AdvSIMD: 1
hw.optional.AdvSIMD_HPFPCvt: 1
hw.optional.ucnormal_mem: 1
hw.optional.arm64: 1
hw.optional.armv8_1_atomics: 1
hw.optional.armv8_2_fhm: 1
hw.optional.armv8_2_sha512: 1
hw.optional.armv8_2_sha3: 1
hw.optional.armv8_3_compnum: 1
hw.optional.armv8_crc32: 1
hw.optional.armv8_gpi: 1
hw.optional.neon: 1
hw.optional.neon_hpfp: 1
hw.optional.neon_fp16: 1
hw.optional.watchpoint: 4
hw.optional.breakpoint: 6
"""
# The fixture apple_m3_ultra.ioreg of the Rust crate, as the text the OS prints.
comptime IOREG: StaticString = """+-o AGXAcceleratorG15X  <class AGXAcceleratorG15X, id 0x100000a1c, registered, matched, active, busy 0 (0 ms), retain 28>
    {
      \"IOClass\" = \"AGXAcceleratorG15X\"
      \"IOProviderClass\" = \"AGXAccelerator\"
      \"model\" = \"Apple M3 Ultra\"
      \"gpu-core-count\" = 80
      \"MetalPluginName\" = \"AGXMetalG15X\"
      \"IOPersonalityPublisher\" = \"com.apple.AGX\"
    }

"""
# The fixture skylake_sp_platinum_8180.cpuinfo of the Rust crate, as the text the OS prints.
comptime SKYLAKE: StaticString = """processor\t: 0
vendor_id\t: GenuineIntel
cpu family\t: 6
model\t\t: 85
model name\t: Intel(R) Xeon(R) Platinum 8180 CPU @ 2.50GHz
stepping\t: 4
microcode\t: 0xb000040
cpu MHz\t\t: 2500.000
cache size\t: 39424 KB
physical id\t: 0
siblings\t: 56
core id\t\t: 0
cpu cores\t: 28
apicid\t\t: 0
initial apicid\t: 0
fpu\t\t: yes
fpu_exception\t: yes
cpuid level\t: 20
wp\t\t: yes
flags\t\t: fpu vme de pse tsc msr pae mce cx8 apic sep mtrr pge mca cmov pat pse36 clflush dts acpi mmx fxsr sse sse2 ss ht tm pbe syscall nx pdpe1gb rdtscp lm constant_tsc art arch_perfmon pebs bts rep_good nopl xtopology nonstop_tsc cpuid aperfmperf pni pclmulqdq dtes64 monitor ds_cpl vmx smx est tm2 ssse3 sdbg fma cx16 xtpr pdcm pcid dca sse4_1 sse4_2 x2apic movbe popcnt tsc_deadline_timer aes xsave avx f16c rdrand lahf_lm abm 3dnowprefetch cpuid_fault epb cat_l3 cdp_l3 invpcid_single pti intel_ppin ssbd mba ibrs ibpb stibp tpr_shadow flexpriority ept vpid ept_ad fsgsbase tsc_adjust bmi1 hle avx2 smep bmi2 erms invpcid rtm cqm mpx rdt_a avx512f avx512dq rdseed adx smap clflushopt clwb intel_pt avx512cd avx512bw avx512vl xsaveopt xsavec xgetbv1 xsaves cqm_llc cqm_occup_llc cqm_mbm_total cqm_mbm_local dtherm ida arat pln pts hwp hwp_act_window hwp_epp hwp_pkg_req vnmi pku ospke md_clear flush_l1d arch_capabilities
vmx flags\t: vnmi preemption_timer posted_intr invvpid ept_x_only ept_ad ept_1gb flexpriority apicv tsc_offset vtpr mtf vapic ept vpid unrestricted_guest vapic_reg vid ple shadow_vmcs pml
bugs\t\t: cpu_meltdown spectre_v1 spectre_v2 spec_store_bypass l1tf mds swapgs taa itlb_multihit mmio_stale_data retbleed
bogomips\t: 5000.00
clflush size\t: 64
cache_alignment\t: 64
address sizes\t: 46 bits physical, 48 bits virtual
power management:

processor\t: 1
vendor_id\t: GenuineIntel
cpu family\t: 6
model\t\t: 85
model name\t: Intel(R) Xeon(R) Platinum 8180 CPU @ 2.50GHz
stepping\t: 4
microcode\t: 0xb000040
cpu MHz\t\t: 2500.000
cache size\t: 39424 KB
physical id\t: 0
siblings\t: 56
core id\t\t: 1
cpu cores\t: 28
apicid\t\t: 2
initial apicid\t: 2
fpu\t\t: yes
fpu_exception\t: yes
cpuid level\t: 20
wp\t\t: yes
flags\t\t: fpu vme de pse tsc msr pae mce cx8 apic sep mtrr pge mca cmov pat pse36 clflush dts acpi mmx fxsr sse sse2 ss ht tm pbe syscall nx pdpe1gb rdtscp lm constant_tsc art arch_perfmon pebs bts rep_good nopl xtopology nonstop_tsc cpuid aperfmperf pni pclmulqdq dtes64 monitor ds_cpl vmx smx est tm2 ssse3 sdbg fma cx16 xtpr pdcm pcid dca sse4_1 sse4_2 x2apic movbe popcnt tsc_deadline_timer aes xsave avx f16c rdrand lahf_lm abm 3dnowprefetch cpuid_fault epb cat_l3 cdp_l3 invpcid_single pti intel_ppin ssbd mba ibrs ibpb stibp tpr_shadow flexpriority ept vpid ept_ad fsgsbase tsc_adjust bmi1 hle avx2 smep bmi2 erms invpcid rtm cqm mpx rdt_a avx512f avx512dq rdseed adx smap clflushopt clwb intel_pt avx512cd avx512bw avx512vl xsaveopt xsavec xgetbv1 xsaves cqm_llc cqm_occup_llc cqm_mbm_total cqm_mbm_local dtherm ida arat pln pts hwp hwp_act_window hwp_epp hwp_pkg_req vnmi pku ospke md_clear flush_l1d arch_capabilities
vmx flags\t: vnmi preemption_timer posted_intr invvpid ept_x_only ept_ad ept_1gb flexpriority apicv tsc_offset vtpr mtf vapic ept vpid unrestricted_guest vapic_reg vid ple shadow_vmcs pml
bugs\t\t: cpu_meltdown spectre_v1 spectre_v2 spec_store_bypass l1tf mds swapgs taa itlb_multihit mmio_stale_data retbleed
bogomips\t: 5000.00
clflush size\t: 64
cache_alignment\t: 64
address sizes\t: 46 bits physical, 48 bits virtual
power management:

"""


def _pci(node_class: String) -> List[PciFunction]:
    """The `(class, vendor)` file text of every PCI function of a node class,
    as sysfs lays out `/sys/bus/pci/devices`."""
    var out = List[PciFunction]()
    if node_class == "gpu_server_4x":
        out.append(PciFunction(String("0x030000\n"), String("0x1a03\n")))
        for _ in range(4):
            out.append(PciFunction(String("0x030200\n"), String("0x10de\n")))
        out.append(PciFunction(String("0x020000\n"), String("0x15b3\n")))
    elif node_class == "cpu_server":
        out.append(PciFunction(String("0x030000\n"), String("0x1a03\n")))
        out.append(PciFunction(String("0x020000\n"), String("0x8086\n")))
    else:
        out.append(PciFunction(String("0x030000\n"), String("0x8086\n")))
        out.append(PciFunction(String("0x030000\n"), String("0x1002\n")))
        out.append(PciFunction(String("0x040300\n"), String("0x1002\n")))
    return out^


def _count(node_class: String) raises ParseError -> UInt64:
    return gpus_from_linux_pci(_pci(node_class))


def _pci_error(class_: String, vendor: String) -> Optional[ParseError]:
    """The error a single PCI function of `class_` and `vendor` raises, or
    None."""
    var functions = List[PciFunction]()
    functions.append(PciFunction(class_.copy(), vendor.copy()))
    try:
        _ = gpus_from_linux_pci(functions)
    except e:
        return Optional[ParseError](e^)
    return None


def _sysctl_error(text: String) -> Optional[ParseError]:
    """The error `gpus_from_macos_sysctl` raises for `text`, or None."""
    try:
        _ = gpus_from_macos_sysctl(text)
    except e:
        return Optional[ParseError](e^)
    return None


def _gpu_node(gpus: UInt64) raises ParseError -> NodeCaps:
    var node = NodeCaps(CpuCaps.from_linux_cpuinfo(String(SKYLAKE)))
    _ = node.consumables.insert(Consumable.Gpus, gpus)
    return node^


def test_a_gpu_server_counts_its_gpus_and_not_its_management_vga() raises:
    assert_equal(_count("gpu_server_4x"), UInt64(4))
    assert_equal(_count("cpu_server"), UInt64(0))


def test_a_workstation_counts_its_card_once() raises:
    assert_equal(_count("workstation_amd"), UInt64(1))
    assert_equal(gpus_from_linux_pci(List[PciFunction]()), UInt64(0))


def test_malformed_pci_values_are_named() raises:
    assert_false(Bool(_pci_error(String("0x030000"), String("0x10de"))))
    assert_equal(
        gpus_from_linux_pci([PciFunction(String("0x030000"), String("0x10de"))]),
        UInt64(1),
    )
    var bad: List[String] = [
        "030000\n", "0x10de\n", "030000\n",
        "0x0300\n", "0x10de\n", "0x0300\n",
        "0x03000g\n", "0x10de\n", "0x03000g\n",
        "0x030000\n", "0x10de0\n", "0x10de0\n",
        "0x030000\n", "0x10de\n\n", "0x10de\n\n",
        "0x030000\n", "0x+0de", "0x+0de",
    ]
    for i in range(6):
        var found = _pci_error(bad[3 * i], bad[3 * i + 1])
        assert_true(Bool(found))
        assert_true(found.value() == ParseError.PciValue(bad[3 * i + 2].copy()))


def test_an_apple_silicon_mac_has_one_gpu() raises:
    assert_equal(gpus_from_macos_sysctl(String(SYSCTL)), UInt64(1))
    var found = _sysctl_error("hw.optional.avx2_0: 1\n")
    assert_true(found.value() == ParseError.NotArm64Mac())


def test_a_macs_gpu_core_count_is_the_registry_line() raises:
    assert_equal(gpu_cores_from_macos_ioreg(String(IOREG)).value(), UInt64(80))
    var none: List[String] = [
        "",
        '+-o AGXAcceleratorG15X\n  "model" = 80\n',
        '"gpu-core-count" = many\n',
        '"gpu-core-count" = 0\n',
        '"gpu-core-count"\n',
        '"gpu-core-count-extra" = 7\n',
    ]
    for i in range(len(none)):
        assert_false(Bool(gpu_cores_from_macos_ioreg(none[i])))
    # Property lines under tree art, and a count nested in another node's dict.
    var tree = String(
        '+-o AGXAcceleratorG15X  <class AGXAcceleratorG15X>\n  | {\n  |   "model" = "Apple M3 Ultra"\n  |   "gpu-core-count" = 80\n  | | "x" = 1\n  | }\n'
    )
    assert_equal(gpu_cores_from_macos_ioreg(tree).value(), UInt64(80))
    var deep = String('  | | | "gpu-core-count" = 60\n')
    assert_equal(gpu_cores_from_macos_ioreg(deep).value(), UInt64(60))
    var nested = String('  "IOKitDiagnostics" = {"gpu-core-count"=7}\n')
    assert_false(Bool(gpu_cores_from_macos_ioreg(nested)))
    var two = String('"gpu-core-count" = 10\n"gpu-core-count" = 40\n')
    assert_equal(gpu_cores_from_macos_ioreg(two).value(), UInt64(10))


def test_a_chips_metal_family_follows_its_generation() raises:
    var known: List[String] = [
        "Apple M1", "Apple M1 Max", "Apple M2 Pro", "Apple M3 Ultra", "Apple M4",
    ]
    var families: List[UInt32] = [7, 7, 8, 9, 9]
    for i in range(5):
        assert_equal(metal_family_of_apple_chip(known[i]).value(), families[i])
    var unknown: List[String] = [
        "",
        "Apple M",
        "Apple M0",
        "Apple M5 Max",
        "Apple M6",
        "Apple M12",
        "Intel(R) Xeon(R)",
        "Apple A17 Pro",
        "Apple Mx",
        "Apple M99999999999",
    ]
    for i in range(len(unknown)):
        assert_false(Bool(metal_family_of_apple_chip(unknown[i])))


def test_gpu_is_a_count() raises:
    var one = _req(["gpu", "1"])
    assert_true(one.matches(_gpu_node(1)))
    assert_true(one.matches(_gpu_node(_count("gpu_server_4x"))))
    assert_true(
        _only(
            one.unmet(_gpu_node(0)),
            Unmet.of_consumable(Consumable.Gpus, UInt64(1), UInt64(0)),
        )
    )
    var bare = NodeCaps(_gpu_node(0).cpu.copy())
    assert_false(one.matches(bare))
    assert_false(_req(["gpu", "2"]).matches(_gpu_node(1)))
    assert_equal(String(Consumable.Gpus), "gpu")


def test_gpu_takes_one_count() raises:
    for v in ["yes", "-1", "nvidia"]:
        assert_true(
            _is(
                _request_error(["gpu", String(v)]),
                RequestError.BadValue(String("gpu"), String(v)),
            )
        )
    assert_true(
        _is(_request_error(["gpu", "1", "gpu", "1"]), RequestError.Repeated(String("gpu")))
    )


def test_gpu_kind_is_an_exact_key_only_a_native_gpu_reports() raises:
    var base: List[String] = ["arch", "arm64", "os", "macos", "gpu", "1"]
    var mac_entries = base.copy()
    mac_entries.extend(
        ["gpu.kind", "native", "gpu.cores", "80", "gpu.metal_family", "9"]
    )
    var mac = _report(mac_entries)
    assert_equal(mac.exact.get(String("gpu.kind")).value(), "native")
    var native = _req(["gpu.kind", "native"])
    assert_true(native.matches(mac))
    assert_false(native.matches(_report(base)))
    var virtual_entries = base.copy()
    virtual_entries.extend(["gpu.kind", "virtual"])
    assert_false(native.matches(_report(virtual_entries)))
    var shown = _shown(native.unmet(_report(base)))
    assert_equal(len(shown), 1)
    assert_equal(shown[0], "gpu.kind=native")
    for key in ["gpu.cores", "gpu.metal_family"]:
        assert_true(
            _is(
                _request_error([String(key), "1"]),
                RequestError.UnknownKey(String(key)),
            )
        )
    var twice = _report_error(
        ["arch", "arm64", "gpu.kind", "native", "gpu.kind", "native"]
    )
    assert_true(Bool(twice))


def main() raises:
    test_a_gpu_server_counts_its_gpus_and_not_its_management_vga()
    test_a_workstation_counts_its_card_once()
    test_malformed_pci_values_are_named()
    test_an_apple_silicon_mac_has_one_gpu()
    test_a_macs_gpu_core_count_is_the_registry_line()
    test_a_chips_metal_family_follows_its_generation()
    test_gpu_is_a_count()
    test_gpu_takes_one_count()
    test_gpu_kind_is_an_exact_key_only_a_native_gpu_reports()
    print("test_gpu: PASS")
