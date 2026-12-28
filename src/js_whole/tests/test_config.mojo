# =============================================================================
# test_config.mojo: the pool settings of the whole-node class: the defaults of
# `dedicated` and `mixed`, the drain deadline, the per-consumer limit and the
# first zero setting.
#
# The ported tests of crates/js-whole/src/config.rs, in its order
# (`a_set_drain_deadline_is_the_deadline_shorter_or_longer_than_the_wall`,
# `a_dedicated_pool_with_no_machine_count_sets_no_whole_count`, `the_per_
# consumer_limit_is_its_own_then_max_whole_node`, `a_set_zero_count_is_named_
# and_an_unset_one_is_not`, `an_unset_drain_deadline_is_the_wall_limit`). The method `drain_deadline_ms(max_wall_ms)` of the Rust type
# is `deadline_for_wall` here. The rest are tests of the lines the two Rust
# tests leave unrun: the defaults, `per_consumer_limit` and `zero_key`, each
# setting in turn.
#
# Catches: the deadline cut to the wall limit or the wall taken whatever is
# set; a default of the table changed; the first zero key named out of order or
# missed; a per-consumer limit read as zero when unset.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_whole import (
    DEFAULT_PREPARE_TIMEOUT_MS,
    DEFAULT_REGAIN_GRACE_MS,
    DEFAULT_RESERVE_BACKOFF_MS,
    WholeNodeConfig,
)


def _set(ms: UInt64) -> WholeNodeConfig:
    var cfg = WholeNodeConfig.dedicated(Optional[UInt64](2))
    cfg.drain_deadline_ms = Optional[UInt64](ms)
    return cfg^


def _key(cfg: WholeNodeConfig) -> String:
    """The zero key, or `none` when there is no zero setting."""
    var key = cfg.zero_key()
    if key:
        return key.value()
    return "none"


def test_a_set_drain_deadline_is_the_deadline_shorter_or_longer_than_the_wall() raises:
    assert_equal(_set(60).deadline_for_wall(1_000), UInt64(60))
    assert_equal(_set(5_000).deadline_for_wall(1_000), UInt64(5_000))


def test_a_dedicated_pool_with_no_machine_count_sets_no_whole_count() raises:
    var uncapped = WholeNodeConfig.dedicated(Optional[UInt64]())
    assert_false(Bool(uncapped.max_whole_node))
    assert_equal(uncapped.keep_for_ordinary, UInt64(0))
    assert_false(Bool(uncapped.per_consumer_limit()))
    assert_false(Bool(uncapped.zero_key()))
    var capped = WholeNodeConfig.dedicated(Optional[UInt64](15))
    assert_equal(capped.max_whole_node.value(), UInt64(15))
    assert_equal(capped.per_consumer_limit().value(), UInt64(15))


def test_the_per_consumer_limit_is_its_own_then_max_whole_node() raises:
    var own = WholeNodeConfig.dedicated(Optional[UInt64]())
    own.max_whole_node_per_consumer = Optional[UInt64](1)
    assert_equal(own.per_consumer_limit().value(), UInt64(1))
    var both = WholeNodeConfig.dedicated(Optional[UInt64](4))
    both.max_whole_node_per_consumer = Optional[UInt64](1)
    assert_equal(both.per_consumer_limit().value(), UInt64(1))


def test_a_set_zero_count_is_named_and_an_unset_one_is_not() raises:
    var zero_whole = WholeNodeConfig.dedicated(Optional[UInt64]())
    zero_whole.max_whole_node = Optional[UInt64](0)
    assert_equal(_key(zero_whole), "max_whole_node")
    var zero_consumer = WholeNodeConfig.dedicated(Optional[UInt64]())
    zero_consumer.max_whole_node_per_consumer = Optional[UInt64](0)
    assert_equal(_key(zero_consumer), "max_whole_node_per_consumer")
    var zero_draining = WholeNodeConfig.dedicated(Optional[UInt64]())
    zero_draining.max_draining = 0
    assert_equal(_key(zero_draining), "max_draining")

def test_an_unset_drain_deadline_is_the_wall_limit() raises:
    var cfg = WholeNodeConfig.dedicated(Optional[UInt64](2))
    assert_false(Bool(cfg.drain_deadline_ms))
    assert_equal(cfg.deadline_for_wall(1_000), UInt64(1_000))
    assert_equal(cfg.deadline_for_wall(UInt64.MAX), UInt64.MAX)


def test_the_defaults_of_a_dedicated_and_a_mixed_pool() raises:
    assert_equal(DEFAULT_RESERVE_BACKOFF_MS, UInt64(300_000))
    assert_equal(DEFAULT_PREPARE_TIMEOUT_MS, UInt64(600_000))
    assert_equal(DEFAULT_REGAIN_GRACE_MS, UInt64(15_000))
    var d = WholeNodeConfig.dedicated(Optional[UInt64](4))
    assert_equal(d.max_whole_node.value(), UInt64(4))
    assert_equal(d.max_draining, UInt64(1))
    assert_false(Bool(d.max_whole_node_per_consumer))
    assert_equal(d.keep_for_ordinary, UInt64(0))
    assert_false(d.allow_last_capable)
    assert_equal(d.drain_after_ms, UInt64(0))
    assert_false(Bool(d.drain_deadline_ms))
    assert_equal(d.reserve_backoff_ms, DEFAULT_RESERVE_BACKOFF_MS)
    assert_equal(d.max_reserve_attempts, UInt32(2))
    assert_equal(d.prepare_timeout_ms, DEFAULT_PREPARE_TIMEOUT_MS)
    assert_equal(d.max_replace, UInt32(3))
    assert_equal(d.regain_grace_ms, DEFAULT_REGAIN_GRACE_MS)
    var m = WholeNodeConfig.mixed(4)
    assert_equal(m.max_whole_node.value(), UInt64(4))
    assert_equal(m.keep_for_ordinary, UInt64(1))
    # Apart from the two fields above, a mixed pool is a dedicated one.
    m.keep_for_ordinary = 0
    assert_true(m == d)


