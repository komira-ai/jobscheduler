# =============================================================================
# test_node_classes.mojo: each node class's fixture parses to the architecture,
# ISA level and features that class really has.
#
# The ported tests of crates/js-caps/tests/node_classes.rs:
# broadwell_is_x86_64_v3, skylake_sp_is_x86_64_v4,
# every_required_flag_is_load_bearing, features_are_common_to_every_processor,
# ampere_altra_max_is_armv8_2_without_sve, m3_ultra_reports_kernel_and_arm_names,
# rejects_unreadable_cpuinfo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import Arch, ArmVersion, CpuCaps, IsaLevel, ParseError, X86Level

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


def _x86(levels: List[X86Level]) -> List[IsaLevel]:
    var out = List[IsaLevel]()
    for i in range(len(levels)):
        out.append(IsaLevel.X86_64(levels[i]))
    return out^


def _same_levels(got: List[IsaLevel], want: List[IsaLevel]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if not (got[i] == want[i]):
            return False
    return True


def _without_flag(text: String, flag: String) -> String:
    """`text` with one flag removed from every `flags` line."""
    var kept_lines = List[String]()
    var pieces = text.split("\n")
    for p in range(len(pieces) - 1):
        var line = String(pieces[p])
        var colon = line.find(":").or_else(-1)
        if colon >= 0 and String(line[byte=0:colon].strip()) == "flags":
            var kept = List[String]()
            for f in String(line[byte = colon + 1 :]).split():
                if String(f) != flag:
                    kept.append(String(f))
            line = String(line[byte=0:colon]) + ": " + String(" ").join(kept)
        kept_lines.append(line^)
    return String("\n").join(kept_lines)


def test_broadwell_is_x86_64_v3() raises:
    var cpu = CpuCaps.from_linux_cpuinfo(String(BROADWELL))
    assert_true(cpu.arch() == Arch.X86_64)
    assert_true(cpu.level().value() == IsaLevel.X86_64(X86Level.V3))
    assert_true(
        _same_levels(cpu.levels(), _x86([X86Level.V1, X86Level.V2, X86Level.V3]))
    )
    for f in ["avx2", "bmi2", "fma", "movbe", "abm", "aes", "rdseed", "adx"]:
        assert_true(cpu.has(String(f)))
    for f in ["avx512f", "ept_x_only", "cpu_meltdown"]:
        assert_false(cpu.has(String(f)))


def test_skylake_sp_is_x86_64_v4() raises:
    var cpu = CpuCaps.from_linux_cpuinfo(String(SKYLAKE))
    assert_true(cpu.arch() == Arch.X86_64)
    assert_true(cpu.level().value() == IsaLevel.X86_64(X86Level.V4))
    assert_true(_same_levels(cpu.levels(), _x86(X86Level.all())))
    for f in ["avx512f", "avx512bw", "avx512cd", "avx512dq", "avx512vl", "clwb", "pku"]:
        assert_true(cpu.has(String(f)))


def test_every_required_flag_is_load_bearing() raises:
    for level in X86Level.all():
        var adds = level.adds()
        for i in range(len(adds)):
            var cpu = CpuCaps.from_linux_cpuinfo(_without_flag(String(SKYLAKE), adds[i]))
            var reaches = Bool(cpu.level()) and cpu.level().value().satisfies(
                IsaLevel.X86_64(level)
            )
            assert_false(reaches)
    var cpu = CpuCaps.from_linux_cpuinfo(_without_flag(String(SKYLAKE), "avx512vl"))
    assert_true(cpu.level().value() == IsaLevel.X86_64(X86Level.V3))


def test_features_are_common_to_every_processor() raises:
    var mixed = String(SKYLAKE) + _without_flag(String(SKYLAKE), "avx512bw")
    var cpu = CpuCaps.from_linux_cpuinfo(mixed)
    assert_false(cpu.has("avx512bw"))
    assert_true(cpu.level().value() == IsaLevel.X86_64(X86Level.V3))


def test_ampere_altra_max_is_armv8_2_without_sve() raises:
    var cpu = CpuCaps.from_linux_cpuinfo(String(AMPERE))
    assert_true(cpu.arch() == Arch.Arm64)
    assert_true(cpu.level().value() == IsaLevel.Arm64(ArmVersion.V8_2))
    var want = List[IsaLevel]()
    want.append(IsaLevel.Arm64(ArmVersion.V8_0))
    want.append(IsaLevel.Arm64(ArmVersion.V8_1))
    want.append(IsaLevel.Arm64(ArmVersion.V8_2))
    assert_true(_same_levels(cpu.levels(), want))
    for f in [
        "asimd", "aes", "pmull", "sha1", "sha2", "crc32", "atomics", "asimddp",
        "fphp", "asimdhp", "lrcpc", "dcpop", "asimdrdm",
    ]:
        assert_true(cpu.has(String(f)))
    assert_false(cpu.has("sve"))


def test_m3_ultra_reports_kernel_and_arm_names() raises:
    var cpu = CpuCaps.from_macos_sysctl(String(SYSCTL))
    assert_true(cpu.arch() == Arch.Arm64)
    assert_true(cpu.level().value() == IsaLevel.Arm64(ArmVersion.V8_4))
    for f in [
        "fp", "asimd", "aes", "pmull", "sha1", "sha2", "sha512", "sha3", "crc32",
        "atomics", "asimdrdm", "asimddp", "fphp", "asimdhp", "asimdfhm", "bf16",
        "i8mm", "bti",
    ]:
        assert_true(cpu.has(String(f)))
    for f in ["FEAT_AES", "FEAT_CSV2", "FEAT_PAuth2", "armv8_gpi", "AdvSIMD"]:
        assert_true(cpu.has(String(f)))
    for f in ["sve", "sme", "FEAT_SME", "FEAT_SPECRES", "watchpoint", "breakpoint"]:
        assert_false(cpu.has(String(f)))


def _parse_error(text: String) -> Optional[ParseError]:
    """The error `CpuCaps.from_linux_cpuinfo` raises for `text`, or None."""
    try:
        _ = CpuCaps.from_linux_cpuinfo(text)
    except e:
        return Optional[ParseError](e^)
    return None


def test_rejects_unreadable_cpuinfo() raises:
    assert_true(
        _parse_error("processor\t: 0\n").value() == ParseError.NoFeatureLine()
    )
    assert_true(
        _parse_error(String(BROADWELL) + String(AMPERE)).value() == ParseError.MixedArch()
    )


def test_cpuinfo_errors_write_their_messages() raises:
    assert_equal(
        String(ParseError.NoFeatureLine()),
        "cpuinfo has no `flags` (x86-64) or `Features` (arm64) line",
    )
    assert_equal(
        String(ParseError.MixedArch()),
        "cpuinfo has both x86-64 `flags` and arm64 `Features` lines",
    )
    assert_true(ParseError.NoFeatureLine().is_no_feature_line())
    assert_true(ParseError.MixedArch().is_mixed_arch())
    assert_true(ParseError.NotArm64Mac().is_not_arm64_mac())
    assert_true(ParseError.PciValue(String("x")).is_pci_value())
    assert_true(ParseError.SysctlDuplicate(String("x")).is_sysctl_duplicate())
    assert_false(ParseError.SysctlDuplicate(String("x")).is_sysctl_line())
    assert_equal(
        String(ParseError.PciValue(String("0x1"))),
        "PCI value \"0x1\" is not `0x` and hex digits of the field's width",
    )
    assert_true(ParseError.MixedArch() != ParseError.NoFeatureLine())


def test_a_cpuinfo_with_a_windows_line_end_and_other_lines_is_read() raises:
    var cpu = CpuCaps.from_linux_cpuinfo(
        "model name\t: x\r\nflags\t\t: fpu sse2 lm\r\nbogus line\r\n"
    )
    assert_true(cpu.has("sse2"))
    assert_true(cpu.has("lm"))
    assert_equal(len(cpu.features()), 3)
    assert_false(Bool(cpu.level()))
    assert_equal(len(cpu.levels()), 0)


def main() raises:
    test_broadwell_is_x86_64_v3()
    test_skylake_sp_is_x86_64_v4()
    test_every_required_flag_is_load_bearing()
    test_features_are_common_to_every_processor()
    test_ampere_altra_max_is_armv8_2_without_sve()
    test_m3_ultra_reports_kernel_and_arm_names()
    test_rejects_unreadable_cpuinfo()
    test_cpuinfo_errors_write_their_messages()
    test_a_cpuinfo_with_a_windows_line_end_and_other_lines_is_read()
    print("test_node_classes: PASS")
