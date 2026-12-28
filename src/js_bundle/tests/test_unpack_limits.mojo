# =============================================================================
# test_unpack_limits.mojo: the ceilings of an extraction and the constants
# they sit beside.
#
# The Rust crate has no test of `Limits` by itself (the extractor tests build
# it field by field); these tests pin its fields, its equality and the two
# constants (`END_BLOCKS`, `DEFAULT_MODEL_BYTES`). The extractor tests of
# crates/js-bundle/tests/{roundtrip,unpack_hostile,stream_limits}.rs stay for
# step J33.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle import DEFAULT_MODEL_BYTES, END_BLOCKS, Limits


def test_limits_hold_their_three_ceilings() raises:
    var limits = Limits(entries=10, bytes=2048, model_bytes=DEFAULT_MODEL_BYTES)
    assert_equal(limits.entries, UInt64(10))
    assert_equal(limits.bytes, UInt64(2048))
    assert_equal(limits.model_bytes, UInt64(268435456))


def test_limits_are_equal_field_by_field() raises:
    var base = Limits(entries=10, bytes=2048, model_bytes=4096)
    assert_true(base == Limits(entries=10, bytes=2048, model_bytes=4096))
    assert_false(base != Limits(entries=10, bytes=2048, model_bytes=4096))
    assert_true(base != Limits(entries=11, bytes=2048, model_bytes=4096))
    assert_true(base != Limits(entries=10, bytes=2049, model_bytes=4096))
    assert_true(base != Limits(entries=10, bytes=2048, model_bytes=4097))
    assert_false(base == Limits(entries=11, bytes=2048, model_bytes=4096))


def test_a_copy_of_limits_is_independent() raises:
    var base = Limits(entries=1, bytes=2, model_bytes=3)
    var copy = base
    copy.entries = 9
    assert_equal(base.entries, UInt64(1))
    assert_equal(copy.entries, UInt64(9))


def test_the_end_of_a_tar_is_two_blocks_of_512() raises:
    assert_equal(END_BLOCKS, UInt64(1024))


def main() raises:
    test_limits_hold_their_three_ceilings()
    test_limits_are_equal_field_by_field()
    test_a_copy_of_limits_is_independent()
    test_the_end_of_a_tar_is_two_blocks_of_512()
    print("test_unpack_limits: PASS")
