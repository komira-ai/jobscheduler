# =============================================================================
# test_members.mojo: `MemberSet`, the ordered set that every `BTreeSet` of the
# crate becomes. The Rust crate has no test of its own for the standard set;
# these show the order, the set rules and the growth past a capacity.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_platform import MemberSet


def test_members_are_read_in_ascending_order() raises:
    """Members come back in ascending order whatever the order they went in,
    and a repeated insert changes nothing."""
    var set = MemberSet[String]()
    assert_true(set.is_empty())
    assert_true(set.insert("b"))
    assert_true(set.insert("a"))
    assert_true(set.insert("c"))
    assert_false(set.insert("b"))
    assert_equal(len(set), 3)
    var list = set.to_list()
    assert_equal(list[0], "a")
    assert_equal(list[1], "b")
    assert_equal(list[2], "c")
    assert_true(set.contains("a"))
    assert_false(set.contains("z"))


def test_a_set_grows_past_its_first_capacity() raises:
    """Nine members go in, more than the first two capacities hold, and every
    one is still there in order."""
    var set = MemberSet[String]()
    for i in range(9, 0, -1):
        assert_true(set.insert(String(i)))
    assert_equal(len(set), 9)
    var list = set.to_list()
    for i in range(9):
        assert_equal(list[i], String(i + 1))


def test_equal_sets_hold_the_same_members() raises:
    """Sets are equal by their members, not by the order they went in or the
    capacity they grew to."""
    var one = MemberSet[String]()
    var two = MemberSet[String]()
    _ = one.insert("x")
    _ = one.insert("y")
    _ = two.insert("y")
    _ = two.insert("x")
    assert_true(one == two)
    _ = two.insert("z")
    assert_false(one == two)
    var other = MemberSet[String]()
    _ = other.insert("x")
    _ = other.insert("q")
    assert_false(one == other)


def test_extend_adds_the_members_of_another_set() raises:
    """Extending adds the members the receiver lacks and leaves the other
    set alone."""
    var one = MemberSet[String]()
    var two = MemberSet[String]()
    _ = one.insert("a")
    _ = two.insert("a")
    _ = two.insert("b")
    one.extend(two)
    assert_equal(len(one), 2)
    assert_equal(len(two), 2)
    assert_true(one == two)


def test_a_copy_is_a_new_set() raises:
    """A copy holds the same members, and inserting into it does not change
    the original."""
    var one = MemberSet[String]()
    _ = one.insert("a")
    var copy = one.copy()
    _ = copy.insert("b")
    assert_equal(len(one), 1)
    assert_equal(len(copy), 2)


def main() raises:
    test_members_are_read_in_ascending_order()
    test_a_set_grows_past_its_first_capacity()
    test_equal_sets_hold_the_same_members()
    test_extend_adds_the_members_of_another_set()
    test_a_copy_is_a_new_set()
    print("test_members: PASS")
