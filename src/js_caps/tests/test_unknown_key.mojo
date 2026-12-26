# =============================================================================
# test_unknown_key.mojo: what the matcher does with a key it does not know.
#
# The three readers differ on purpose: a request naming an unknown key is
# refused, a platform skips a property that is not a capability, and a node
# report skips an entry it does not match on.
#
# The ported tests of crates/js-caps/tests/unknown_key.rs:
# a_request_with_an_unknown_key_is_refused,
# request_keys_are_case_sensitive_and_never_empty,
# the_first_fault_in_key_order_is_the_one_reported,
# a_platform_skips_a_property_that_is_not_a_capability,
# a_node_report_skips_an_entry_it_does_not_match_on.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CpuCaps, property_name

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


def _cpu_node() raises -> NodeCaps:
    return NodeCaps(CpuCaps.from_linux_cpuinfo(String(SKYLAKE)))


def test_a_request_with_an_unknown_key_is_refused() raises:
    var unknown = RequestError.UnknownKey(String("tier"))
    assert_true(_is(_request_error(["tier", "gold"]), unknown))
    assert_true(_is(_request_error(["tier", "gold", "arch", "x86_64"]), unknown))
    assert_true(_is(_request_error(["arch", "x86_64", "tier", "gold"]), unknown))
    assert_equal(String(unknown), 'unknown capability key "tier"')


def test_request_keys_are_case_sensitive_and_never_empty() raises:
    for key in ["ARCH", "Cpus", "OS", "Mem_Gib", ""]:
        assert_true(
            _is(_request_error([String(key), "1"]), RequestError.UnknownKey(String(key)))
        )


def test_the_first_fault_in_key_order_is_the_one_reported() raises:
    assert_true(
        _is(
            _request_error(["tier", "gold", "arch", "riscv64"]),
            RequestError.UnknownKey(String("tier")),
        )
    )
    assert_true(
        _is(
            _request_error(["arch", "riscv64", "tier", "gold"]),
            RequestError.BadValue(String("arch"), String("riscv64")),
        )
    )


def test_a_platform_skips_a_property_that_is_not_a_capability() raises:
    assert_false(Bool(property_name("tier")))
    assert_false(Bool(property_name("container-image")))
    var with_tier = _from(["tier", "gold", "OSFamily", "linux"])
    var without = _from(["OSFamily", "linux"])
    assert_true(with_tier == without)
    assert_true(with_tier == _req(["os", "linux"]))
    var only_unknown = _from(["tier", "gold"])
    assert_true(only_unknown == Request())
    assert_true(only_unknown.matches(_cpu_node()))


def test_a_node_report_skips_an_entry_it_does_not_match_on() raises:
    var base = _report(["arch", "x86_64", "os", "linux", "cpus", "8"])
    var extra = _report(
        [
            "arch", "x86_64",
            "tier", "gold",
            "os", "linux",
            "cpus", "8",
            "isa_level", "x86-64-v3",
        ]
    )
    assert_true(extra == base)


def main() raises:
    test_a_request_with_an_unknown_key_is_refused()
    test_request_keys_are_case_sensitive_and_never_empty()
    test_the_first_fault_in_key_order_is_the_one_reported()
    test_a_platform_skips_a_property_that_is_not_a_capability()
    test_a_node_report_skips_an_entry_it_does_not_match_on()
    print("test_unknown_key: PASS")
