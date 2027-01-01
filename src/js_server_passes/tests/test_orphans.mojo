# =============================================================================
# test_orphans.mojo: the orphans of a host and the guard, on the job tables
# alone: what `held` keeps of a listing and `judge` decides from it, at each
# boundary of the guard and of the bound.
#
# The port of crates/js-lease-server/src/orphans_tests.rs: the tests
# the_row_keeps_each_running_unknown_job_with_the_time_it_was_first_listed,
# more_than_half_of_a_listing_unknown_stops_nothing_but_an_operators_end and
# only_the_orphan_listed_longest_is_ended_and_only_once_past_the_bound.
#
# Differences from the Rust tests: the job tables are a `js_jobs_suite` rig
# on a manual clock; a time is a `StoreTime` of nanoseconds and the bound is
# `JobLimits.orphan_after_ns`; the counts of the orphans found and of the
# guard are the `OrphanTold` records of a `PassMetrics`, oldest first, where
# Rust's sink pushes the texts `found <host> <n>` and `guarded <host>`.
#
# Catches: an orphan whose age starts again at every beat (it would never reach
# its bound), an ended job kept as an orphan (its host would never be clean),
# and a clock read on every beat; a guard that trips on a host with one unknown
# job among its own, one that never trips, and one that holds an operator's
# end; a whole host's orphans ended in one beat, an orphan ended early, one
# never ended, and a bound that bypasses the guard.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Orphan
from js_jobs._ordered import OrderedMap
from js_state import StoreTime
from js_types import HostId
from js_wire import StopReason

from js_server_passes import JobLimits, OrphanTold, PassMetrics
from js_server_passes.orphans import Judged, Listing, held, judge
from js_server_passes.testing import secs, tables

comptime _HOUR_NS: UInt64 = 3_600_000_000_000


def _host() raises -> HostId:
    return HostId.new("host-a")


def _at(seconds: UInt64) -> StoreTime:
    """The store's clock `seconds` seconds from its origin."""
    return StoreTime(secs(seconds))


def _orphan(seconds: UInt64, end_asked: Bool) -> Orphan:
    return Orphan(first_seen=_at(seconds), end_asked=end_asked)


def _put(mut orphans: OrderedMap[String, Orphan], job: String, orphan: Orphan):
    """Adds the orphan `orphan` of `job` to `orphans`."""
    _ = orphans.insert(job.copy(), orphan.copy())


def _list(mut unknown: OrderedMap[String, Bool], job: String, ended: Bool):
    """Adds the listed job `job` to `unknown`, `ended` on the host or not."""
    _ = unknown.insert(job.copy(), ended)


def _stop(mut stops: OrderedMap[String, StopReason], job: String, why: StopReason):
    """Adds the stop of `job` for `why` to `stops`."""
    _ = stops.insert(job.copy(), why)


def _limits() -> JobLimits:
    return JobLimits.default().with_orphan_after(_HOUR_NS)


def _judged(
    metrics: PassMetrics,
    listed: Int,
    var stopped: OrderedMap[String, StopReason],
    now_orphans: OrderedMap[String, Orphan],
    before: OrderedMap[String, Orphan],
    now: Optional[StoreTime],
) raises -> Judged:
    """`judge` of a listing of `listed` jobs with `stopped` stopped for a
    record, over `now_orphans` (the orphans after the listing) and `before`
    (the row's), at `now`."""
    var listing = Listing(listed, stopped^)
    return judge(_host(), metrics, _limits(), listing, now_orphans, before, now)


