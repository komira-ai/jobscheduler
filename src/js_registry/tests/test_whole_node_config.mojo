# Ported from crates/js-registry/tests/whole_node_config.rs. Difference: the
# method `drain_deadline_ms(default)` of Rust is `deadline_for_wall` in
# `js_whole`.

from std.testing import assert_equal, assert_false, assert_true

from js_registry import (
    ConfigError,
    DEFAULT_REGAIN_GRACE_MS,
    DEFAULT_RESERVE_BACKOFF_MS,
    PoolConfig,
    WholeNodeConfig,
)
from js_registry.testing import config, fixture, fixture_of, pool_shape
from js_types import Admission, ClassId, Dims, ProviderId, ResourceClass
from js_wire import DEFAULT_GRACE_MS


def pool_of(admission: Admission, max_machines: Int) raises -> PoolConfig:
    var class_ = ResourceClass.new(ClassId.new("any"), admission.copy(), 0)
    return PoolConfig.new(ProviderId.new("p"), class_^, pool_shape(), max_machines)


def dedicated(n: UInt64) -> WholeNodeConfig:
    return WholeNodeConfig.dedicated(Optional[UInt64](n))


# (ported)
def test_a_dedicated_pool_keeps_its_settings_and_reports_the_surplus() raises:
    var pool = pool_of(Admission.Whole(), 6)
    assert_false(Bool(pool.whole_node()))
    assert_equal(pool.whole_surplus(), 0)
    var full = pool.copy()^.with_whole_node(dedicated(6))
    assert_true(full.whole_node().value() == dedicated(6))
    assert_equal(full.whole_surplus(), 0)
    var some = pool^.with_whole_node(dedicated(4))
    assert_equal(some.whole_surplus(), 2)


# (ported)
def test_the_registry_answers_the_whole_node_settings_of_its_pool() raises:
    var settings = dedicated(6)
    settings.prepare_timeout_ms = 7_000
    var pool = pool_of(Admission.Whole(), 6)^.with_whole_node(settings.copy())
    var whole = fixture_of(pool^)
    assert_true(whole.registry.whole_node().value() == settings)
    assert_false(Bool(fixture(2).registry.whole_node()))


def _refused(var pool: PoolConfig, settings: WholeNodeConfig, want: ConfigError) raises -> Bool:
    try:
        _ = pool^.with_whole_node(settings.copy())
    except e:
        return e == want
    return False


# (ported)
def test_settings_are_checked_against_the_pool() raises:
    var book = Admission.Book(Dims())
    _ = pool_of(book.copy(), 3)^.with_whole_node(WholeNodeConfig.mixed(2))
    assert_true(_refused(pool_of(book.copy(), 3), WholeNodeConfig.mixed(3), ConfigError.WholeCeiling()))
    var none_kept = WholeNodeConfig.mixed(3)
    none_kept.keep_for_ordinary = 0
    _ = pool_of(book.copy(), 3)^.with_whole_node(none_kept^)
    var kept = dedicated(3)
    kept.keep_for_ordinary = 1
    assert_true(_refused(pool_of(Admission.Whole(), 3), kept, ConfigError.DedicatedKeep()))
    assert_true(_refused(pool_of(Admission.Whole(), 3), dedicated(4), ConfigError.WholeAboveMachines()))
    assert_true(_refused(config(3), dedicated(3), ConfigError.WholeNodeClass()))
    var zero = dedicated(3)
    zero.max_draining = 0
    assert_true(_refused(pool_of(Admission.Whole(), 3), zero, ConfigError.WholeZero("max_draining")))
    assert_equal(String(ConfigError.WholeZero("max_draining")), "max_draining must be at least 1")


# (ported)
def test_dedicated_defaults_are_the_tables() raises:
    var c = dedicated(6)
    assert_equal(c.max_whole_node.value(), UInt64(6))
    assert_equal(c.max_draining, UInt64(1))
    assert_equal(c.keep_for_ordinary, UInt64(0))
    assert_false(Bool(c.max_whole_node_per_consumer))
    assert_false(c.allow_last_capable)
    assert_equal(c.drain_after_ms, UInt64(0))
    assert_false(Bool(c.drain_deadline_ms))
    assert_equal(c.max_reserve_attempts, UInt32(2))
    assert_equal(c.max_replace, UInt32(3))
    assert_equal(c.prepare_timeout_ms, UInt64(600_000))
    assert_equal(c.reserve_backoff_ms, DEFAULT_RESERVE_BACKOFF_MS)
    assert_equal(c.regain_grace_ms, DEFAULT_REGAIN_GRACE_MS)
    assert_equal(c.per_consumer_limit().value(), UInt64(6))
    assert_equal(c.deadline_for_wall(900), UInt64(900))


# (ported)
def test_mixed_keeps_one_and_set_keys_win() raises:
    var c = WholeNodeConfig.mixed(2)
    assert_equal(c.max_whole_node.value(), UInt64(2))
    assert_equal(c.keep_for_ordinary, UInt64(1))
    var set = c.copy()
    set.max_whole_node_per_consumer = Optional[UInt64](1)
    set.drain_deadline_ms = Optional[UInt64](5)
    assert_equal(set.per_consumer_limit().value(), UInt64(1))
    assert_equal(set.deadline_for_wall(900), UInt64(5))


# (ported)
def test_zero_is_refused_per_key() raises:
    var keys = List[String]()
    var configs = List[WholeNodeConfig]()
    var a = dedicated(3)
    a.max_whole_node = Optional[UInt64](0)
    keys.append("max_whole_node")
    configs.append(a^)
    var b = dedicated(3)
    b.max_draining = 0
    keys.append("max_draining")
    configs.append(b^)
    var c = dedicated(3)
    c.max_whole_node_per_consumer = Optional[UInt64](0)
    keys.append("max_whole_node_per_consumer")
    configs.append(c^)
    var d = dedicated(3)
    d.max_reserve_attempts = 0
    keys.append("max_reserve_attempts")
    configs.append(d^)
    var e = dedicated(3)
    e.max_replace = 0
    keys.append("max_replace")
    configs.append(e^)
    var f = dedicated(3)
    f.reserve_backoff_ms = 0
    keys.append("reserve_backoff")
    configs.append(f^)
    var g = dedicated(3)
    g.prepare_timeout_ms = 0
    keys.append("prepare_timeout")
    configs.append(g^)
    var h = dedicated(3)
    h.regain_grace_ms = 0
    keys.append("regain_grace")
    configs.append(h^)
    var i = dedicated(3)
    i.drain_deadline_ms = Optional[UInt64](0)
    keys.append("drain_deadline")
    configs.append(i^)
    for k in range(len(keys)):
        assert_true(_refused(pool_of(Admission.Whole(), 3), configs[k], ConfigError.WholeZero(keys[k])))
    _ = pool_of(Admission.Whole(), 3)^.with_whole_node(dedicated(3))


# (ported)
def test_regain_grace_default_is_the_wire_grace() raises:
    assert_equal(DEFAULT_REGAIN_GRACE_MS, DEFAULT_GRACE_MS)


def main() raises:
    test_a_dedicated_pool_keeps_its_settings_and_reports_the_surplus()
    test_the_registry_answers_the_whole_node_settings_of_its_pool()
    test_settings_are_checked_against_the_pool()
    test_dedicated_defaults_are_the_tables()
    test_mixed_keeps_one_and_set_keys_win()
    test_zero_is_refused_per_key()
    test_regain_grace_default_is_the_wire_grace()
    print("test_whole_node_config: PASS")
