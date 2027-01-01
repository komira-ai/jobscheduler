# =============================================================================
# test_tally.mojo: counts by a key of one or two texts, sorted and bounded
# (js_server_metrics.tally).
#
# New tests: Rust's `BTreeMap` needs none; the tally is the port's own.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_server_metrics import TALLY_KEYS, Tally
from js_server_metrics.tally import compare_bytes, lower_bound


def test_keys_are_kept_in_the_byte_order_of_the_pair() raises:
    """Keys sort by the first text and then the second, by bytes, whatever the
    order they were added in, and a key added again adds to its count."""
    var tally = Tally()
    tally.add("b", "x", 1)
    tally.add("a", "z", 1)
    tally.add("a", "y", 2)
    tally.add("a", "y", 3)
    tally.add("a", "", 4)
    tally.add("ab", "", 5)
    assert_equal(len(tally), 5)
    assert_equal(tally.firsts[0], "a")
    assert_equal(tally.seconds[0], "")
    assert_equal(tally.seconds[1], "y")
    assert_equal(tally.seconds[2], "z")
    assert_equal(tally.firsts[3], "ab")
    assert_equal(tally.firsts[4], "b")
    assert_equal(tally.get("a", "y"), 5)
    assert_equal(tally.get("a", "none"), 0)


def test_a_count_stops_at_the_largest_and_the_keys_at_their_bound() raises:
    """A count never wraps, and a key past the bound is not added while the
    keys held still count."""
    var tally = Tally()
    tally.add("k", "", UInt64.MAX)
    tally.add("k", "", 1)
    assert_equal(tally.get("k", ""), UInt64.MAX)
    for i in range(TALLY_KEYS):
        tally.add("h" + String(10_000 + i), "", 1)
    assert_equal(len(tally), TALLY_KEYS)
    assert_equal(tally.get("h10000", ""), 1)
    tally.add("h10000", "", 1)
    assert_equal(tally.get("h10000", ""), 2)
    tally.add("late", "", 1)
    assert_equal(tally.get("late", ""), 0)


def test_bytes_compare_as_bytes_and_a_prefix_is_less() raises:
    """Texts compare by their bytes, a prefix before what extends it."""
    assert_equal(compare_bytes("a", "b"), -1)
    assert_equal(compare_bytes("b", "a"), 1)
    assert_equal(compare_bytes("a", "a"), 0)
    assert_equal(compare_bytes("a", "ab"), -1)
    assert_equal(compare_bytes("ab", "a"), 1)
    var keys = List[String]()
    keys.append("b")
    keys.append("d")
    assert_equal(lower_bound(keys, "a")[0], 0)
    assert_false(lower_bound(keys, "c")[1])
    assert_equal(lower_bound(keys, "c")[0], 1)
    assert_true(lower_bound(keys, "d")[1])
    assert_equal(lower_bound(keys, "e")[0], 2)


def main() raises:
    test_keys_are_kept_in_the_byte_order_of_the_pair()
    test_a_count_stops_at_the_largest_and_the_keys_at_their_bound()
    test_bytes_compare_as_bytes_and_a_prefix_is_less()
    print("test_tally: PASS")