def _same_orphans(a: OrderedMap[String, Orphan], b: OrderedMap[String, Orphan]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        var other = b.get(a.key_at(i))
        if not other or not (other.value() == a.value_at(i)):
            return False
    return True


def test_the_row_keeps_each_running_unknown_job_with_the_time_it_was_first_listed() raises:
    var r = tables()
    r.clock.advance_ns(secs(500))
    r.store[].fail_clock(True)
    var ended_only = OrderedMap[String, Bool]()
    _list(ended_only, "done", True)
    var none = held(r.jobs, OrderedMap[String, Orphan](), ended_only)
    assert_equal(len(none.orphans), 0)
    assert_false(Bool(none.at))
    var new_only = OrderedMap[String, Bool]()
    _list(new_only, "new", False)
    var failed = False
    try:
        _ = held(r.jobs, OrderedMap[String, Orphan](), new_only)
    except e:
        failed = e.is_store()
    assert_true(failed)
    r.store[].fail_clock(False)

    var before = OrderedMap[String, Orphan]()
    _put(before, "kept", _orphan(100, True))
    _put(before, "ended-now", _orphan(100, False))
    _put(before, "gone", _orphan(100, False))
    var listed = OrderedMap[String, Bool]()
    _list(listed, "kept", False)
    _list(listed, "ended-now", True)
    _list(listed, "new", False)
    var now = StoreTime(r.clock.now_ns())
    var kept = held(r.jobs, before, listed)
    assert_true(Bool(kept.at))
    assert_equal(kept.at.value(), now)
    var expected = OrderedMap[String, Orphan]()
    _put(expected, "kept", _orphan(100, True))
    _put(expected, "new", Orphan(first_seen=now, end_asked=False))
    assert_true(_same_orphans(kept.orphans, expected))


def test_more_than_half_of_a_listing_unknown_stops_nothing_but_an_operators_end() raises:
    var metrics = PassMetrics()
    var none = OrderedMap[String, Orphan]()
    var two = OrderedMap[String, Orphan]()
    _put(two, "o1", _orphan(0, False))
    _put(two, "o2", _orphan(0, True))
    var cancelled = OrderedMap[String, StopReason]()
    _stop(cancelled, "c1", StopReason.Cancelled)
    _stop(cancelled, "e1", StopReason.Ended)
    var only_cancelled = OrderedMap[String, StopReason]()
    _stop(only_cancelled, "c1", StopReason.Cancelled)

    var half = _judged(metrics, 4, cancelled.copy(), two, two, Optional[StoreTime](_at(1)))
    assert_false(half.guarded)
    var every = OrderedMap[String, StopReason]()
    _stop(every, "c1", StopReason.Cancelled)
    _stop(every, "e1", StopReason.Ended)
    _stop(every, "o2", StopReason.Operator)
    assert_true(half.same_as(Judged(every^, False)))
    assert_equal(len(metrics.take_orphans()), 0)

    var more = _judged(metrics, 3, only_cancelled^, two, none, Optional[StoreTime](_at(1)))
    assert_true(more.guarded)
    var operator = OrderedMap[String, StopReason]()
    _stop(operator, "o2", StopReason.Operator)
    assert_true(more.same_as(Judged(operator^, True)))
    var told = metrics.take_orphans()
    assert_equal(len(told), 2)
    assert_true(told[0] == OrphanTold(_host(), False, 2))
    assert_true(told[1] == OrphanTold(_host(), True, 0))

    var one = OrderedMap[String, Orphan]()
    _put(one, "o1", _orphan(0, False))
    var alone = _judged(
        metrics, 1, OrderedMap[String, StopReason](), one, one,
        Optional[StoreTime](_at(1)),
    )
    assert_true(alone.same_as(Judged(OrderedMap[String, StopReason](), True)))
    var guarded = metrics.take_orphans()
    assert_equal(len(guarded), 1)
    assert_true(guarded[0] == OrphanTold(_host(), True, 0))

    var nothing = _judged(
        metrics, 2, OrderedMap[String, StopReason](), none, none, Optional[StoreTime]()
    )
    assert_true(nothing.same_as(Judged()))
    assert_equal(len(metrics.take_orphans()), 0)


def test_only_the_orphan_listed_longest_is_ended_and_only_once_past_the_bound() raises:
    var metrics = PassMetrics()
    var three = OrderedMap[String, Orphan]()
    _put(three, "o-b", _orphan(10, False))
    _put(three, "o-a", _orphan(10, False))
    _put(three, "o-c", _orphan(20, False))
    var empty = OrderedMap[String, StopReason]()
    var early = _judged(
        metrics, 7, empty.copy(), three, three, Optional[StoreTime](_at(10 + 3599))
    )
    assert_equal(len(early.stops), 0)
    var expired = OrderedMap[String, StopReason]()
    _stop(expired, "o-a", StopReason.OrphanExpired)
    var due = _judged(
        metrics, 7, empty.copy(), three, three, Optional[StoreTime](_at(10 + 3600))
    )
    assert_true(due.same_as(Judged(expired.copy(), False)))
    var later = _judged(
        metrics, 7, empty.copy(), three, three, Optional[StoreTime](_at(20 + 7200))
    )
    assert_true(later.same_as(Judged(expired^, False)))

    var asked = OrderedMap[String, Orphan]()
    _put(asked, "o-a", _orphan(10, True))
    _put(asked, "o-b", _orphan(10, False))
    var past = _judged(
        metrics, 4, empty.copy(), asked, asked, Optional[StoreTime](_at(10 + 3600))
    )
    var both = OrderedMap[String, StopReason]()
    _stop(both, "o-a", StopReason.Operator)
    _stop(both, "o-b", StopReason.OrphanExpired)
    assert_true(past.same_as(Judged(both^, False)))

    var guarded = _judged(
        metrics, 5, empty^, three, three, Optional[StoreTime](_at(20 + 7200))
    )
    assert_true(guarded.guarded)
    assert_equal(len(guarded.stops), 0)


def main() raises:
    test_the_row_keeps_each_running_unknown_job_with_the_time_it_was_first_listed()
    test_more_than_half_of_a_listing_unknown_stops_nothing_but_an_operators_end()
    test_only_the_orphan_listed_longest_is_ended_and_only_once_past_the_bound()
    print("test_orphans: PASS")
