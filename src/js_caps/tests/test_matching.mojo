# =============================================================================
# test_matching.mojo: requests against the node classes' fixture capabilities.
#
# The ported tests of crates/js-caps/tests/matching.rs: skylake_serves_v3,
# broadwell_does_not_serve_v4, levels_do_not_cross_families,
# features_are_a_subset, consumables_are_minimums,
# xcode_is_matched_by_membership, a_request_names_one_xcode, arch_is_exact,
# a_label_key_is_unknown_in_a_request_and_skipped_in_a_report,
# parse_rejects_what_it_cannot_compare,
# a_request_is_written_as_the_properties_it_parses_from,
# a_device_request_is_written_as_the_properties_it_parses_from.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import Arch, Consumable, CpuCaps, IsaLevel, X86Level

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
# The fixture broadwell_e5_2699_v4.cpuinfo of the Rust crate, as the text the OS prints.
comptime BROADWELL: StaticString = """processor\t: 0
vendor_id\t: GenuineIntel
cpu family\t: 6
model\t\t: 79
model name\t: Intel(R) Xeon(R) CPU E5-2699 v4 @ 2.20GHz
stepping\t: 1
microcode\t: 0xb000040
cpu MHz\t\t: 2200.000
cache size\t: 56320 KB
physical id\t: 0
siblings\t: 44
core id\t\t: 0
cpu cores\t: 22
apicid\t\t: 0
initial apicid\t: 0
fpu\t\t: yes
fpu_exception\t: yes
cpuid level\t: 20
wp\t\t: yes
flags\t\t: fpu vme de pse tsc msr pae mce cx8 apic sep mtrr pge mca cmov pat pse36 clflush dts acpi mmx fxsr sse sse2 ss ht tm pbe syscall nx pdpe1gb rdtscp lm constant_tsc arch_perfmon pebs bts rep_good nopl xtopology nonstop_tsc cpuid aperfmperf pni pclmulqdq dtes64 monitor ds_cpl vmx smx est tm2 ssse3 sdbg fma cx16 xtpr pdcm pcid dca sse4_1 sse4_2 x2apic movbe popcnt tsc_deadline_timer aes xsave avx f16c rdrand lahf_lm abm 3dnowprefetch cpuid_fault epb cat_l3 cdp_l3 invpcid_single pti intel_ppin ssbd ibrs ibpb stibp tpr_shadow flexpriority ept vpid ept_ad fsgsbase tsc_adjust bmi1 hle avx2 smep bmi2 erms invpcid rtm cqm rdt_a rdseed adx smap intel_pt xsaveopt cqm_llc cqm_occup_llc cqm_mbm_total cqm_mbm_local dtherm ida arat pln pts vnmi md_clear flush_l1d
vmx flags\t: vnmi preemption_timer posted_intr invvpid ept_x_only ept_ad ept_1gb flexpriority apicv tsc_offset vtpr mtf vapic ept vpid unrestricted_guest vapic_reg vid ple shadow_vmcs pml
bugs\t\t: cpu_meltdown spectre_v1 spectre_v2 spec_store_bypass l1tf mds swapgs taa itlb_multihit mmio_stale_data retbleed
bogomips\t: 4399.99
clflush size\t: 64
cache_alignment\t: 64
address sizes\t: 46 bits physical, 48 bits virtual
power management:

processor\t: 1
vendor_id\t: GenuineIntel
cpu family\t: 6
model\t\t: 79
model name\t: Intel(R) Xeon(R) CPU E5-2699 v4 @ 2.20GHz
stepping\t: 1
microcode\t: 0xb000040
cpu MHz\t\t: 2200.000
cache size\t: 56320 KB
physical id\t: 0
siblings\t: 44
core id\t\t: 1
cpu cores\t: 22
apicid\t\t: 2
initial apicid\t: 2
fpu\t\t: yes
fpu_exception\t: yes
cpuid level\t: 20
wp\t\t: yes
flags\t\t: fpu vme de pse tsc msr pae mce cx8 apic sep mtrr pge mca cmov pat pse36 clflush dts acpi mmx fxsr sse sse2 ss ht tm pbe syscall nx pdpe1gb rdtscp lm constant_tsc arch_perfmon pebs bts rep_good nopl xtopology nonstop_tsc cpuid aperfmperf pni pclmulqdq dtes64 monitor ds_cpl vmx smx est tm2 ssse3 sdbg fma cx16 xtpr pdcm pcid dca sse4_1 sse4_2 x2apic movbe popcnt tsc_deadline_timer aes xsave avx f16c rdrand lahf_lm abm 3dnowprefetch cpuid_fault epb cat_l3 cdp_l3 invpcid_single pti intel_ppin ssbd ibrs ibpb stibp tpr_shadow flexpriority ept vpid ept_ad fsgsbase tsc_adjust bmi1 hle avx2 smep bmi2 erms invpcid rtm cqm rdt_a rdseed adx smap intel_pt xsaveopt cqm_llc cqm_occup_llc cqm_mbm_total cqm_mbm_local dtherm ida arat pln pts vnmi md_clear flush_l1d
vmx flags\t: vnmi preemption_timer posted_intr invvpid ept_x_only ept_ad ept_1gb flexpriority apicv tsc_offset vtpr mtf vapic ept vpid unrestricted_guest vapic_reg vid ple shadow_vmcs pml
bugs\t\t: cpu_meltdown spectre_v1 spectre_v2 spec_store_bypass l1tf mds swapgs taa itlb_multihit mmio_stale_data retbleed
bogomips\t: 4399.99
clflush size\t: 64
cache_alignment\t: 64
address sizes\t: 46 bits physical, 48 bits virtual
power management:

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
# The fixture ampere_altra_max_m128_30.cpuinfo of the Rust crate, as the text the OS prints.
comptime AMPERE: StaticString = """processor\t: 0
BogoMIPS\t: 50.00
Features\t: fp asimd evtstrm aes pmull sha1 sha2 crc32 atomics fphp asimdhp cpuid asimdrdm lrcpc dcpop asimddp ssbs
CPU implementer\t: 0x41
CPU architecture: 8
CPU variant\t: 0x3
CPU part\t: 0xd0c
CPU revision\t: 1

