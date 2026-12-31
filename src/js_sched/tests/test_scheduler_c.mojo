# =============================================================================
# test_scheduler_c.mojo: the scheduler's rules, one scenario each, driven
# through its public inputs: a lease a heartbeat leaves out, registering again,
# a replaced daemon process, capacity changes and `not_held`.
#
# The port of the tests of crates/js-sched/tests/scheduler.rs from
# `a_lease_left_out_of_the_running_set_is_requeued_after_the_start_grace` to
# `not_held_names_the_listed_leases_given_up_on_the_worker`. The ones before are
# in `test_scheduler_a` and `test_scheduler_b`.
#
# Differences from the Rust tests:
# - Rust's `both_rules!` makes a `booked_rule` and a `load_rule` test of each
#   body; here each test calls its `_body(config)` under the booked rule and
#   then under the default load rule.
# - Durations are milliseconds: `HANDOVER_GRACE_NS` is divided by 1,000,000.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.fence import HANDOVER_GRACE_NS
from js_sched.input import Event, Request
from js_sched.scheduler.view import booked, not_held, state
from js_sched.state import OpState
from js_sched.testing import (
    GIB,
    booked_config,
    is_leased,
    is_queued,
    linux_caps,
    ok,
    request_of,
)
from js_sched.testing_harness import Harness
from js_types.sched import ControlRecord, LeaseId, OperationId, Resources, WorkerId

comptime _HANDOVER_MS: UInt64 = HANDOVER_GRACE_NS // 1_000_000


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _one(lease: LeaseId) -> List[LeaseId]:
    var out = List[LeaseId]()
    out.append(lease)
    return out^


