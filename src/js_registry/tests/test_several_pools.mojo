# =============================================================================
# test_several_pools.mojo: a registry that serves several pools
# (`Registry.with_pools`): a hello joins the pool it names and is checked,
# booked, timed and counted as that pool's, a host id is one host in one pool,
# and the first pool is the one the registry is named for.
#
# The port of crates/js-registry/tests/several_pools.rs: every test. Differences:
# a `Duration` is `UInt64` nanoseconds; a registry over other pools is built by
# `registry_of`, which gives it the fixture's clock and placer; the pools of a
# fixture are replaced through `Fixture.over_pools`.
#
# Catches: a registry that books every host as the first pool or answers a host
# of the second with the first's timing, a fall back to the first pool for an
# unknown name, a floor or a contract read from the first pool, a host moved
# into another pool by a hello that names it, a limit shared between pools, a
# host timed by the first pool, a restored host held to the first pool, two pools
# of one name, a registry named for the wrong pool, and a heartbeat interval of
# the first pool alone.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import (
    Binding,
    ConfigError,
    PoolConfig,
    Refusal,
    ShapeFault,
    WholeNodeConfig,
)
from js_registry.testing import (
    Fixture,
    class_,
    config,
    cred,
    fixture,
    hello,
    host,
    host_view,
    map,
    pool_shape,
    provider_id,
    registry_of,
    stamp,
    taint_of,
)
from js_types import ExecMode, HostState, ResourceClass, Resources, Shape
from js_wire import DEFAULT_GRACE_MS, Hello, Taint
from js_wire import refusal as wire_refusal


def ms(n: UInt64) -> UInt64:
    return n * 1_000_000


def pairs(*kv: Tuple[String, String]) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    for pair in kv:
        out.append(pair)
    return out^


def linux_pool(max_machines: Int) raises -> PoolConfig:
    """The second pool: Linux hosts on x86_64 of 16 cores and 64 GiB, in the
    container mode, timed apart from the first (a 2 s heartbeat, a 10 s grace,
    a two-minute retention)."""
    var resources = Resources.new(16_000, UInt64(64) << 30, 0, Optional[String]())
    var shape = Shape.new(resources^, map(pairs(("os", "linux"), ("arch", "x86_64"))))
    var pool = PoolConfig.new(provider_id("farm"), class_(), shape^, max_machines)
    return pool^.with_exec(ExecMode.Container).with_timing(2_000, 10_000).with_lost_retention(120_000)


def two_pools(max_machines: Int) raises -> Fixture:
    """A registry over the first pool `config` (`builders`, macOS on arm64,
    with a one-minute retention) and `linux_pool` (`farm`), each up to
    `max_machines` hosts."""
    return over(config(max_machines).with_lost_retention(60_000), max_machines)


def over(var first: PoolConfig, max_machines: Int) raises -> Fixture:
    """A registry over `first` and `linux_pool` of up to `max_machines`
    hosts."""
    var fx = fixture(max_machines)
    var more = List[PoolConfig]()
    more.append(linux_pool(max_machines))
    fx.over_pools(first^, more^)
    return fx^


def linux_hello(name: String) -> Hello:
    """A hello for the pool `farm`: more than its shape, Linux on x86_64, with
    a container runtime."""
    var out = hello(name)
    out.pool = "farm"
    out.shape.cpu_millis = 32_000
    out.shape.memory_bytes = UInt64(128) << 30
    out.capabilities = map(
        pairs(("os", "linux"), ("arch", "x86_64"), ("exec", "container"), ("runtime", "container"))
    )
    return out^


def refused_of(fx: Fixture, claim: Hello) raises -> Refusal:
    return fx.refused_hello(claim, cred("t"))


# (ported)
def test_a_hello_joins_the_pool_it_names_and_is_booked_as_that_pool() raises:
    var fx = two_pools(4)
    var mac = fx.hello(hello("mac-1"), cred("m"))
    var linux = fx.hello(linux_hello("node-1"), cred("l"))
    assert_equal(mac.pool, "builders")
    assert_equal(linux.pool, "farm")
    assert_equal(linux.heartbeat_interval_ms, UInt64(2_000))
    assert_equal(linux.grace_ms, UInt64(10_000))
    assert_equal(mac.grace_ms, DEFAULT_GRACE_MS)
    var mac_shape = host_view(fx, "mac-1").shape.copy()
    assert_equal(mac_shape.resources().cpu_millis(), UInt64(8_000))
    assert_equal(mac_shape.resources().memory_bytes(), UInt64(16) << 30)
    assert_true(mac_shape.capabilities() == pool_shape().capabilities())
    var farm = host_view(fx, "node-1").shape.copy()
    assert_equal(farm.resources().cpu_millis(), UInt64(32_000))
    assert_equal(farm.resources().memory_bytes(), UInt64(128) << 30)
    assert_equal(farm.capabilities().get("os").value(), "linux")
    assert_equal(farm.capabilities().get("exec").value(), "container")
    assert_equal(fx.placer.hosts_kept(), 2)


