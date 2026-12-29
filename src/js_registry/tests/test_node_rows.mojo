# =============================================================================
# test_node_rows.mojo: what a server needs of the registry to place over the
# hosts' `node/` rows in the job store: the times that judge a row live and
# forget it, and a pool's machine cap and its booking rule.
#
# The port of crates/js-registry/tests/node_rows.rs: every test. A `Duration`
# is `UInt64` nanoseconds.
#
# Catches: a row judged live by another grace than the registry's, a forget
# sooner than the registry forgets the host, a cap read from the wrong pool, a
# grace invented for a pool that is not served, and a claim ignored in a pool
# that places by hello or leaking into one that does not.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_registry import DEFAULT_LOST_RETENTION_MS, PoolConfig
from js_registry.testing import (
    Fixture,
    class_,
    config,
    map,
    provider_id,
)
from js_types import Resources, Shape
from js_wire import DEFAULT_GRACE_MS


def ms(n: UInt64) -> UInt64:
    return n * 1_000_000


def farm() raises -> PoolConfig:
    """The second pool: a 2 s heartbeat, a 10 s grace, a two-minute retention,
    up to five hosts, placing each host by its hello."""
    var resources = Resources.new(16_000, UInt64(64) << 30, 0, Optional[String]())
    var pairs = List[Tuple[String, String]]()
    pairs.append(("os", "linux"))
    pairs.append(("arch", "x86_64"))
    var shape = Shape.new(resources^, map(pairs))
    var pool = PoolConfig.new(provider_id("farm"), class_(), shape^, 5).placing_by_hello()
    return pool^.with_timing(2_000, 10_000).with_lost_retention(120_000)


def two_pools() raises -> Fixture:
    """A registry over `config` of three hosts (`builders`, retention one
    minute) and `farm`."""
    var first = config(3).with_lost_retention(60_000)
    var fx = Fixture(config(3))
    var more = List[PoolConfig]()
    more.append(farm())
    fx.over_pools(first^, more^)
    return fx^


# (ported)
def test_one_pools_times_are_its_grace_and_the_grace_plus_retention() raises:
    var fx = Fixture(config(3))
    assert_equal(fx.registry.longest_grace(), ms(DEFAULT_GRACE_MS))
    assert_equal(fx.registry.forget_after(), ms(DEFAULT_GRACE_MS) + ms(DEFAULT_LOST_RETENTION_MS))


# (ported)
def test_several_pools_times_are_the_longest_grace_and_the_longest_retention() raises:
    var fx = two_pools()
    assert_equal(fx.registry.longest_grace(), ms(DEFAULT_GRACE_MS))
    assert_equal(fx.registry.forget_after(), ms(DEFAULT_GRACE_MS) + ms(120_000))


# (ported)
def test_a_pools_cap_is_its_machine_count_and_a_pool_not_served_has_none() raises:
    var fx = two_pools()
    assert_equal(fx.registry.pool_cap("builders").value(), 3)
    assert_equal(fx.registry.pool_cap("farm").value(), 5)
    assert_false(Bool(fx.registry.pool_cap("elsewhere")))


# (ported)
def test_a_pools_grace_is_its_own_and_a_pool_not_served_has_none() raises:
    var fx = two_pools()
    assert_equal(fx.registry.pool_grace("builders").value(), ms(DEFAULT_GRACE_MS))
    assert_equal(fx.registry.pool_grace("farm").value(), ms(10_000))
    assert_false(Bool(fx.registry.pool_grace("elsewhere")))


# (ported)
def test_a_hosts_placement_shape_follows_its_pools_booking_rule() raises:
    var fx = two_pools()
    var resources = Resources.new(4000, UInt64(8) << 30, 0, Optional[String]())
    var linux = List[Tuple[String, String]]()
    linux.append(("os", "linux"))
    var booked = Shape.new(resources.copy(), map(linux))
    var layered = List[Tuple[String, String]]()
    layered.append(("os", "linux"))
    layered.append(("layered-rootfs", "true"))
    var claim = Shape.new(resources^, map(layered))

    var by_hello = fx.registry.placement_shape_in("farm", booked, Optional[Shape](claim.copy())).value().copy()
    assert_equal(by_hello.capabilities().get("layered-rootfs").value(), "true")
    var own = fx.registry.placement_shape_in("builders", booked, Optional[Shape](claim.copy())).value().copy()
    assert_true(own.capabilities() == booked.capabilities())
    var no_claim = fx.registry.placement_shape_in("farm", booked, Optional[Shape]()).value().copy()
    assert_true(no_claim.capabilities() == booked.capabilities())
    assert_false(Bool(fx.registry.placement_shape_in("elsewhere", booked, Optional[Shape](claim^))))


def main() raises:
    test_one_pools_times_are_its_grace_and_the_grace_plus_retention()
    test_several_pools_times_are_the_longest_grace_and_the_longest_retention()
    test_a_pools_cap_is_its_machine_count_and_a_pool_not_served_has_none()
    test_a_pools_grace_is_its_own_and_a_pool_not_served_has_none()
    test_a_hosts_placement_shape_follows_its_pools_booking_rule()
    print("test_node_rows: PASS")
