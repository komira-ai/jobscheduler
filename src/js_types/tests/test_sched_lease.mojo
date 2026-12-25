# =============================================================================
# test_sched_lease.mojo: the scheduler's LeaseId (ordering, text form,
# conversions to and from the root LeaseId) and LeaseKind (names, drivers).
#
# Ports the tests of crates/js-types/src/sched/lease.rs and the test
# `the_module_and_the_root_each_have_their_own_lease_id` of
# crates/js-types/src/sched.rs. The Rust `From` conversions are the methods
# `LeaseId.from_root` and `LeaseId.to_root`; the Rust `TypeId` comparison has
# no Mojo form, so the two types are shown apart by their text forms and by
# the fact that this file names both.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_types import LeaseId as RootLeaseId
from js_types.sched import LeaseId, LeaseKind

comptime MAX = UInt64.MAX


def _sorted(var ids: List[LeaseId]) -> List[LeaseId]:
    """Insertion sort by the type's own order."""
    for i in range(1, len(ids)):
        var j = i
        while j > 0 and ids[j] < ids[j - 1]:
            var held = ids[j]
            ids[j] = ids[j - 1]
            ids[j - 1] = held
            j -= 1
    return ids^


def _kinds() -> List[LeaseKind]:
    var out = List[LeaseKind]()
    out.append(LeaseKind.Action)
    out.append(LeaseKind.WholeMachine)
    out.append(LeaseKind.Vm)
    return out^


def _has(names: List[String], name: String) -> Bool:
    for n in names:
        if n == name:
            return True
    return False


def test_the_two_lease_ids_convert_both_ways_without_loss() raises:
    var cases = List[Tuple[UInt64, UInt64]]()
    cases.append((UInt64(0), UInt64(0)))
    cases.append((UInt64(3), UInt64(9)))
    cases.append((MAX, MAX))
    cases.append((UInt64(0), MAX))
    cases.append((MAX, UInt64(0)))
    for c in cases:
        var term = c[0]
        var seq = c[1]
        var sched = LeaseId.new(term, seq)
        var root = sched.to_root()
        assert_equal(root.term(), term)
        assert_equal(root.sequence(), seq)
        assert_true(LeaseId.from_root(root) == sched)
        assert_true(RootLeaseId.new(term, seq) == root)
    var sched = LeaseId.new(3, 9)
    assert_equal(String(sched), "3.9")
    assert_equal(String(sched.to_root()), "3-9")


def test_orders_by_term_then_seq() raises:
    var old_leader = LeaseId.new(1, 900)
    var new_leader = LeaseId.new(2, 1)
    assert_true(old_leader < new_leader)
    assert_true(LeaseId.new(2, 1) < LeaseId.new(2, 2))
    assert_true(LeaseId.new(3, 4) == LeaseId.new(3, 4))

    var ids = List[LeaseId]()
    ids.append(LeaseId.new(2, 1))
    ids.append(LeaseId.new(1, 7))
    ids.append(LeaseId.new(2, 0))
    ids.append(LeaseId.new(1, 9))
    var got = _sorted(ids^)
    var want_t: List[UInt64] = [1, 1, 2, 2]
    var want_s: List[UInt64] = [7, 9, 0, 1]
    assert_equal(len(got), 4)
    for i in range(4):
        assert_true(got[i] == LeaseId.new(want_t[i], want_s[i]))


def test_kinds_name_and_drivers() raises:
    for kind in _kinds():
        var back = LeaseKind.from_name(kind.name())
        assert_true(Bool(back))
        assert_true(back.value() == kind)
    assert_false(Bool(LeaseKind.from_name("whole-machine")))
    assert_true(LeaseKind.default() == LeaseKind.Action)
    assert_equal(String(LeaseKind.WholeMachine), "whole_machine")
    var action_drivers: List[String] = ["container", "native", "fake", "local"]
    for driver in action_drivers:
        assert_true(LeaseKind.Action.served_by(driver))
        assert_false(LeaseKind.WholeMachine.served_by(driver))
        assert_false(LeaseKind.Vm.served_by(driver))
    assert_true(LeaseKind.WholeMachine.served_by("native-whole-machine"))
    assert_false(LeaseKind.Action.served_by("native-whole-machine"))
    assert_true(LeaseKind.Vm.served_by("vm"))
    assert_false(LeaseKind.Action.served_by("vm"))


def test_displays_term_dot_seq() raises:
    assert_equal(String(LeaseId.new(7, 42)), "7.42")


