# =============================================================================
# test_providers_walk.mojo: a pool with more than one machine provider, driven
# through `step` with the providers' answers handed in by hand: pass 2 walks the
# providers in the pool's order, each inside its own limits and share; a refusal
# is failed over to the next provider and charged to the one that gave it.
#
# The port of the first five tests of crates/js-scaler/tests/providers.rs. The
# rest are in test_providers_later.mojo and test_providers_named.mojo has two
# tests of the Mojo port itself.
#
# Catches: a walk that stops at the first provider or orders them by price, a
# refusal charged to the pool's first provider whatever gave it, a share counted
# over the whole pool, a provider's limits applied to every provider, a provider
# written into the file of every pool, and a pass-over keyed to the first
# provider or timed by its backoff.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Instant, Offer, RefusalCode
from js_sched.failover import PassUntil, PassedOver
from js_scaler import (
    Blocked,
    MINUTE_NS,
    Phase,
    ProviderSettings,
    Settings,
    decode_records,
    encode_records,
    unnamed_provider,
)
from js_scaler.fixtures import MINUTE, SECOND, at, has, offer, record, request, settings
from js_scaler.input import Waiting
from js_scaler.testing import Rig, accepted, answered
from js_scaler.testing_failover import (
    answers,
    calm,
    no_answers,
    only,
    refusal,
    show,
    step_with,
    labels,
)
from js_scaler.testing_providers import (
    declined,
    first,
    named,
    next_provider,
    none_of,
    one_of,
    rig_of,
    two,
)


def _only_refusal(rig: Rig, expected_provider: String, offer_id: String) raises:
    assert_equal(len(rig.state.refusals), 1)
    assert_true(rig.state.refusals[0] == declined(
        first() if expected_provider == "first" else next_provider(), offer_id
    ))


# (ported)
def test_a_capacity_refusal_falls_through_to_the_next_provider_and_the_first_is_asked_again() raises:
    var rig = rig_of(two(), one_of(offer("a", 90)), one_of(offer("b", 40)))
    var one = only(step_with(rig, at(0), no_answers()))
    assert_true(one.provider == first())
    assert_equal(one.offer.id, "a")

    var refused = answered(one, refusal(RefusalCode.Capacity))
    var next = only(step_with(rig, at(SECOND), answers(refused^)))
    assert_true(next.provider == next_provider())
    assert_equal(next.offer.id, "b")
    _only_refusal(rig, "first", "a")
    calm(rig)

    var refused_again = answered(next, refusal(RefusalCode.Capacity))
    assert_equal(len(step_with(rig, at(2 * SECOND), answers(refused_again^))), 0)
    _only_refusal(rig, "next", "b")
    assert_equal(len(rig.state.records.cooldowns), 0)
    assert_equal(len(rig.state.records.brake), 0)

    var early = step_with(rig, at(62 * SECOND - 1), no_answers())
    assert_equal(len(early), 0, show(labels(early)))
    var again = only(step_with(rig, at(62 * SECOND), no_answers()))
    assert_true(again.provider == first())
    assert_equal(again.offer.id, "a")
    _ = step_with(rig, at(63 * SECOND), answers(accepted(again, "i-1")))
    var booting = 0
    for each in rig.state.records.instances:
        if each.phase == Phase.Booting:
            booting += 1
            assert_equal(each.provider.value(), "first")
    assert_equal(booting, 1)


def _shared() raises -> Settings:
    var made = two()
    made.provider_share = Optional[UInt32](1)
    made.later[0].share = Optional[UInt32](1)
    return made^


# (ported)
def test_a_provider_holding_its_share_is_passed_over_for_the_next() raises:
    var rig = rig_of(_shared(), one_of(offer("a", 60)), one_of(offer("b", 60)))
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    rig.input.waiting.append(request("r2"))
    rig.input.waiting.append(request("r3"))
    rig.input.pools[0].settings.max_step = 3
    var plans = step_with(rig, at(0), no_answers())
    assert_equal(len(plans), 2)
    assert_true(plans[0].provider == first())
    assert_true(plans[1].provider == next_provider())
    var names = named(rig)
    assert_equal(len(names), 2)
    assert_equal(names[0].value(), "first")
    assert_equal(names[1].value(), "next")
    assert_true(rig.state.blocked.get("gpu").value() == Blocked.MaxInstances)

    var old = rig_of(_shared(), one_of(offer("a", 60)), one_of(offer("b", 60)))
    old.state.records.instances.append(record(Phase.Booting, 60, 0))
    old.input.waiting = List[Waiting]()
    old.input.waiting.append(request("r1"))
    old.input.waiting.append(request("r2"))
    var plan = only(step_with(old, at(SECOND), no_answers()))
    assert_true(plan.provider == next_provider())
    assert_equal(plan.offer.id, "b")


