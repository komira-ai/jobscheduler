# =============================================================================
# test_pool_settings.mojo: the checks a pool passes before the registry takes
# it: the whole-node settings and their defaults, the timing of a welcome, the
# lost-host retention, the share class, the disk quota, the capabilities the
# wire allows and the classes a pool file names.
#
# The ported cases of crates/js-registry/tests/whole_node_config.rs
# (`a_dedicated_pool_keeps_its_settings_and_reports_the_surplus`,
# `settings_are_checked_against_the_pool`, `dedicated_defaults_are_the_tables`,
# `mixed_keeps_one_and_set_keys_win`, `zero_is_refused_per_key`,
# `regain_grace_default_is_the_wire_grace`), of
# crates/js-registry/tests/share_class.rs
# (`a_share_class_books_part_of_a_host_and_is_not_the_pools_own`), of
# crates/js-registry/tests/uncapped_pool.rs (the whole-node refusal of a pool
# with no cap), of crates/js-registry/tests/disk_floor.rs
# (`checked_refuses_a_quota_pool_without_disk`), of
# crates/js-registry/tests/admission.rs (the `with_timing` refusals), of the
# `#[cfg(test)]` module of crates/js-whole/src/config.rs (the drain deadline),
# and the boundaries of each range and cap the code implies.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    Admission,
    ClassId,
    Dims,
    ExecMode,
    MemoryPercent,
    ProviderId,
    ResourceClass,
    Resources,
    Shape,
    TextMap,
)

from js_config.pool_settings import (
    CAPABILITIES_TOO_LONG,
    DEFAULT_GRACE_MS,
    DEFAULT_HEARTBEAT_INTERVAL_MS,
    DEFAULT_LOST_RETENTION_MS,
    DEFAULT_PREPARE_TIMEOUT_MS,
    DEFAULT_REGAIN_GRACE_MS,
    DEFAULT_RESERVE_BACKOFF_MS,
    MAX_CPU_MILLIS,
    MAX_DISK_BYTES,
    MAX_GPUS,
    MAX_MACHINES,
    MAX_MEMORY_BYTES,
    PoolSettings,
    WholeNode,
    capabilities_fit,
    share_class,
    shipped_class,
)

comptime GIB = UInt64(1) << 30


def _resources(disk_bytes: UInt64) raises -> Resources:
    return Resources.new(4000, 8 * GIB, 0, Optional[String]()).with_disk_bytes(
        disk_bytes
    )


def _shape(flat: List[String], disk_bytes: UInt64) raises -> Shape:
    """A shape of 4000 millis and 8 GiB with these capabilities (a flat list of
    key, value, key, value, ...)."""
    var caps = TextMap()
    var i = 0
    while i + 1 < len(flat):
        _ = caps.insert(flat[i], flat[i + 1])
        i += 2
    return Shape.new(_resources(disk_bytes), caps^)


def _book() raises -> ResourceClass:
    return ResourceClass.new(
        ClassId.new("any"), Admission.Book(Dims()), 0
    )


def _of_class(
    class_: ResourceClass, name: String, max_machines: Optional[UInt64]
) raises -> PoolSettings:
    return PoolSettings.new(
        ProviderId.new(name),
        class_,
        _shape(List[String](), 0),
        max_machines,
    )


def _dedicated_pool(machines: UInt64) raises -> PoolSettings:
    return _of_class(
        ResourceClass.whole_node(), "p", Optional[UInt64](machines)
    )


def _mixed_pool(machines: UInt64) raises -> PoolSettings:
    return _of_class(_book(), "p", Optional[UInt64](machines))


def _whole_refusal(pool: PoolSettings, whole: WholeNode) -> String:
    """The reason the pool refuses `whole`, `accepted` when it takes it."""
    try:
        _ = pool.with_whole_node(whole)
    except e:
        return String(e)
    return String("accepted")


def _some(n: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](n)


def _has(opt: Optional[UInt64], want: UInt64) -> Bool:
    """Whether `opt` is set to `want`."""
    if not opt:
        return False
    return opt.value() == want


def _timing_refusal(pool: PoolSettings, interval: UInt64, grace: UInt64) -> String:
    try:
        _ = pool.with_timing(interval, grace)
    except e:
        return String(e)
    return String("accepted")


def _retention_refusal(pool: PoolSettings, ms: UInt64) -> String:
    try:
        _ = pool.with_lost_retention(ms)
    except e:
        return String(e)
    return String("accepted")


