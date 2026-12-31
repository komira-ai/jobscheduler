# =============================================================================
# test_curves.mojo: which hosts book by curve and book memory by curve, the hosts a
# memory selection names, and the lists of record resources and definitions.
#
# Covers `CurveHosts.books`, `MemoryCurveHosts.books`, `MemoryCurveHosts.named`,
# `RecordResource.all` and `RecordDefinition.all` of js_placer/curves.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer import (
    CurveHosts,
    MemoryCurveHosts,
    RecordDefinition,
    RecordResource,
)
from js_placer.testing import host
from js_types import HostId


def _names(a: String, b: String) raises -> List[HostId]:
    var out = List[HostId]()
    out.append(host(a))
    out.append(host(b))
    return out^


# Asserts that a selection naming no host books every host, the one the default builds and
# the one `new` builds from an empty list. Catches an empty selection that books nothing.
def test_an_empty_curve_selection_books_every_host() raises:
    assert_true(CurveHosts().books(host("a")))
    assert_true(CurveHosts().books(host("zz")))
    assert_true(CurveHosts.new(List[HostId]()).books(host("a")))


# Asserts that a named selection books its members and refuses every other host, however
# the names were ordered or repeated. Catches a selection that books hosts it does not name.
def test_a_named_curve_selection_books_only_its_members() raises:
    var named = _names("b", "a")
    named.append(host("b"))
    var hosts = CurveHosts.new(named)
    assert_equal(len(hosts.hosts), 2)
    assert_true(hosts.books(host("a")))
    assert_true(hosts.books(host("b")))
    assert_false(hosts.books(host("c")))
    assert_false(hosts.books(host("ab")))


# Asserts that a selection naming no host books every host's memory by curve. Catches an
# empty memory selection that books no host's memory.
def test_an_empty_memory_selection_books_every_host() raises:
    assert_true(MemoryCurveHosts().books(host("a")))
    assert_true(MemoryCurveHosts().books(host("zz")))
    assert_true(MemoryCurveHosts.new(List[HostId]()).books(host("a")))


# Asserts that a named memory selection books its members and refuses other hosts. Catches
# a memory selection that answers for hosts it does not name.
def test_a_named_memory_selection_books_only_its_members() raises:
    var hosts = MemoryCurveHosts.new(_names("m2", "m1"))
    assert_true(hosts.books(host("m1")))
    assert_true(hosts.books(host("m2")))
    assert_false(hosts.books(host("m3")))
    assert_false(hosts.books(host("m")))


# Asserts that the hosts a memory selection names come back in id order, each once, and
# that an empty selection names none. Catches an unsorted or duplicated list.
def test_the_named_memory_hosts_are_sorted_and_each_once() raises:
    var input = _names("m2", "m1")
    input.append(host("m2"))
    var named = MemoryCurveHosts.new(input).named()
    assert_equal(len(named), 2)
    assert_true(named[0] == host("m1"))
    assert_true(named[1] == host("m2"))
    assert_equal(len(MemoryCurveHosts().named()), 0)
    assert_equal(len(MemoryCurveHosts.new(List[HostId]()).named()), 0)


# Asserts that the record resources are cpu then memory, with their labels. Catches a list
# that is missing a resource or in the wrong order.
def test_all_record_resources_are_cpu_then_memory() raises:
    var listed = RecordResource.all()
    assert_equal(len(listed), 2)
    assert_true(listed[0] == RecordResource.Cpu)
    assert_true(listed[1] == RecordResource.Memory)
    assert_equal(listed[0].label(), "cpu")
    assert_equal(listed[1].label(), "memory")


# Asserts that the record definitions are ended0 then survivor, with their labels. Catches
# a list that is missing a definition or in the wrong order.
def test_all_record_definitions_are_ended0_then_survivor() raises:
    var listed = RecordDefinition.all()
    assert_equal(len(listed), 2)
    assert_true(listed[0] == RecordDefinition.Ended0)
    assert_true(listed[1] == RecordDefinition.Survivor)
    assert_equal(listed[0].label(), "ended0")
    assert_equal(listed[1].label(), "survivor")


def main() raises:
    test_an_empty_curve_selection_books_every_host()
    test_a_named_curve_selection_books_only_its_members()
    test_an_empty_memory_selection_books_every_host()
    test_a_named_memory_selection_books_only_its_members()
    test_the_named_memory_hosts_are_sorted_and_each_once()
    test_all_record_resources_are_cpu_then_memory()
    test_all_record_definitions_are_ended0_then_survivor()
    print("test_curves: PASS")