def test_a_config_equals_its_copy_until_a_field_differs() raises:
    var base = WholeNodeConfig.mixed(3)
    assert_true(base == base.copy())
    var c = base.copy()
    c.max_whole_node = Optional[UInt64](4)
    assert_false(c == base)
    c = base.copy()
    c.max_draining = 2
    assert_false(c == base)
    c = base.copy()
    c.max_whole_node_per_consumer = Optional[UInt64](1)
    assert_false(c == base)
    c = base.copy()
    c.keep_for_ordinary = 0
    assert_false(c == base)
    c = base.copy()
    c.allow_last_capable = True
    assert_false(c == base)
    c = base.copy()
    c.drain_after_ms = 1
    assert_false(c == base)
    c = base.copy()
    c.drain_deadline_ms = Optional[UInt64](1)
    assert_false(c == base)
    c = base.copy()
    c.reserve_backoff_ms = 1
    assert_false(c == base)
    c = base.copy()
    c.max_reserve_attempts = 1
    assert_false(c == base)
    c = base.copy()
    c.prepare_timeout_ms = 1
    assert_false(c == base)
    c = base.copy()
    c.max_replace = 1
    assert_false(c == base)
    c = base.copy()
    c.regain_grace_ms = 1
    assert_false(c == base)


def test_the_per_consumer_limit_is_the_setting_or_the_whole_node_ceiling() raises:
    var cfg = WholeNodeConfig.dedicated(Optional[UInt64](5))
    assert_equal(cfg.per_consumer_limit().value(), UInt64(5))
    cfg.max_whole_node_per_consumer = Optional[UInt64](2)
    assert_equal(cfg.per_consumer_limit().value(), UInt64(2))
    cfg.max_whole_node_per_consumer = Optional[UInt64](0)
    assert_equal(cfg.per_consumer_limit().value(), UInt64(0))


def test_a_default_config_has_no_zero_key() raises:
    assert_equal(_key(WholeNodeConfig.dedicated(Optional[UInt64](2))), "none")
    assert_equal(_key(WholeNodeConfig.mixed(2)), "none")
    # The deprecated `drain_after_ms` may be zero: it is the default.
    assert_equal(WholeNodeConfig.dedicated(Optional[UInt64](2)).drain_after_ms, UInt64(0))


def test_each_zero_setting_is_named_by_its_key() raises:
    var cfg = WholeNodeConfig.dedicated(Optional[UInt64](0))
    assert_equal(_key(cfg), "max_whole_node")
    cfg = WholeNodeConfig.dedicated(Optional[UInt64](2))
    cfg.max_draining = 0
    assert_equal(_key(cfg), "max_draining")
    cfg = WholeNodeConfig.dedicated(Optional[UInt64](2))
    cfg.max_whole_node_per_consumer = Optional[UInt64](0)
    assert_equal(_key(cfg), "max_whole_node_per_consumer")
    cfg = WholeNodeConfig.dedicated(Optional[UInt64](2))
    cfg.max_reserve_attempts = 0
    assert_equal(_key(cfg), "max_reserve_attempts")
    cfg = WholeNodeConfig.dedicated(Optional[UInt64](2))
    cfg.max_replace = 0
    assert_equal(_key(cfg), "max_replace")
    cfg = WholeNodeConfig.dedicated(Optional[UInt64](2))
    cfg.reserve_backoff_ms = 0
    assert_equal(_key(cfg), "reserve_backoff")
    cfg = WholeNodeConfig.dedicated(Optional[UInt64](2))
    cfg.prepare_timeout_ms = 0
    assert_equal(_key(cfg), "prepare_timeout")
    cfg = WholeNodeConfig.dedicated(Optional[UInt64](2))
    cfg.regain_grace_ms = 0
    assert_equal(_key(cfg), "regain_grace")
    cfg = WholeNodeConfig.dedicated(Optional[UInt64](2))
    cfg.drain_deadline_ms = Optional[UInt64](0)
    assert_equal(_key(cfg), "drain_deadline")


def test_the_first_zero_setting_in_the_order_of_the_keys_is_named() raises:
    var cfg = WholeNodeConfig.dedicated(Optional[UInt64](2))
    cfg.regain_grace_ms = 0
    cfg.max_replace = 0
    cfg.drain_deadline_ms = Optional[UInt64](0)
    assert_equal(_key(cfg), "max_replace")
    # With no per-consumer limit set, a zero ceiling is named by itself.
    var zero = WholeNodeConfig.dedicated(Optional[UInt64](0))
    zero.max_draining = 0
    assert_equal(_key(zero), "max_whole_node")


def main() raises:
    test_a_set_drain_deadline_is_the_deadline_shorter_or_longer_than_the_wall()
    test_a_dedicated_pool_with_no_machine_count_sets_no_whole_count()
    test_the_per_consumer_limit_is_its_own_then_max_whole_node()
    test_a_set_zero_count_is_named_and_an_unset_one_is_not()
    test_an_unset_drain_deadline_is_the_wall_limit()
    test_the_defaults_of_a_dedicated_and_a_mixed_pool()
    test_a_config_equals_its_copy_until_a_field_differs()
    test_the_per_consumer_limit_is_the_setting_or_the_whole_node_ceiling()
    test_a_default_config_has_no_zero_key()
    test_each_zero_setting_is_named_by_its_key()
    test_the_first_zero_setting_in_the_order_of_the_keys_is_named()
    print("test_config: PASS")
