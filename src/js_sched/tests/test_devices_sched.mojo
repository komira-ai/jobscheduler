# =============================================================================
# test_devices_sched.mojo: iOS device leases through the scheduler: a request
# with `ios.device=1` books one device that satisfies every device attribute, the
# `Start` names it, and the booking lasts until the lease ends.
#
# The port of crates/js-sched/tests/devices.rs: the tests
# only_a_device_satisfying_every_key_is_booked_and_start_names_it,
# a_daemon_that_reports_no_device_is_never_placed_a_device_lease,
# the_reason_names_the_closest_device, a_booking_lasts_until_its_lease_ends,
# a_given_up_lease_frees_its_device and one_device_lease_per_worker.
#
# Differences from the Rust tests:
# - The action digest is its text form (`testing_rig`): the first 8 bytes of the
#   hash are the number `n`.
#
# Catches: device attributes matched across a node's devices rather than within
# one, a booking of the first device by id whatever its attributes, a `Start`
# that does not name the booked device, a device lease placed on a node whose
# report has no `ios.device` entry, a request no node can serve waiting without
# naming the closest device, a device booking ended before its lease is or never
# freed, and more than `DEVICE_LEASES_PER_WORKER` device leases on one Mac.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report, request_from_platform
from js_sched.devices import DEVICE_LEASES_PER_WORKER
from js_sched.input import Event, Request
from js_sched.scheduler.view import waiting
from js_sched.testing_rig import (
    Farm,
    GIB,
    entry,
    prefix_hash,
    w,
    work_key,
)
from js_types.sched import (
    LeaseGrant,
    LeaseId,
    LeaseKind,
    OperationId,
    Outcome,
    Qos,
    ResultRef,
    Resources,
    StartLease,
)

comptime PHONE_18 = "class=iPhone,id=dev-a,os_build=22G86,os_version=18.6,product_type=iPhone17,3"
comptime PAD_26 = "class=iPad,id=dev-b,os_build=23A341,os_version=26.0,product_type=iPad16,3"
comptime PHONE_18_C = "class=iPhone,id=dev-c,os_build=22G86,os_version=18.6,product_type=iPhone17,3"
comptime PHONE_26 = "class=iPhone,id=dev-d,os_build=23A341,os_version=26.0,product_type=iPhone17,3"


def _request(n: UInt64, platform: List[CapEntry]) raises -> Request:
    """Action `n`, one core and 1 GiB, needing what the REAPI `platform` asks
    for."""
    var r = Request.new(
        work_key(prefix_hash(n, 8), n), LeaseKind.Action, Resources.new(1_000, GIB)
    )
    r.qos = Qos.Ci()
    r.needs = request_from_platform(platform)
    return r^


def _phone_26(n: UInt64) raises -> Request:
    """`ios.device=1` for an iPhone17,3 on iOS 26.0."""
    var platform = List[CapEntry]()
    platform.append(entry("ios.device", "1"))
    platform.append(entry("ios.device.os_version", "26.0"))
    platform.append(entry("ios.device.product_type", "iPhone17,3"))
    return _request(n, platform)


def _any_device(n: UInt64) raises -> Request:
    var platform = List[CapEntry]()
    platform.append(entry("ios.device", "1"))
    return _request(n, platform)


def _plain(n: UInt64) raises -> Request:
    return _request(n, List[CapEntry]())


def _mac(*devices: String) raises -> NodeCaps:
    """A Mac running the native driver whose report lists `devices`."""
    var entries = List[CapEntry]()
    entries.append(entry("arch", "arm64"))
    entries.append(entry("os", "macos"))
    for device in devices:
        entries.append(entry("ios.device", device))
    var drivers = List[String]()
    drivers.append("native")
    return node_caps_from_report(entries).with_drivers(drivers)


def _completed(n: UInt64) -> Outcome:
    return Outcome.Completed(ResultRef.new(prefix_hash(100 + n, 8), 100 + n))


struct _Started(Movable):
    var grant: LeaseGrant
    var start: StartLease

    def __init__(out self, var grant: LeaseGrant, var start: StartLease):
        self.grant = grant^
        self.start = start^


struct Rig(Movable):
    var farm: Farm

    def __init__(out self):
        self.farm = Farm()

    def worker(mut self, name: String, var caps: NodeCaps) raises:
        """Registers `name` with 8 cores, 16 GiB and `caps`: a new session of
        that process if it registered before."""
        self.farm.up(name, Resources.new(8_000, 16 * GIB), caps)

    def one_start(mut self) raises -> _Started:
        """Ticks, expects one grant, commits it and reports it started."""
        var grants = self.farm.grants()
        assert_equal(len(grants), 1)
        var start = self.farm.start(grants[0])
        return _Started(grants[0].copy(), start^)

    def finish(mut self, grant: LeaseGrant) raises:
        self.farm.finish(grant, _completed(grant.operation.value))


