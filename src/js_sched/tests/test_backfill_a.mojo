# =============================================================================
# test_backfill_a.mojo: backfill on a held worker (`with_backfill`), the first
# half: an operation after a whole-machine request in queue order is placed on
# the worker the request holds only if it ends, with a minute to spare, by the
# end of that worker's tail as the hold took it, and the request starts when the
# tail ends. Every time is farm time fed to the scheduler; an operation's end is
# its max wall time, the bound an executor enforces.
#
# The port of the first twelve tests of crates/js-sched/tests/backfill.rs:
# `a_job_ending_inside_the_tail_backfills_and_one_ending_after_does_not`,
# `a_job_fits_up_to_the_tail_end_less_a_minute_and_not_a_millisecond_more`,
# `the_whole_machine_request_starts_when_the_tail_it_held_by_ends`,
# `with_bounds_not_enforced_nothing_backfills`,
# `a_bound_above_the_ceiling_or_none_never_backfills`,
# `a_worker_with_a_lease_of_unknown_end_takes_no_backfill`,
# `an_overdue_lease_admits_no_backfill_and_the_request_waits_for_it`,
# `a_hold_made_on_an_overdue_worker_admits_no_backfill`,
# `work_ahead_of_the_request_in_queue_order_is_not_held_to_the_tail`,
# `work_placed_since_the_hold_never_moves_its_start_later`,
# `a_tail_that_ends_sooner_lowers_the_start` and
# `a_worker_held_for_an_owner_action_takes_backfill_by_its_tail`.
# The rest of the file is in test_backfill_b.mojo.
#
# Differences from the Rust tests: a `Duration` is `UInt64` nanoseconds; the
# rigs are `js_sched.testing_backfill` and `js_sched.testing_whole`; the
# `Vec<(u64, LeaseGrant)>` of running leases is a list of `Ending`.
#
# Catches: a held worker closed to all later work (no backfill), or open to work
# that ends after the tail; the margin left out, or `<` for `<=`; backfill
# delaying the whole-machine request past the tail it held by; backfill with no
# executor that enforces a bound; a bound above the ceiling trusted, the ceiling
# itself refused, a job with no wall time taken to end at once; a held worker
# whose tail is unknown taken as free, or as ending now; an overdue lease read
# as gone; a hold made on an overdue worker given a start of now; the gate
# applied to work ahead of the request, or not to work behind it; the start time
# taken again every round; a start kept when the tail ends sooner; the gate
# written for whole-machine marks alone.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.backfill import Backfill
from js_sched.testing_backfill import (
    Ending,
    advance_none,
    assert_ops,
    enforced,
    farm_with,
    held_on,
    is_on,
    job,
    job_of,
    marked,
    millis_ns,
    secs_opt,
    submit_owner,
    ms_list,
)
from js_sched.testing_whole import secs, w
from js_types.sched import Qos, WorkerId


def _none(got: Optional[WorkerId]) raises:
    assert_true(not got)


def test_a_job_ending_inside_the_tail_backfills_and_one_ending_after_does_not() raises:
    var f = enforced()
    var m = marked(f)
    f.at(10_000)
    f.beat()
    assert_true(is_on(job(f, secs_opt(300)), "a"))
    _none(job(f, secs_opt(600)))
    assert_true(held_on(f, m.whole, "a"))


def test_a_job_fits_up_to_the_tail_end_less_a_minute_and_not_a_millisecond_more() raises:
    var f = enforced()
    _ = marked(f)
    f.at(10_000)
    f.beat()
    _none(job(f, Optional[UInt64](millis_ns(530_001))))
    assert_true(is_on(job(f, secs_opt(530)), "a"))


def test_the_whole_machine_request_starts_when_the_tail_it_held_by_ends() raises:
    var f = enforced()
    var m = marked(f)
    var running = List[Ending]()
    var waiting = List[UInt64]()
    var times = ms_list(100_000, 200_000, 300_000, 400_000, 500_000)
    for at in times:
        var batch = running^
        running = List[Ending]()
        for entry in batch:
            if entry.end <= at:
                advance_none(f, entry.end)
                f.finish(entry.grant)
            else:
                running.append(entry.copy())
        advance_none(f, at)
        var got = job_of(f, Qos.Ci(), secs_opt(120))
        if got.grant:
            assert_true(got.grant.value().worker == w("a"))
            running.append(Ending(at + 120_000, got.grant.value().copy()))
        else:
            waiting.append(at)
    assert_equal(len(running), 1)
    assert_equal(len(waiting), 1)
    assert_equal(waiting[0], UInt64(500_000))
    var last = running.pop()
    advance_none(f, last.end)
    f.finish(last.grant)
    advance_none(f, 599_999)
    f.at(600_000)
    f.finish(m.lease)
    var grants = f.grants()
    assert_ops(grants, m.whole)
    assert_true(grants[0].worker == w("a"))


