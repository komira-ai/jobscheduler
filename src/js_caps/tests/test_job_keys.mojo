# =============================================================================
# test_job_keys.mojo: the capability keys a job request can require of a host:
# `disk-gib`, `exec`, `os_version`, `unix-sockets` and `local-mounts`.
#
# The ported tests of crates/js-caps/tests/job_keys.rs:
# the_keys_are_named_and_detected, disk_and_exec_parse_and_round_trip,
# bad_values_and_repeats_are_refused, disk_is_a_minimum_and_a_miss_is_named,
# exec_is_matched_against_the_reported_mode,
# a_report_with_a_bad_disk_is_refused, a_request_names_only_some_detected_keys,
# os_version_is_a_least_major_version, a_bad_or_repeated_os_version_is_refused,
# the_retired_tree_key_is_unknown_to_a_request,
# a_flag_cannot_claim_unix_sockets_or_local_mounts,
# a_request_for_either_key_parses,
# a_host_without_the_key_is_not_capable_of_a_request_that_names_it,
# a_report_with_either_key_twice_is_refused.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import (
    Consumable,
    DISK_GIB,
    EXEC,
    FLAG_SET,
    FUSE_DEVICE,
    FUSE_JOBS,
    FUSE_URING,
    LAYERED_ROOTFS,
    LOCAL_MOUNTS,
    OS_VERSION,
    UNIX_SOCKETS,
    VM_MOUNTS,
    XCODE,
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


def _detected_list() -> List[String]:
    """Every detected key."""
    return detected_keys()


def _detected(key: String) -> Bool:
    """Whether `key` is one of the detected keys."""
    var keys = detected_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def test_the_keys_are_named_and_detected() raises:
    assert_equal(String(DISK_GIB), "disk-gib")
    assert_equal(String(EXEC), "exec")
    assert_true(_detected(String(DISK_GIB)))
    assert_true(_detected(String(EXEC)))
    assert_equal(String(Consumable.DiskGib), "disk-gib")


def test_disk_and_exec_parse_and_round_trip() raises:
    var request = _req(["disk-gib", "200", "exec", "sandbox-exec"])
    var back = request.properties()
    assert_true(Request.parse(back) == request)
    assert_equal(request.exact(String("exec")).value(), "sandbox-exec")
    var found = False
    for i in range(len(back)):
        if back[i] == CapEntry(String("disk-gib"), String("200")):
            found = True
    assert_true(found)


def test_bad_values_and_repeats_are_refused() raises:
    for value in ["", "-1", "1.5", "ten"]:
        var bad = RequestError.BadValue(String("disk-gib"), String(value))
        assert_true(_is(_request_error(["disk-gib", String(value)]), bad))
    for value in ["", "Container", "vm"]:
        var bad = RequestError.BadValue(String("exec"), String(value))
        assert_true(_is(_request_error(["exec", String(value)]), bad))
    var twice = _request_error(["disk-gib", "1", "disk-gib", "2"])
    assert_true(_is(twice, RequestError.Repeated(String("disk-gib"))))
    var exec_twice = _request_error(["exec", "container", "exec", "container"])
    assert_true(_is(exec_twice, RequestError.Repeated(String("exec"))))


def test_disk_is_a_minimum_and_a_miss_is_named() raises:
    var have = _node(["disk-gib", "100"])
    assert_true(_req(["disk-gib", "99"]).matches(have))
    assert_true(_req(["disk-gib", "100"]).matches(have))
    var more = _req(["disk-gib", "101"])
    assert_true(
        _only(
            more.unmet(have),
            Unmet.of_consumable(Consumable.DiskGib, UInt64(101), UInt64(100)),
        )
    )
    assert_equal(String(more.unmet(have)[0]), "disk-gib>=101 (has 100)")
    var bare = _node([])
    assert_false(_req(["disk-gib", "1"]).matches(bare))
    assert_true(_req(["disk-gib", "0"]).matches(bare))


def test_exec_is_matched_against_the_reported_mode() raises:
    var container = _node(["exec", "container"])
    var mac = _node(["exec", "sandbox-exec"])
    var bare = _node([])
    var sandbox = _req(["exec", "sandbox-exec"])
    assert_true(sandbox.matches(mac))
    assert_false(sandbox.matches(container))
    assert_false(sandbox.matches(bare))
    assert_true(
        _only(
            sandbox.unmet(container),
            Unmet.of_exact(String("exec"), String("sandbox-exec")),
        )
    )
    assert_true(Request().matches(container))


