# =============================================================================
# test_ios_device.mojo: iOS device requests and report entries
# (`docs/design/ios-devices.md`, sections 5.2 and 5.3): one device must satisfy
# every `ios.device.*` key of a request.
#
# The ported tests of crates/js-caps/tests/ios_device.rs:
# one_device_must_satisfy_every_attribute,
# a_node_without_devices_matches_no_device_request,
# a_device_without_the_attribute_does_not_match,
# device_keys_are_read_in_any_case, malformed_device_requests_are_refused,
# a_report_lists_each_device_with_its_attributes,
# malformed_device_entries_are_refused,
# names_that_only_begin_like_a_device_key_are_left_alone.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import property_name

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

comptime OLD_PHONE = "class=iPhone,id=dev-a,os_build=22G86,os_version=18.6,product_type=iPhone17,3"
comptime NEW_PAD = "class=iPad,id=dev-b,os_build=23A341,os_version=26.0,product_type=iPad16,3"
comptime NEW_PHONE = "class=iPhone,id=dev-c,os_build=23A341,os_version=26.0,product_type=iPhone17,3"


def _mac(devices: List[String]) raises ReportError -> NodeCaps:
    """A Mac reporting `devices`, each an `ios.device` entry's value."""
    var entries = _pairs(["arch", "arm64", "os", "macos"])
    for i in range(len(devices)):
        entries.append(CapEntry(String("ios.device"), devices[i].copy()))
    return node_caps_from_report(entries)


def _ids_are(got: List[String], want: List[String]) -> Bool:
    """Whether `got` is exactly `want`."""
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def _device_error(value: String) -> Optional[ReportError]:
    """The error a report of one `ios.device` entry `value` raises, or None."""
    var entries = _pairs(["arch", "arm64"])
    entries.append(CapEntry(String("ios.device"), value.copy()))
    try:
        _ = node_caps_from_report(entries)
    except e:
        return Optional[ReportError](e^)
    return None


def test_one_device_must_satisfy_every_attribute() raises:
    var want = _from(
        [
            "ios.device", "1",
            "ios.device.os_version", "26.0",
            "ios.device.product_type", "iPhone17,3",
        ]
    )
    var split = _mac([String(OLD_PHONE), String(NEW_PAD)])
    assert_false(want.matches(split))
    assert_equal(len(want.devices(split)), 0)
    # Both devices lack one attribute; the first by id is the closest.
    var lacks = _shown(want.unmet(split))
    assert_true(
        _ids_are(lacks, ["ios.device.os_version=26.0 (device dev-a has 18.6)"])
    )

    var with_all = _mac([String(OLD_PHONE), String(NEW_PAD), String(NEW_PHONE)])
    assert_true(want.matches(with_all))
    assert_true(_ids_are(want.devices(with_all), ["dev-c"]))

    # No attribute: every device serves.
    assert_true(
        _ids_are(
            _from(["ios.device", "1"]).devices(with_all), ["dev-a", "dev-b", "dev-c"]
        )
    )


def test_a_node_without_devices_matches_no_device_request() raises:
    var bare = _mac([])
    var want = _from(["OSFamily", "Darwin", "ios.device", "1"])
    assert_false(want.matches(bare))
    assert_true(_ids_are(_shown(want.unmet(bare)), ["ios.device=1"]))
    assert_true(want.wants_device())
    var plain = _from(["OSFamily", "Darwin"])
    assert_false(plain.wants_device())
    assert_true(plain.matches(bare))
    assert_equal(len(plain.devices(_mac([String(NEW_PHONE)]))), 0)


def test_a_device_without_the_attribute_does_not_match() raises:
    var node = _mac(["id=dev-z,class=iPhone"])
    var want = _from(["ios.device", "1", "ios.device.os_build", "23A341"])
    assert_false(want.matches(node))
    assert_true(
        _ids_are(
            _shown(want.unmet(node)),
            ["ios.device.os_build=23A341 (device dev-z has none)"],
        )
    )


def test_device_keys_are_read_in_any_case() raises:
    var sent: List[String] = [
        "ios.device", "IOS.Device", "iOS.Device.OS_Version", "ios.device.os",
    ]
    var key: List[String] = [
        "ios.device", "ios.device", "ios.device.os_version", "ios.device.os",
    ]
    for i in range(len(sent)):
        assert_equal(property_name(sent[i]).value(), key[i])
    var want = _from(["IOS.Device", "1", "Ios.Device.Class", "iPad"])
    assert_true(
        _ids_are(want.devices(_mac([String(NEW_PHONE), String(NEW_PAD)])), ["dev-b"])
    )


