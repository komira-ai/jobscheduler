# =============================================================================
# test_accessors.mojo: small public accessors and a parser branch no other
# test of this package reaches: the drivers a node runs, the exact value a
# request names, and blank lines in macOS `sysctl` text.
#
# The ported tests of crates/js-caps/tests/accessors.rs:
# with_drivers_adds_to_the_drivers_a_node_runs,
# a_request_reports_the_exact_value_it_names,
# a_malformed_sysctl_line_is_refused, blank_lines_in_sysctl_text_are_skipped.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CpuCaps, ParseError, gpus_from_macos_sysctl

from js_caps import (
    CapEntry,
    FromPlatformError,
    NodeCaps,
    ReportError,
    Request,
    RequestError,
    TextMap,
    Unmet,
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


def _sysctl_error(text: String) -> Optional[ParseError]:
    """The error `CpuCaps.from_macos_sysctl` raises for `text`, or None."""
    try:
        _ = CpuCaps.from_macos_sysctl(text)
    except e:
        return Optional[ParseError](e^)
    return None


def _gpu_error(text: String) -> Optional[ParseError]:
    """The error `gpus_from_macos_sysctl` raises for `text`, or None."""
    try:
        _ = gpus_from_macos_sysctl(text)
    except e:
        return Optional[ParseError](e^)
    return None


def test_with_drivers_adds_to_the_drivers_a_node_runs() raises:
    var cpu = CpuCaps.from_macos_sysctl(String(SYSCTL))
    var node = NodeCaps(cpu^)
    assert_true(node.drivers.is_empty())
    node = node^.with_drivers(["container", "native"]).with_drivers(["native", "vm"])
    var drivers = node.drivers.to_list()
    assert_equal(len(drivers), 3)
    assert_equal(drivers[0], "container")
    assert_equal(drivers[1], "native")
    assert_equal(drivers[2], "vm")


def test_a_request_reports_the_exact_value_it_names() raises:
    var request = _req(["os", "linux", "cpus", "4"])
    assert_equal(request.exact("os").value(), "linux")
    assert_false(Bool(request.exact("cpu.model")))
    assert_false(Bool(request.exact("cpus")))


def test_a_malformed_sysctl_line_is_refused() raises:
    var spoiled = String(SYSCTL) + "hw.optional.bogus 1\n"
    assert_true(Bool(_sysctl_error(spoiled)))
    assert_true(Bool(_gpu_error(spoiled)))


def test_blank_lines_in_sysctl_text_are_skipped() raises:
    var spaced = "\n  \n" + String(SYSCTL).replace("\n", "\n\n") + "\n\n"
    assert_true(
        CpuCaps.from_macos_sysctl(spaced) == CpuCaps.from_macos_sysctl(String(SYSCTL))
    )


def main() raises:
    test_with_drivers_adds_to_the_drivers_a_node_runs()
    test_a_request_reports_the_exact_value_it_names()
    test_a_malformed_sysctl_line_is_refused()
    test_blank_lines_in_sysctl_text_are_skipped()
    print("test_accessors: PASS")