def _share_refusal(pool: PoolSettings, class_: ResourceClass) -> String:
    try:
        _ = pool.with_share_class(class_)
    except e:
        return String(e)
    return String("accepted")


def _named_share_refusal(name: String) -> String:
    try:
        _ = share_class(name)
    except e:
        return String(e)
    return String("accepted")


def _checked_refusal(pool: PoolSettings) -> String:
    try:
        _ = pool.checked()
    except e:
        return String(e)
    return String("accepted")


def _holds(opt: Optional[String], want: String) -> Bool:
    if not opt:
        return False
    return opt.value() == want


# --- the defaults of the design's table --------------------------------------


def test_the_dedicated_defaults_are_the_tables() raises:
    var c = WholeNode.dedicated(_some(6))
    assert_true(_has(c.max_whole_node, 6))
    assert_equal(c.max_draining, UInt64(1))
    assert_equal(c.keep_for_ordinary, UInt64(0))
    assert_false(Bool(c.max_whole_node_per_consumer))
    assert_false(c.allow_last_capable)
    assert_equal(c.drain_after_ms, UInt64(0))
    assert_false(Bool(c.drain_deadline_ms))
    assert_equal(c.max_reserve_attempts, UInt32(2))
    assert_equal(c.max_replace, UInt32(3))
    assert_equal(c.prepare_timeout_ms, UInt64(600000))
    assert_equal(c.reserve_backoff_ms, DEFAULT_RESERVE_BACKOFF_MS)
    assert_equal(DEFAULT_RESERVE_BACKOFF_MS, UInt64(300000))
    assert_equal(c.regain_grace_ms, DEFAULT_REGAIN_GRACE_MS)
    assert_true(_has(c.per_consumer_limit(), 6))
    assert_equal(c.drain_deadline(900), UInt64(900))


def test_the_regain_grace_default_is_the_wires_heartbeat_grace() raises:
    assert_equal(DEFAULT_REGAIN_GRACE_MS, DEFAULT_GRACE_MS)
    assert_equal(DEFAULT_PREPARE_TIMEOUT_MS, UInt64(600000))


def test_a_mixed_pool_keeps_one_and_set_keys_win() raises:
    var c = WholeNode.mixed(2)
    assert_true(_has(c.max_whole_node, 2))
    assert_equal(c.keep_for_ordinary, UInt64(1))
    var set = WholeNode.mixed(2)
    set.max_whole_node_per_consumer = Optional[UInt64](1)
    set.drain_deadline_ms = Optional[UInt64](5)
    assert_true(_has(set.per_consumer_limit(), 1))
    assert_equal(set.drain_deadline(900), UInt64(5))


def test_a_set_drain_deadline_is_the_deadline_shorter_or_longer_than_the_wall() raises:
    var set = WholeNode.dedicated(_some(2))
    set.drain_deadline_ms = Optional[UInt64](60)
    assert_equal(set.drain_deadline(1000), UInt64(60))
    set.drain_deadline_ms = Optional[UInt64](5000)
    assert_equal(set.drain_deadline(1000), UInt64(5000))


def test_an_unset_drain_deadline_is_the_wall_limit() raises:
    var cfg = WholeNode.dedicated(_some(2))
    assert_false(Bool(cfg.drain_deadline_ms))
    assert_equal(cfg.drain_deadline(1000), UInt64(1000))
    assert_equal(cfg.drain_deadline(UInt64.MAX), UInt64.MAX)


def test_whole_node_settings_compare_by_every_field() raises:
    assert_true(WholeNode.dedicated(_some(3)) == WholeNode.dedicated(_some(3)))
    assert_false(WholeNode.dedicated(_some(3)) == WholeNode.dedicated(_some(4)))
    assert_false(WholeNode.dedicated(_some(2)) == WholeNode.mixed(2))
    var other = WholeNode.dedicated(_some(3))
    other.regain_grace_ms = 1
    assert_false(WholeNode.dedicated(_some(3)) == other)


# --- zero is refused per key --------------------------------------------------


def _zeroed(index: Int) raises -> WholeNode:
    var w = WholeNode.dedicated(_some(3))
    if index == 0:
        w.max_whole_node = _some(0)
    elif index == 1:
        w.max_draining = 0
    elif index == 2:
        w.max_whole_node_per_consumer = Optional[UInt64](0)
    elif index == 3:
        w.max_reserve_attempts = 0
    elif index == 4:
        w.max_replace = 0
    elif index == 5:
        w.reserve_backoff_ms = 0
    elif index == 6:
        w.prepare_timeout_ms = 0
    elif index == 7:
        w.regain_grace_ms = 0
    else:
        w.drain_deadline_ms = Optional[UInt64](0)
    return w^


