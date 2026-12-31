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
# keeps a duplicate or drops a key. In place: an index that points at the wrong
# key, a borrowed value that is a copy (a change through it is lost), a
# replace that loses the old value, a pop that does not take the least key.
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


def _filled() -> OrderedMap[WorkerId, List[Int]]:
    var map = OrderedMap[WorkerId, List[Int]]()
    var names = List[String]()
    names.append("c")
    names.append("a")
    names.append("e")
    for name in names:
        var items = List[Int]()
        items.append(1)
        map.insert(_w(name), items^)
    return map^


def test_index_of_and_lower_bound_find_a_key_and_its_place() raises:
    var map = _filled()
    assert_false(map.is_empty())
    assert_true(OrderedMap[WorkerId, Int]().is_empty())
    assert_equal(map.index_of(_w("a")), 0)
    assert_equal(map.index_of(_w("c")), 1)
    assert_equal(map.index_of(_w("e")), 2)
    assert_equal(map.index_of(_w("b")), -1)
    assert_equal(map.index_of(_w("z")), -1)
    assert_equal(map.lower_bound(_w("0")), 0)
    assert_equal(map.lower_bound(_w("a")), 0)
    assert_equal(map.lower_bound(_w("b")), 1)
    assert_equal(map.lower_bound(_w("c")), 1)
    assert_equal(map.lower_bound(_w("d")), 2)
    assert_equal(map.lower_bound(_w("f")), 3)
    assert_equal(map.first_key().value().as_str(), "a")
    assert_false(Bool(OrderedMap[WorkerId, Int]().first_key()))


def test_a_value_is_read_and_changed_in_place() raises:
    var map = _filled()
    var at = map.index_of(_w("c"))
    assert_equal(len(map.value_ref(at)), 1)
    map.value_mut(at).append(7)
    map.value_mut(at).append(8)
    assert_equal(len(map.value_ref(at)), 3)
    assert_equal(map.value_ref(at)[2], 8)
    assert_equal(len(map.get(_w("c")).value()), 3)
    assert_equal(len(map.value_at(map.index_of(_w("a")))), 1)
    assert_equal(len(map.value_ref(map.index_of(_w("e")))), 1)


def test_replace_at_swaps_a_value_and_answers_the_old_one() raises:
    var map = OrderedMap[WorkerId, Int]()
    map.insert(_w("a"), 1)
    map.insert(_w("b"), 2)
    assert_equal(map.replace_at(1, 20), 2)
    assert_equal(map.replace_at(0, 10), 1)
    assert_equal(map.get(_w("a")).value(), 10)
    assert_equal(map.get(_w("b")).value(), 20)
    assert_equal(len(map), 2)


def test_remove_at_and_pop_first_take_an_entry_out_in_order() raises:
    var map = OrderedMap[WorkerId, Int]()
    assert_false(Bool(map.pop_first()))
    map.insert(_w("b"), 2)
    map.insert(_w("c"), 3)
    map.insert(_w("a"), 1)
    var middle = map.remove_at(1)
    assert_equal(middle.key.as_str(), "b")
    assert_equal(middle.value, 2)
    assert_equal(_names(map.keys()), "a,c")
    var first = map.pop_first().value().copy()
    assert_equal(first.key.as_str(), "a")
    assert_equal(first.value, 1)
    assert_equal(_names(map.keys()), "c")
    var last = map.pop_first().value().copy()
    assert_equal(last.key.as_str(), "c")
    assert_equal(last.value, 3)
    assert_true(map.is_empty())
    assert_false(Bool(map.pop_first()))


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
    test_index_of_and_lower_bound_find_a_key_and_its_place()
    test_a_value_is_read_and_changed_in_place()
    test_replace_at_swaps_a_value_and_answers_the_old_one()
    test_remove_at_and_pop_first_take_an_entry_out_in_order()
    test_a_set_reads_in_order_and_holds_each_key_once()
    test_a_set_of_a_list_and_a_union_sort_and_drop_duplicates()
    print("test_ordered: PASS")
