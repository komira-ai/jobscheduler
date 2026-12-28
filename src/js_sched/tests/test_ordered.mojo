# =============================================================================
# test_ordered.mojo: the ordered map and the sorted-list sets the backfill and
# whole-host modules keep their state in, for Rust's `BTreeMap` and
# `BTreeSet`.
#
# Not ported: Rust's collections come with its standard library. These tests
# hold the two to what the Rust code reads of those: keys in order and each
# once, a value replaced by a second insert, a remove that answers what was
# there, and sets that read in order whatever order they were filled in.
#
# Catches: a map or set that keeps keys in insertion order (the walk and the
# drain would then answer in an order Rust's do not), keeps a key twice,
# loses a value on a second insert of its key, removes the wrong key, or
# answers a value for a key it does not hold; a union or a set of a list that
# keeps a duplicate or drops a key.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.ordered import (
    OrderedMap,
    set_contains,
    set_insert,
    set_of,
    set_remove,
    set_union,
)
from js_types.sched import WorkerId


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _names(items: List[WorkerId]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i].as_str()
    return out^


def test_a_map_keeps_its_keys_in_order_each_once() raises:
    var map = OrderedMap[WorkerId, Int]()
    assert_equal(len(map), 0)
    assert_false(map.contains(_w("a")))
    assert_false(Bool(map.get(_w("a"))))
    map.insert(_w("c"), 3)
    map.insert(_w("a"), 1)
    map.insert(_w("b"), 2)
    map.insert(_w("a"), 10)
    assert_equal(len(map), 3)
    assert_equal(_names(map.keys()), "a,b,c")
    assert_equal(map.key_at(0).as_str(), "a")
    assert_equal(map.value_at(0), 10)
    assert_equal(map.value_at(1), 2)
    assert_equal(map.value_at(2), 3)
    assert_true(map.contains(_w("b")))
    assert_equal(map.get(_w("c")).value(), 3)
    assert_false(Bool(map.get(_w("bb"))))
    assert_false(Bool(map.get(_w("d"))))


def test_a_remove_answers_what_the_map_held() raises:
    var map = OrderedMap[WorkerId, Int]()
    map.insert(_w("a"), 1)
    map.insert(_w("b"), 2)
    assert_false(Bool(map.remove(_w("z"))))
    assert_false(Bool(map.remove(_w("0"))))
    assert_equal(len(map), 2)
    assert_equal(map.remove(_w("a")).value(), 1)
    assert_false(map.contains(_w("a")))
    assert_false(Bool(map.remove(_w("a"))))
    assert_equal(_names(map.keys()), "b")
    var copy = map.copy()
    _ = map.remove(_w("b"))
    assert_equal(len(map), 0)
    assert_equal(len(copy), 1)


def test_a_set_reads_in_order_and_holds_each_key_once() raises:
    var set = List[WorkerId]()
    assert_true(set_insert(set, _w("b")))
    assert_true(set_insert(set, _w("a")))
    assert_true(set_insert(set, _w("c")))
    assert_false(set_insert(set, _w("b")))
    assert_equal(_names(set), "a,b,c")
    assert_true(set_contains(set, _w("c")))
    assert_false(set_contains(set, _w("d")))
    assert_false(set_contains(set, _w("aa")))
    assert_true(set_remove(set, _w("b")))
    assert_false(set_remove(set, _w("b")))
    assert_false(set_remove(set, _w("z")))
    assert_equal(_names(set), "a,c")


def test_a_set_of_a_list_and_a_union_sort_and_drop_duplicates() raises:
    var items = List[WorkerId]()
    items.append(_w("c"))
    items.append(_w("a"))
    items.append(_w("c"))
    items.append(_w("b"))
    var set = set_of(items)
    assert_equal(_names(set), "a,b,c")
    assert_equal(_names(set_of(List[WorkerId]())), "")
    var other = List[WorkerId]()
    other.append(_w("b"))
    other.append(_w("d"))
    assert_equal(_names(set_union(set, other)), "a,b,c,d")
    assert_equal(_names(set_union(List[WorkerId](), other)), "b,d")
    assert_equal(_names(set_union(set, List[WorkerId]())), "a,b,c")


def main() raises:
    test_a_map_keeps_its_keys_in_order_each_once()
    test_a_remove_answers_what_the_map_held()
    test_a_set_reads_in_order_and_holds_each_key_once()
    test_a_set_of_a_list_and_a_union_sort_and_drop_duplicates()
    print("test_ordered: PASS")