def test_zero_is_refused_per_key_by_its_name() raises:
    var keys = List[String]()
    keys.append("max_whole_node")
    keys.append("max_draining")
    keys.append("max_whole_node_per_consumer")
    keys.append("max_reserve_attempts")
    keys.append("max_replace")
    keys.append("reserve_backoff")
    keys.append("prepare_timeout")
    keys.append("regain_grace")
    keys.append("drain_deadline")
    for i in range(len(keys)):
        var zeroed = _zeroed(i)
        assert_true(_holds(zeroed.zero_key(), keys[i]))
        assert_equal(
            _whole_refusal(_dedicated_pool(3), zeroed),
            keys[i] + " must be at least 1",
        )
    assert_false(Bool(WholeNode.dedicated(_some(3)).zero_key()))
    assert_equal(_whole_refusal(_dedicated_pool(3), WholeNode.dedicated(_some(3))), "accepted")


def test_a_zero_drain_after_is_not_refused() raises:
    var w = WholeNode.dedicated(_some(3))
    assert_equal(w.drain_after_ms, UInt64(0))
    assert_equal(_whole_refusal(_dedicated_pool(3), w), "accepted")


def test_the_first_zero_key_in_the_registrys_order_is_the_one_named() raises:
    var w = WholeNode.dedicated(_some(3))
    w.max_replace = 0
    w.max_draining = 0
    assert_equal(
        _whole_refusal(_dedicated_pool(3), w), "max_draining must be at least 1"
    )


# --- the whole-node settings are checked against the pool ----------------------


def test_a_dedicated_pool_keeps_its_settings_and_reports_the_surplus() raises:
    var pool = _dedicated_pool(6)
    assert_false(Bool(pool.whole_node))
    assert_equal(pool.whole_surplus(), UInt64(0))
    var full = pool.with_whole_node(WholeNode.dedicated(_some(6)))
    assert_true(full.whole_node.value() == WholeNode.dedicated(_some(6)))
    assert_equal(full.whole_surplus(), UInt64(0))
    var some = pool.with_whole_node(WholeNode.dedicated(_some(4)))
    assert_equal(some.whole_surplus(), UInt64(2))
    assert_false(Bool(pool.whole_node))


def test_a_surplus_below_zero_counts_as_none() raises:
    var pool = _dedicated_pool(3)
    pool.whole_node = Optional[WholeNode](WholeNode.dedicated(_some(9)))
    assert_equal(pool.whole_surplus(), UInt64(0))


def test_a_mixed_pool_fits_up_to_its_size_and_is_refused_one_over() raises:
    assert_equal(
        _whole_refusal(_mixed_pool(3), WholeNode.mixed(2)), "accepted"
    )
    assert_equal(
        _whole_refusal(_mixed_pool(3), WholeNode.mixed(3)),
        "max_whole_node plus keep_for_ordinary must not exceed max_machines",
    )
    var none_kept = WholeNode.mixed(3)
    none_kept.keep_for_ordinary = 0
    assert_equal(_whole_refusal(_mixed_pool(3), none_kept), "accepted")


def test_a_dedicated_pool_keeps_no_host_for_ordinary_work() raises:
    var kept = WholeNode.dedicated(_some(3))
    kept.keep_for_ordinary = 1
    assert_equal(
        _whole_refusal(_dedicated_pool(3), kept),
        "keep_for_ordinary is for mixed pools; a dedicated pool keeps none",
    )


def test_a_dedicated_pool_allows_as_many_whole_hosts_as_machines_and_no_more() raises:
    assert_equal(
        _whole_refusal(_dedicated_pool(3), WholeNode.dedicated(_some(3))), "accepted"
    )
    assert_equal(
        _whole_refusal(_dedicated_pool(3), WholeNode.dedicated(_some(4))),
        "max_whole_node must not exceed max_machines",
    )


def test_a_class_that_books_all_takes_no_whole_node_settings() raises:
    var books_all = _of_class(
        ResourceClass.gpu_host(), "p", Optional[UInt64](UInt64(3))
    )
    assert_equal(
        _whole_refusal(books_all, WholeNode.dedicated(_some(3))),
        "whole-node settings need a class that offers the whole-node lease",
    )