def test_the_module_and_the_root_each_have_their_own_lease_id() raises:
    var here: LeaseId = LeaseId.new(1, 7)
    assert_equal(String(here), "1.7")
    # The root's id, built from the same numbers, prints another way.
    var root: RootLeaseId = RootLeaseId.new(1, 7)
    assert_equal(String(root), "1-7")
    assert_equal(here.term, root.term())
    assert_equal(here.seq, root.sequence())


def test_a_lease_id_keeps_its_public_fields() raises:
    var id = LeaseId(term=4, seq=5)
    assert_equal(id.term, UInt64(4))
    assert_equal(id.seq, UInt64(5))
    assert_true(id == LeaseId.new(4, 5))
    assert_true(id != LeaseId.new(5, 4))


def test_the_ends_of_the_order() raises:
    assert_true(LeaseId.new(0, MAX) < LeaseId.new(1, 0))
    assert_true(LeaseId.new(MAX, 0) > LeaseId.new(MAX - 1, MAX))
    assert_true(LeaseId.new(0, 0) <= LeaseId.new(0, 0))
    assert_true(LeaseId.new(MAX, MAX) >= LeaseId.new(MAX, MAX))
    assert_equal(String(LeaseId.new(MAX, MAX)), "18446744073709551615.18446744073709551615")


def test_each_kind_has_its_name_and_text_form() raises:
    assert_equal(String(LeaseKind.Action.name()), "action")
    assert_equal(String(LeaseKind.WholeMachine.name()), "whole_machine")
    assert_equal(String(LeaseKind.Vm.name()), "vm")
    assert_equal(String(LeaseKind.Action), "action")
    assert_equal(String(LeaseKind.Vm), "vm")


def test_kinds_are_distinct_and_ordered_as_declared() raises:
    assert_true(LeaseKind.Action != LeaseKind.WholeMachine)
    assert_true(LeaseKind.WholeMachine != LeaseKind.Vm)
    assert_true(LeaseKind.Action == LeaseKind.Action)
    assert_true(LeaseKind.Action < LeaseKind.WholeMachine)
    assert_true(LeaseKind.WholeMachine < LeaseKind.Vm)


def test_from_name_refuses_every_other_spelling() raises:
    var bad: List[String] = ["", "Action", "ACTION", "whole", "Vm", " vm", "vm "]
    for name in bad:
        assert_false(Bool(LeaseKind.from_name(name)), name)


def test_each_kind_lists_its_drivers() raises:
    var action = LeaseKind.Action.drivers()
    assert_equal(len(action), 4)
    assert_true(_has(action, "container"))
    assert_true(_has(action, "native"))
    assert_true(_has(action, "fake"))
    assert_true(_has(action, "local"))
    var whole = LeaseKind.WholeMachine.drivers()
    assert_equal(len(whole), 1)
    assert_equal(whole[0], "native-whole-machine")
    var vm = LeaseKind.Vm.drivers()
    assert_equal(len(vm), 1)
    assert_equal(vm[0], "vm")


def test_a_driver_that_no_kind_lists_serves_none() raises:
    for kind in _kinds():
        assert_false(kind.served_by("unknown"))
        assert_false(kind.served_by(""))
        assert_false(kind.served_by("Container"))


def test_every_kind_compares_both_ways() raises:
    assert_true(LeaseKind.Vm > LeaseKind.Action)
    assert_true(LeaseKind.Vm >= LeaseKind.Vm)
    assert_true(LeaseKind.Action <= LeaseKind.Action)
    assert_true(LeaseKind.Action <= LeaseKind.Vm)
    assert_false(LeaseKind.Action >= LeaseKind.Vm)
    assert_equal(len(LeaseKind.all()), 3)


def main() raises:
    test_the_two_lease_ids_convert_both_ways_without_loss()
    test_orders_by_term_then_seq()
    test_kinds_name_and_drivers()
    test_displays_term_dot_seq()
    test_the_module_and_the_root_each_have_their_own_lease_id()
    test_a_lease_id_keeps_its_public_fields()
    test_the_ends_of_the_order()
    test_each_kind_has_its_name_and_text_form()
    test_kinds_are_distinct_and_ordered_as_declared()
    test_from_name_refuses_every_other_spelling()
    test_each_kind_lists_its_drivers()
    test_a_driver_that_no_kind_lists_serves_none()
    test_every_kind_compares_both_ways()
    print("test_sched_lease: PASS")
