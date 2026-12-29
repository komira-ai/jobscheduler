# =============================================================================
# test_failover_refusals.mojo: what the scaler does when a provider refuses an
# acquire for capacity or quota, driven through `step` with the answers handed
# in by hand.
#
# The port of the first four tests of crates/js-scaler/tests/failover.rs: the
# walk through zones and offers, the pass-over of a quota refusal, the stale
# offer and the retry of a request every offer refused. The rest are in
# test_failover_answers.mojo. Time is a `Millis` the tests name; nothing sleeps
# or reads a clock.
#
# Catches: a refusal forgotten after the step that read it, one that cools the
# pool, a walk that ignores the zones of the refused offer, a quota refusal that
# cools the pool or strikes the brake, a pass-over that ends early, late or
# never, a refusal that leaves a record of the refused offer, and a retry
# asked in the tick after the refusal or never.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Held, HostStatus, Instant, RefusalCode
from js_sched.failover import PassUntil, PassedOver, Refused
from js_scaler import MINUTE_NS, Phase, unnamed_provider
from js_scaler.fixtures import MINUTE, SECOND, at, offer, request, settings
from js_scaler.input import Waiting
from js_scaler.testing import accepted, answered, listed
from js_scaler.testing_failover import (
    answers,
    calm,
    capacity,
    capacity_of,
    kept,
    label,
    labels,
    no_answers,
    offers,
    only,
    refusal,
    rig_with,
    show,
    step_with,
    zoned,
)
from js_types import RequestId


def _held(var one: Held) -> Optional[List[Held]]:
    var out = List[Held]()
    out.append(one^)
    return Optional[List[Held]](out^)


def _is(got: List[Refused], var expected: Refused) -> Bool:
    return len(got) == 1 and got[0] == expected


# (ported)
def test_capacity_falls_through_zone_then_offer() raises:
    var three = offers(zoned("X", "z1", 60), zoned("X", "z2", 80))
    three.append(zoned("Y", "z1", 70))
    var rig = rig_with(settings("gpu"), three^)

    var first = only(step_with(rig, at(0), no_answers()))
    assert_equal(label(first), "X/z1")
    assert_equal(len(rig.state.refusals), 0)

    var second = only(step_with(rig, at(SECOND), answers(capacity(first))))
    assert_equal(label(second), "X/z2")
    assert_true(_is(rig.state.refusals, capacity_of("X", "z1")))
    calm(rig)

    var third = only(step_with(rig, at(2 * SECOND), answers(capacity(second))))
    assert_equal(label(third), "Y/z1")
    assert_true(_is(rig.state.refusals, capacity_of("X", "z2")))
    calm(rig)

    var ended = step_with(rig, at(3 * SECOND), answers(capacity(third)))
    assert_equal(len(ended), 0, show(labels(ended)))
    assert_true(_is(rig.state.refusals, capacity_of("Y", "z1")))
    assert_equal(len(rig.state.records.instances), 0)
    calm(rig)

    var early = step_with(rig, at(63 * SECOND - 1), no_answers())
    assert_equal(len(early), 0, show(labels(early)))
    assert_equal(len(rig.state.refusals), 0)
    var again = only(step_with(rig, at(63 * SECOND), no_answers()))
    assert_equal(label(again), "X/z1")

    rig.input.pools[0].held = _held(listed(again, "i-1", HostStatus.Booting()))
    var none = step_with(rig, at(64 * SECOND), answers(accepted(again, "i-1")))
    assert_equal(len(none), 0)
    assert_equal(rig.phase(0), Phase.Booting)
    assert_equal(len(rig.state.refusals), 0)
    calm(rig)


# (ported)
def test_quota_passes_over_that_type_for_quota_backoff() raises:
    var limits = settings("gpu")
    limits.quota_backoff = 30 * MINUTE_NS
    var rig = rig_with(limits^, offers(offer("a", 60), offer("b", 90)))

    var a = only(step_with(rig, at(0), no_answers()))
    assert_equal(label(a), "a/z1")

    var quota = answered(a, refusal(RefusalCode.Quota))
    var b1 = only(step_with(rig, at(SECOND), answers(quota^)))
    assert_equal(label(b1), "b/z1")
    var until = Instant.from_millis(at(SECOND).as_millis() + 30 * MINUTE)
    var passed = PassedOver(unnamed_provider(), "a", Optional[String]("z1"))
    var logged = Refused(
        unnamed_provider(),
        "a",
        Optional[String]("z1"),
        RefusalCode.Quota,
        Optional[PassUntil](PassUntil(passed^, until)),
        Optional[RequestId](RequestId.new("r1")),
    )
    assert_true(_is(rig.state.refusals, logged^))
    calm(rig)

    # Another request: the pass-over is not the first request's alone.
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r2"))
    var b2 = only(step_with(rig, at(2 * SECOND), answers(capacity(b1))))
    assert_equal(label(b2), "b/z1")

    var ended = step_with(rig, at(3 * SECOND), answers(capacity(b2)))
    assert_equal(len(ended), 0, show(labels(ended)))
    calm(rig)

    var b3 = only(step_with(rig, at(63 * SECOND), no_answers()))
    assert_equal(label(b3), "b/z1")
    var ended_again = step_with(rig, at(64 * SECOND), answers(capacity(b3)))
    assert_equal(len(ended_again), 0, show(labels(ended_again)))

    var b4 = only(step_with(rig, at(30 * MINUTE), no_answers()))
    assert_equal(label(b4), "b/z1")

    var last = only(step_with(rig, at(30 * MINUTE + SECOND), answers(capacity(b4))))
    assert_equal(label(last), "a/z1")
    calm(rig)


