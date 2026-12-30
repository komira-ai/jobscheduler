"""The provider's table of unanswered inserts keeps one row per acquire, and
the count of an accelerator offer is read as a whole number of 32 bits."""

from std.testing import assert_equal, assert_false, assert_true

from js_provider_gce.provider_state import Unknown, _parse_count


def test_an_acquire_put_twice_has_the_later_time() raises:
    var unknown = Unknown()
    unknown.put("a1", UInt64(5))
    unknown.put("a1", UInt64(9))
    assert_equal(len(unknown.rows), 1)
    assert_equal(unknown.get("a1").value(), UInt64(9))
    unknown.remove("a1")
    assert_false(Bool(unknown.get("a1")))


def test_a_count_is_decimal_digits_with_one_optional_plus() raises:
    assert_equal(_parse_count("4").value(), UInt32(4))
    assert_equal(_parse_count("+4").value(), UInt32(4))
    assert_equal(_parse_count("4294967295").value(), UInt32.MAX)
    assert_false(Bool(_parse_count("")))
    assert_false(Bool(_parse_count("+")))
    assert_false(Bool(_parse_count("4x")))
    assert_false(Bool(_parse_count("4294967296")))


def main() raises:
    test_an_acquire_put_twice_has_the_later_time()
    test_a_count_is_decimal_digits_with_one_optional_plus()
    print("test_state_edges: PASS")
