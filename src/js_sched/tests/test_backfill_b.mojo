# =============================================================================
# test_backfill_b.mojo: backfill on a held worker (`with_backfill`), the second
# half: workers held outside the scheduler, probes, room and platform, owner
# actions, holds that move, the P90 of a key, and work ahead of a request in
# queue order. Every time is farm time fed to the scheduler.
#
# The port of the last eleven tests of crates/js-sched/tests/backfill.rs:
# `without_whole_node_settings_a_hold_takes_backfill_by_its_tail`,
# `a_worker_held_outside_takes_only_backfill_by_its_start`,
# `a_probe_on_a_worker_held_outside_is_placed_only_as_backfill`,
# `a_job_that_fits_the_tail_still_needs_room_and_a_platform_match`,
# `an_owner_action_starts_at_its_tail_through_a_stream_of_backfill`,
# `a_hold_moves_with_its_start_when_work_ahead_lands_on_its_worker`,
# `a_moved_hold_takes_its_new_workers_start_and_frees_the_old_one`,
# `a_lease_that_outlives_its_p90_stops_backfill_and_the_request_waits_for_it`,
# `backfill_that_outlives_its_p90_admits_no_more_and_the_request_waits_for_it`,
# `older_work_ahead_lands_on_the_held_worker_and_the_request_starts_before_later_work`
# and `a_lower_qos_request_waits_out_a_higher_qos_stream_and_starts_when_it_stops`.
# The first twelve are in test_backfill_a.mojo.
#
# Differences from the Rust tests: a `Duration` is `UInt64` nanoseconds; the
# rigs are `js_sched.testing_backfill` and `js_sched.testing_whole`; the
# `Vec<(u64, LeaseGrant)>` of running leases is a list of `Ending`; the curve
# source `OneP90` is the scheduler's own `CurveBook` with `set_life` for one key
# (it holds no curve, as `OneP90` holds none), and `Curves` with `set_life_all`
# is `CurveBook.set_life_all`; the closures `probe` and `ask` are the functions
# `_probe` and `_ask`.
#
# Catches: a worker held outside the scheduler open to all work, closed to
# backfill, or held by a request of the scheduler; a probe let past the outside
# hold of its worker; a job that fits the tail placed whatever its room or
# platform; an owner action delayed past its start by backfill; a hold kept on
# its worker when work ahead makes that worker the dearer to drain, or a moved
# hold keeping the start of the worker it left; an underestimated tail read as
# still to come or as a free worker; backfill that outlives its estimate let
# more in; a held worker closed to work ahead of its request, the request started
# before that work ends, or work behind it started ahead of it; a queued request
# aged past work of a higher QoS.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.backfill import Backfill
from js_sched.input import Event
from js_sched.scheduler.core import Scheduler, with_load_config
from js_sched.scheduler.gate_ops import reserve_outside, with_backfill
from js_sched.scheduler.view import next_operation
from js_sched.scheduler.whole_api import set_max_wall, whole_mark
from js_sched.testing import needs_os
from js_sched.testing_backfill import (
    Ending,
    advance_none,
    assert_ops,
    enforced,
    farm_of,
    full_on,
    grant_on,
    held_on,
    is_on,
    job,
    job_of,
    marked,
    secs_opt,
    sort_endings,
    submit_owner,
    ms_list,
)
from js_sched.testing_whole import DAY, Farm, GIB, booked, request, secs, t, w
from js_types.sched import FarmTime, LeaseKind, Qos, Resources, WorkerId


def _none(got: Optional[WorkerId]) raises:
    assert_true(not got)


def test_without_whole_node_settings_a_hold_takes_backfill_by_its_tail() raises:
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_backfill(s, Backfill.enforced(DAY))
    var f = Farm(s^)
    _ = marked(f)
    f.at(10_000)
    f.beat()
    assert_true(is_on(job(f, secs_opt(300)), "a"))
    _none(job(f, secs_opt(600)))


def test_a_worker_held_outside_takes_only_backfill_by_its_start() raises:
    var f = enforced()
    f.worker("a")
    f.worker("b")
    _ = f.lease_on("a", secs(600))
    _ = f.place_on("b", Optional[UInt64]())
    reserve_outside(f.s, w("a"), Optional[FarmTime](t(600_000)))
    var whole = f.whole()
    assert_true(held_on(f, whole, "b"))
    f.at(10_000)
    f.beat()
    assert_true(is_on(job(f, secs_opt(300)), "a"))
    _none(job(f, secs_opt(600)))
    reserve_outside(f.s, w("a"), Optional[FarmTime]())
    _none(job(f, secs_opt(1)))


def _probe(mut f: Farm, wall: UInt64) raises -> Optional[WorkerId]:
    """Submits an action pinned to `a` that may run `wall`, runs a round: its
    worker, if it was placed (not started)."""
    f.next_n += 1
    var operation = next_operation(f.s)
    set_max_wall(f.s, operation, wall)
    var r = request(f.next_n, LeaseKind.Action)
    r.pin = Optional[WorkerId](w("a"))
    f.submit(r^)
    for grant in f.grants():
        if grant.operation == operation:
            return Optional[WorkerId](grant.worker.copy())
    return Optional[WorkerId]()


