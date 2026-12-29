# Ported from the inline tests of crates/js-registry/src/config.rs, with
# Mojo-only cases for the pool settings.

from std.testing import assert_equal, assert_false, assert_true

from js_caps import (
    COMPRESSOR,
    MEMORY_CAP_BYTES,
    SCRATCH_DEFAULT_GIB,
    SCRATCH_QUOTA,
    SWAP_BYTES,
    ZSWAP,
)
from js_registry import placement_shape, quota_default
from js_types import Resources, Shape, TextMap
from js_wire.limits import MAX_DISK_BYTES


def _caps(quota: String, gib: String) -> TextMap:
    var out = TextMap()
    out.insert(String(SCRATCH_QUOTA), quota.copy())
    out.insert(String(SCRATCH_DEFAULT_GIB), gib.copy())
    return out^


def _shape(pairs: List[Tuple[String, String]]) raises -> Shape:
    var caps = TextMap()
    for p in pairs:
        _ = caps.insert(p[0].copy(), p[1].copy())
    return Shape.new(Resources.new(4000, UInt64(8) << 30, 0, Optional[String]()), caps^)


def _pair(k: String, v: String) -> Tuple[String, String]:
    return (k.copy(), v.copy())


# (ported)
def test_the_default_is_bounded_by_the_wire_maximum() raises:
    var top = MAX_DISK_BYTES >> 30
    assert_equal(top, UInt64(65_535))
    assert_equal(quota_default(_caps("project", "65535")).value(), top << 30)
    assert_false(Bool(quota_default(_caps("project", "65536"))))
    assert_equal(quota_default(_caps("project", "1")).value(), UInt64(1) << 30)
    assert_false(Bool(quota_default(_caps("no", "1"))))


def test_a_default_that_does_not_parse_is_none() raises:
    assert_false(Bool(quota_default(_caps("project", "x"))))
    assert_false(Bool(quota_default(_caps("project", ""))))
    assert_false(Bool(quota_default(_caps("project", "-1"))))
    assert_equal(quota_default(_caps("project", "+2")).value(), UInt64(2) << 30)
    var no_default = TextMap()
    no_default.insert(String(SCRATCH_QUOTA), "project")
    assert_false(Bool(quota_default(no_default)))


# (ported)
def test_a_host_is_placed_by_the_memory_cap_its_claim_reports_and_never_the_pools() raises:
    var cap = String(MEMORY_CAP_BYTES)
    var pool = List[Tuple[String, String]]()
    pool.append(_pair("os", "linux"))
    pool.append(_pair(cap, "1"))
    var pool_shape = _shape(pool)
    var by = List[Bool]()
    by.append(False)
    by.append(True)
    for by_hello in by:
        var one = List[Tuple[String, String]]()
        one.append(_pair(cap, "2"))
        var expected = List[Tuple[String, String]]()
        expected.append(_pair("os", "linux"))
        expected.append(_pair(cap, "2"))
        assert_true(placement_shape(pool_shape, Optional[Shape](_shape(one)), by_hello) == _shape(expected))
        var bare = List[Tuple[String, String]]()
        bare.append(_pair("os", "linux"))
        var none = List[Tuple[String, String]]()
        assert_true(placement_shape(pool_shape, Optional[Shape](_shape(none)), by_hello) == _shape(bare))
        assert_true(placement_shape(pool_shape, Optional[Shape](), by_hello) == _shape(bare))


# (ported)
def test_a_host_is_placed_by_the_swap_facts_its_claim_reports_and_never_the_pools() raises:
    var pool = List[Tuple[String, String]]()
    pool.append(_pair("os", "linux"))
    pool.append(_pair(String(SWAP_BYTES), "1"))
    pool.append(_pair(String(ZSWAP), "true"))
    var pool_shape = _shape(pool)
    var by = List[Bool]()
    by.append(False)
    by.append(True)
    for by_hello in by:
        var swapping = List[Tuple[String, String]]()
        swapping.append(_pair(String(SWAP_BYTES), "2"))
        swapping.append(_pair(String(ZSWAP), "true"))
        var expected = List[Tuple[String, String]]()
        expected.append(_pair("os", "linux"))
        expected.append(_pair(String(SWAP_BYTES), "2"))
        expected.append(_pair(String(ZSWAP), "true"))
        assert_true(placement_shape(pool_shape, Optional[Shape](_shape(swapping)), by_hello) == _shape(expected))
        var no_zswap = List[Tuple[String, String]]()
        no_zswap.append(_pair(String(SWAP_BYTES), "0"))
        var expected2 = List[Tuple[String, String]]()
        expected2.append(_pair("os", "linux"))
        expected2.append(_pair(String(SWAP_BYTES), "0"))
        assert_true(placement_shape(pool_shape, Optional[Shape](_shape(no_zswap)), by_hello) == _shape(expected2))
        var bare = List[Tuple[String, String]]()
        bare.append(_pair("os", "linux"))
        var none = List[Tuple[String, String]]()
        assert_true(placement_shape(pool_shape, Optional[Shape](_shape(none)), by_hello) == _shape(bare))
        assert_true(placement_shape(pool_shape, Optional[Shape](), by_hello) == _shape(bare))


# (ported)
def test_a_host_is_placed_by_the_compressor_fact_its_claim_reports_and_never_the_pools() raises:
    var pool = List[Tuple[String, String]]()
    pool.append(_pair("os", "macos"))
    pool.append(_pair(String(COMPRESSOR), "true"))
    var pool_shape = _shape(pool)
    var by = List[Bool]()
    by.append(False)
    by.append(True)
    var said = List[String]()
    said.append("true")
    said.append("false")
    for by_hello in by:
        for s in said:
            var claim = List[Tuple[String, String]]()
            claim.append(_pair(String(COMPRESSOR), s))
            var expected = List[Tuple[String, String]]()
            expected.append(_pair("os", "macos"))
            expected.append(_pair(String(COMPRESSOR), s))
            assert_true(placement_shape(pool_shape, Optional[Shape](_shape(claim)), by_hello) == _shape(expected))
        var bare = List[Tuple[String, String]]()
        bare.append(_pair("os", "macos"))
        var none = List[Tuple[String, String]]()
        assert_true(placement_shape(pool_shape, Optional[Shape](_shape(none)), by_hello) == _shape(bare))
        assert_true(placement_shape(pool_shape, Optional[Shape](), by_hello) == _shape(bare))


def main() raises:
    test_the_default_is_bounded_by_the_wire_maximum()
    test_a_default_that_does_not_parse_is_none()
    test_a_host_is_placed_by_the_memory_cap_its_claim_reports_and_never_the_pools()
    test_a_host_is_placed_by_the_swap_facts_its_claim_reports_and_never_the_pools()
    test_a_host_is_placed_by_the_compressor_fact_its_claim_reports_and_never_the_pools()
    print("test_config: PASS")