def test_a_pool_with_no_machine_cap_takes_whole_node_settings_with_no_count_to_check() raises:
    var open = _of_class(ResourceClass.whole_node(), "p", Optional[UInt64]())
    assert_equal(open.whole_surplus(), UInt64(0))
    var taken = open.with_whole_node(WholeNode.dedicated(Optional[UInt64]()))
    assert_true(taken.whole_node.value() == WholeNode.dedicated(Optional[UInt64]()))
    assert_equal(taken.whole_surplus(), UInt64(0))
    var five = WholeNode.dedicated(Optional[UInt64]())
    five.max_whole_node = _some(5)
    var kept = WholeNode.mixed(3)
    kept.keep_for_ordinary = 2
    var open_mixed = _of_class(_book(), "p", Optional[UInt64]())
    # With no cap there is no count to check against; the same settings are
    # refused by a cap of four.
    assert_equal(_whole_refusal(open, five), "accepted")
    assert_equal(
        _whole_refusal(_dedicated_pool(4), five),
        "max_whole_node must not exceed max_machines",
    )
    assert_equal(_whole_refusal(open_mixed, kept), "accepted")
    assert_equal(
        _whole_refusal(_mixed_pool(4), kept),
        "max_whole_node plus keep_for_ordinary must not exceed max_machines",
    )
    assert_equal(_whole_refusal(open_mixed, WholeNode.mixed(2)), "accepted")
    var zero = WholeNode.dedicated(Optional[UInt64]())
    zero.max_whole_node = _some(0)
    assert_equal(_whole_refusal(open, zero), "max_whole_node must be at least 1")
    var keeping = WholeNode.dedicated(Optional[UInt64]())
    keeping.keep_for_ordinary = 1
    assert_equal(
        _whole_refusal(open, keeping),
        "keep_for_ordinary is for mixed pools; a dedicated pool keeps none",
    )
    assert_equal(
        _whole_refusal(_dedicated_pool(4), WholeNode.dedicated(_some(4))), "accepted"
    )


def test_a_ceiling_that_overflows_is_refused_as_above_the_cap() raises:
    var w = WholeNode.mixed(UInt64.MAX)
    w.keep_for_ordinary = 5
    assert_equal(
        _whole_refusal(_mixed_pool(3), w),
        "max_whole_node plus keep_for_ordinary must not exceed max_machines",
    )


def test_a_dedicated_pool_with_no_machine_count_sets_no_whole_count() raises:
    var open = WholeNode.dedicated(Optional[UInt64]())
    assert_false(Bool(open.max_whole_node))
    assert_equal(open.keep_for_ordinary, UInt64(0))
    assert_false(Bool(open.per_consumer_limit()))
    assert_false(Bool(open.zero_key()))
    var capped = WholeNode.dedicated(_some(15))
    assert_true(_has(capped.max_whole_node, 15))
    assert_true(_has(capped.per_consumer_limit(), 15))


def test_the_per_consumer_limit_is_its_own_then_max_whole_node() raises:
    var own = WholeNode.dedicated(Optional[UInt64]())
    own.max_whole_node_per_consumer = _some(1)
    assert_true(_has(own.per_consumer_limit(), 1))
    var both = WholeNode.dedicated(_some(4))
    both.max_whole_node_per_consumer = _some(1)
    assert_true(_has(both.per_consumer_limit(), 1))


def test_a_set_zero_count_is_named_and_an_unset_one_is_not() raises:
    var zero_whole = WholeNode.dedicated(Optional[UInt64]())
    zero_whole.max_whole_node = _some(0)
    assert_true(_holds(zero_whole.zero_key(), "max_whole_node"))
    var zero_consumer = WholeNode.dedicated(Optional[UInt64]())
    zero_consumer.max_whole_node_per_consumer = _some(0)
    assert_true(_holds(zero_consumer.zero_key(), "max_whole_node_per_consumer"))
    var zero_draining = WholeNode.dedicated(Optional[UInt64]())
    zero_draining.max_draining = 0
    assert_true(_holds(zero_draining.zero_key(), "max_draining"))


def test_a_whole_node_setting_without_max_whole_node_has_no_surplus() raises:
    var pool = _dedicated_pool(6)
    pool.whole_node = Optional[WholeNode](WholeNode.dedicated(Optional[UInt64]()))
    assert_equal(pool.whole_surplus(), UInt64(0))


