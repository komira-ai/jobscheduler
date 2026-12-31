# =============================================================================
# test_whole_node_estimates.mojo: the estimate feed of the drain cost: a lease
# whose key has a P90 of wall minutes is costed to end that long after it
# started, cut to its max-wall bound, so the worker held for a whole-machine
# request is the one that empties first by estimate. Every time is farm time fed
# to the scheduler.
#
# The port of crates/js-sched/tests/whole_node_estimates.rs: the tests
# `a_short_estimate_makes_the_worker_cheaper_than_a_shorter_bound`,
# `a_key_with_no_p90_is_costed_at_its_bound`,
# `the_estimate_counts_from_the_start_of_the_lease`,
# `an_estimate_beyond_the_bound_is_cut_to_the_bound`,
# `with_no_curves_the_bounds_decide`,
# `a_lease_past_its_bound_does_not_make_its_worker_the_cheapest`,
# `a_lease_past_its_bound_reads_as_ending_a_minute_from_now`,
# `a_lease_at_its_bound_now_reads_as_ending_a_minute_from_now`,
# `a_lease_past_its_estimate_reads_as_ending_a_minute_from_now` and
# `a_lease_with_no_bound_past_its_estimate_reads_as_ending_a_minute_from_now`.
#
# Differences from the Rust tests: the estimates are a `CurveBook` with a life
# per key (`set_life`), where Rust implements `CurveSource` on a list of keys;
# the scheduler without curves is the one never given a book.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.curve_book import CurveBook
from js_sched.scheduler.core import Scheduler, with_curves, with_load_config, with_whole_node
from js_sched.scheduler.whole_api import whole_mark
from js_sched.testing_whole import Farm, booked, request, secs, t, w
from js_types.sched import LeaseKind, OperationId
from js_whole import WholeNodeConfig


def _lives(n: UInt8, minutes: UInt32) -> CurveBook:
    """P90 wall minutes for the key of the `n`th action the rig submits."""
    var book = CurveBook()
    book.set_life(request(n, LeaseKind.Action).key.copy(), minutes)
    return book^


def _farm(var lives: Optional[CurveBook]) -> Farm:
    var whole = WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4)))
    whole.max_draining = 4
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_whole_node(s, whole^)
    if lives:
        with_curves(s, lives.take())
    return Farm(s^)


def _held(f: Farm, whole: OperationId, name: String) -> Bool:
    var held = f.held_for(whole)
    return Bool(held) and held.value() == w(name)


def test_a_short_estimate_makes_the_worker_cheaper_than_a_shorter_bound() raises:
    var f = _farm(Optional[CurveBook](_lives(1, 1)))
    f.worker("a")
    _ = f.lease_on("a", secs(600))
    f.worker("b")
    _ = f.lease_on("b", secs(300))
    var whole = f.whole()
    assert_true(_held(f, whole, "a"))


def test_a_key_with_no_p90_is_costed_at_its_bound() raises:
    var f = _farm(Optional[CurveBook](_lives(3, 1)))
    f.worker("a")
    _ = f.lease_on("a", secs(600))
    f.worker("b")
    _ = f.lease_on("b", secs(300))
    var whole = f.whole()
    assert_true(_held(f, whole, "b"))


def test_the_estimate_counts_from_the_start_of_the_lease() raises:
    var f = _farm(Optional[CurveBook](_lives(1, 3)))
    f.worker("a")
    _ = f.lease_on("a", secs(900))
    f.worker("b")
    _ = f.lease_on("b", secs(250))
    f.at(120_000)
    f.beat()
    var whole = f.whole()
    assert_true(_held(f, whole, "a"))


def test_an_estimate_beyond_the_bound_is_cut_to_the_bound() raises:
    var f = _farm(Optional[CurveBook](_lives(1, 600)))
    f.worker("a")
    _ = f.lease_on("a", secs(300))
    f.worker("b")
    _ = f.lease_on("b", secs(400))
    var whole = f.whole()
    assert_true(_held(f, whole, "a"))


