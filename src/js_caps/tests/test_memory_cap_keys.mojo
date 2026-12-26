# =============================================================================
# test_memory_cap_keys.mojo: the memory cap capability key: named, detected so
# an operator cannot claim it, and not a key a request can name.
#
# The ported tests of crates/js-caps/tests/memory_cap_keys.rs:
# flag_cannot_claim_a_memory_cap_and_a_request_cannot_name_one,
# flag_cannot_claim_swap_facts_and_a_request_cannot_name_them.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_caps import (
    COMPRESSOR,
    FLAG_SET,
    MEMORY_CAP_BYTES,
    SWAP_BYTES,
    ZSWAP,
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


def test_flag_cannot_claim_a_memory_cap_and_a_request_cannot_name_one() raises:
    assert_equal(String(MEMORY_CAP_BYTES), "memory-cap-bytes")
    assert_true(_detected(String(MEMORY_CAP_BYTES)))
    var refused = _request_error([String(MEMORY_CAP_BYTES), "1073741824"])
    assert_true(_is(refused, RequestError.UnknownKey(String(MEMORY_CAP_BYTES))))


def test_flag_cannot_claim_swap_facts_and_a_request_cannot_name_them() raises:
    assert_equal(String(SWAP_BYTES), "swap-bytes")
    assert_equal(String(ZSWAP), "zswap")
    assert_equal(String(COMPRESSOR), "compressor")
    assert_equal(String(FLAG_SET), "true")
    var keys = [String(SWAP_BYTES), String(ZSWAP), String(COMPRESSOR)]
    for i in range(3):
        assert_true(_detected(keys[i]))
        var refused = _request_error([keys[i].copy(), "true"])
        assert_true(_is(refused, RequestError.UnknownKey(keys[i].copy())))


def main() raises:
    test_flag_cannot_claim_a_memory_cap_and_a_request_cannot_name_one()
    test_flag_cannot_claim_swap_facts_and_a_request_cannot_name_them()
    print("test_memory_cap_keys: PASS")