processor\t: 1
BogoMIPS\t: 50.00
Features\t: fp asimd evtstrm aes pmull sha1 sha2 crc32 atomics fphp asimdhp cpuid asimdrdm lrcpc dcpop asimddp ssbs
CPU implementer\t: 0x41
CPU architecture: 8
CPU variant\t: 0x3
CPU part\t: 0xd0c
CPU revision\t: 1

"""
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


def _linux(cpu: String) raises -> NodeCaps:
    return NodeCaps(CpuCaps.from_linux_cpuinfo(cpu))


def _broadwell() raises -> NodeCaps:
    return _linux(String(BROADWELL))


def _skylake() raises -> NodeCaps:
    return _linux(String(SKYLAKE))


def _ampere() raises -> NodeCaps:
    return _linux(String(AMPERE))


def _mac(xcodes: List[String]) raises -> NodeCaps:
    """A Mac with the Xcode builds in `xcodes` installed."""
    var node = NodeCaps(CpuCaps.from_macos_sysctl(String(SYSCTL)))
    for i in range(len(xcodes)):
        _ = node.members.insert(String("xcode"), xcodes[i])
    _ = node.exact.insert(String("os"), String("macos"))
    return node^


def test_skylake_serves_v3() raises:
    var v3 = _req(["isa_level", "x86-64-v3"])
    assert_true(v3.matches(_skylake()))
    assert_true(v3.matches(_broadwell()))


def test_broadwell_does_not_serve_v4() raises:
    var v4 = _req(["isa_level", "x86-64-v4"])
    assert_true(v4.matches(_skylake()))
    assert_true(
        _only(v4.unmet(_broadwell()), Unmet.of_isa_level(IsaLevel.X86_64(X86Level.V4)))
    )


def test_levels_do_not_cross_families() raises:
    assert_false(_req(["isa_level", "x86-64-v1"]).matches(_ampere()))
    assert_false(_req(["isa_level", "armv8.0-a"]).matches(_skylake()))
    assert_true(_req(["isa_level", "armv8.2-a"]).matches(_ampere()))
    assert_false(_req(["isa_level", "armv8.3-a"]).matches(_ampere()))
    assert_true(_req(["isa_level", "armv8.4-a"]).matches(_mac(["x"])))


def test_features_are_a_subset() raises:
    var r = _req(["cpu.feature", "aes", "cpu.feature", "sve"])
    assert_true(_only(r.unmet(_ampere()), Unmet.of_feature(String("sve"))))
    var both: List[String] = ["cpu.feature", "aes", "cpu.feature", "asimddp"]
    assert_true(_req(both).matches(_ampere()))
    assert_true(_req(both).matches(_mac(["x"])))


def test_consumables_are_minimums() raises:
    var n = _broadwell()
    _ = n.consumables.insert(Consumable.Cpus, 44)
    assert_true(_req(["cpus", "8"]).matches(n))
    assert_true(_req(["cpus", "44"]).matches(n))
    assert_true(
        _only(
            _req(["cpus", "45"]).unmet(n),
            Unmet.of_consumable(Consumable.Cpus, UInt64(45), UInt64(44)),
        )
    )
    assert_false(_req(["nvme_gib", "1"]).matches(n))


def test_xcode_is_matched_by_membership() raises:
    var old = _req(["xcode", "16C5032a", "os", "macos"])
    var new = _req(["xcode", "16E140"])
    var both = _mac(["16C5032a", "16E140"])
    assert_true(old.matches(both))
    assert_true(new.matches(both))
    assert_true(old.matches(_mac(["16C5032a"])))
    assert_true(
        _only(
            old.unmet(_mac(["16E140"])),
            Unmet.of_member(String("xcode"), String("16C5032a")),
        )
    )
    assert_true(
        _only(
            new.unmet(_mac([])), Unmet.of_member(String("xcode"), String("16E140"))
        )
    )
    assert_equal(String(Unmet.of_member(String("xcode"), String("16E140"))), "xcode=16E140")


def test_a_request_names_one_xcode() raises:
    var twice = _request_error(["xcode", "16E140", "xcode", "16C5032a"])
    assert_true(_is(twice, RequestError.Repeated(String("xcode"))))
    var empty = _request_error(["xcode", ""])
    assert_true(_is(empty, RequestError.BadValue(String("xcode"), String(""))))


def test_arch_is_exact() raises:
    var n = _ampere()
    assert_true(_req(["arch", "arm64"]).matches(n))
    assert_true(_only(_req(["arch", "x86_64"]).unmet(n), Unmet.of_arch(Arch.X86_64)))


def test_a_label_key_is_unknown_in_a_request_and_skipped_in_a_report() raises:
    for key in ["label.rack", "label.pool", "Label.rack", "LABEL.x", "label.", "label"]:
        var refused = _request_error(["arch", "arm64", String(key), "r1"])
        assert_true(_is(refused, RequestError.UnknownKey(String(key))))
    var node = _report(
        [
            "arch", "arm64",
            "os", "macos",
            "label.rack", "r1",
            "label.pool", "darwin-sized",
        ]
    )
    var keys = node.exact.keys()
    for i in range(len(keys)):
        assert_false(keys[i].startswith("label"))
    assert_equal(node.exact.get(String("os")).value(), "macos")
    assert_true(_req(["arch", "arm64", "os", "macos"]).matches(node))


def test_parse_rejects_what_it_cannot_compare() raises:
    assert_true(
        _is(_request_error(["isa", "x86-64-v3"]), RequestError.UnknownKey(String("isa")))
    )
    var bad: List[String] = [
        "isa_level", "x86-64-v9",
        "arch", "riscv64",
        "cpus", "-1",
        "cpu.feature", "",
        "cpu.feature", "aes sve",
    ]
    var i = 0
    while i < len(bad):
        var k = bad[i].copy()
        var v = bad[i + 1].copy()
        assert_true(_is(_request_error([k.copy(), v.copy()]), RequestError.BadValue(k^, v^)))
        i += 2
    for k in ["isa_level", "arch", "cpus", "os", "xcode"]:
        var v = String("b")
        if k == "isa_level":
            v = String("x86-64-v3")
        elif k == "arch":
            v = String("arm64")
        elif k == "cpus":
            v = String("1")
        assert_true(
            _is(
                _request_error([String(k), v.copy(), String(k), v.copy()]),
                RequestError.Repeated(String(k)),
            )
        )
    var reserved = _req(
        [
            "kbf-lease", "action",
            "kbf-cpu", "dedicated",
            "kbf-book-cpus", "8",
            "kbf-book-mem-gib", "16",
        ]
    )
    assert_true(reserved == Request())


def test_a_request_is_written_as_the_properties_it_parses_from() raises:
    var image = "base@sha256:" + String("ab") * 32
    var given: List[String] = [
        "vm.image", image,
        "os", "linux",
        "mem_gib", "8",
        "cpus", "4",
        "cpu.feature", "avx2",
        "cpu.feature", "aes",
        "isa_level", "x86-64-v3",
        "arch", "x86_64",
        "xcode", "16C5032a",
        "kbf-lease", "action",
    ]
    var request = _req(given)
    var written = request.properties()
    var want: List[String] = [
        "arch", "x86_64",
        "isa_level", "x86-64-v3",
        "cpu.feature", "aes",
        "cpu.feature", "avx2",
        "cpus", "4",
        "mem_gib", "8",
        "os", "linux",
        "vm.image", image,
        "xcode", "16C5032a",
    ]
    assert_true(_same_pairs(written, want))
    assert_true(Request.parse(written) == request)
    assert_equal(len(Request().properties()), 0)


def test_a_device_request_is_written_as_the_properties_it_parses_from() raises:
    var given: List[String] = [
        "ios.device.os_build", "23A341",
        "ios.device.class", "iPhone",
        "os", "macos",
        "ios.device.os_version", "26.0",
        "ios.device", "1",
        "ios.device.product_type", "iPhone17,3",
    ]
    var request = _req(given)
    var written = request.properties()
    var want: List[String] = [
        "os", "macos",
        "ios.device", "1",
        "ios.device.class", "iPhone",
        "ios.device.product_type", "iPhone17,3",
        "ios.device.os_version", "26.0",
        "ios.device.os_build", "23A341",
    ]
    assert_true(_same_pairs(written, want))
    assert_true(Request.parse(written) == request)
    var any = _req(["ios.device", "1"])
    assert_true(_same_pairs(any.properties(), ["ios.device", "1"]))
    assert_true(any != Request())


def main() raises:
    test_skylake_serves_v3()
    test_broadwell_does_not_serve_v4()
    test_levels_do_not_cross_families()
    test_features_are_a_subset()
    test_consumables_are_minimums()
    test_xcode_is_matched_by_membership()
    test_a_request_names_one_xcode()
    test_arch_is_exact()
    test_a_label_key_is_unknown_in_a_request_and_skipped_in_a_report()
    test_parse_rejects_what_it_cannot_compare()
    test_a_request_is_written_as_the_properties_it_parses_from()
    test_a_device_request_is_written_as_the_properties_it_parses_from()
    print("test_matching: PASS")
