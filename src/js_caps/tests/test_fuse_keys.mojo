# =============================================================================
# test_fuse_keys.mojo: the capability keys of the FUSE test environment,
# `fuse-device`, `fuse-jobs` and `fuse-uring`: named, detected so an operator
# cannot claim them, kept from a node's report, matched exactly by a request,
# and passed through from a platform's properties.
#
# The ported tests of crates/js-caps/tests/fuse_keys.rs:
# a_flag_cannot_claim_the_fuse_keys, a_request_for_fuse_jobs_parses,
# a_request_for_fuse_uring_parses, a_reported_fuse_jobs_is_matched_exactly,
# a_reported_fuse_uring_is_matched_exactly,
# a_report_keeps_both_fuse_keys_once_each,
# the_fuse_properties_pass_through_from_platform,
# a_misspelt_fuse_key_is_unknown, a_flag_cannot_claim_the_fuse_device_key,
# a_request_for_fuse_device_parses, a_reported_fuse_device_is_matched_exactly.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import FLAG_SET, FUSE_DEVICE, FUSE_JOBS, FUSE_URING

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


def test_a_flag_cannot_claim_the_fuse_keys() raises:
    assert_equal(String(FUSE_JOBS), "fuse-jobs")
    assert_equal(String(FUSE_URING), "fuse-uring")
    assert_equal(String(FLAG_SET), "true")
    assert_true(_detected(String(FUSE_JOBS)))
    assert_true(_detected(String(FUSE_URING)))


def test_a_request_for_fuse_jobs_parses() raises:
    var request = _req([String(FUSE_JOBS), String(FLAG_SET)])
    assert_equal(request.exact(String(FUSE_JOBS)).value(), "true")
    assert_true(_same_pairs(request.properties(), ["fuse-jobs", "true"]))
    var twice = _request_error(["fuse-jobs", "true", "fuse-jobs", "true"])
    assert_true(_is(twice, RequestError.Repeated(String("fuse-jobs"))))


def test_a_request_for_fuse_uring_parses() raises:
    var request = _req([String(FUSE_URING), String(FLAG_SET)])
    assert_equal(request.exact(String(FUSE_URING)).value(), "true")
    assert_true(_same_pairs(request.properties(), ["fuse-uring", "true"]))
    var twice = _request_error(["fuse-uring", "true", "fuse-uring", "true"])
    assert_true(_is(twice, RequestError.Repeated(String("fuse-uring"))))
    var both = _req(["fuse-uring", "true", "fuse-jobs", "true"])
    assert_true(
        _same_pairs(both.properties(), ["fuse-jobs", "true", "fuse-uring", "true"])
    )


def test_a_reported_fuse_jobs_is_matched_exactly() raises:
    var wanted = _req(["fuse-jobs", "true"])
    var reporting = _node(["fuse-jobs", "true"])
    assert_true(wanted.matches(reporting))
    var silent = _node([])
    assert_true(_only(wanted.unmet(silent), Unmet.of_exact(String("fuse-jobs"), String("true"))))
    assert_equal(String(wanted.unmet(silent)[0]), "fuse-jobs=true")
    var other = _node(["fuse-jobs", "false"])
    assert_true(_only(wanted.unmet(other), Unmet.of_exact(String("fuse-jobs"), String("true"))))
    assert_true(Request().matches(silent))


def test_a_reported_fuse_uring_is_matched_exactly() raises:
    var wanted = _req(["fuse-uring", "true"])
    var reporting = _node(["fuse-jobs", "true", "fuse-uring", "true"])
    assert_true(wanted.matches(reporting))
    var unmet = Unmet.of_exact(String("fuse-uring"), String("true"))
    var without = _node(["fuse-jobs", "true"])
    assert_true(_only(wanted.unmet(without), unmet))
    assert_equal(String(wanted.unmet(without)[0]), "fuse-uring=true")
    var other = _node(["fuse-jobs", "true", "fuse-uring", "false"])
    assert_true(_only(wanted.unmet(other), unmet))


def test_a_report_keeps_both_fuse_keys_once_each() raises:
    var both = _node(["fuse-jobs", "true", "fuse-uring", "true"])
    var wants = _req(["fuse-jobs", "true", "fuse-uring", "true"])
    assert_true(wants.matches(both))
    var jobs_twice = _node_error(["fuse-jobs", "true", "fuse-jobs", "true"])
    assert_true(_is_report(jobs_twice, ReportError.Repeated(String("fuse-jobs"))))
    var uring_twice = _node_error(["fuse-uring", "true", "fuse-uring", "true"])
    assert_true(_is_report(uring_twice, ReportError.Repeated(String("fuse-uring"))))


def test_the_fuse_properties_pass_through_from_platform() raises:
    var lower = _from(["fuse-jobs", "true", "fuse-uring", "true"])
    assert_true(
        _same_pairs(lower.properties(), ["fuse-jobs", "true", "fuse-uring", "true"])
    )
    var upper = _from(["FUSE-JOBS", "true", "Fuse-Uring", "true"])
    assert_true(upper == lower)


def test_a_misspelt_fuse_key_is_unknown() raises:
    var refused = _request_error(["fuse-job", "true"])
    assert_true(_is(refused, RequestError.UnknownKey(String("fuse-job"))))


def test_a_flag_cannot_claim_the_fuse_device_key() raises:
    assert_equal(String(FUSE_DEVICE), "fuse-device")
    assert_true(_detected(String(FUSE_DEVICE)))


def test_a_request_for_fuse_device_parses() raises:
    var request = _req([String(FUSE_DEVICE), String(FLAG_SET)])
    assert_equal(request.exact(String(FUSE_DEVICE)).value(), "true")
    assert_true(_same_pairs(request.properties(), ["fuse-device", "true"]))
    var twice = _request_error(["fuse-device", "true", "fuse-device", "true"])
    assert_true(_is(twice, RequestError.Repeated(String("fuse-device"))))
    var upper = _from(["FUSE-DEVICE", "true"])
    assert_true(upper == request)


def test_a_reported_fuse_device_is_matched_exactly() raises:
    var wanted = _req(["fuse-device", "true"])
    var reporting = _node(["fuse-device", "true"])
    assert_true(wanted.matches(reporting))
    var unmet = Unmet.of_exact(String("fuse-device"), String("true"))
    var capability_mode = _node(["fuse-jobs", "true", "fuse-uring", "true"])
    assert_true(_only(wanted.unmet(capability_mode), unmet))
    assert_equal(String(wanted.unmet(capability_mode)[0]), "fuse-device=true")
    var other = _node(["fuse-device", "false"])
    assert_true(_only(wanted.unmet(other), unmet))
    var twice = _node_error(["fuse-device", "true", "fuse-device", "true"])
    assert_true(_is_report(twice, ReportError.Repeated(String("fuse-device"))))


def main() raises:
    test_a_flag_cannot_claim_the_fuse_keys()
    test_a_request_for_fuse_jobs_parses()
    test_a_request_for_fuse_uring_parses()
    test_a_reported_fuse_jobs_is_matched_exactly()
    test_a_reported_fuse_uring_is_matched_exactly()
    test_a_report_keeps_both_fuse_keys_once_each()
    test_the_fuse_properties_pass_through_from_platform()
    test_a_misspelt_fuse_key_is_unknown()
    test_a_flag_cannot_claim_the_fuse_device_key()
    test_a_request_for_fuse_device_parses()
    test_a_reported_fuse_device_is_matched_exactly()
    print("test_fuse_keys: PASS")