def test_a_probe_on_a_worker_held_outside_is_placed_only_as_backfill() raises:
    var f = enforced()
    f.worker("a")
    _ = f.lease_on("a", secs(600))
    reserve_outside(f.s, w("a"), Optional[FarmTime](t(600_000)))
    _ = f.feed(Event.Cordon(w("a")))
    f.at(10_000)
    f.beat()
    _none(_probe(f, secs(600)))
    assert_true(is_on(_probe(f, secs(300)), "a"))


def _ask(mut f: Farm, change: Int) raises -> Optional[WorkerId]:
    """Submits an action that may run 300 s, changed as `change` says (0: not at
    all, 1: asks 7.5 cores, 2: needs macOS), runs a round: its worker, if it was
    placed."""
    f.next_n += 1
    var operation = next_operation(f.s)
    set_max_wall(f.s, operation, secs(300))
    var r = request(f.next_n, LeaseKind.Action)
    if change == 1:
        r.resources = Resources.new(7_500, GIB)
    elif change == 2:
        r.needs = needs_os("macos")
    f.submit(r^)
    for grant in f.grants():
        if grant.operation == operation:
            return Optional[WorkerId](grant.worker.copy())
    return Optional[WorkerId]()


def test_a_job_that_fits_the_tail_still_needs_room_and_a_platform_match() raises:
    var f = enforced()
    _ = marked(f)
    f.at(10_000)
    f.beat()
    _none(_ask(f, 1))
    _none(_ask(f, 2))
    assert_true(is_on(_ask(f, 0), "a"))


def test_an_owner_action_starts_at_its_tail_through_a_stream_of_backfill() raises:
    var f = enforced()
    f.worker("a")
    var lease = f.lease_on("a", secs(600))
    var owner = submit_owner(f)
    assert_equal(len(f.grants()), 0)
    assert_true(held_on(f, owner, "a"))
    var running = List[Ending]()
    var placed = List[UInt64]()
    var times = ms_list(100_000, 200_000, 300_000, 400_000, 500_000)
    for at in times:
        sort_endings(running)
        while len(running) > 0 and running[0].end <= at:
            var entry = running.pop(0)
            advance_none(f, entry.end)
            f.finish(entry.grant)
        advance_none(f, at)
        var got = job_of(f, Qos.Ci(), secs_opt(120))
        if got.grant:
            assert_true(got.grant.value().worker == w("a"))
            placed.append(at)
            running.append(Ending(at + 120_000, got.grant.value().copy()))
    assert_equal(len(placed), 4)
    assert_equal(placed[0], UInt64(100_000))
    assert_equal(placed[1], UInt64(200_000))
    assert_equal(placed[2], UInt64(300_000))
    assert_equal(placed[3], UInt64(400_000))
    assert_equal(len(running), 1)
    sort_endings(running)
    for entry in running:
        advance_none(f, entry.end)
        f.finish(entry.grant)
    advance_none(f, 599_000)
    f.at(600_000)
    f.finish(lease)
    assert_ops(f.grants(), owner)


def test_a_hold_moves_with_its_start_when_work_ahead_lands_on_its_worker() raises:
    var f = enforced()
    f.worker("a")
    f.worker("b")
    _ = f.lease_on("a", secs(600))
    _ = f.lease_on("b", secs(900))
    var whole = f.whole()
    assert_true(held_on(f, whole, "a"))
    var made = whole_mark(f.s, whole).value().made
    f.at(10_000)
    f.beat()
    var ahead = job_of(f, Qos.Interactive(), secs_opt(3_600))
    assert_true(grant_on(ahead.grant, "a"))
    assert_true(held_on(f, whole, "b"))
    var mark = whole_mark(f.s, whole).value().copy()
    assert_true(mark.made == made)
    assert_true(mark.tail_end == Optional[FarmTime](t(900_000)))
    assert_equal(len(f.grants()), 0)
    f.at(20_000)
    f.beat()
    assert_true(is_on(job(f, secs_opt(900)), "a"))
    assert_true(held_on(f, whole, "b"))


def test_a_moved_hold_takes_its_new_workers_start_and_frees_the_old_one() raises:
    var f = enforced()
    f.worker("a")
    f.worker("b")
    _ = f.lease_on("a", secs(600))
    _ = f.lease_on("b", secs(900))
    var whole = f.whole()
    assert_true(held_on(f, whole, "a"))
    f.at(10_000)
    _ = f.feed(Event.Cordon(w("a")))
    f.beat()
    assert_equal(len(f.grants()), 0)
    assert_true(held_on(f, whole, "b"))
    f.at(20_000)
    f.beat()
    assert_true(is_on(job(f, secs_opt(700)), "b"))
    _ = f.feed(Event.Uncordon(w("a")))
    f.at(30_000)
    f.beat()
    assert_equal(len(f.grants()), 0)
    assert_true(held_on(f, whole, "a"))
    assert_true(is_on(job(f, secs_opt(3_600)), "b"))
    assert_true(held_on(f, whole, "a"))