def _a_lease_left_out_of_the_running_set_is_requeued_after_the_start_grace(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker("a", 1_000, GIB)
    h.submit(1, request_of(1))
    var first = h.one_grant()
    # The Start goes out at 1 s.
    h.at_secs(1)
    _ = h.commit_and_start(first)

    h.at_secs(30)
    h.heartbeat_running("a", _one(first.lease))
    h.at_millis(60_999)
    h.heartbeat("a")
    # Requeued before the Start grace, if not running.
    assert_true(h.running(first))
    h.at_secs(61)
    h.heartbeat("a")
    assert_true(is_queued(state(h.s, first.operation)))
    assert_true(booked(h.s, _w("a")).value() == Resources.default())

    var second = h.one_grant()
    assert_true(second.lease > first.lease)
    _ = h.commit_and_start(second)
    # A late result proposed.
    assert_equal(len(h.report(first, ok(1))), 0)
    var answer = h.finish(second, ok(2))
    assert_true(answer.lease == second.lease)


def test_a_lease_left_out_of_the_running_set_is_requeued_after_the_start_grace() raises:
    _a_lease_left_out_of_the_running_set_is_requeued_after_the_start_grace(
        booked_config()
    )
    _a_lease_left_out_of_the_running_set_is_requeued_after_the_start_grace(
        LoadConfig()
    )


def _a_lease_whose_result_was_reported_is_kept_when_left_out(config: LoadConfig) raises:
    var h = Harness.with_config(config)
    h.worker("a", 1_000, GIB)
    h.submit(1, request_of(1))
    var grant = h.one_grant()
    _ = h.commit_and_start(grant)
    var result = h.propose(grant, ok(1))

    h.at_secs(60)
    h.heartbeat("a")
    h.worker("a", 1_000, GIB)
    h.heartbeat("a")
    # Requeued with its result on the way, if not running.
    assert_true(h.running(grant))
    var answered = h.commit(result^)
    assert_equal(len(answered), 1)
    assert_true(answered[0].is_answer())
    assert_true(answered[0].answer.value().lease == grant.lease)
    assert_true(booked(h.s, _w("a")).value() == Resources.default())


def test_a_lease_whose_result_was_reported_is_kept_when_left_out() raises:
    _a_lease_whose_result_was_reported_is_kept_when_left_out(booked_config())
    _a_lease_whose_result_was_reported_is_kept_when_left_out(LoadConfig())


def _a_heartbeat_after_registering_again_requeues_at_once_only_what_the_worker_lost(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker("a", 3_000, 3 * GIB)
    h.submit(1, request_of(1))
    h.submit(2, request_of(2))
    h.submit(3, request_of(3))
    var grants = h.tick()
    assert_equal(len(grants), 3)
    var kept = grants[0].copy()
    var lost = grants[1].copy()
    var pending = grants[2].copy()
    _ = h.commit_and_start(kept)
    _ = h.commit_and_start(lost)

    # The daemon opens a new stream 10 s later; it still runs `kept`. Its Hello
    # lists nothing.
    h.at_secs(10)
    h.worker("a", 3_000, 3 * GIB)
    # Requeued on Hello, if either is not running.
    assert_true(h.running(kept) and h.running(lost))
    # `pending` is committed after the registration: its Start goes to the new
    # session.
    var started = h.commit(ControlRecord.Lease(pending.copy()))
    assert_equal(len(started), 1)
    assert_true(started[0].is_start())
    assert_true(started[0].start.value().lease == pending.lease)

    # The first heartbeat lists `kept`; it has not received `pending` yet.
    h.at_secs(11)
    h.heartbeat_running("a", _one(kept.lease))
    # A re-adopted lease requeued, if `kept` is not running.
    assert_true(h.running(kept))
    assert_true(is_queued(state(h.s, lost.operation)))
    # Requeued before the Start grace, if `pending` is not leased and committed.
    assert_true(is_leased(state(h.s, pending.operation), True))
    assert_true(booked(h.s, _w("a")).value() == Resources.new(2_000, 2 * GIB))

    var again = h.one_grant()
    assert_true(again.operation == lost.operation)
    _ = h.commit_and_start(again)
    # A late result proposed.
    assert_equal(len(h.report(lost, ok(2))), 0)


def test_a_heartbeat_after_registering_again_requeues_at_once_only_what_the_worker_lost() raises:
    _a_heartbeat_after_registering_again_requeues_at_once_only_what_the_worker_lost(
        booked_config()
    )
    _a_heartbeat_after_registering_again_requeues_at_once_only_what_the_worker_lost(
        LoadConfig()
    )


def _two(a: LeaseId, b: LeaseId) -> List[LeaseId]:
    var out = List[LeaseId]()
    out.append(a)
    out.append(b)
    return out^


def _a_lease_of_a_replaced_daemon_process_is_kept_until_that_process_has_fenced(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker_by("a", "one", 4_000, 4 * GIB)
    for n in range(1, 5):
        var networked = request_of(UInt8(n))
        networked.hermetic = False
        h.submit(UInt64(n), networked^)
    var grants = h.tick()
    assert_equal(len(grants), 4)
    var first = grants[0].copy()
    var second = grants[1].copy()
    var third = grants[2].copy()
    var fourth = grants[3].copy()
    _ = h.commit_and_start(first)

    # Process `one` is last heard at 20 s; process `two` registers as `a` at 30 s
    # and lists nothing.
    h.at_secs(20)
    h.heartbeat_running("a", _one(first.lease))
    h.at_secs(30)
    h.worker_by("a", "two", 4_000, 4 * GIB)
    h.at_secs(31)
    h.heartbeat("a")
    # Requeued on another process's heartbeat, if not running.
    assert_true(h.running(first))
    # `second` goes to process `two`, which then reconnects without it.
    _ = h.commit_and_start(second)
    var handover = 20_000 + _HANDOVER_MS
    var just_before = handover - 1
    h.at_millis(just_before)
    h.heartbeat("a")
    # Requeued before the replaced process fenced, if not running.
    assert_true(h.running(first))
    h.worker_by("a", "two", 4_000, 4 * GIB)
    h.heartbeat("a")
    # A lease the same process lost kept, if not queued.
    assert_true(is_queued(state(h.s, second.operation)))
    # A reconnect ended the handover grace, if not running.
    assert_true(h.running(first))
    h.at_millis(handover)
    h.heartbeat("a")
    assert_true(is_queued(state(h.s, first.operation)))

    # Process `one` comes back. `third`, started on process `two`, is kept
    # although `one` registered before `two` did.
    _ = h.commit_and_start(third)
    h.at_secs(80)
    h.worker_by("a", "one", 4_000, 4 * GIB)
    h.at_secs(81)
    h.heartbeat("a")
    # Process two's lease requeued by process one, if not running.
    assert_true(h.running(third))

    # Without an instance id, each registration is another process's.
    h.at_secs(140)
    h.worker_by("a", "", 4_000, 4 * GIB)
    _ = h.commit_and_start(fourth)
    h.at_secs(141)
    h.heartbeat_running("a", _two(third.lease, fourth.lease))
    h.at_secs(142)
    h.worker_by("a", "", 4_000, 4 * GIB)
    h.at_secs(143)
    h.heartbeat_running("a", _one(third.lease))
    # Two unnamed processes taken for one, if `fourth` is not running.
    assert_true(h.running(fourth))


def test_a_lease_of_a_replaced_daemon_process_is_kept_until_that_process_has_fenced() raises:
    _a_lease_of_a_replaced_daemon_process_is_kept_until_that_process_has_fenced(
        booked_config()
    )
    _a_lease_of_a_replaced_daemon_process_is_kept_until_that_process_has_fenced(
        LoadConfig()
    )


def _a_capacity_change_resizes_the_worker_and_opens_no_session(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker("a", 1_000, 4 * GIB)
    h.submit(1, request_of(1))
    h.submit(2, request_of(2))
    var first = h.one_grant()
    _ = h.commit_and_start(first)
    # Placed beyond the capacity, if a grant is proposed.
    assert_equal(len(h.tick()), 0)

    # The node report changes 50 s in: twice the CPUs.
    var resend = Event.Capacity(_w("a"), Resources.new(2_000, 4 * GIB), linux_caps())
    h.at_secs(50)
    assert_equal(len(h.feed(resend^)), 0)
    # A heartbeat that has not listed `first` yet keeps it: same session, inside
    # G.
    h.at_secs(51)
    h.heartbeat("a")
    # A capacity change opened a session, if `first` is not running.
    assert_true(h.running(first))
    # Heard at 51 s at the latest: alive at 100 s, and roomier.
    h.at_secs(100)
    var second = h.one_grant()
    assert_true(second.worker == _w("a"))
    assert_true(booked(h.s, _w("a")).value() == Resources.new(2_000, 2 * GIB))

    var unknown = Event.Capacity(_w("z"), Resources.new(2_000, 4 * GIB), linux_caps())
    assert_equal(len(h.feed(unknown^)), 0)
    # A capacity change registered a worker, if one is booked.
    assert_false(Bool(booked(h.s, _w("z"))))


def test_a_capacity_change_resizes_the_worker_and_opens_no_session() raises:
    _a_capacity_change_resizes_the_worker_and_opens_no_session(booked_config())
    _a_capacity_change_resizes_the_worker_and_opens_no_session(LoadConfig())


def _a_capacity_change_counts_as_hearing_from_the_worker(config: LoadConfig) raises:
    var h = Harness.with_config(config)
    h.worker("a", 1_000, GIB)
    var resend = Event.Capacity(_w("a"), Resources.new(1_000, GIB), linux_caps())
    h.at_secs(50)
    assert_equal(len(h.feed(resend^)), 0)
    h.submit(1, request_of(1))
    h.at_secs(100)
    var grant = h.one_grant()
    # A resend did not count as hearing, if the grant is elsewhere.
    assert_true(grant.worker == _w("a"))


def test_a_capacity_change_counts_as_hearing_from_the_worker() raises:
    _a_capacity_change_counts_as_hearing_from_the_worker(booked_config())
    _a_capacity_change_counts_as_hearing_from_the_worker(LoadConfig())


def _not_held_of(h: Harness, worker: String, running: List[LeaseId]) -> List[LeaseId]:
    return not_held(h.s, _w(worker), running)


def _same(got: List[LeaseId], want: List[LeaseId]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


def _not_held_names_the_listed_leases_given_up_on_the_worker(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker("a", 1_000, GIB)
    h.worker("b", 2_000, 2 * GIB)
    # One lease on each worker: the first goes to `a` (`b` is held out for its
    # round), the second does not fit `a` beside it and goes to `b`.
    _ = h.feed(Event.Cordon(_w("b")))
    h.submit(1, request_of(1))
    var on_a = h.one_grant()
    _ = h.feed(Event.Uncordon(_w("b")))
    h.submit(2, request_of(2))
    var on_b = h.one_grant()
    assert_true(on_a.worker == _w("a"))
    assert_true(on_b.worker == _w("b"))
    h.at_secs(1)
    _ = h.commit_and_start(on_a)
    _ = h.commit_and_start(on_b)
    var listed = _two(on_a.lease, on_b.lease)
    # Leases this scheduler never granted: a later sequence number of its term,
    # and another term's.
    listed.append(LeaseId.new(1, 99))
    listed.append(LeaseId.new(2, 0))
    listed.append(LeaseId.new(0, 0))
    assert_true(_same(_not_held_of(h, "a", listed), _one(on_b.lease)))
    assert_true(_same(_not_held_of(h, "b", listed), _one(on_a.lease)))

    # `on_a` is given up: its Start has been out for the grace and `a` leaves it
    # out.
    h.at_secs(61)
    h.heartbeat("a")
    h.heartbeat_running("b", _one(on_b.lease))
    assert_true(_same(_not_held_of(h, "a", _one(on_a.lease)), _one(on_a.lease)))
    # Given up as not started, `a` is avoided: the retry goes to `b`, which has
    # room.
    var retry = h.one_grant()
    assert_true(retry.worker == _w("b"))
    assert_true(
        _same(
            _not_held_of(h, "a", _two(on_a.lease, retry.lease)),
            _two(on_a.lease, retry.lease),
        )
    )
    assert_true(
        _same(
            _not_held_of(h, "b", _two(on_a.lease, retry.lease)), _one(on_a.lease)
        )
    )
    _ = h.commit_and_start(retry)
    assert_true(
        _same(
            _not_held_of(h, "b", _two(on_a.lease, retry.lease)), _one(on_a.lease)
        )
    )

    # A finished operation's lease is held nowhere.
    _ = h.finish(on_b, ok(2))
    assert_true(_same(_not_held_of(h, "b", _one(on_b.lease)), _one(on_b.lease)))


def test_not_held_names_the_listed_leases_given_up_on_the_worker() raises:
    _not_held_names_the_listed_leases_given_up_on_the_worker(booked_config())
    _not_held_names_the_listed_leases_given_up_on_the_worker(LoadConfig())


def main() raises:
    test_a_lease_left_out_of_the_running_set_is_requeued_after_the_start_grace()
    test_a_lease_whose_result_was_reported_is_kept_when_left_out()
    test_a_heartbeat_after_registering_again_requeues_at_once_only_what_the_worker_lost()
    test_a_lease_of_a_replaced_daemon_process_is_kept_until_that_process_has_fenced()
    test_a_capacity_change_resizes_the_worker_and_opens_no_session()
    test_a_capacity_change_counts_as_hearing_from_the_worker()
    test_not_held_names_the_listed_leases_given_up_on_the_worker()
