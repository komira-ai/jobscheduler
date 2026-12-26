# =============================================================================
# test_vm.mojo: the VM keys: `vm.image` matched by membership on its digest,
# and the report-only `vm.slots`, `vm.max_cpus` and `vm.max_mem_gib`.
#
# The ported tests of crates/js-caps/tests/vm.rs: vm_image_is_matched_on_the_digest,
# a_report_lists_every_vm_image, a_vm_image_without_a_digest_is_refused,
# a_request_names_one_vm_image, report_only_keys_are_refused_in_a_request,
# report_only_keys_are_whole_numbers_once_in_a_report,
# the_vm_mounts_key_is_spelled_as_the_agent_reports_it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import FLAG_SET, VM_MOUNTS, property_name, report_only_keys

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

comptime X = "sha256:1111111111111111111111111111111111111111111111111111111111111111"
comptime Y = "sha256:2222222222222222222222222222222222222222222222222222222222222222"


def _image(name: String, digest: String) -> String:
    return name + "@" + digest


def _mac(images: List[String]) raises ReportError -> NodeCaps:
    """A Mac reporting the VM images `images`, and two VM slots."""
    var entries = _pairs(["arch", "arm64", "os", "macos", "vm.slots", "2"])
    for i in range(len(images)):
        entries.append(CapEntry(String("vm.image"), images[i].copy()))
    return node_caps_from_report(entries)


def test_vm_image_is_matched_on_the_digest() raises:
    var wants_x = _from(["OSFamily", "darwin", "vm.image", _image("a", String(X))])
    assert_true(wants_x.matches(_mac([_image("b", String(X))])))
    assert_true(wants_x.matches(_mac([_image("a", String(X))])))
    var wants_y = _from(["vm.image", _image("a", String(Y))])
    assert_true(
        _only(
            wants_y.unmet(_mac([_image("a", String(X))])),
            Unmet.of_member(String("vm.image"), _image("a", String(Y))),
        )
    )
    var shown = _shown(wants_y.unmet(_mac([])))
    assert_equal(len(shown), 1)
    assert_equal(shown[0], "vm.image=a@" + String(Y))


def test_a_report_lists_every_vm_image() raises:
    var node = _mac(
        [_image("xcode-26", String(Y)), _image("xcode-16", String(X)), _image("again", String(X))]
    )
    var digests = node.members.get(String("vm.image")).value().to_list()
    assert_equal(len(digests), 2)
    assert_equal(digests[0], String(X))
    assert_equal(digests[1], String(Y))
    assert_false(node.exact.contains(String("vm.image")))
    for digest in [String(X), String(Y)]:
        var wants = _from(["vm.image", _image("any", digest)])
        assert_true(wants.matches(node))


def test_a_vm_image_without_a_digest_is_refused() raises:
    var short = "sha256:" + String("1") * 63
    var long = "sha256:" + String("1") * 65
    var upper = "sha256:" + String("A") * 64
    var not_hex = "sha256:" + String("g") * 64
    var sha512 = "sha512:" + String("1") * 64
    var bad: List[String] = [
        "macos-26",
        "macos-26:latest",
        "macos-26@",
        _image("macos-26", short),
        _image("macos-26", long),
        _image("macos-26", upper),
        _image("macos-26", not_hex),
        _image("macos-26", sha512),
        _image("", String(X)),
        _image("macos 26", String(X)),
        _image("a@b", String(X)),
        String(X),
    ]
    for i in range(len(bad)):
        var request = _from_error(["vm.image", bad[i]])
        assert_true(
            request.value()
            == FromPlatformError.Invalid(RequestError.NoImageDigest(bad[i].copy()))
        )
        var report = _report_error(["arch", "arm64", "vm.image", bad[i]])
        assert_true(_is_report(report, ReportError.NoImageDigest(bad[i].copy())))
    var empty = _from_error(["vm.image", ""])
    assert_true(empty.value().invalid.value().is_bad_value())
    assert_equal(
        String(RequestError.NoImageDigest(String("macos-26:latest"))),
        'vm.image "macos-26:latest" names no digest; name an image as '
        "<name>@sha256:<64 lowercase hex digits>",
    )


def test_a_request_names_one_vm_image() raises:
    var x = _image("a", String(X))
    var y = _image("a", String(Y))
    for second in ["vm.image", "VM.Image"]:
        var found = _from_error(["vm.image", x, String(second), y])
        assert_true(
            found.value()
            == FromPlatformError.Invalid(RequestError.Repeated(String("vm.image")))
        )


def test_report_only_keys_are_refused_in_a_request() raises:
    var keys = report_only_keys()
    assert_equal(len(keys), 3)
    assert_equal(keys[0], "vm.slots")
    assert_equal(keys[1], "vm.max_cpus")
    assert_equal(keys[2], "vm.max_mem_gib")
    for i in range(len(keys)):
        var key = keys[i].copy()
        var upper = key.upper()
        for sent in [key.copy(), upper.copy()]:
            var found = _from_error([sent, "2"])
            assert_true(
                found.value()
                == FromPlatformError.Invalid(RequestError.ReportOnly(key.copy()))
            )
        assert_true(_is(_request_error([key.copy(), "2"]), RequestError.ReportOnly(key.copy())))
        assert_equal(property_name(upper).value(), key)
    assert_equal(
        String(RequestError.ReportOnly(String("vm.slots"))),
        '"vm.slots" is reported by a node and cannot be requested',
    )


def test_report_only_keys_are_whole_numbers_once_in_a_report() raises:
    var node = _report(
        [
            "arch", "arm64",
            "vm.slots", "2",
            "vm.max_cpus", "12",
            "vm.max_mem_gib", "33",
        ]
    )
    assert_true(node.exact.is_empty())
    assert_true(node.members.is_empty())
    assert_true(node.consumables.is_empty())
    var keys = report_only_keys()
    for i in range(len(keys)):
        var key = keys[i].copy()
        assert_true(
            _is_report(
                _report_error(["arch", "arm64", key.copy(), "two"]),
                ReportError.NotANumber(key.copy(), String("two")),
            )
        )
        assert_true(
            _is_report(
                _report_error(["arch", "arm64", key.copy(), "2", key.copy(), "2"]),
                ReportError.Repeated(key.copy()),
            )
        )


def test_the_vm_mounts_key_is_spelled_as_the_agent_reports_it() raises:
    assert_equal(String(VM_MOUNTS), "vm-mounts")
    assert_equal(String(FLAG_SET), "true")


def main() raises:
    test_vm_image_is_matched_on_the_digest()
    test_a_report_lists_every_vm_image()
    test_a_vm_image_without_a_digest_is_refused()
    test_a_request_names_one_vm_image()
    test_report_only_keys_are_refused_in_a_request()
    test_report_only_keys_are_whole_numbers_once_in_a_report()
    test_the_vm_mounts_key_is_spelled_as_the_agent_reports_it()
    print("test_vm: PASS")