def test_the_class_is_checked_before_a_zero_and_a_zero_before_the_machine_cap() raises:
    var zero = WholeNode.dedicated(_some(3))
    zero.max_draining = 0
    var books_all = _of_class(
        ResourceClass.gpu_host(), "p", Optional[UInt64]()
    )
    assert_equal(
        _whole_refusal(books_all, zero),
        "whole-node settings need a class that offers the whole-node lease",
    )
    var open = _of_class(ResourceClass.whole_node(), "p", Optional[UInt64]())
    assert_equal(_whole_refusal(open, zero), "max_draining must be at least 1")


def test_the_kept_host_is_refused_before_the_ceiling_of_a_dedicated_pool() raises:
    var both = WholeNode.dedicated(_some(9))
    both.keep_for_ordinary = 1
    assert_equal(
        _whole_refusal(_dedicated_pool(3), both),
        "keep_for_ordinary is for mixed pools; a dedicated pool keeps none",
    )


def test_a_mixed_pool_whose_floor_alone_exceeds_its_size_is_refused() raises:
    var w = WholeNode.mixed(1)
    w.keep_for_ordinary = 5
    assert_equal(
        _whole_refusal(_mixed_pool(3), w),
        "max_whole_node plus keep_for_ordinary must not exceed max_machines",
    )
    w.keep_for_ordinary = 2
    assert_equal(_whole_refusal(_mixed_pool(3), w), "accepted")


# --- the timing of a welcome ---------------------------------------------------


def test_a_new_pool_starts_at_the_wire_defaults() raises:
    var pool = _of_class(ResourceClass.whole_node(), "burst", Optional[UInt64](UInt64(2)))
    assert_equal(pool.heartbeat_interval_ms, DEFAULT_HEARTBEAT_INTERVAL_MS)
    assert_equal(pool.heartbeat_interval_ms, UInt64(5000))
    assert_equal(pool.grace_ms, DEFAULT_GRACE_MS)
    assert_equal(pool.grace_ms, UInt64(15000))
    assert_equal(pool.lost_retention_ms, DEFAULT_LOST_RETENTION_MS)
    assert_equal(pool.lost_retention_ms, UInt64(86400000))
    assert_true(pool.memory_percent == MemoryPercent.FULL)
    assert_false(Bool(pool.whole_node))
    assert_false(Bool(pool.exec))
    assert_false(Bool(pool.share_class))
    assert_false(pool.places_by_hello)
    assert_equal(pool.name.as_str(), "burst")
    assert_equal(pool.max_machines.value(), UInt64(2))


def test_a_timing_the_wire_would_refuse_is_refused_and_a_good_one_is_kept() raises:
    var pool = _dedicated_pool(1)
    assert_true(_timing_refusal(pool, 1000, 2000) != "accepted")
    assert_equal(
        _timing_refusal(pool, 1000, 2000), "grace_ms contradicts another field"
    )
    assert_equal(
        _timing_refusal(pool, 0, 10000), "heartbeat_interval_ms is outside its range"
    )
    var timed = pool.with_timing(1000, 5000)
    assert_equal(timed.heartbeat_interval_ms, UInt64(1000))
    assert_equal(timed.grace_ms, UInt64(5000))
    assert_equal(pool.heartbeat_interval_ms, DEFAULT_HEARTBEAT_INTERVAL_MS)


def test_the_heartbeat_interval_is_from_250_ms_to_an_hour() raises:
    var pool = _dedicated_pool(1)
    var refused = "heartbeat_interval_ms is outside its range"
    assert_equal(_timing_refusal(pool, 249, 100000), refused)
    assert_equal(_timing_refusal(pool, 250, 501), "accepted")
    assert_equal(_timing_refusal(pool, 3600000, 7200001), "accepted")
    assert_equal(_timing_refusal(pool, 3600001, 86400000), refused)


def test_the_grace_is_more_than_two_intervals_and_at_most_a_day() raises:
    var pool = _dedicated_pool(1)
    assert_equal(_timing_refusal(pool, 5000, 0), "grace_ms is outside its range")
    assert_equal(
        _timing_refusal(pool, 5000, 10000), "grace_ms contradicts another field"
    )
    assert_equal(_timing_refusal(pool, 5000, 10001), "accepted")
    assert_equal(_timing_refusal(pool, 5000, 86400000), "accepted")
    assert_equal(
        _timing_refusal(pool, 5000, 86400001), "grace_ms is outside its range"
    )