# (ported)
def test_a_hello_for_a_pool_the_registry_does_not_serve_is_refused() raises:
    var fx = two_pools(4)
    for pool in ["gpus", "Farm", "builders-2"]:
        var other = hello("h")
        other.pool = String(pool)
        assert_true(refused_of(fx, other) == Refusal.UnknownPool(), pool)
    assert_equal(len(fx.registry.hosts()), 0)


# (ported)
def test_a_hello_is_checked_against_the_floor_and_the_mode_of_its_own_pool() raises:
    var fx = two_pools(4)
    var mac_in_farm = hello("mac-1")
    mac_in_farm.pool = "farm"
    _ = mac_in_farm.capabilities.insert("runtime", "container")
    assert_true(refused_of(fx, mac_in_farm) == Refusal.ShapeNotAccepted(ShapeFault.BelowFloor))
    var linux_in_builders = linux_hello("node-1")
    linux_in_builders.pool = "builders"
    assert_true(refused_of(fx, linux_in_builders) == Refusal.ShapeNotAccepted(ShapeFault.BelowFloor))
    var native = linux_hello("node-2")
    _ = native.capabilities.insert("exec", "sandbox-exec")
    var refused = refused_of(fx, native)
    assert_equal(String(refused.code()), String(wire_refusal.EXECUTION_MISMATCH))
    assert_equal(len(fx.registry.hosts()), 0)


# (ported)
def test_a_host_of_one_pool_cannot_say_hello_in_another() raises:
    var fx = two_pools(4)
    _ = fx.hello(hello("h"), cred("t"))
    fx.pass_grace()
    var moved = linux_hello("h")
    moved.shape = hello("h").shape.copy()
    moved.shape.cpu_millis = 32_000
    moved.shape.memory_bytes = UInt64(128) << 30
    assert_true(refused_of(fx, moved) == Refusal.HostListed())
    var kept = host_view(fx, "h")
    assert_equal(kept.shape.resources().cpu_millis(), UInt64(8_000))
    assert_equal(kept.shape.resources().memory_bytes(), UInt64(16) << 30)
    assert_true(kept.shape.capabilities() == pool_shape().capabilities())
    assert_true(kept.state == HostState.Lost)
    assert_equal(kept.epoch, UInt64(1))
    assert_equal(fx.hello(hello("h"), cred("t")).epoch, UInt64(2))


# (ported)
def test_each_pool_counts_its_own_hosts_against_its_limit() raises:
    var fx = two_pools(1)
    _ = fx.hello(hello("mac-1"), cred("t"))
    _ = fx.hello(linux_hello("node-1"), cred("t"))
    assert_true(refused_of(fx, hello("mac-2")) == Refusal.PoolFull())
    assert_true(refused_of(fx, linux_hello("node-2")) == Refusal.PoolFull())
    assert_equal(len(fx.registry.hosts()), 2)


# (ported)
def test_a_host_is_lost_and_forgotten_by_the_timing_of_its_own_pool() raises:
    var fx = two_pools(4)
    _ = fx.hello(hello("mac-1"), cred("t"))
    _ = fx.hello(linux_hello("node-1"), cred("t"))
    fx.advance_ms(10_001)
    assert_true(host_view(fx, "node-1").state == HostState.Lost)
    assert_true(host_view(fx, "mac-1").state == HostState.Live)
    assert_equal(stamp(fx.registry.silent_since(host("node-1"))), String(1_000_000 + 10_000))
    assert_equal(stamp(fx.registry.silent_since(host("mac-1"))), "none")
    # The Mac host is past its grace (15 s) and retention (60 s); the Linux host
    # is not past its grace (10 s) and retention (120 s).
    fx.advance_ms(70_000)
    var left = fx.registry.hosts()
    assert_equal(len(left), 1)
    assert_true(left[0].id == host("node-1"))
    assert_equal(fx.placer.hosts_kept(), 1)
    fx.advance_ms(60_000)
    assert_equal(len(fx.registry.hosts()), 0)


