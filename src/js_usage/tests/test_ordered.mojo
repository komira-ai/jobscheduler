# =============================================================================
# test_ordered.mojo: `OrderedMap` and `OrderedSet` of js_usage/_ordered.mojo:
# ascending order whatever the order of insertion, replacing, removal, the
# index reads, bytewise String order and copies.
#
# There is no Rust test this ports: the collections stand for `BTreeMap` and
# `BTreeSet`, whose order every row scan of the store relies on.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_usage._ordered import OrderedMap, OrderedSet, map_eq


def test_map_reads_in_ascending_key_order() raises:
    """Keys inserted out of order come back ascending from `keys`, `values`,
    `key_at` and `value_at`.

    Catches a map that keeps insertion order, so a scan of rows is not in key
    order.
    """
    var m = OrderedMap[String, Int]()
    _ = m.insert("c", 3)
    _ = m.insert("a", 1)
    _ = m.insert("b", 2)
    assert_equal(len(m), 3)
    var keys = m.keys()
    assert_equal(keys[0], "a")
    assert_equal(keys[1], "b")
    assert_equal(keys[2], "c")
    var values = m.values()
    assert_equal(values[0], 1)
    assert_equal(values[1], 2)
    assert_equal(values[2], 3)
    assert_equal(m.key_at(1), "b")
    assert_equal(m.value_at(2), 3)
    assert_equal(m.first().value(), "a")
    assert_equal(m.last().value(), "c")


def test_map_insert_answers_the_replaced_value() raises:
    """`insert` answers None for a new key and the old value for a key it
    replaces, and the map keeps one entry per key.

    Catches an insert that adds a second entry for a key or loses the old value.
    """
    var m = OrderedMap[String, Int]()
    assert_false(Bool(m.insert("k", 1)))
    var old = m.insert("k", 2)
    assert_true(Bool(old))
    assert_equal(old.value(), 1)
    assert_equal(len(m), 1)
    assert_equal(m.get("k").value(), 2)


def test_map_get_contains_and_remove() raises:
    """`get` and `contains` find present keys only; `remove` answers the value
    and leaves the others in order.

    Catches a lookup that finds the neighbour of an absent key, or a removal
    that drops the wrong entry.
    """
    var m = OrderedMap[String, Int]()
    _ = m.insert("a", 1)
    _ = m.insert("c", 3)
    assert_false(m.contains("b"))
    assert_false(Bool(m.get("b")))
    assert_false(m.contains("d"))
    assert_true(m.contains("c"))
    assert_false(Bool(m.remove("b")))
    assert_equal(m.remove("a").value(), 1)
    assert_equal(len(m), 1)
    assert_equal(m.first().value(), "c")
    assert_equal(m.remove("c").value(), 3)
    assert_true(m.is_empty())
    assert_false(Bool(m.first()))
    assert_false(Bool(m.last()))


def test_map_orders_strings_bytewise() raises:
    """A longer key with the same start orders after the shorter one, and an
    upper case letter orders before a lower case one.

    Catches a string order that is not bytewise, so a scan differs from Rust's.
    """
    var m = OrderedMap[String, Int]()
    _ = m.insert("job/ab", 1)
    _ = m.insert("job/a", 2)
    _ = m.insert("job/B", 3)
    var keys = m.keys()
    assert_equal(keys[0], "job/B")
    assert_equal(keys[1], "job/a")
    assert_equal(keys[2], "job/ab")


def test_map_copy_is_independent_and_compares() raises:
    """A copy holds the same entries, compares equal under `map_eq`, and a
    later insert into the copy leaves the original as it was.

    Catches a copy that shares its lists with the original.
    """
    var m = OrderedMap[String, Int]()
    _ = m.insert("a", 1)
    var c = m.copy()
    assert_true(map_eq(m, c))
    _ = c.insert("b", 2)
    assert_equal(len(m), 1)
    assert_false(map_eq(m, c))
    var d = OrderedMap[String, Int]()
    _ = d.insert("a", 9)
    assert_false(map_eq(m, d))


def test_set_inserts_removes_and_orders() raises:
    """A set answers whether an insert or a remove changed it, holds each key
    once and reads ascending.

    Catches a set that holds a key twice or reads out of order.
    """
    var s = OrderedSet[Int]()
    assert_true(s.insert(5))
    assert_true(s.insert(1))
    assert_false(s.insert(5))
    assert_true(s.insert(3))
    assert_equal(len(s), 3)
    var keys = s.keys()
    assert_equal(keys[0], 1)
    assert_equal(keys[1], 3)
    assert_equal(keys[2], 5)
    assert_equal(s.key_at(2), 5)
    assert_equal(s.first().value(), 1)
    assert_equal(s.last().value(), 5)
    assert_true(s.contains(3))
    assert_false(s.contains(4))
    assert_true(s.remove(3))
    assert_false(s.remove(3))
    assert_equal(len(s), 2)
    assert_true(s.remove(1))
    assert_true(s.remove(5))
    assert_true(s.is_empty())
    assert_false(Bool(s.first()))
    assert_false(Bool(s.last()))


def test_set_equality_and_copy() raises:
    """Sets with the same keys are equal whatever the order of insertion; a
    copy is independent.

    Catches an equality that depends on insertion order or on length alone.
    """
    var a = OrderedSet[String]()
    _ = a.insert("x")
    _ = a.insert("y")
    var b = OrderedSet[String]()
    _ = b.insert("y")
    _ = b.insert("x")
    assert_true(a == b)
    var c = a.copy()
    _ = c.insert("z")
    assert_true(a != c)
    assert_equal(len(a), 2)
    var d = OrderedSet[String]()
    _ = d.insert("x")
    _ = d.insert("w")
    assert_true(a != d)


def test_map_lower_bound_remove_at_and_split_off() raises:
    """`lower_bound` is where a key is or would go, `remove_at` removes by
    position, and `split_off` moves the keys from a key up into a new map.

    Catches a split that keeps the moved keys, drops the key it is given, or
    moves the keys below it; a lower bound past or before the key.
    """
    var m = OrderedMap[Int, Int]()
    for k in [10, 20, 30, 40]:
        _ = m.insert(k, k * 2)
    assert_equal(m.lower_bound(5), 0)
    assert_equal(m.lower_bound(20), 1)
    assert_equal(m.lower_bound(25), 2)
    assert_equal(m.lower_bound(99), 4)
    m.remove_at(1)
    assert_equal(len(m), 3)
    assert_false(m.contains(20))
    var tail = m.split_off(30)
    assert_equal(len(m), 1)
    assert_equal(m.key_at(0), 10)
    assert_equal(len(tail), 2)
    assert_equal(tail.key_at(0), 30)
    assert_equal(tail.value_at(1), 80)
    var none = m.split_off(100)
    assert_true(none.is_empty())
    assert_equal(len(m), 1)
    var all = m.split_off(0)
    assert_true(m.is_empty())
    assert_equal(len(all), 1)


def main() raises:
    test_map_reads_in_ascending_key_order()
    test_map_insert_answers_the_replaced_value()
    test_map_get_contains_and_remove()
    test_map_orders_strings_bytewise()
    test_map_copy_is_independent_and_compares()
    test_set_inserts_removes_and_orders()
    test_set_equality_and_copy()
    test_map_lower_bound_remove_at_and_split_off()
    print("test_ordered: PASS")