def test_the_interval_is_judged_before_the_grace() raises:
    assert_equal(
        _timing_refusal(_dedicated_pool(1), 0, 0),
        "heartbeat_interval_ms is outside its range",
    )


def test_a_pool_name_the_wire_cannot_carry_is_refused_by_the_timing() raises:
    var dotted = _of_class(
        ResourceClass.whole_node(), ".hidden", Optional[UInt64](UInt64(1))
    )
    assert_equal(
        _timing_refusal(dotted, 5000, 15000), "pool holds a character that is not allowed"
    )
    var dashed = _of_class(
        ResourceClass.whole_node(), "-x", Optional[UInt64](UInt64(1))
    )
    assert_equal(
        _timing_refusal(dashed, 5000, 15000), "pool holds a character that is not allowed"
    )
    var plain = _of_class(
        ResourceClass.whole_node(), "x-1.a_b", Optional[UInt64](UInt64(1))
    )
    assert_equal(_timing_refusal(plain, 5000, 15000), "accepted")


def _named_unchecked(name: String) raises -> PoolSettings:
    """A pool whose name skipped the checks of `ProviderId.new`, as a name
    read off a wire message would be."""
    return PoolSettings.new(
        ProviderId(_checked=name),
        ResourceClass.whole_node(),
        _shape(List[String](), 0),
        Optional[UInt64](UInt64(1)),
    )


def test_an_empty_pool_name_and_one_over_the_wire_cap_are_refused_by_the_timing() raises:
    assert_equal(
        _timing_refusal(_named_unchecked(""), 5000, 15000),
        "pool must not be empty",
    )
    assert_equal(
        _timing_refusal(_named_unchecked(String("a") * 128), 5000, 15000),
        "accepted",
    )
    assert_equal(
        _timing_refusal(_named_unchecked(String("a") * 129), 5000, 15000),
        "pool is longer than the cap",
    )


# --- the lost-host retention ----------------------------------------------------


def test_the_lost_retention_is_from_a_minute_to_thirty_days() raises:
    var pool = _dedicated_pool(1)
    var refused = "the lost-host retention must be between one minute and thirty days"
    assert_equal(_retention_refusal(pool, 59999), refused)
    assert_equal(_retention_refusal(pool, 60000), "accepted")
    assert_equal(_retention_refusal(pool, 120000), "accepted")
    assert_equal(_retention_refusal(pool, 2592000000), "accepted")
    assert_equal(_retention_refusal(pool, 2592000001), refused)
    assert_equal(_retention_refusal(pool, 0), refused)
    assert_equal(pool.with_lost_retention(120000).lost_retention_ms, UInt64(120000))
    assert_equal(pool.lost_retention_ms, DEFAULT_LOST_RETENTION_MS)


# --- the share class --------------------------------------------------------------


def test_a_share_class_books_part_of_a_host_and_is_not_the_pools_own() raises:
    var pool = _of_class(
        ResourceClass.gpu_host(), "builders", Optional[UInt64](UInt64(4))
    )
    assert_false(Bool(pool.share_class))
    var shared = pool.with_share_class(
        ResourceClass.new(ClassId.new("share"), Admission.Book(Dims()), 0)
    )
    assert_true(
        shared.share_class.value()
        == ResourceClass.new(ClassId.new("share"), Admission.Book(Dims()), 0)
    )
    var refused = "must name a class that books part of a host, other than the pool's class"
    assert_equal(_share_refusal(pool, ResourceClass.whole_node()), refused)
    var own = ResourceClass.new(
        ClassId.new("gpu-host"), Admission.Book(Dims()), 0
    )
    assert_equal(_share_refusal(pool, own), refused)
    var books_all = ResourceClass.new(ClassId.new("big"), Admission.BookAll(), 0)
    assert_equal(_share_refusal(pool, books_all), refused)


def test_a_named_share_class_books_part_of_a_host() raises:
    var made = share_class("shared")
    assert_equal(made.id().as_str(), "shared")
    assert_true(made.admission().is_book())
    assert_equal(made.min_gpus(), UInt64(0))


def test_a_shipped_class_is_refused_as_a_share_class() raises:
    assert_equal(
        _named_share_refusal("whole-node"),
        '"whole-node" is a shipped class that books a whole host',
    )
    assert_equal(
        _named_share_refusal("gpu-host"),
        '"gpu-host" is a shipped class that books a whole host',
    )


