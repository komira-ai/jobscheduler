# =============================================================================
# test_mount_provider_keys.mojo: the capability keys of node-local mount
# providers, `mount-provider.<name>`: a family of keys, not a fixed name, so
# none is in the detected keys. A request names one as an exact key, a node's
# report keeps one, and the bare prefix names no provider.
#
# The ported tests of crates/js-caps/tests/mount_provider_keys.rs:
# a_mount_provider_key_is_the_prefix_and_a_name,
# the_family_is_not_among_the_detected_keys,
# a_request_for_a_mount_provider_parses, a_mount_provider_is_matched_exactly,
# a_report_keeps_its_mount_providers, the_bare_prefix_is_still_an_unknown_key,
# a_platform_property_naming_a_mount_provider_is_read_as_its_key.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import (
    FLAG_SET,
    MOUNT_PROVIDER_PREFIX,
    is_mount_provider_key,
    mount_provider_key,
    property_name,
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


def test_a_mount_provider_key_is_the_prefix_and_a_name() raises:
    assert_equal(String(MOUNT_PROVIDER_PREFIX), "mount-provider.")
    assert_equal(mount_provider_key("tierstore"), "mount-provider.tierstore")
    assert_equal(mount_provider_key(""), "mount-provider.")
    var keys: List[String] = [
        "mount-provider.tierstore",
        "mount-provider.a",
        "mount-provider.a.b",
        "mount-provider.",
        "mount-provider",
        "mount-provider-tierstore",
        "Mount-Provider.tierstore",
        "x.mount-provider.tierstore",
        "layered-rootfs",
        "",
    ]
    var expected: List[Bool] = [True, True, True, False, False, False, False, False, False, False]
    for i in range(len(keys)):
        assert_equal(is_mount_provider_key(keys[i]), expected[i])


def test_the_family_is_not_among_the_detected_keys() raises:
    var keys = detected_keys()
    for i in range(len(keys)):
        assert_false(is_mount_provider_key(keys[i]))
    assert_false(_detected(mount_provider_key("tierstore")))


def test_a_request_for_a_mount_provider_parses() raises:
    var key = mount_provider_key("tierstore")
    var request = _req([key.copy(), String(FLAG_SET)])
    assert_equal(request.exact(String("mount-provider.tierstore")).value(), "true")
    assert_true(_same_pairs(request.properties(), ["mount-provider.tierstore", "true"]))
    var twice = _request_error([key.copy(), "true", key.copy(), "true"])
    assert_true(
        _is(twice, RequestError.Repeated(String("mount-provider.tierstore")))
    )
    var two = _req(["mount-provider.b", "true", "mount-provider.a", "true"])
    assert_true(
        _same_pairs(
            two.properties(),
            ["mount-provider.a", "true", "mount-provider.b", "true"],
        )
    )
    assert_true(Request.parse(two.properties()) == two)


def test_a_mount_provider_is_matched_exactly() raises:
    var wanted = _req(["mount-provider.tierstore", "true"])
    var reporting = _node(["mount-provider.tierstore", "true"])
    assert_true(wanted.matches(reporting))
    var unmet = Unmet.of_exact(String("mount-provider.tierstore"), String("true"))
    var silent = _node([])
    assert_true(_only(wanted.unmet(silent), unmet))
    assert_equal(String(wanted.unmet(silent)[0]), "mount-provider.tierstore=true")
    var other = _node(["mount-provider.scratch", "true"])
    assert_true(_only(wanted.unmet(other), unmet))
    var off = _node(["mount-provider.tierstore", "false"])
    assert_true(_only(wanted.unmet(off), unmet))
    assert_true(Request().matches(silent))


def test_a_report_keeps_its_mount_providers() raises:
    var caps = _node(["mount-provider.tierstore", "true", "mount-provider.scratch", "true"])
    assert_equal(caps.exact.get(String("mount-provider.tierstore")).value(), "true")
    assert_equal(caps.exact.get(String("mount-provider.scratch")).value(), "true")
    assert_equal(len(caps.exact), 2)
    var twice = _node_error(
        ["mount-provider.tierstore", "true", "mount-provider.tierstore", "true"]
    )
    assert_true(
        _is_report(twice, ReportError.Repeated(String("mount-provider.tierstore")))
    )


def test_the_bare_prefix_is_still_an_unknown_key() raises:
    for key in ["mount-provider.", "mount-provider", "mount-provider-x"]:
        assert_true(
            _is(
                _request_error([String(key), "true"]),
                RequestError.UnknownKey(String(key)),
            )
        )
        var skipped = _node([String(key), "true"])
        assert_true(skipped.exact.is_empty())


def test_a_platform_property_naming_a_mount_provider_is_read_as_its_key() raises:
    assert_equal(
        property_name("mount-provider.tierstore").value(), "mount-provider.tierstore"
    )
    assert_equal(
        property_name("Mount-Provider.Tierstore").value(), "mount-provider.tierstore"
    )
    assert_false(Bool(property_name("mount-provider.")))
    var request = _from(["mount-provider.tierstore", "true"])
    assert_equal(request.exact(String("mount-provider.tierstore")).value(), "true")


def main() raises:
    test_a_mount_provider_key_is_the_prefix_and_a_name()
    test_the_family_is_not_among_the_detected_keys()
    test_a_request_for_a_mount_provider_parses()
    test_a_mount_provider_is_matched_exactly()
    test_a_report_keeps_its_mount_providers()
    test_the_bare_prefix_is_still_an_unknown_key()
    test_a_platform_property_naming_a_mount_provider_is_read_as_its_key()
    print("test_mount_provider_keys: PASS")
