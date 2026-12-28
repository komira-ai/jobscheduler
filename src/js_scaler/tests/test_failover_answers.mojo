# =============================================================================
# test_failover_answers.mojo: the answers that are not a failover: a deferral, a
# free host that beats a retry, the shape and denied refusals, a restart, an
# acceptance, a cooldown an earlier release wrote, and the failover memory a
# reader outside the step sees.
#
# The port of seven tests of crates/js-scaler/tests/failover.rs, and the
# deferral half of `an_unknown_answer_never_launches_a_second_instance`. The
# first four tests are in test_failover_refusals.mojo.
#
# Catches: a deferral that lets another offer be asked, a retry timer that
# acquires a machine although a host is free, a shape or denial that is failed
# over as capacity, a memory written to the records that outlives a restart, an
# acceptance taken in as a refusal, a quota cooldown read from an older file
# that is dropped, and a reader handed a copy the step does not update.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Acquired, Held, HostStatus, Instant, RefusalCode
from js_scaler import (
    Blocked,
    Cooldown,
    CooldownReason,
    MINUTE_NS,
    Phase,
    State,
)
from js_scaler.fixtures import MINUTE, SECOND, at, host, offer, request, settings
from js_scaler.input import Waiting
from js_scaler.testing import Rig, accepted, answered, listed
from js_scaler.testing_failover import (
    answers,
    calm,
    capacity,
    capacity_of,
    label,
    labels,
    no_answers,
    offers,
    one_offer,
    only,
    refusal,
    rig_with,
    show,
    step_with,
    zoned,
)
from js_scaler import AcquirePlan


def _held(var one: Held) -> Optional[List[Held]]:
    var out = List[Held]()
    out.append(one^)
    return Optional[List[Held]](out^)


# (ported, the deferral half; the half that loses an answer against the fake cloud
# is test_a_lost_answer_never_launches_a_second_instance in test_failover_unknown.mojo)
def test_a_deferral_never_launches_a_second_instance() raises:
    var rig = rig_with(settings("gpu"), offers(offer("a10", 60), offer("b", 90)))
    var plan = only(step_with(rig, at(0), no_answers()))
    assert_equal(label(plan), "a10/z1")
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    rig.input.waiting.append(request("r2"))
    var during = step_with(rig, at(SECOND), answers(answered(plan, Acquired.Deferred(12000))))
    assert_equal(len(during), 0, show(labels(during)))
    assert_equal(rig.phase(0), Phase.Planned)
    assert_true(rig.state.blocked.get("gpu").value() == Blocked.Deferred)
    assert_equal(len(rig.state.refusals), 0)
    var early = step_with(rig, at(13 * SECOND - 1), no_answers())
    assert_equal(len(early), 0, show(labels(early)))

    var retry = only(step_with(rig, at(13 * SECOND), no_answers()))
    assert_true(retry.acquire == plan.acquire)
    assert_equal(label(retry), "a10/z1")
    assert_equal(len(rig.state.records.instances), 1)


# (ported)
def test_a_free_host_beats_a_retry() raises:
    var rig = rig_with(settings("gpu"), one_offer(offer("a10", 60)))
    var first = only(step_with(rig, at(0), no_answers()))
    assert_equal(len(step_with(rig, at(SECOND), answers(capacity(first)))), 0)

    rig.input.hosts.append(host("static-1", "gpu"))
    assert_equal(len(step_with(rig, at(2 * SECOND), no_answers())), 0)
    assert_equal(len(step_with(rig, at(61 * SECOND), no_answers())), 0)
    assert_equal(len(step_with(rig, at(62 * SECOND), no_answers())), 0)

    rig.input.hosts.clear()
    var again = only(step_with(rig, at(63 * SECOND), no_answers()))
    assert_equal(label(again), "a10/z1")


def _not_failed_over(code: RefusalCode, expected: Blocked) raises:
    var rig = rig_with(settings("gpu"), offers(offer("a", 60), offer("b", 90)))
    var plan = only(step_with(rig, at(0), no_answers()))
    assert_equal(label(plan), "a/z1")
    var after = step_with(rig, at(SECOND), answers(answered(plan, refusal(code))))
    assert_equal(len(after), 0, show(labels(after)))
    assert_true(rig.state.blocked.get("gpu").value() == expected)
    assert_equal(len(rig.state.records.cooldowns), 1)
    var brake = rig.state.records.brake.get("gpu")
    assert_true(Bool(brake))
    assert_equal(brake.value().failures, 1)
    assert_equal(len(rig.state.refusals), 0)


# (ported)
def test_shape_and_denied_do_not_fail_over_here() raises:
    _not_failed_over(RefusalCode.Denied, Blocked.Denied)
    _not_failed_over(RefusalCode.Shape, Blocked.Shape)