def _count_asked(log: List[String], prefix: String) -> Int:
    var n = 0
    for each in log:
        if each.startswith(prefix):
            n += 1
    return n


# (ported)
def test_a_stale_offer_costs_one_refused_acquire_not_a_wrong_placement() raises:
    var rig = rig_with(settings("gpu"), offers(offer("S", 60), offer("O", 90)))
    var log = List[String]()

    var plans = step_with(rig, at(0), no_answers())
    log.extend(labels(plans))
    var s = only(plans)
    assert_equal(label(s), "S/z1")
    var phases = kept(rig, "S")
    assert_equal(len(phases), 1)
    assert_true(phases[0] == Phase.Launching)

    var plans2 = step_with(rig, at(SECOND), answers(capacity(s)))
    log.extend(labels(plans2))
    var o = only(plans2)
    assert_equal(label(o), "O/z1")
    assert_equal(len(kept(rig, "S")), 0)
    assert_true(_is(rig.state.refusals, capacity_of("S", "z1")))
    calm(rig)

    # The refreshed catalog: S is no longer available.
    var stale = offer("S", 60)
    stale.available = False
    rig.input.pools[0].offers = offers(stale^, offer("O", 90))
    rig.input.pools[0].catalog_refreshed = True
    rig.input.pools[0].held = _held(listed(o, "i-1", HostStatus.Booting()))
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    rig.input.waiting.append(request("r2"))
    var plans3 = step_with(rig, at(2 * SECOND), answers(accepted(o, "i-1")))
    log.extend(labels(plans3))
    var seen = labels(plans3)
    assert_equal(len(seen), 1)
    assert_equal(seen[0], "O/z1")
    assert_equal(len(kept(rig, "S")), 0)
    assert_equal(len(rig.state.refusals), 0)
    calm(rig)

    assert_equal(_count_asked(log, "S/"), 1, show(log))


# (ported)
def test_every_offer_refused_keeps_the_job_queued_and_retries_on_the_interval() raises:
    var rig = rig_with(settings("gpu"), offers(offer("a", 60), offer("b", 90)))

    var one = only(step_with(rig, at(0), no_answers()))
    assert_equal(label(one), "a/z1")
    var two = only(step_with(rig, at(SECOND), answers(capacity(one))))
    assert_equal(label(two), "b/z1")
    var ended = step_with(rig, at(2 * SECOND), answers(capacity(two)))
    assert_equal(len(ended), 0, show(labels(ended)))
    calm(rig)
    assert_equal(len(step_with(rig, at(3 * SECOND), no_answers())), 0)
    assert_equal(len(step_with(rig, at(62 * SECOND - 1), no_answers())), 0)

    var three = only(step_with(rig, at(62 * SECOND), no_answers()))
    assert_equal(label(three), "a/z1")
    var four = only(step_with(rig, at(63 * SECOND), answers(capacity(three))))
    assert_equal(label(four), "b/z1")
    assert_equal(len(step_with(rig, at(64 * SECOND), answers(capacity(four)))), 0)
    assert_equal(len(step_with(rig, at(124 * SECOND - 1), no_answers())), 0)

    var five = only(step_with(rig, at(124 * SECOND), no_answers()))
    assert_equal(label(five), "a/z1")
    var six = only(step_with(rig, at(125 * SECOND), answers(capacity(five))))
    assert_equal(label(six), "b/z1")
    assert_equal(len(step_with(rig, at(126 * SECOND), answers(capacity(six)))), 0)
    assert_equal(len(step_with(rig, at(127 * SECOND - 1), no_answers())), 0)

    # A refreshed catalog ends the wait that would run to 186 seconds.
    rig.input.pools[0].catalog_refreshed = True
    var seven = only(step_with(rig, at(127 * SECOND), no_answers()))
    assert_equal(label(seven), "a/z1")
    rig.input.pools[0].catalog_refreshed = False
    var eight = only(step_with(rig, at(128 * SECOND), answers(capacity(seven))))
    assert_equal(label(eight), "b/z1")
    assert_equal(len(step_with(rig, at(129 * SECOND), answers(capacity(eight)))), 0)
    assert_equal(len(step_with(rig, at(189 * SECOND - 1), no_answers())), 0)
    calm(rig)
    assert_equal(len(rig.input.waiting), 1)

    # The cloud has room again: the next attempt launches.
    var nine = only(step_with(rig, at(189 * SECOND), no_answers()))
    assert_equal(label(nine), "a/z1")
    rig.input.pools[0].held = _held(listed(nine, "i-1", HostStatus.Booting()))
    var none = step_with(rig, at(190 * SECOND), answers(accepted(nine, "i-1")))
    assert_equal(len(none), 0)
    assert_equal(rig.phase(0), Phase.Booting)
    calm(rig)


def main() raises:
    test_capacity_falls_through_zone_then_offer()
    print("test_capacity_falls_through_zone_then_offer: PASS")
    test_quota_passes_over_that_type_for_quota_backoff()
    print("test_quota_passes_over_that_type_for_quota_backoff: PASS")
    test_a_stale_offer_costs_one_refused_acquire_not_a_wrong_placement()
    print("test_a_stale_offer_costs_one_refused_acquire_not_a_wrong_placement: PASS")
    test_every_offer_refused_keeps_the_job_queued_and_retries_on_the_interval()
    print("test_every_offer_refused_keeps_the_job_queued_and_retries_on_the_interval: PASS")