# (ported)
def test_the_heartbeat_check_forgets_a_host_by_its_own_pools_timing() raises:
    var fx = over(config(4).with_lost_retention(600_000), 4)
    _ = fx.hello(hello("mac-1"), cred("t"))
    _ = fx.hello(linux_hello("node-1"), cred("t"))
    fx.advance_ms(130_001)
    var linux = fx.heartbeat("node-1", 1)
    var refused = Optional[Refusal]()
    try:
        _ = fx.registry.check_heartbeat(linux, cred("t"))
    except e:
        refused = Optional[Refusal](e^)
    assert_true(refused.value() == Refusal.UnknownHost())
    var mac = fx.heartbeat("mac-1", 1)
    _ = fx.registry.check_heartbeat(mac, cred("t"))


# (ported)
def test_a_restored_host_joins_the_pool_its_next_hello_names() raises:
    var fx = two_pools(1)
    var bound = Binding(cred("t"), None).with_taint(Optional[Taint](taint_of("kept")))
    fx.registry.restore_tainted(host("node-1"), bound^)
    assert_true(host_view(fx, "node-1").state == HostState.Awaiting)
    assert_true(refused_of(fx, hello("mac-1")) == Refusal.PoolFull())
    var back = fx.hello(linux_hello("node-1"), cred("t"))
    assert_equal(back.pool, "farm")
    assert_equal(host_view(fx, "node-1").shape.capabilities().get("os").value(), "linux")
    assert_true(Bool(host_view(fx, "node-1").taint))
    assert_equal(fx.join("mac-1", "t"), UInt64(1))


# (ported)
def test_two_pools_of_one_name_are_refused() raises:
    var fx = fixture(4)
    var more = List[PoolConfig]()
    more.append(linux_pool(4))
    more.append(config(2))
    var refused = Optional[ConfigError]()
    try:
        _ = registry_of(fx, config(4), more^)
    except e:
        refused = Optional[ConfigError](e^)
    assert_true(refused.value() == ConfigError.PoolNamedTwice("builders"))
    assert_equal(
        String(refused.value()),
        'two pools are named "builders": a hello could not say which it joins',
    )


# (ported)
def test_the_first_pool_names_the_registry_and_gives_its_whole_node_settings() raises:
    var fx = two_pools(4)
    assert_equal(fx.registry.pool_id().as_str(), "builders")
    assert_false(Bool(fx.registry.whole_node()))
    var whole = WholeNodeConfig.dedicated(Optional[UInt64](4))
    var farm = linux_pool(4)
    var whole_pool = PoolConfig.new(provider_id("farm"), ResourceClass.whole_node(), farm.shape(), 4)
    whole_pool = whole_pool^.with_whole_node(whole^)
    var more = List[PoolConfig]()
    more.append(config(4))
    var registry = registry_of(fx, whole_pool^, more^)
    assert_equal(registry.pool_id().as_str(), "farm")
    assert_true(Bool(registry.whole_node()))


# (ported)
def test_the_heartbeat_interval_of_several_pools_is_the_shortest() raises:
    var fx = two_pools(4)
    assert_equal(fx.registry.heartbeat_interval(), ms(2_000))
    var more = List[PoolConfig]()
    more.append(config(4))
    var registry = registry_of(fx, linux_pool(4), more^)
    assert_equal(registry.heartbeat_interval(), ms(2_000))


def main() raises:
    test_a_hello_joins_the_pool_it_names_and_is_booked_as_that_pool()
    test_a_hello_for_a_pool_the_registry_does_not_serve_is_refused()
    test_a_hello_is_checked_against_the_floor_and_the_mode_of_its_own_pool()
    test_a_host_of_one_pool_cannot_say_hello_in_another()
    test_each_pool_counts_its_own_hosts_against_its_limit()
    test_a_host_is_lost_and_forgotten_by_the_timing_of_its_own_pool()
    test_the_heartbeat_check_forgets_a_host_by_its_own_pools_timing()
    test_a_restored_host_joins_the_pool_its_next_hello_names()
    test_two_pools_of_one_name_are_refused()
    test_the_first_pool_names_the_registry_and_gives_its_whole_node_settings()
    test_the_heartbeat_interval_of_several_pools_is_the_shortest()
    print("test_several_pools: PASS")
