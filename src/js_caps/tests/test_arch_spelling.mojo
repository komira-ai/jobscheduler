# =============================================================================
# test_arch_spelling.mojo: one spelling of 64-bit Arm: `arm64`, with `aarch64`
# read as it in a hello and in a request, and always printed as `arm64`.
#
# The ported tests of crates/js-caps/tests/arch_spelling.rs:
# aarch64_is_normalised_in_a_hello,
# a_request_for_aarch64_is_a_request_for_arm64.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import Arch, ArmVersion, UnknownArch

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


def _arm_report(arch: String) raises ReportError -> NodeCaps:
    """An Arm node's report: the architecture as spelt by `arch`, the features
    of `armv8.2-a`, Linux."""
    var entries = _pairs(["arch", arch, "os", "linux", "cpus", "4"])
    var versions = ArmVersion.all()
    for v in range(3):
        var adds = versions[v].adds()
        for f in range(len(adds)):
            entries.append(CapEntry(String("cpu.features"), adds[f].copy()))
    return node_caps_from_report(entries)


def test_aarch64_is_normalised_in_a_hello() raises:
    var old = _arm_report("aarch64")
    assert_true(old.cpu.arch() == Arch.Arm64)
    assert_true(_req(["arch", "arm64"]).matches(old))
    assert_true(_req(["arch", "arm64", "isa_level", "armv8.2-a"]).matches(old))
    assert_false(_req(["arch", "x86_64"]).matches(old))
    var new = _arm_report("arm64")
    assert_true(old == new)
    var sparc = _report_error(["arch", "sparc"])
    assert_true(_is_report(sparc, ReportError.UnknownArch(UnknownArch(String("sparc")))))


def test_a_request_for_aarch64_is_a_request_for_arm64() raises:
    var alias = _req(["arch", "aarch64"])
    assert_true(alias == _req(["arch", "arm64"]))
    assert_true(_same_pairs(alias.properties(), ["arch", "arm64"]))
    assert_true(alias.matches(_arm_report("arm64")))
    var x86 = _report(["arch", "x86_64"])
    var unmet = alias.unmet(x86)
    assert_true(_only(unmet, Unmet.of_arch(Arch.Arm64)))
    assert_equal(String(unmet[0]), "arch=arm64")


def main() raises:
    test_aarch64_is_normalised_in_a_hello()
    test_a_request_for_aarch64_is_a_request_for_arm64()
    print("test_arch_spelling: PASS")