def test_a_share_class_name_that_is_no_id_is_refused_with_the_id_error() raises:
    assert_equal(
        _named_share_refusal("Shared"),
        'class id "Shared" must be 1 to 63 characters of [a-z0-9._-]',
    )
    assert_equal(
        _named_share_refusal(""),
        'class id "" must be 1 to 63 characters of [a-z0-9._-]',
    )


def test_a_shipped_class_keeps_its_meaning_and_any_other_books_a_whole_host() raises:
    assert_true(shipped_class(ClassId.new("whole-node")) == ResourceClass.whole_node())
    assert_true(shipped_class(ClassId.new("gpu-host")) == ResourceClass.gpu_host())
    var other = shipped_class(ClassId.new("burst-host"))
    assert_equal(other.id().as_str(), "burst-host")
    assert_true(other.admission().is_book_all())
    assert_equal(other.min_gpus(), UInt64(0))


# --- the disk quota -------------------------------------------------------------------


def _quota_pool(disk_bytes: UInt64, quota: Bool) raises -> PoolSettings:
    var flat = List[String]()
    if quota:
        flat.append("scratch-quota")
        flat.append("project")
    return PoolSettings.new(
        ProviderId.new("p"),
        ResourceClass.whole_node(),
        _shape(flat, disk_bytes),
        Optional[UInt64](UInt64(1)),
    )


def test_a_quota_pool_without_disk_is_refused() raises:
    assert_equal(
        _checked_refusal(_quota_pool(0, True)),
        "a pool that names scratch-quota must set a disk_bytes above zero",
    )
    assert_equal(_checked_refusal(_quota_pool(0, False)), "accepted")
    assert_equal(_checked_refusal(_quota_pool(GIB, True)), "accepted")
    assert_equal(_checked_refusal(_quota_pool(GIB, False)), "accepted")
    assert_equal(_quota_pool(1, True).checked().shape.resources().disk_bytes(), UInt64(1))


# --- the capabilities the wire allows ------------------------------------------------------