def test_with_bounds_not_enforced_nothing_backfills() raises:
    var f = farm_with(Optional[Backfill]())
    _ = marked(f)
    f.at(10_000)
    f.beat()
    _none(job(f, secs_opt(1)))
    var g = farm_with(Optional[Backfill](Backfill.default()))
    _ = marked(g)
    g.at(10_000)
    g.beat()
    _none(job(g, secs_opt(1)))


def test_a_bound_above_the_ceiling_or_none_never_backfills() raises:
    var f = farm_with(Optional[Backfill](Backfill.enforced(secs(300))))
    _ = marked(f)
    f.at(10_000)
    f.beat()
    _none(job(f, secs_opt(301)))
    _none(job(f, Optional[UInt64]()))
    assert_true(is_on(job(f, secs_opt(300)), "a"))


def test_a_worker_with_a_lease_of_unknown_end_takes_no_backfill() raises:
    var f = enforced()
    f.worker("a")
    _ = f.place_on("a", Optional[UInt64]())
    var whole = f.whole()
    assert_true(held_on(f, whole, "a"))
    f.at(10_000)
    f.beat()
    _none(job(f, secs_opt(1)))


def test_an_overdue_lease_admits_no_backfill_and_the_request_waits_for_it() raises:
    var f = enforced()
    var m = marked(f)
    advance_none(f, 650_000)
    _none(job(f, secs_opt(1)))
    advance_none(f, 699_000)
    f.at(700_000)
    f.finish(m.lease)
    assert_ops(f.grants(), m.whole)


def test_a_hold_made_on_an_overdue_worker_admits_no_backfill() raises:
    var f = enforced()
    f.worker("a")
    _ = f.lease_on("a", secs(60))
    advance_none(f, 100_000)
    var whole = f.whole()
    assert_true(held_on(f, whole, "a"))
    _none(job(f, secs_opt(1)))


def test_work_ahead_of_the_request_in_queue_order_is_not_held_to_the_tail() raises:
    var f = enforced()
    _ = marked(f)
    f.at(10_000)
    f.beat()
    var ahead = job_of(f, Qos.Interactive(), secs_opt(3_600))
    assert_true(Bool(ahead.grant) and ahead.grant.value().worker == w("a"))
    _none(job(f, secs_opt(3_600)))


def test_work_placed_since_the_hold_never_moves_its_start_later() raises:
    var f = enforced()
    _ = marked(f)
    f.at(10_000)
    f.beat()
    var ahead = job_of(f, Qos.Interactive(), secs_opt(3_600))
    assert_true(Bool(ahead.grant))
    f.at(20_000)
    f.beat()
    _none(job(f, secs_opt(1_000)))
    assert_true(is_on(job(f, secs_opt(500)), "a"))


def test_a_tail_that_ends_sooner_lowers_the_start() raises:
    var f = enforced()
    f.worker("a")
    var long = f.lease_on("a", secs(600))
    _ = f.lease_on("a", secs(300))
    var whole = f.whole()
    assert_true(held_on(f, whole, "a"))
    f.at(50_000)
    f.finish(long)
    assert_equal(len(f.grants()), 0)
    f.at(60_000)
    f.beat()
    _none(job(f, secs_opt(400)))
    assert_true(is_on(job(f, secs_opt(100)), "a"))


def test_a_worker_held_for_an_owner_action_takes_backfill_by_its_tail() raises:
    var f = enforced()
    f.worker("a")
    _ = f.lease_on("a", secs(600))
    var owner = submit_owner(f)
    assert_equal(len(f.grants()), 0)
    assert_true(held_on(f, owner, "a"))
    f.at(10_000)
    f.beat()
    assert_true(is_on(job(f, secs_opt(300)), "a"))
    _none(job(f, secs_opt(600)))


def main() raises:
    test_a_job_ending_inside_the_tail_backfills_and_one_ending_after_does_not()
    test_a_job_fits_up_to_the_tail_end_less_a_minute_and_not_a_millisecond_more()
    test_the_whole_machine_request_starts_when_the_tail_it_held_by_ends()
    test_with_bounds_not_enforced_nothing_backfills()
    test_a_bound_above_the_ceiling_or_none_never_backfills()
    test_a_worker_with_a_lease_of_unknown_end_takes_no_backfill()
    test_an_overdue_lease_admits_no_backfill_and_the_request_waits_for_it()
    test_a_hold_made_on_an_overdue_worker_admits_no_backfill()
    test_work_ahead_of_the_request_in_queue_order_is_not_held_to_the_tail()
    test_work_placed_since_the_hold_never_moves_its_start_later()
    test_a_tail_that_ends_sooner_lowers_the_start()
    test_a_worker_held_for_an_owner_action_takes_backfill_by_its_tail()
    print("test_backfill_a: PASS")