def test_a_lease_that_outlives_its_p90_stops_backfill_and_the_request_waits_for_it() raises:
    var s = Scheduler(1)
    with_load_config(s, booked())
    s.curves.set_life_all(1)
    with_backfill(s, Backfill.enforced(DAY))
    var f = farm_of(s^)
    f.worker("a")
    var lease = f.lease_on("a", secs(3_600))
    var whole = f.whole()
    assert_true(held_on(f, whole, "a"))
    f.at(30_000)
    f.beat()
    _none(job(f, secs_opt(3_600)))
    advance_none(f, 90_000)
    _none(job(f, secs_opt(1)))
    advance_none(f, 199_000)
    f.at(200_000)
    f.finish(lease)
    assert_ops(f.grants(), whole)


def test_backfill_that_outlives_its_p90_admits_no_more_and_the_request_waits_for_it() raises:
    # In `marked`, the lease is the first request and the whole-machine one the
    # second, so the job is the third.
    var third = request(3, LeaseKind.Action).key.copy()
    var s = Scheduler(1)
    with_load_config(s, booked())
    s.curves.set_life(third^, 1)
    with_backfill(s, Backfill.enforced(DAY))
    var f = farm_of(s^)
    var m = marked(f)
    f.at(10_000)
    f.beat()
    var long = job_of(f, Qos.Ci(), secs_opt(3_600))
    assert_true(grant_on(long.grant, "a"))
    advance_none(f, 599_000)
    f.at(600_000)
    f.finish(m.lease)
    assert_equal(len(f.grants()), 0)
    advance_none(f, 650_000)
    _none(job(f, secs_opt(1)))
    advance_none(f, 899_000)
    f.at(900_000)
    f.finish(long.grant.value())
    assert_ops(f.grants(), m.whole)


def test_older_work_ahead_lands_on_the_held_worker_and_the_request_starts_before_later_work() raises:
    var f = enforced()
    f.worker("a")
    f.worker("b")
    var on_a = full_on(f, "a", secs(600))
    _ = full_on(f, "b", secs(7_200))
    var older = job_of(f, Qos.Ci(), secs_opt(3_600))
    assert_true(not older.grant)
    var whole = f.whole()
    assert_true(held_on(f, whole, "a"))
    f.at(10_000)
    f.beat()
    var later = job_of(f, Qos.Ci(), secs_opt(3_600))
    assert_true(not later.grant)
    advance_none(f, 599_000)
    f.at(600_000)
    f.finish(on_a)
    var grants = f.grants()
    assert_ops(grants, older.operation)
    assert_true(grants[0].worker == w("a"))
    f.start(grants[0])
    assert_true(held_on(f, whole, "a"))
    advance_none(f, 4_199_000)
    f.at(4_200_000)
    f.finish(grants[0])
    var after = f.grants()
    assert_ops(after, whole)
    assert_true(after[0].worker == w("a"))


def test_a_lower_qos_request_waits_out_a_higher_qos_stream_and_starts_when_it_stops() raises:
    var f = enforced()
    var m = marked(f)
    var running = List[Ending]()
    running.append(Ending(600_000, m.lease.copy()))
    var at = UInt64(100_000)
    while at <= 14_400_000:
        sort_endings(running)
        while len(running) > 0 and running[0].end <= at:
            var entry = running.pop(0)
            advance_none(f, entry.end)
            f.finish(entry.grant)
        advance_none(f, at)
        var got = job_of(f, Qos.Interactive(), secs_opt(120))
        assert_true(grant_on(got.grant, "a"))
        running.append(Ending(at + 120_000, got.grant.value().copy()))
        at += 100_000
    assert_true(held_on(f, m.whole, "a"))
    sort_endings(running)
    assert_equal(len(running), 2)
    var last = running.pop()
    var entry = running.pop()
    advance_none(f, entry.end)
    f.finish(entry.grant)
    advance_none(f, last.end - 1_000)
    f.at(last.end)
    f.finish(last.grant)
    var grants = f.grants()
    assert_ops(grants, m.whole)
    assert_true(grants[0].worker == w("a"))


def main() raises:
    test_without_whole_node_settings_a_hold_takes_backfill_by_its_tail()
    test_a_worker_held_outside_takes_only_backfill_by_its_start()
    test_a_probe_on_a_worker_held_outside_is_placed_only_as_backfill()
    test_a_job_that_fits_the_tail_still_needs_room_and_a_platform_match()
    test_an_owner_action_starts_at_its_tail_through_a_stream_of_backfill()
    test_a_hold_moves_with_its_start_when_work_ahead_lands_on_its_worker()
    test_a_moved_hold_takes_its_new_workers_start_and_frees_the_old_one()
    test_a_lease_that_outlives_its_p90_stops_backfill_and_the_request_waits_for_it()
    test_backfill_that_outlives_its_p90_admits_no_more_and_the_request_waits_for_it()
    test_older_work_ahead_lands_on_the_held_worker_and_the_request_starts_before_later_work()
    test_a_lower_qos_request_waits_out_a_higher_qos_stream_and_starts_when_it_stops()
    print("test_backfill_b: PASS")
