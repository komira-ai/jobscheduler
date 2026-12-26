# =============================================================================
# test_layered_rootfs_keys.mojo: the capability key of a job's layered root,
# `layered-rootfs`: named, detected so an operator cannot claim it, kept from a
# node's report, and matched exactly by a request.
#
# The ported tests of crates/js-caps/tests/layered_rootfs_keys.rs:
# a_flag_cannot_claim_layered_rootfs, a_request_for_layered_rootfs_parses,
# a_reported_layered_rootfs_is_matched_exactly,
# a_report_with_layered_rootfs_twice_is_refused.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_caps import FLAG_SET, LAYERED_ROOTFS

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


def test_a_flag_cannot_claim_layered_rootfs() raises:
    assert_equal(String(LAYERED_ROOTFS), "layered-rootfs")
    assert_equal(String(FLAG_SET), "true")
    assert_true(_detected(String(LAYERED_ROOTFS)))


def test_a_request_for_layered_rootfs_parses() raises:
    var request = _req([String(LAYERED_ROOTFS), String(FLAG_SET)])
    assert_equal(request.exact(String(LAYERED_ROOTFS)).value(), "true")
    assert_true(_same_pairs(request.properties(), ["layered-rootfs", "true"]))
    var twice = _request_error(
        ["layered-rootfs", "true", "layered-rootfs", "true"]
    )
    assert_true(_is(twice, RequestError.Repeated(String("layered-rootfs"))))


def test_a_reported_layered_rootfs_is_matched_exactly() raises:
    var layered = _req([String(LAYERED_ROOTFS), String(FLAG_SET)])
    var reporting = _node([String(LAYERED_ROOTFS), String(FLAG_SET)])
    assert_true(layered.matches(reporting))
    var unmet = Unmet.of_exact(String("layered-rootfs"), String("true"))
    var silent = _node([])
    assert_true(_only(layered.unmet(silent), unmet))
    assert_equal(String(layered.unmet(silent)[0]), "layered-rootfs=true")
    var other = _node([String(LAYERED_ROOTFS), "false"])
    assert_true(_only(layered.unmet(other), unmet))
    assert_true(Request().matches(silent))


def test_a_report_with_layered_rootfs_twice_is_refused() raises:
    var twice = _node_error(["layered-rootfs", "true", "layered-rootfs", "true"])
    assert_true(_is_report(twice, ReportError.Repeated(String("layered-rootfs"))))


def main() raises:
    test_a_flag_cannot_claim_layered_rootfs()
    test_a_request_for_layered_rootfs_parses()
    test_a_reported_layered_rootfs_is_matched_exactly()
    test_a_report_with_layered_rootfs_twice_is_refused()
    print("test_layered_rootfs_keys: PASS")