def test_only_a_device_satisfying_every_key_is_booked_and_start_names_it() raises:
    var h = Rig()
    h.worker("a-split", _mac(PHONE_18, PAD_26))
    h.worker("b-both", _mac(PHONE_18_C, PHONE_26))
    h.farm.submit(1, _phone_26(1))
    var got = h.one_start()
    assert_true(got.grant.worker == w("b-both"))
    assert_equal(got.start.device.value(), "dev-d")
    assert_true(got.start.resources == Resources.new(1_000, GIB))

    # An action that asks for no device names none.
    h.farm.submit(2, _plain(2))
    var plain = h.one_start()
    assert_false(Bool(plain.start.device))


def test_a_daemon_that_reports_no_device_is_never_placed_a_device_lease() raises:
    var h = Rig()
    var report = List[CapEntry]()
    report.append(entry("arch", "x86_64"))
    report.append(entry("os", "linux"))
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("native")
    h.worker("a-linux", node_caps_from_report(report).with_drivers(drivers))
    h.worker("b-old-mac", _mac())
    h.farm.submit(1, _any_device(1))
    assert_equal(len(h.farm.grants()), 0)
    var why = waiting(h.farm.s, OperationId(value=0))
    assert_true(Bool(why))
    assert_true("lacks ios.device=1" in why.value())

    # A node with a device registers, and the lease goes there.
    h.worker("c-mac", _mac(PHONE_26))
    var grants = h.farm.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].worker == w("c-mac"))


def test_the_reason_names_the_closest_device() raises:
    var h = Rig()
    h.worker("split", _mac(PHONE_18, PAD_26))
    h.farm.submit(1, _phone_26(1))
    assert_equal(len(h.farm.grants()), 0)
    var why = waiting(h.farm.s, OperationId(value=0))
    assert_true(Bool(why))
    assert_true(
        why.value().endswith(
            "the closest, split, lacks ios.device.os_version=26.0 (device dev-a has 18.6)"
        )
    )


def test_a_booking_lasts_until_its_lease_ends() raises:
    var h = Rig()
    h.worker("mac", _mac(PHONE_26))
    h.farm.submit(1, _any_device(1))
    var first = h.one_start()
    assert_equal(first.start.device.value(), "dev-d")
    h.farm.submit(2, _any_device(2))
    assert_equal(len(h.farm.grants()), 0)

    h.worker("mac", _mac(PHONE_26))
    var running = List[LeaseId]()
    running.append(first.grant.lease)
    _ = h.farm.heartbeat("mac", running)
    # A new session freed the device.
    assert_equal(len(h.farm.grants()), 0)
    for i in range(2):
        var caps: NodeCaps
        if i == 0:
            caps = _mac()
        else:
            caps = _mac(PHONE_26)
        _ = h.farm.feed(Event.Capacity(w("mac"), Resources.new(8_000, 16 * GIB), caps^))
        # A resent report freed the device.
        assert_equal(len(h.farm.grants()), 0)

    h.finish(first.grant)
    var second = h.one_start()
    assert_equal(second.start.device.value(), "dev-d")


def test_a_given_up_lease_frees_its_device() raises:
    var h = Rig()
    h.worker("mac", _mac(PHONE_26))
    h.farm.submit(1, _any_device(1))
    var first = h.one_start()
    h.worker("mac", _mac(PHONE_26))
    _ = h.farm.heartbeat("mac", List[LeaseId]())
    var again = h.one_start()
    assert_true(again.grant.operation == first.grant.operation)
    assert_false(again.grant.lease == first.grant.lease)
    assert_equal(again.start.device.value(), "dev-d")


def test_one_device_lease_per_worker() raises:
    assert_equal(DEVICE_LEASES_PER_WORKER, 1)
    var h = Rig()
    h.worker("mac", _mac(PHONE_18, PHONE_26))
    h.farm.submit(1, _any_device(1))
    h.farm.submit(2, _any_device(2))
    h.farm.submit(3, _plain(3))
    var grants = h.farm.grants()
    assert_equal(len(grants), 2)
    assert_equal(grants[0].operation.value, UInt64(0))
    assert_equal(grants[1].operation.value, UInt64(2))


def main() raises:
    test_only_a_device_satisfying_every_key_is_booked_and_start_names_it()
    test_a_daemon_that_reports_no_device_is_never_placed_a_device_lease()
    test_the_reason_names_the_closest_device()
    test_a_booking_lasts_until_its_lease_ends()
    test_a_given_up_lease_frees_its_device()
    test_one_device_lease_per_worker()
    print("test_devices_sched: PASS")