def test_with_no_curves_the_bounds_decide() raises:
    var f = _farm(Optional[CurveBook]())
    f.worker("a")
    _ = f.lease_on("a", secs(600))
    f.worker("b")
    _ = f.lease_on("b", secs(300))
    var whole = f.whole()
    assert_true(_held(f, whole, "b"))


struct _Late(Movable):
    var f: Farm
    var whole: OperationId

    def __init__(out self, var f: Farm, whole: OperationId):
        self.f = f^
        self.whole = whole


def _late_a_against_b(b_wall: UInt64) raises -> _Late:
    """`a` holds a lease of 60 s, past its bound at 100 s; `b` then takes a lease
    of `b_wall` seconds, and a whole-machine request arrives: the farm and the
    request."""
    var f = _farm(Optional[CurveBook]())
    f.worker("a")
    _ = f.lease_on("a", secs(60))
    f.worker("b")
    assert_equal(len(f.advance(100_000)), 0)
    _ = f.lease_on("b", secs(b_wall))
    var whole = f.whole()
    return _Late(f^, whole)


def test_a_lease_past_its_bound_does_not_make_its_worker_the_cheapest() raises:
    var late = _late_a_against_b(30)
    assert_true(_held(late.f, late.whole, "b"))


def test_a_lease_past_its_bound_reads_as_ending_a_minute_from_now() raises:
    var first = _late_a_against_b(59)
    assert_true(_held(first.f, first.whole, "b"))
    var second = _late_a_against_b(60)
    assert_true(_held(second.f, second.whole, "a"))
    var mark = whole_mark(second.f.s, second.whole).value().copy()
    assert_true(mark.tail_end.value() == t(160_000))


def test_a_lease_at_its_bound_now_reads_as_ending_a_minute_from_now() raises:
    var f = _farm(Optional[CurveBook]())
    f.worker("a")
    _ = f.lease_on("a", secs(100))
    f.worker("b")
    assert_equal(len(f.advance(100_000)), 0)
    _ = f.lease_on("b", secs(59))
    var whole = f.whole()
    assert_true(_held(f, whole, "b"))


def test_a_lease_past_its_estimate_reads_as_ending_a_minute_from_now() raises:
    var f = _farm(Optional[CurveBook](_lives(1, 1)))
    f.worker("a")
    _ = f.lease_on("a", secs(900))
    f.worker("b")
    assert_equal(len(f.advance(120_000)), 0)
    _ = f.lease_on("b", secs(30))
    var whole = f.whole()
    assert_true(_held(f, whole, "b"))


def test_a_lease_with_no_bound_past_its_estimate_reads_as_ending_a_minute_from_now() raises:
    var f = _farm(Optional[CurveBook](_lives(1, 1)))
    f.worker("a")
    _ = f.place_on("a", Optional[UInt64]())
    f.worker("b")
    assert_equal(len(f.advance(120_000)), 0)
    _ = f.lease_on("b", secs(30))
    var whole = f.whole()
    assert_true(_held(f, whole, "b"))


def main() raises:
    test_a_short_estimate_makes_the_worker_cheaper_than_a_shorter_bound()
    test_a_key_with_no_p90_is_costed_at_its_bound()
    test_the_estimate_counts_from_the_start_of_the_lease()
    test_an_estimate_beyond_the_bound_is_cut_to_the_bound()
    test_with_no_curves_the_bounds_decide()
    test_a_lease_past_its_bound_does_not_make_its_worker_the_cheapest()
    test_a_lease_past_its_bound_reads_as_ending_a_minute_from_now()
    test_a_lease_at_its_bound_now_reads_as_ending_a_minute_from_now()
    test_a_lease_past_its_estimate_reads_as_ending_a_minute_from_now()
    test_a_lease_with_no_bound_past_its_estimate_reads_as_ending_a_minute_from_now()
    print("test_whole_node_estimates: PASS")
