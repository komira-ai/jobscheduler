# =============================================================================
# test_cordon.mojo: the rule of a host's cordon and of who holds it:
# `Asker`, `Cordon`, `Cordoning`, `Uncordoning`, `cordon` and `uncordon`.
#
# The ported cases of every test of crates/js-types/src/cordon.rs
# (`with_no_cordon_in_force_every_asker_places_one` through
# `a_holder_is_an_id`), with the writing of a cordon's holder, a cordon whose
# time is another type than `UInt64`, and the boundaries of equal times.
# The generic `Cordon[T]` is instantiated with `UInt64`, as the Rust tests do.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import CordonHolder
from js_types.cordon import (
    Asker,
    Cordon,
    Cordoning,
    Uncordoning,
    cordon,
    uncordon,
)


def _holder(name: String) raises -> CordonHolder:
    return CordonHolder.new(name)


def _held(until: UInt64, by: String) raises -> Cordon[UInt64]:
    """A cordon until `until` held by the holder `by`."""
    return Cordon[UInt64](until=until, holder=Optional[CordonHolder](_holder(by)))


def _unheld(until: UInt64) -> Cordon[UInt64]:
    """A cordon until `until` that names no holder."""
    return Cordon[UInt64](until=until, holder=None)


def _cordoning(
    var c: Cordon[UInt64], already: Bool, held_by_other: Bool
) -> Cordoning[UInt64]:
    return Cordoning[UInt64](
        cordon=c^, already=already, held_by_other=held_by_other
    )


def _lift(lifted: Bool, held_by_other: Bool) -> Uncordoning:
    return Uncordoning(lifted=lifted, held_by_other=held_by_other)


def _in_force(c: Cordon[UInt64]) -> Optional[Cordon[UInt64]]:
    return Optional[Cordon[UInt64]](c.copy())


def test_with_no_cordon_in_force_every_asker_places_one() raises:
    assert_true(
        cordon[UInt64](None, 10, Asker.Unnamed())
        == _cordoning(_unheld(10), False, False)
    )
    var by = Asker.Holder(_holder("run-a"))
    assert_true(
        cordon[UInt64](None, 10, by) == _cordoning(_held(10, "run-a"), False, False)
    )
    var take = Asker.TakeOver(_holder("run-a"))
    assert_true(
        cordon[UInt64](None, 10, take)
        == _cordoning(_held(10, "run-a"), False, False)
    )


def test_the_holder_renews_its_cordon_and_never_shortens_it() raises:
    var by = Asker.Holder(_holder("run-a"))
    var longer = cordon(_in_force(_held(10, "run-a")), 20, by)
    assert_true(longer == _cordoning(_held(20, "run-a"), True, False))
    var shorter = cordon(_in_force(_held(30, "run-a")), 20, by)
    assert_true(shorter.cordon == _held(30, "run-a"))


def test_another_holders_cordon_is_left_as_it_is() raises:
    var by = Asker.Holder(_holder("run-b"))
    var found = List[Cordon[UInt64]]()
    found.append(_held(10, "run-a"))
    found.append(_unheld(10))
    for one in found:
        assert_true(
            cordon(_in_force(one), 50, by) == _cordoning(one.copy(), True, True)
        )


def test_an_unnamed_request_extends_any_cordon_and_unnames_what_it_extends() raises:
    var extended = cordon(_in_force(_held(10, "run-a")), 20, Asker.Unnamed())
    assert_true(extended == _cordoning(_unheld(20), True, False))
    var within = cordon(_in_force(_held(30, "run-a")), 20, Asker.Unnamed())
    assert_true(within.cordon == _held(30, "run-a"))
    var same = cordon(_in_force(_held(20, "run-a")), 20, Asker.Unnamed())
    assert_true(same.cordon == _held(20, "run-a"))
    var kept = cordon(_in_force(_unheld(30)), 20, Asker.Unnamed())
    assert_true(kept.cordon == _unheld(30))


def test_a_take_over_makes_the_cordon_the_askers() raises:
    var by = Asker.TakeOver(_holder("run-b"))
    var taken = cordon(_in_force(_held(10, "run-a")), 20, by)
    assert_true(taken == _cordoning(_held(20, "run-b"), True, False))
    var longer = cordon(_in_force(_unheld(30)), 20, by)
    assert_true(longer.cordon == _held(30, "run-b"))


def test_a_lift_ends_only_the_cordon_it_may() raises:
    var nothing = _lift(False, False)
    var lifted = _lift(True, False)
    var left = _lift(False, True)
    var run_a = _holder("run-a")
    assert_true(
        uncordon[UInt64](None, Optional[CordonHolder](run_a.copy())) == nothing
    )
    assert_true(uncordon[UInt64](None, None) == nothing)
    assert_true(uncordon(_in_force(_held(10, "run-b")), None) == lifted)
    assert_true(
        uncordon(_in_force(_held(10, "run-a")), Optional[CordonHolder](run_a.copy()))
        == lifted
    )
    assert_true(
        uncordon(_in_force(_held(10, "run-b")), Optional[CordonHolder](run_a.copy()))
        == left
    )
    assert_true(
        uncordon(_in_force(_unheld(10)), Optional[CordonHolder](run_a.copy()))
        == left
    )


