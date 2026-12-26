# =============================================================================
# test_xcode_keys.mojo: the capability key `xcode`: named, detected so an
# operator cannot claim it, and read from a node report whose one value holds
# every installed build joined with `,`.
#
# The ported tests of crates/js-caps/tests/xcode_keys.rs:
# a_flag_cannot_claim_xcode, a_joined_xcode_value_holds_every_build,
# a_single_build_stays_one_member_and_empty_pieces_are_skipped.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import XCODE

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


def _builds(node: NodeCaps) -> List[String]:
    """The Xcode builds `node` holds, in order."""
    return node.members.get(String("xcode")).value().to_list()


def _is_list(got: List[String], want: List[String]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def test_a_flag_cannot_claim_xcode() raises:
    assert_equal(String(XCODE), "xcode")
    assert_true(_detected(String(XCODE)))


def test_a_joined_xcode_value_holds_every_build() raises:
    var mac = _node(["xcode", "16C5032a,16E140"])
    assert_true(_is_list(_builds(mac), ["16C5032a", "16E140"]))
    assert_true(_req(["xcode", "16E140"]).matches(mac))
    assert_true(_req(["xcode", "16C5032a"]).matches(mac))
    var other = _req(["xcode", "15F31d"])
    assert_false(other.matches(mac))
    assert_true(_only(other.unmet(mac), Unmet.of_member(String("xcode"), String("15F31d"))))


def test_a_single_build_stays_one_member_and_empty_pieces_are_skipped() raises:
    var one = _node(["xcode", "16E140"])
    assert_true(_req(["xcode", "16E140"]).matches(one))
    assert_equal(len(_builds(one)), 1)

    var gaps = _node(["xcode", ",16C5032a,,16E140,"])
    assert_true(_is_list(_builds(gaps), ["16C5032a", "16E140"]))

    var mixed = _node(["xcode", "16C5032a,16E140", "xcode", "15F31d"])
    assert_true(_is_list(_builds(mixed), ["15F31d", "16C5032a", "16E140"]))

    var none = _node(["xcode", ""])
    assert_false(_req(["xcode", "16E140"]).matches(none))


def main() raises:
    test_a_flag_cannot_claim_xcode()
    test_a_joined_xcode_value_holds_every_build()
    test_a_single_build_stays_one_member_and_empty_pieces_are_skipped()
    print("test_xcode_keys: PASS")