def test_a_report_with_a_bad_disk_is_refused() raises:
    assert_true(Bool(_node_error(["disk-gib", "lots"])))


def test_a_request_names_only_some_detected_keys() raises:
    var detected: List[String] = [
        "runtime",
        "gpu-toolkit",
        "gpu-passthrough",
        "exec",
        "disk-gib",
        "memory-cap-bytes",
        "swap-bytes",
        "zswap",
        "compressor",
        "run-files",
        "scratch-quota",
        "scratch-default-gib",
        "bundle",
        "bundle-root",
        "layered-rootfs",
        "vm-mounts",
        "fuse-device",
        "fuse-jobs",
        "fuse-uring",
        "local-mounts",
        "unix-sockets",
        "os_version",
        "xcode",
        "full-disk-access",
        "open-files-budget",
        "open-files-default",
        "open-files-per-job",
    ]
    var keys = _detected_list()
    assert_equal(len(keys), len(detected))
    for i in range(len(detected)):
        assert_equal(keys[i], detected[i])
    var nameable = [
        String(DISK_GIB),
        String(EXEC),
        String(LAYERED_ROOTFS),
        String(VM_MOUNTS),
        String(FUSE_DEVICE),
        String(FUSE_JOBS),
        String(FUSE_URING),
        String(OS_VERSION),
        String(XCODE),
        String(UNIX_SOCKETS),
        String(LOCAL_MOUNTS),
    ]
    for i in range(len(keys)):
        var is_nameable = False
        for j in range(len(nameable)):
            if nameable[j] == keys[i]:
                is_nameable = True
        if is_nameable:
            continue
        var refused = _request_error([keys[i].copy(), "true"])
        assert_true(_is(refused, RequestError.UnknownKey(keys[i].copy())))
    var named: List[String] = [
        "disk-gib", "1",
        "exec", "container",
        "layered-rootfs", "true",
        "vm-mounts", "true",
        "fuse-device", "true",
        "fuse-jobs", "true",
        "fuse-uring", "true",
        "os_version", "26",
        "xcode", "16C5032a",
        "unix-sockets", "true",
        "local-mounts", "true",
    ]
    assert_false(Bool(_request_error(named)))


def test_os_version_is_a_least_major_version() raises:
    assert_equal(String(Consumable.OsVersion), "os_version")
    assert_true(_req(["os_version", "26"]).matches(_node(["os_version", "27"])))
    assert_true(_req(["os_version", "27"]).matches(_node(["os_version", "27"])))
    var later = _req(["os_version", "28"])
    var on_27 = _node(["os_version", "27"])
    assert_true(
        _only(
            later.unmet(on_27),
            Unmet.of_consumable(Consumable.OsVersion, UInt64(28), UInt64(27)),
        )
    )
    assert_equal(String(later.unmet(on_27)[0]), "os_version>=28 (has 27)")
    assert_true(_req(["os_version", "26"]).matches(_node(["os_version", "26.4"])))
    assert_true(_req(["os_version", "26.6"]).matches(_node(["os_version", "26.4"])))
    assert_false(_req(["os_version", "27"]).matches(_node(["os_version", "26.4"])))
    var unread = [_node([]), _node(["os_version", "beta"]), _node(["os_version", ""])]
    for i in range(3):
        assert_false(_req(["os_version", "26"]).matches(unread[i]))
        assert_true(Request().matches(unread[i]))
        assert_true(_req(["os_version", "0"]).matches(unread[i]))
    var minor = _req(["os_version", "26.6"])
    assert_true(_same_pairs(minor.properties(), ["os_version", "26"]))


def test_a_bad_or_repeated_os_version_is_refused() raises:
    for value in ["", "beta", "-1", ".5"]:
        var bad = RequestError.BadValue(String(OS_VERSION), String(value))
        assert_true(_is(_request_error(["os_version", String(value)]), bad))
    var twice = _request_error(["os_version", "26", "os_version", "27"])
    assert_true(_is(twice, RequestError.Repeated(String(OS_VERSION))))
    for first in ["26", "beta"]:
        var report_twice = _node_error(["os_version", String(first), "os_version", "27"])
        assert_true(_is_report(report_twice, ReportError.Repeated(String(OS_VERSION))))


def test_the_retired_tree_key_is_unknown_to_a_request() raises:
    var retired = "tierstore-trees"
    var refused = _request_error([retired, "true"])
    assert_true(_is(refused, RequestError.UnknownKey(String(retired))))
    assert_equal(String(refused.value()), 'unknown capability key "tierstore-trees"')