def test_an_asker_names_its_holder() raises:
    var run_a = _holder("run-a")
    assert_false(Bool(Asker.Unnamed().holder()))
    assert_true(Asker.Holder(run_a.copy()).holder().value() == run_a)
    assert_true(Asker.TakeOver(run_a.copy()).holder().value() == run_a)


def _refusal(text: String) -> String:
    """The message of the refusal `CordonHolder.new(text)` raises; `accepted`
    when it takes the text."""
    try:
        _ = CordonHolder.new(text)
    except e:
        return String(e)
    return String("accepted")


def test_a_holder_is_an_id() raises:
    assert_equal(_holder("cordon-1a2b.x_y").as_str(), "cordon-1a2b.x_y")
    assert_equal(String(_holder("run-a")), "run-a")
    var bad = List[String]()
    bad.append(String(""))
    bad.append(String("Run-A"))
    bad.append(String("a b"))
    bad.append(String("a") * 64)
    for text in bad:
        assert_true(_refusal(text).startswith("cordon holder id "))


def test_a_holder_of_one_and_of_sixty_three_characters_is_an_id() raises:
    assert_equal(_refusal(String("a") * 63), "accepted")
    assert_equal(_refusal("a"), "accepted")
    assert_equal(_refusal(String("a") * 64).startswith("cordon holder id "), True)


def test_each_asker_is_only_itself() raises:
    var a = _holder("run-a")
    assert_true(Asker.Unnamed().is_unnamed())
    assert_false(Asker.Unnamed().is_holder())
    assert_false(Asker.Unnamed().is_take_over())
    assert_true(Asker.Holder(a.copy()).is_holder())
    assert_false(Asker.Holder(a.copy()).is_unnamed())
    assert_false(Asker.Holder(a.copy()).is_take_over())
    assert_true(Asker.TakeOver(a.copy()).is_take_over())
    assert_false(Asker.TakeOver(a.copy()).is_unnamed())
    assert_false(Asker.TakeOver(a.copy()).is_holder())
    assert_true(Asker.Unnamed() == Asker.Unnamed())
    assert_true(Asker.Holder(a.copy()) == Asker.Holder(a.copy()))
    assert_false(Asker.Holder(a.copy()) == Asker.Holder(_holder("run-b")))
    assert_false(Asker.Holder(a.copy()) == Asker.TakeOver(a.copy()))
    assert_false(Asker.Unnamed() == Asker.Holder(a.copy()))
    assert_true(Asker.TakeOver(a.copy()) == Asker.TakeOver(a.copy()))
    assert_false(Asker.TakeOver(a.copy()) == Asker.TakeOver(_holder("run-b")))


def test_a_cordon_and_its_outcome_compare_by_every_field() raises:
    assert_true(_held(1, "run-a") == _held(1, "run-a"))
    assert_false(_held(1, "run-a") == _held(2, "run-a"))
    assert_false(_held(1, "run-a") == _held(1, "run-b"))
    assert_false(_held(1, "run-a") == _unheld(1))
    assert_false(
        _cordoning(_unheld(1), True, False) == _cordoning(_unheld(1), False, False)
    )
    assert_false(
        _cordoning(_unheld(1), True, False) == _cordoning(_unheld(1), True, True)
    )
    assert_false(
        _cordoning(_unheld(1), True, False) == _cordoning(_unheld(2), True, False)
    )
    assert_false(_lift(True, False) == _lift(False, False))
    assert_false(_lift(True, False) == _lift(True, True))


def test_the_cordon_holds_to_the_later_of_two_times_at_their_edge() raises:
    var by = Asker.Holder(_holder("run-a"))
    var equal = cordon(_in_force(_held(20, "run-a")), 20, by)
    assert_true(equal.cordon == _held(20, "run-a"))
    var one_more = cordon(_in_force(_held(20, "run-a")), 21, by)
    assert_true(one_more.cordon == _held(21, "run-a"))
    var most = UInt64(18446744073709551615)
    var at_most = cordon(_in_force(_held(most, "run-a")), 0, by)
    assert_true(at_most.cordon == _held(most, "run-a"))


def test_a_cordon_may_count_a_time_of_another_type() raises:
    var held = Cordon[Int](until=5, holder=None)
    var outcome = cordon(Optional[Cordon[Int]](held.copy()), 9, Asker.Unnamed())
    assert_equal(outcome.cordon.until, 9)
    assert_true(outcome.already)
    assert_false(Bool(outcome.cordon.holder))
    var lifted = uncordon(Optional[Cordon[Int]](held^), None)
    assert_true(lifted.lifted)
    assert_false(lifted.held_by_other)


def main() raises:
    test_with_no_cordon_in_force_every_asker_places_one()
    test_the_holder_renews_its_cordon_and_never_shortens_it()
    test_another_holders_cordon_is_left_as_it_is()
    test_an_unnamed_request_extends_any_cordon_and_unnames_what_it_extends()
    test_a_take_over_makes_the_cordon_the_askers()
    test_a_lift_ends_only_the_cordon_it_may()
    test_an_asker_names_its_holder()
    test_a_holder_is_an_id()
    test_a_holder_of_one_and_of_sixty_three_characters_is_an_id()
    test_each_asker_is_only_itself()
    test_a_cordon_and_its_outcome_compare_by_every_field()
    test_the_cordon_holds_to_the_later_of_two_times_at_their_edge()
    test_a_cordon_may_count_a_time_of_another_type()
    print("test_cordon: PASS")