def test_malformed_device_requests_are_refused() raises:
    var bad_two = _request_error(["ios.device", "2"])
    assert_true(_is(bad_two, RequestError.BadValue(String("ios.device"), String("2"))))
    var bad_true = _request_error(["ios.device", "true"])
    assert_true(_is(bad_true, RequestError.BadValue(String("ios.device"), String("true"))))
    var alone = _request_error(["ios.device.class", "iPhone"])
    assert_true(_is(alone, RequestError.DeviceAttributeAlone(String("ios.device.class"))))
    var unknown = _request_error(["ios.device", "1", "ios.device.os", "26.0"])
    assert_true(
        _is(unknown, RequestError.UnknownDeviceAttribute(String("ios.device.os")))
    )
    var empty_name = _request_error(["ios.device", "1", "ios.device.", "x"])
    assert_true(
        _is(empty_name, RequestError.UnknownDeviceAttribute(String("ios.device.")))
    )
    var empty_value = _request_error(["ios.device", "1", "ios.device.class", ""])
    assert_true(
        _is(empty_value, RequestError.BadValue(String("ios.device.class"), String("")))
    )
    var on_linux = _request_error(["ios.device", "1", "os", "linux"])
    assert_true(_is(on_linux, RequestError.DeviceNotOnMacos(String("linux"))))
    var platform = _from_error(["OSFamily", "linux", "ios.device", "1"])
    assert_true(
        platform.value()
        == FromPlatformError.Invalid(RequestError.DeviceNotOnMacos(String("linux")))
    )
    var twice = _request_error(["ios.device", "1", "ios.device", "1"])
    assert_true(_is(twice, RequestError.Repeated(String("ios.device"))))
    var class_twice = _request_error(
        ["ios.device", "1", "ios.device.class", "iPhone", "ios.device.class", "iPad"]
    )
    assert_true(_is(class_twice, RequestError.Repeated(String("ios.device.class"))))
    # The attribute may come before `ios.device=1`.
    assert_false(Bool(_request_error(["ios.device.class", "iPhone", "ios.device", "1"])))
    assert_false(Bool(_request_error(["ios.device", "1", "os", "macos"])))
    assert_true(
        "ios.device.os_version" in String(unknown.value())
    )


def test_a_report_lists_each_device_with_its_attributes() raises:
    var node = _mac([String(NEW_PHONE), "battery=80,id=dev-d,class=iPad"])
    assert_true(_ids_are(node.devices.ids(), ["dev-c", "dev-d"]))
    var phone = node.devices.get(String("dev-c")).value().copy()
    assert_equal(phone.get(String("os_version")).value(), "26.0")
    # A model identifier holds a comma: it is one value, not a field `3`.
    assert_equal(phone.get(String("product_type")).value(), "iPhone17,3")
    assert_equal(len(phone), 4)
    assert_false(Bool(phone.get(String("id"))))
    var pad = node.devices.get(String("dev-d")).value().copy()
    assert_equal(pad.get(String("class")).value(), "iPad")
    assert_equal(pad.get(String("battery")).value(), "80")


def test_malformed_device_entries_are_refused() raises:
    var values: List[String] = [
        "class=iPhone",
        "id=",
        "id=a,class=",
        "17,3,id=a",
        "id=a,=x",
        "id=a=b",
        "id=a,class=iPhone,class=iPad",
        "id=a,id=b",
        "",
    ]
    for i in range(len(values)):
        assert_true(
            _is_report(_device_error(values[i]), ReportError.BadDevice(values[i].copy()))
        )
    var repeated = _report_error(
        [
            "arch", "arm64",
            "ios.device", "id=a,class=iPhone",
            "ios.device", "id=a,class=iPad",
        ]
    )
    assert_true(_is_report(repeated, ReportError.RepeatedDevice(String("a"))))


def test_names_that_only_begin_like_a_device_key_are_left_alone() raises:
    var names: List[String] = [
        "ios.devices", "ios.deviceclass", "ios.simulator", "iosx", "ios",
    ]
    for i in range(len(names)):
        assert_false(Bool(property_name(names[i])))
        assert_true(_from([names[i], "1"]) == Request())


def main() raises:
    test_one_device_must_satisfy_every_attribute()
    test_a_node_without_devices_matches_no_device_request()
    test_a_device_without_the_attribute_does_not_match()
    test_device_keys_are_read_in_any_case()
    test_malformed_device_requests_are_refused()
    test_a_report_lists_each_device_with_its_attributes()
    test_malformed_device_entries_are_refused()
    test_names_that_only_begin_like_a_device_key_are_left_alone()
    print("test_ios_device: PASS")
