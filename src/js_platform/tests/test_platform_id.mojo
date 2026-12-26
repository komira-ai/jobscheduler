# =============================================================================
# test_platform_id.mojo: `PlatformId`, the name of a platform.
#
# Ports the id part of `the_values_carry_what_they_were_made_with`
# (crates/js-platform/src/lib.rs): `as_str`, `Display` and `AsRef` of a
# `PlatformId`. The handle, ack, result, log stream, error and submit spec
# that test also checks are the hostless calls' types, which the port does not
# carry. Adds the order and equality of ids.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_platform import PlatformId


def test_the_values_carry_what_they_were_made_with() raises:
    """An id reads back its name, and writes it."""
    var id = PlatformId.new("ours")
    assert_equal(id.as_str(), "ours")
    assert_equal(String(id), "ours")
    assert_equal(PlatformId("other").as_str(), "other")
    assert_equal(PlatformId("").as_str(), "")


def test_ids_compare_and_order_by_their_name() raises:
    """Ids are equal when their names are, and order as their names do."""
    var a = PlatformId("a")
    var b = PlatformId("b")
    assert_true(a == PlatformId("a"))
    assert_false(a == b)
    assert_true(a != b)
    assert_true(a < b)
    assert_true(a <= b)
    assert_true(b > a)
    assert_true(b >= a)
    assert_false(b < a)


def main() raises:
    test_the_values_carry_what_they_were_made_with()
    test_ids_compare_and_order_by_their_name()
    print("test_platform_id: PASS")