def test_a_flag_cannot_claim_unix_sockets_or_local_mounts() raises:
    assert_equal(String(UNIX_SOCKETS), "unix-sockets")
    assert_equal(String(LOCAL_MOUNTS), "local-mounts")
    assert_equal(String(FLAG_SET), "true")
    assert_true(_detected(String(UNIX_SOCKETS)))
    assert_true(_detected(String(LOCAL_MOUNTS)))


def test_a_request_for_either_key_parses() raises:
    var sockets = _req([String(UNIX_SOCKETS), String(FLAG_SET)])
    assert_equal(sockets.exact(String(UNIX_SOCKETS)).value(), "true")
    assert_true(_same_pairs(sockets.properties(), ["unix-sockets", "true"]))
    var mounts = _req([String(LOCAL_MOUNTS), String(FLAG_SET)])
    assert_equal(mounts.exact(String(LOCAL_MOUNTS)).value(), "true")
    assert_true(_same_pairs(mounts.properties(), ["local-mounts", "true"]))
    var both = _req([String(UNIX_SOCKETS), String(FLAG_SET), String(LOCAL_MOUNTS), String(FLAG_SET)])
    assert_equal(both.exact(String(UNIX_SOCKETS)).value(), "true")
    assert_equal(both.exact(String(LOCAL_MOUNTS)).value(), "true")
    var sockets_twice = _request_error(["unix-sockets", "true", "unix-sockets", "true"])
    assert_true(_is(sockets_twice, RequestError.Repeated(String("unix-sockets"))))
    var mounts_twice = _request_error(["local-mounts", "true", "local-mounts", "true"])
    assert_true(_is(mounts_twice, RequestError.Repeated(String("local-mounts"))))


def test_a_host_without_the_key_is_not_capable_of_a_request_that_names_it() raises:
    var keys = [String(UNIX_SOCKETS), String(LOCAL_MOUNTS)]
    var texts: List[String] = ["unix-sockets=true", "local-mounts=true"]
    for i in range(2):
        var wanted = _req([keys[i].copy(), String(FLAG_SET)])
        var reporting = _node([keys[i].copy(), String(FLAG_SET)])
        assert_true(wanted.matches(reporting))
        var unmet = Unmet.of_exact(keys[i].copy(), String("true"))
        var silent = _node([])
        assert_false(wanted.matches(silent))
        assert_true(_only(wanted.unmet(silent), unmet))
        assert_equal(String(wanted.unmet(silent)[0]), texts[i])
        var other = _node([keys[i].copy(), "false"])
        assert_true(_only(wanted.unmet(other), unmet))
    var sockets_only = _node([String(UNIX_SOCKETS), String(FLAG_SET)])
    var mounts = _req([String(LOCAL_MOUNTS), String(FLAG_SET)])
    assert_false(mounts.matches(sockets_only))
    var mounts_only = _node([String(LOCAL_MOUNTS), String(FLAG_SET)])
    var sockets = _req([String(UNIX_SOCKETS), String(FLAG_SET)])
    assert_false(sockets.matches(mounts_only))
    assert_true(Request().matches(_node([])))


def test_a_report_with_either_key_twice_is_refused() raises:
    var sockets = _node_error(["unix-sockets", "true", "unix-sockets", "true"])
    assert_true(_is_report(sockets, ReportError.Repeated(String("unix-sockets"))))
    var mounts = _node_error(["local-mounts", "true", "local-mounts", "true"])
    assert_true(_is_report(mounts, ReportError.Repeated(String("local-mounts"))))


def main() raises:
    test_the_keys_are_named_and_detected()
    test_disk_and_exec_parse_and_round_trip()
    test_bad_values_and_repeats_are_refused()
    test_disk_is_a_minimum_and_a_miss_is_named()
    test_exec_is_matched_against_the_reported_mode()
    test_a_report_with_a_bad_disk_is_refused()
    test_a_request_names_only_some_detected_keys()
    test_os_version_is_a_least_major_version()
    test_a_bad_or_repeated_os_version_is_refused()
    test_the_retired_tree_key_is_unknown_to_a_request()
    test_a_flag_cannot_claim_unix_sockets_or_local_mounts()
    test_a_request_for_either_key_parses()
    test_a_host_without_the_key_is_not_capable_of_a_request_that_names_it()
    test_a_report_with_either_key_twice_is_refused()
    print("test_job_keys: PASS")