def _repeat(unit: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += unit
    return out^


def _one_cap(key: String, value: String) -> TextMap:
    var caps = TextMap()
    _ = caps.insert(key, value)
    return caps^


def test_at_most_64_capabilities_fit() raises:
    var caps = TextMap()
    for i in range(64):
        _ = caps.insert("k" + String(i), "v")
    assert_equal(len(caps), 64)
    assert_true(capabilities_fit(caps))
    _ = caps.insert("one-more", "v")
    assert_false(capabilities_fit(caps))
    assert_true(capabilities_fit(TextMap()))


def test_a_capability_key_fits_up_to_64_bytes() raises:
    assert_true(capabilities_fit(_one_cap(_repeat("k", 64), "v")))
    assert_false(capabilities_fit(_one_cap(_repeat("k", 65), "v")))


def test_a_capability_value_fits_up_to_128_bytes() raises:
    assert_true(capabilities_fit(_one_cap("os", _repeat("v", 128))))
    assert_false(capabilities_fit(_one_cap("os", _repeat("v", 129))))


def test_a_bundle_list_and_a_port_list_may_be_longer() raises:
    assert_true(capabilities_fit(_one_cap("bundle", _repeat("d", 1151))))
    assert_false(capabilities_fit(_one_cap("bundle", _repeat("d", 1152))))
    assert_true(capabilities_fit(_one_cap("egress-ports", _repeat("p", 191))))
    assert_false(capabilities_fit(_one_cap("egress-ports", _repeat("p", 192))))
    assert_false(capabilities_fit(_one_cap("egress", _repeat("p", 129))))


def test_one_long_entry_among_short_ones_is_refused() raises:
    var caps = _one_cap("a", "b")
    _ = caps.insert("c", _repeat("v", 129))
    assert_false(capabilities_fit(caps))


def test_the_refusal_of_capabilities_is_the_wires_text() raises:
    assert_equal(
        String(CAPABILITIES_TOO_LONG),
        "capabilities hold more or longer entries than the wire allows",
    )


# --- the wire's caps and the pool's other settings ------------------------------------------


def test_the_caps_of_the_wire_are_its_numbers() raises:
    assert_equal(MAX_MACHINES, UInt64(262144))
    assert_equal(MAX_CPU_MILLIS, UInt64(4294967296))
    assert_equal(MAX_MEMORY_BYTES, UInt64(35184372088832))
    assert_equal(MAX_GPUS, UInt64(256))
    assert_equal(MAX_DISK_BYTES, UInt64(70368744177663))


def test_a_pool_takes_an_exec_mode_a_memory_percent_and_a_hello_placement() raises:
    var pool = _dedicated_pool(2)
    var sandboxed = pool.with_exec(ExecMode.SandboxExec)
    assert_true(sandboxed.exec.value() == ExecMode.SandboxExec)
    assert_false(Bool(pool.exec))
    var cut = pool.with_memory_percent(MemoryPercent.new(60))
    assert_equal(cut.memory_percent.get(), UInt8(60))
    assert_equal(pool.memory_percent.get(), UInt8(100))
    var elastic = pool.placing_by_hello()
    assert_true(elastic.places_by_hello)
    assert_false(pool.places_by_hello)


def main() raises:
    test_the_dedicated_defaults_are_the_tables()
    test_the_regain_grace_default_is_the_wires_heartbeat_grace()
    test_a_mixed_pool_keeps_one_and_set_keys_win()
    test_a_set_drain_deadline_is_the_deadline_shorter_or_longer_than_the_wall()
    test_an_unset_drain_deadline_is_the_wall_limit()
    test_whole_node_settings_compare_by_every_field()
    test_zero_is_refused_per_key_by_its_name()
    test_a_zero_drain_after_is_not_refused()
    test_the_first_zero_key_in_the_registrys_order_is_the_one_named()
    test_a_dedicated_pool_keeps_its_settings_and_reports_the_surplus()
    test_a_surplus_below_zero_counts_as_none()
    test_a_mixed_pool_fits_up_to_its_size_and_is_refused_one_over()
    test_a_dedicated_pool_keeps_no_host_for_ordinary_work()
    test_a_dedicated_pool_allows_as_many_whole_hosts_as_machines_and_no_more()
    test_a_class_that_books_all_takes_no_whole_node_settings()
    test_a_pool_with_no_machine_cap_takes_whole_node_settings_with_no_count_to_check()
    test_a_ceiling_that_overflows_is_refused_as_above_the_cap()
    test_a_dedicated_pool_with_no_machine_count_sets_no_whole_count()
    test_the_per_consumer_limit_is_its_own_then_max_whole_node()
    test_a_set_zero_count_is_named_and_an_unset_one_is_not()
    test_a_whole_node_setting_without_max_whole_node_has_no_surplus()
    test_the_class_is_checked_before_a_zero_and_a_zero_before_the_machine_cap()
    test_the_kept_host_is_refused_before_the_ceiling_of_a_dedicated_pool()
    test_a_mixed_pool_whose_floor_alone_exceeds_its_size_is_refused()
    test_a_new_pool_starts_at_the_wire_defaults()
    test_a_timing_the_wire_would_refuse_is_refused_and_a_good_one_is_kept()
    test_the_heartbeat_interval_is_from_250_ms_to_an_hour()
    test_the_grace_is_more_than_two_intervals_and_at_most_a_day()
    test_the_interval_is_judged_before_the_grace()
    test_a_pool_name_the_wire_cannot_carry_is_refused_by_the_timing()
    test_an_empty_pool_name_and_one_over_the_wire_cap_are_refused_by_the_timing()
    test_the_lost_retention_is_from_a_minute_to_thirty_days()
    test_a_share_class_books_part_of_a_host_and_is_not_the_pools_own()
    test_a_named_share_class_books_part_of_a_host()
    test_a_shipped_class_is_refused_as_a_share_class()
    test_a_share_class_name_that_is_no_id_is_refused_with_the_id_error()
    test_a_shipped_class_keeps_its_meaning_and_any_other_books_a_whole_host()
    test_a_quota_pool_without_disk_is_refused()
    test_at_most_64_capabilities_fit()
    test_a_capability_key_fits_up_to_64_bytes()
    test_a_capability_value_fits_up_to_128_bytes()
    test_a_bundle_list_and_a_port_list_may_be_longer()
    test_one_long_entry_among_short_ones_is_refused()
    test_the_refusal_of_capabilities_is_the_wires_text()
    test_the_caps_of_the_wire_are_its_numbers()
    test_a_pool_takes_an_exec_mode_a_memory_percent_and_a_hello_placement()
    print("test_pool_settings: PASS")