def _after_quota(mut plans: List[AcquirePlan]) raises -> Rig:
    var rig = rig_with(settings("gpu"), offers(offer("a", 60), offer("b", 90)))
    var a = only(step_with(rig, at(0), no_answers()))
    var quota = answered(a, refusal(RefusalCode.Quota))
    var b = only(step_with(rig, at(SECOND), answers(quota^)))
    assert_equal(label(b), "b/z1")
    plans.append(b^)
    return rig^


# (ported)
def test_a_restart_forgets_the_attempts() raises:
    var plans = List[AcquirePlan]()
    var kept_running = _after_quota(plans)
    var left = step_with(kept_running, at(2 * SECOND), answers(capacity(plans[0])))
    assert_equal(len(left), 0, show(labels(left)))

    var more = List[AcquirePlan]()
    var restarted = _after_quota(more)
    restarted.state = State.new(restarted.state.records.copy())
    var again = only(step_with(restarted, at(2 * SECOND), answers(capacity(more[0]))))
    assert_equal(label(again), "a/z1")


# (ported)
def test_an_accepted_answer_records_no_refusal() raises:
    var rig = rig_with(settings("gpu"), offers(offer("a", 60), offer("b", 90)))
    var a = only(step_with(rig, at(0), no_answers()))
    var b = only(step_with(rig, at(SECOND), answers(capacity(a))))
    assert_equal(label(b), "b/z1")
    assert_equal(len(rig.state.refusals), 1)
    assert_true(rig.state.refusals[0] == capacity_of("a", "z1"))

    rig.input.pools[0].held = _held(listed(b, "i-1", HostStatus.Booting()))
    var after = step_with(rig, at(2 * SECOND), answers(accepted(b, "i-1")))
    assert_equal(len(after), 0, show(labels(after)))
    assert_equal(rig.phase(0), Phase.Booting)
    assert_equal(len(rig.state.refusals), 0)
    calm(rig)


# (ported)
def test_a_quota_cooldown_an_earlier_release_wrote_still_holds_the_pool() raises:
    var rig = rig_with(settings("gpu"), one_offer(offer("a", 60)))
    var records = rig.state.records.copy()
    records.cooldowns.insert(
        String("gpu"), Cooldown(until=at(10 * MINUTE), reason=CooldownReason.Quota)
    )
    rig.state = State.new(records^)

    var held = step_with(rig, at(0), no_answers())
    assert_equal(len(held), 0, show(labels(held)))
    assert_true(rig.state.blocked.get("gpu").value() == Blocked.Quota)

    var launched = only(step_with(rig, at(10 * MINUTE), no_answers()))
    assert_equal(label(launched), "a/z1")


# (ported)
def test_the_failover_memory_is_readable_from_the_state() raises:
    var limits = settings("gpu")
    limits.quota_backoff = 30 * MINUTE_NS
    var rig = rig_with(limits^, offers(zoned("X", "z1", 60), zoned("X", "z2", 80)))
    assert_equal(len(rig.state.failover().declined()), 0)

    var first = only(step_with(rig, at(0), no_answers()))
    var second = only(step_with(rig, at(SECOND), answers(capacity(first))))
    var declined = rig.state.failover().declined()
    assert_equal(len(declined), 1)
    assert_equal(String(declined[0].request), "r1")
    assert_equal(declined[0].key.offer, "X")
    assert_equal(declined[0].key.zone.value(), "z1")
    assert_equal(declined[0].at.millis(), at(SECOND).as_millis())

    var quota = answered(second, refusal(RefusalCode.Quota))
    _ = step_with(rig, at(2 * SECOND), answers(quota^))
    var now = Instant.from_millis(at(2 * SECOND).as_millis())
    var passed = rig.state.failover().passed_over(now)
    assert_equal(len(passed), 1)
    assert_equal(passed[0].key.instance_type, "X")
    assert_equal(passed[0].key.region.value(), "z2")
    assert_equal(passed[0].until.millis(), at(2 * SECOND).as_millis() + 30 * MINUTE)


def main() raises:
    test_a_deferral_never_launches_a_second_instance()
    print("test_a_deferral_never_launches_a_second_instance: PASS")
    test_a_free_host_beats_a_retry()
    print("test_a_free_host_beats_a_retry: PASS")
    test_shape_and_denied_do_not_fail_over_here()
    print("test_shape_and_denied_do_not_fail_over_here: PASS")
    test_a_restart_forgets_the_attempts()
    print("test_a_restart_forgets_the_attempts: PASS")
    test_an_accepted_answer_records_no_refusal()
    print("test_an_accepted_answer_records_no_refusal: PASS")
    test_a_quota_cooldown_an_earlier_release_wrote_still_holds_the_pool()
    print("test_a_quota_cooldown_an_earlier_release_wrote_still_holds_the_pool: PASS")
    test_the_failover_memory_is_readable_from_the_state()
    print("test_the_failover_memory_is_readable_from_the_state: PASS")
