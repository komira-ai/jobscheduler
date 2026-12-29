# Ported from crates/js-registry/tests/mac_pool_shape.rs. The pools of the last
# test are made with `Registry.with_pools` over the fixture's clock and placer.

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_registry import PoolConfig, Refusal, Registry, SequentialSessions, ShapeFault
from js_registry.testing import (
    ARCH,
    Fixture,
    TestPlacer,
    class_,
    cred,
    fixture_of,
    hello,
    map,
)
from js_types import ProviderId, Resources, Shape
from js_wire import Hello
from js_wire import refusal as wire_refusal

comptime SMALL_MAC_CPU: UInt64 = 28_000
comptime LARGE_MAC_CPU: UInt64 = 32_000
comptime MAC_MEMORY: UInt64 = UInt64(96) << 30
comptime NATIVE_CPU: UInt64 = 10_000
comptime NATIVE_MEMORY: UInt64 = UInt64(36) << 30
comptime GUEST_CPU: UInt64 = 14_000
comptime GUEST_MEMORY: UInt64 = UInt64(40) << 30


def _pairs(os: String, arch: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    out.append(("os", os.copy()))
    out.append(("arch", arch.copy()))
    return out^


def mac_pool(cpu_millis: UInt64, memory_bytes: UInt64) raises -> PoolConfig:
    var resources = Resources.new(cpu_millis, memory_bytes, 0, Optional[String]())
    var shape = Shape.new(resources^, map(_pairs("macos", String(ARCH))))
    return PoolConfig.new(ProviderId.new("builders"), class_(), shape^, 4)


def mac_hello(host: String, cpu_millis: UInt64, memory_bytes: UInt64) -> Hello:
    var claim = hello(host)
    claim.shape.cpu_millis = cpu_millis
    claim.shape.memory_bytes = memory_bytes
    return claim^


def assert_below_floor(fx: Fixture, claim: Hello) raises:
    var refused = fx.refused_hello(claim, cred("t"))
    assert_true(refused == Refusal.ShapeNotAccepted(ShapeFault.BelowFloor))
    assert_equal(String(refused.code()), String(wire_refusal.SHAPE_NOT_ACCEPTED))
    assert_equal(String(refused.reason().value()), String(wire_refusal.SHAPE_BELOW_FLOOR))


def listed(fx: Fixture, name: String) raises -> Tuple[UInt64, UInt64]:
    for view in fx.registry.hosts():
        if view.id.as_str() == name:
            var resources = view.shape.resources()
            return (resources.cpu_millis(), resources.memory_bytes())
    raise Error("no such host: " + name)


# (ported)
def test_a_mac_offering_exactly_the_pool_shape_joins() raises:
    assert_equal(MAC_MEMORY, UInt64(103_079_215_104))
    var fx = fixture_of(mac_pool(SMALL_MAC_CPU, MAC_MEMORY))
    _ = fx.hello(mac_hello("mac-28", SMALL_MAC_CPU, MAC_MEMORY), cred("t"))
    var view = fx.registry.hosts()[0].copy()
    assert_equal(view.id.as_str(), "mac-28")
    assert_equal(view.shape.resources().cpu_millis(), SMALL_MAC_CPU)
    assert_equal(view.shape.resources().memory_bytes(), MAC_MEMORY)


# (ported)
def test_a_32_core_mac_joins_the_28_core_pool_and_is_booked_at_32() raises:
    var fx = fixture_of(mac_pool(SMALL_MAC_CPU, MAC_MEMORY))
    _ = fx.hello(mac_hello("mac-32", LARGE_MAC_CPU, MAC_MEMORY), cred("t"))
    var view = fx.registry.hosts()[0].copy()
    assert_equal(view.shape.resources().cpu_millis(), LARGE_MAC_CPU)
    assert_equal(view.shape.resources().memory_bytes(), MAC_MEMORY)
    var claim = view.claim.value().copy()
    assert_equal(claim.resources().cpu_millis(), LARGE_MAC_CPU)


# (ported)
def test_a_mac_offering_less_than_the_pool_shape_joins_at_what_it_offers() raises:
    var fx = fixture_of(mac_pool(SMALL_MAC_CPU, MAC_MEMORY))
    var names = List[String]()
    var cpus = List[UInt64]()
    var mems = List[UInt64]()
    names.append("cpu-under")
    cpus.append(SMALL_MAC_CPU - 1)
    mems.append(MAC_MEMORY)
    names.append("memory-under")
    cpus.append(SMALL_MAC_CPU)
    mems.append(MAC_MEMORY - 1)
    names.append("both-under")
    cpus.append(SMALL_MAC_CPU - 1)
    mems.append(MAC_MEMORY - 1)
    names.append("mac-24")
    cpus.append(24_000)
    mems.append(MAC_MEMORY)
    for i in range(len(names)):
        _ = fx.hello(mac_hello(names[i], cpus[i], mems[i]), cred("t"))
        var got = listed(fx, names[i])
        assert_equal(got[0], cpus[i])
        assert_equal(got[1], mems[i])
    var other_arch = mac_hello("other-arch", LARGE_MAC_CPU, MAC_MEMORY)
    other_arch.capabilities = map(_pairs("macos", "x86_64"))
    assert_below_floor(fx, other_arch)
    var hosts = fx.registry.hosts()
    assert_equal(len(hosts), 4)
    for view in hosts:
        assert_true(view.id.as_str() != "other-arch")


# (ported)
def test_a_pool_shaped_at_32_cores_admits_the_28_core_mac_at_28() raises:
    var fx = fixture_of(mac_pool(LARGE_MAC_CPU, MAC_MEMORY))
    _ = fx.hello(mac_hello("mac-28", SMALL_MAC_CPU, MAC_MEMORY), cred("t"))
    _ = fx.hello(mac_hello("mac-32", LARGE_MAC_CPU, MAC_MEMORY), cred("t"))
    var small = listed(fx, "mac-28")
    assert_true(small[0] == SMALL_MAC_CPU and small[1] == MAC_MEMORY)
    var large = listed(fx, "mac-32")
    assert_true(large[0] == LARGE_MAC_CPU and large[1] == MAC_MEMORY)


def guest_pool() raises -> PoolConfig:
    var resources = Resources.new(GUEST_CPU, GUEST_MEMORY, 0, Optional[String]())
    var shape = Shape.new(resources^, map(_pairs("linux", String(ARCH))))
    return PoolConfig.new(ProviderId.new("guests"), class_(), shape^, 4)


def guest_hello(host: String) -> Hello:
    var claim = mac_hello(host, GUEST_CPU, GUEST_MEMORY)
    claim.pool = "guests"
    claim.capabilities = map(_pairs("linux", String(ARCH)))
    return claim^


# (ported)
def test_native_and_guest_pools_each_shaped_to_fit_a_28_core_mac_admit_both() raises:
    var native_pool = mac_pool(NATIVE_CPU, NATIVE_MEMORY)
    var fx = fixture_of(native_pool.copy())
    var more = List[PoolConfig]()
    more.append(guest_pool().booking_whole_memory())
    fx.registry = Registry[TestPlacer, SequentialSessions, ManualClock].with_pools(
        native_pool^.booking_whole_memory(),
        more^,
        fx.clock.copy(),
        SequentialSessions(),
        fx.placer.copy(),
    )

    var misplaced = guest_hello("mac-28-guest")
    misplaced.pool = "builders"
    assert_below_floor(fx, misplaced)

    var native = fx.hello(mac_hello("mac-28", SMALL_MAC_CPU, MAC_MEMORY), cred("t"))
    var guest = fx.hello(guest_hello("mac-28-guest"), cred("t"))
    assert_equal(native.pool, "builders")
    assert_equal(guest.pool, "guests")

    var a = listed(fx, "mac-28")
    assert_true(a[0] == SMALL_MAC_CPU and a[1] == MAC_MEMORY)
    var b = listed(fx, "mac-28-guest")
    assert_true(b[0] == GUEST_CPU and b[1] == GUEST_MEMORY)


def test_two_pools_of_one_name_are_refused() raises:
    var fx = fixture_of(mac_pool(NATIVE_CPU, NATIVE_MEMORY))
    var more = List[PoolConfig]()
    more.append(mac_pool(NATIVE_CPU, NATIVE_MEMORY))
    var refused = False
    try:
        _ = Registry[TestPlacer, SequentialSessions, ManualClock].with_pools(
            mac_pool(NATIVE_CPU, NATIVE_MEMORY),
            more^,
            fx.clock.copy(),
            SequentialSessions(),
            fx.placer.copy(),
        )
    except e:
        refused = "builders" in String(e)
    assert_true(refused)


def main() raises:
    test_a_mac_offering_exactly_the_pool_shape_joins()
    test_a_32_core_mac_joins_the_28_core_pool_and_is_booked_at_32()
    test_a_mac_offering_less_than_the_pool_shape_joins_at_what_it_offers()
    test_a_pool_shaped_at_32_cores_admits_the_28_core_mac_at_28()
    test_native_and_guest_pools_each_shaped_to_fit_a_28_core_mac_admit_both()
    test_two_pools_of_one_name_are_refused()
    print("test_mac_pool_shape: PASS")
