# =============================================================================
# test_devices.mojo: iOS device bookings, `free_device` and
# `DEVICE_LEASES_PER_WORKER`.
#
# crates/js-sched/src/devices.rs has no unit test; the tests of
# crates/js-sched/tests/devices.rs book devices through a scheduler and come
# with it. These tests run `free_device` on its inputs: the first device by id
# that satisfies every attribute of the request, none for a request that asks
# for no device or for a device the worker does not report, and none once the
# worker holds `DEVICE_LEASES_PER_WORKER` device leases.
#
# Differences from the Rust tests: `free_device` is a function of the worker's
# capabilities and booked device ids (see the header of `devices`).
#
# Catches: a device that does not satisfy every attribute booked, a later one
# booked before an earlier, a second device lease on a worker that holds one,
# a device handed to a request that asks for none.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report, request_from_platform
from js_caps import Request as Needs
from js_sched.devices import DEVICE_LEASES_PER_WORKER, free_device

comptime PHONE_18 = "class=iPhone,id=dev-a,os_build=22G86,os_version=18.6,product_type=iPhone17,3"
comptime PAD_26 = "class=iPad,id=dev-b,os_build=23A341,os_version=26.0,product_type=iPad16,3"
comptime PHONE_18_C = "class=iPhone,id=dev-c,os_build=22G86,os_version=18.6,product_type=iPhone17,3"
comptime PHONE_26 = "class=iPhone,id=dev-d,os_build=23A341,os_version=26.0,product_type=iPhone17,3"


def _mac(devices: List[String]) raises -> NodeCaps:
    """A Mac running the native driver whose report lists `devices`."""
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("arm64")))
    entries.append(CapEntry(String("os"), String("macos")))
    for device in devices:
        entries.append(CapEntry(String("ios.device"), device.copy()))
    var drivers = List[String]()
    drivers.append("native")
    return node_caps_from_report(entries).with_drivers(drivers)


def _asks(os_version: String) raises -> Needs:
    """A request for one device on `os_version`; any device for empty."""
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("ios.device"), String("1")))
    if os_version.byte_length() > 0:
        entries.append(CapEntry(String("ios.device.os_version"), os_version.copy()))
    return request_from_platform(entries)


def _four() -> List[String]:
    var out = List[String]()
    out.append(String(PHONE_18))
    out.append(String(PAD_26))
    out.append(String(PHONE_18_C))
    out.append(String(PHONE_26))
    return out^


def test_a_lease_books_the_first_device_by_id_that_satisfies_it() raises:
    var caps = _mac(_four())
    var none = List[String]()
    assert_equal(free_device(caps, none, _asks("")).value(), "dev-a")
    assert_equal(free_device(caps, none, _asks("26.0")).value(), "dev-b")
    assert_equal(free_device(caps, none, _asks("18.6")).value(), "dev-a")
    assert_false(Bool(free_device(caps, none, _asks("17.0"))))


def test_a_request_that_asks_for_no_device_books_none() raises:
    var caps = _mac(_four())
    assert_false(Bool(free_device(caps, List[String](), Needs())))
    var empty = _mac(List[String]())
    assert_false(Bool(free_device(empty, List[String](), _asks(""))))


def test_a_worker_holds_at_most_one_device_lease_at_a_time() raises:
    assert_equal(DEVICE_LEASES_PER_WORKER, 1)
    var caps = _mac(_four())
    var booked = List[String]()
    booked.append("dev-a")
    assert_false(Bool(free_device(caps, booked, _asks(""))))
    assert_false(Bool(free_device(caps, booked, _asks("26.0"))))


def main() raises:
    test_a_lease_books_the_first_device_by_id_that_satisfies_it()
    test_a_request_that_asks_for_no_device_books_none()
    test_a_worker_holds_at_most_one_device_lease_at_a_time()
    print("test_devices: PASS")
