# Ported from crates/js-registry/tests/uncapped_pool.rs.
# Every test is ported. The whole-node settings test is run on the pool's own
# getters.

from std.testing import assert_equal, assert_false, assert_true

from js_registry import Binding, ConfigError, Credential, PoolConfig, Refusal, WholeNodeConfig
from js_registry.testing import class_, config, cred, fixture, fixture_of, hello, host, pool_shape
from js_types import Admission as ClassAdmission
from js_types import ClassId, Dims, ProviderId, ResourceClass
from js_wire import Taint


def uncapped() raises -> PoolConfig:
    return PoolConfig.uncapped(ProviderId.new("builders"), class_(), pool_shape())


# (ported)
def test_a_pool_with_no_cap_admits_every_new_host_and_a_capped_one_does_not() raises:
    var fx = fixture_of(uncapped())
    for n in range(1, 10):
        assert_equal(fx.join("host-" + String(n), "t"), UInt64(1))
    var listed = fx.registry.hosts()
    assert_equal(len(listed), 9)
    for view in listed:
        assert_equal(view.shape.resources().cpu_millis(), UInt64(8000))
    var capped = fixture(6)
    for n in range(1, 7):
        _ = capped.join("host-" + String(n), "t")
    var seventh = capped.refused_hello(hello("host-7"), cred("t"))
    assert_true(seventh == Refusal.PoolFull())


# (ported)
def test_hosts_put_back_after_a_restart_do_not_fill_a_pool_with_no_cap() raises:
    var fx = fixture_of(uncapped())
    var names = List[String]()
    names.append("old-1")
    names.append("old-2")
    names.append("old-3")
    for name in names:
        var taint = Taint(String("residue"), Optional[String](), Optional[String]())
        var binding = Binding(Credential.of_token("t"), None)
        fx.registry.restore_tainted(host(name), binding^.with_taint(Optional[Taint](taint^)))
    assert_equal(fx.join("new", "t"), UInt64(1))
    assert_equal(len(fx.registry.hosts()), 4)


# (ported)
def test_a_pool_with_no_cap_takes_whole_node_settings_with_no_count_to_check() raises:
    var whole = ResourceClass.whole_node()
    var mixed = ResourceClass.new(ClassId.new("mixed"), ClassAdmission.Book(Dims()), 0)

    var dedicated = WholeNodeConfig.dedicated(Optional[UInt64]())
    var five = WholeNodeConfig.dedicated(Optional[UInt64]())
    five.max_whole_node = Optional[UInt64](5)
    var kept = WholeNodeConfig.mixed(3)
    kept.keep_for_ordinary = 2

    # a whole-node pool with no ceiling: taken, by an open and a capped pool
    var open = PoolConfig.uncapped(ProviderId.new("whole"), whole.copy(), pool_shape())
    var taken = open^.with_whole_node(dedicated.copy())
    assert_true(taken.whole_node().value() == dedicated)
    assert_equal(taken.whole_surplus(), 0)
    var capped = PoolConfig.new(ProviderId.new("whole"), whole.copy(), pool_shape(), 4)
    assert_equal(capped^.with_whole_node(dedicated.copy()).whole_surplus(), 0)

    # a ceiling of five is taken by an open pool and refused over four machines
    var open5 = PoolConfig.uncapped(ProviderId.new("whole"), whole.copy(), pool_shape())
    var taken5 = open5^.with_whole_node(five.copy())
    assert_true(taken5.whole_node().value() == five)
    assert_equal(taken5.whole_surplus(), 0)
    var refused5 = False
    var base1 = PoolConfig.new(ProviderId.new("whole"), whole.copy(), pool_shape(), 4)
    try:
        _ = base1^.with_whole_node(five.copy())
    except e:
        refused5 = e == ConfigError.WholeAboveMachines()
    assert_true(refused5)

    # a mixed pool that keeps two for ordinary jobs
    var open_mixed = PoolConfig.uncapped(ProviderId.new("whole"), mixed.copy(), pool_shape())
    var taken_mixed = open_mixed^.with_whole_node(kept.copy())
    assert_true(taken_mixed.whole_node().value() == kept)
    assert_equal(taken_mixed.whole_surplus(), 0)
    var refused_mixed = False
    var base2 = PoolConfig.new(ProviderId.new("whole"), mixed.copy(), pool_shape(), 4)
    try:
        _ = base2^.with_whole_node(kept.copy())
    except e:
        refused_mixed = e == ConfigError.WholeCeiling()
    assert_true(refused_mixed)

    var zero = WholeNodeConfig.dedicated(Optional[UInt64]())
    zero.max_whole_node = Optional[UInt64](0)
    var refused_zero = False
    var base3 = PoolConfig.uncapped(ProviderId.new("whole"), whole.copy(), pool_shape())
    try:
        _ = base3^.with_whole_node(zero^)
    except e:
        refused_zero = e == ConfigError.WholeZero("max_whole_node")
    assert_true(refused_zero)
    var keeping = WholeNodeConfig.dedicated(Optional[UInt64]())
    keeping.keep_for_ordinary = 1
    var refused_keep = False
    var base4 = PoolConfig.uncapped(ProviderId.new("whole"), whole.copy(), pool_shape())
    try:
        _ = base4^.with_whole_node(keeping^)
    except e:
        refused_keep = e == ConfigError.DedicatedKeep()
    assert_true(refused_keep)


def farm() raises -> PoolConfig:
    return PoolConfig.uncapped(ProviderId.new("farm"), class_(), pool_shape())


def assert_caps_of(var first: PoolConfig, var more: PoolConfig) raises:
    var fx = fixture(3)
    var rest = List[PoolConfig]()
    rest.append(more^)
    fx.over_pools(first^, rest^)
    assert_equal(fx.registry.pool_cap("builders").value(), 3)
    assert_false(Bool(fx.registry.pool_cap("farm")))
    assert_false(Bool(fx.registry.pool_cap("elsewhere")))


# (ported)
def test_the_cap_of_a_pool_with_no_cap_is_none_beside_a_capped_pool() raises:
    assert_caps_of(config(3), farm())
    var fx = fixture(3)
    var rest = List[PoolConfig]()
    rest.append(config(3))
    fx.over_pools(farm(), rest^)
    assert_equal(fx.registry.pool_cap("builders").value(), 3)
    assert_false(Bool(fx.registry.pool_cap("farm")))
    assert_false(Bool(fx.registry.pool_cap("elsewhere")))


# (ported)
def test_a_lost_host_of_a_pool_with_no_cap_is_forgotten() raises:
    var fx = fixture_of(uncapped())
    _ = fx.join("old", "t")
    var old = host("old")
    assert_false(fx.registry.forget_host(old), "a live host was forgotten")
    fx.pass_grace()
    assert_true(fx.registry.forget_host(old), "a lost host was kept")
    assert_equal(len(fx.registry.hosts()), 0)
    assert_false(fx.registry.bindings().contains(old))
    assert_false(fx.registry.forget_host(old), "a repeat forgot")


def main() raises:
    test_a_pool_with_no_cap_admits_every_new_host_and_a_capped_one_does_not()
    test_hosts_put_back_after_a_restart_do_not_fill_a_pool_with_no_cap()
    test_a_pool_with_no_cap_takes_whole_node_settings_with_no_count_to_check()
    test_the_cap_of_a_pool_with_no_cap_is_none_beside_a_capped_pool()
    test_a_lost_host_of_a_pool_with_no_cap_is_forgotten()
    print("test_uncapped_pool: PASS")