def _limited() raises -> Settings:
    var made = two()
    var allowed = List[String]()
    allowed.append("a")
    made.allowed_instance_types = Optional[List[String]](allowed^)
    made.later[0].max_price_cents_per_hour = Optional[UInt64](50)
    return made^


# (ported)
def test_each_provider_launches_only_inside_its_own_limits() raises:
    var next_offers = List[Offer]()
    next_offers.append(offer("b", 60))
    next_offers.append(offer("c", 50))
    var rig = rig_of(_limited(), one_of(offer("big", 10)), next_offers^)
    var plan = only(step_with(rig, at(0), no_answers()))
    assert_true(plan.provider == next_provider())
    assert_equal(plan.offer.id, "c")

    var unpriced_offers = List[Offer]()
    unpriced_offers.append(offer("b", 60))
    unpriced_offers.append(offer("free", 0))
    var unpriced = rig_of(_limited(), one_of(offer("big", 10)), unpriced_offers^)
    assert_equal(len(step_with(unpriced, at(0), no_answers())), 0)
    assert_true(unpriced.state.blocked.get("gpu").value() == Blocked.Unpriced)


# (ported)
def test_a_record_names_its_provider_only_when_its_pool_has_several() raises:
    var one = Rig(settings("gpu"))
    one.input.waiting.append(request("r1"))
    var plan = only(step_with(one, at(0), no_answers()))
    assert_true(plan.provider == unnamed_provider())
    var names = named(one)
    assert_equal(len(names), 1)
    assert_false(Bool(names[0]))
    var text = encode_records(one.state.records)
    assert_false(has(text, "\"provider\""), text)

    var several = rig_of(two(), none_of(), one_of(offer("b", 60)))
    _ = step_with(several, at(0), no_answers())
    var several_names = named(several)
    assert_equal(len(several_names), 1)
    assert_equal(several_names[0].value(), "next")
    var written = encode_records(several.state.records)
    assert_true(has(written, "\"provider\": \"next\""), written)
    assert_true(decode_records(written) == several.state.records)


# (ported)
def test_a_quota_refusal_passes_over_the_type_of_the_provider_that_gave_it() raises:
    var limits = two()
    limits.later[0].quota_backoff = 10 * MINUTE_NS
    var next_offers = List[Offer]()
    next_offers.append(offer("b", 60))
    next_offers.append(offer("c", 70))
    var rig = rig_of(limits^, none_of(), next_offers^)
    var plan = only(step_with(rig, at(0), no_answers()))
    assert_true(plan.provider == next_provider())
    assert_equal(plan.offer.id, "b")
    var refused = answered(plan, refusal(RefusalCode.Quota))
    var after = only(step_with(rig, at(SECOND), answers(refused^)))
    assert_equal(after.offer.id, "c")
    var over = PassedOver(next_provider(), "b", Optional[String]("z1"))
    var until = Instant.from_millis(at(SECOND + 10 * MINUTE).as_millis())
    assert_true(
        rig.state.refusals[0].passed_over.value() == PassUntil(over^, until)
    )


def main() raises:
    test_a_capacity_refusal_falls_through_to_the_next_provider_and_the_first_is_asked_again()
    print("test_a_capacity_refusal_falls_through_to_the_next_provider_and_the_first_is_asked_again: PASS")
    test_a_provider_holding_its_share_is_passed_over_for_the_next()
    print("test_a_provider_holding_its_share_is_passed_over_for_the_next: PASS")
    test_each_provider_launches_only_inside_its_own_limits()
    print("test_each_provider_launches_only_inside_its_own_limits: PASS")
    test_a_record_names_its_provider_only_when_its_pool_has_several()
    print("test_a_record_names_its_provider_only_when_its_pool_has_several: PASS")
    test_a_quota_refusal_passes_over_the_type_of_the_provider_that_gave_it()
    print("test_a_quota_refusal_passes_over_the_type_of_the_provider_that_gave_it: PASS")
