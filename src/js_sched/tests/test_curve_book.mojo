# =============================================================================
# test_curve_book.mojo: `CurveBook`, the curves and wall-minute P90s a
# scheduler admits by.
#
# The behaviour of the `Curves` fake of crates/js-sched/tests/load_curves/mod.rs
# (the one the Rust profile tests fill and change while a scheduler runs): a
# curve and a life by key, the same curve and life for every key, a key's own
# beating the one for every key, `remove`, and `NoCurves` as the empty book.
# `scorer_of` of `scorer` is tested here too, as it is a one-line forward of
# the scheduler's settings.
#
# Catches: a key that answers another's curve; a key's own curve or life lost
# to the one for every key; a removed curve that still answers; a book that
# is not a `CurveSource` (admission reads it through the trait); a curve set a
# second time that keeps the first.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.curve_book import CurveBook
from js_sched.scorer import scorer_of
from js_types.sched import WorkKey
from js_types.sched.usage import Curve, CurveSource, MinutePoint


def _key(name: String) -> WorkKey:
    return WorkKey.new("main", name)


def _curve(cores: UInt32, runs: UInt16) raises -> Curve:
    var points = List[MinutePoint]()
    points.append(MinutePoint(cores_milli=cores, working_set_bytes=UInt64(cores) << 10))
    points.append(MinutePoint(cores_milli=cores + 1, working_set_bytes=UInt64(cores) << 11))
    return Curve.new(points^, runs)


def _curve_of[S: CurveSource](source: S, key: WorkKey) -> Optional[Curve]:
    return source.curve(key)


def _life_of[S: CurveSource](source: S, key: WorkKey) -> Optional[UInt32]:
    return source.wall_minutes_p90(key)


def test_an_empty_book_knows_no_curve_and_no_life() raises:
    var book = CurveBook()
    assert_false(Bool(_curve_of(book, _key("a"))))
    assert_false(Bool(_life_of(book, _key("a"))))


def test_a_curve_and_a_life_answer_for_their_key_only() raises:
    var book = CurveBook()
    book.set_curve(_key("a"), _curve(100, 5))
    book.set_life(_key("a"), 12)
    assert_true(_curve_of(book, _key("a")).value() == _curve(100, 5))
    assert_equal(_life_of(book, _key("a")).value(), UInt32(12))
    assert_false(Bool(_curve_of(book, _key("b"))))
    assert_false(Bool(_life_of(book, _key("b"))))
    assert_false(Bool(_curve_of(book, WorkKey.new("other", "a"))))


def test_setting_a_curve_again_replaces_it_and_a_key_may_be_removed() raises:
    var book = CurveBook()
    book.set_curve(_key("a"), _curve(100, 5))
    book.set_curve(_key("a"), _curve(200, 6))
    assert_true(_curve_of(book, _key("a")).value() == _curve(200, 6))
    assert_true(book.remove_curve(_key("a")))
    assert_false(Bool(_curve_of(book, _key("a"))))
    assert_false(book.remove_curve(_key("a")))
    book.set_life(_key("a"), 3)
    book.set_life(_key("a"), 4)
    assert_equal(_life_of(book, _key("a")).value(), UInt32(4))


def test_the_curve_and_life_of_every_key_answer_where_a_key_has_none() raises:
    var book = CurveBook()
    book.set_all(_curve(300, 7))
    book.set_life_all(20)
    assert_true(_curve_of(book, _key("x")).value() == _curve(300, 7))
    assert_equal(_life_of(book, _key("x")).value(), UInt32(20))

    book.set_curve(_key("a"), _curve(100, 5))
    book.set_life(_key("a"), 12)
    assert_true(_curve_of(book, _key("a")).value() == _curve(100, 5))
    assert_equal(_life_of(book, _key("a")).value(), UInt32(12))
    assert_true(_curve_of(book, _key("x")).value() == _curve(300, 7))

    assert_true(book.remove_curve(_key("a")))
    assert_true(_curve_of(book, _key("a")).value() == _curve(300, 7))
    assert_equal(_life_of(book, _key("a")).value(), UInt32(12))


def test_a_book_is_copied_with_its_curves() raises:
    var book = CurveBook()
    book.set_curve(_key("a"), _curve(100, 5))
    var copy = book.copy()
    book.set_curve(_key("a"), _curve(200, 6))
    assert_true(_curve_of(copy, _key("a")).value() == _curve(100, 5))


def test_scorer_of_builds_a_scorer_that_has_made_no_evaluation() raises:
    var scorer = scorer_of(LoadConfig())
    assert_equal(scorer.evaluations(), UInt64(0))


def main() raises:
    test_an_empty_book_knows_no_curve_and_no_life()
    test_a_curve_and_a_life_answer_for_their_key_only()
    test_setting_a_curve_again_replaces_it_and_a_key_may_be_removed()
    test_the_curve_and_life_of_every_key_answer_where_a_key_has_none()
    test_a_book_is_copied_with_its_curves()
    test_scorer_of_builds_a_scorer_that_has_made_no_evaluation()
    print("test_curve_book: PASS")
