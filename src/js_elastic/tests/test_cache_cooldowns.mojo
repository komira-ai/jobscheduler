# =============================================================================
# test_cache_cooldowns.mojo: how cool-downs are keyed, extended, merged and
# forgotten (`OfferKey`, `Cooldowns`), and how an `OfferKey` orders and writes.
#
# The port of the tests of crates/js-elastic/src/cache_tests.rs that concern
# `OfferKey` and `Cooldowns`, with the tests that run every function and
# branch of them. A `Duration` is a `UInt64` of milliseconds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Cooldowns, Instant, Offer, OfferKey, PriceUnit
from js_types import ExecMode, ProviderId

comptime HOUR: UInt64 = 3_600_000
comptime MS: UInt64 = 1


def _at(millis: UInt64) -> Instant:
    return Instant.from_millis(millis)


def _offer(id: String, zone: Optional[String]) -> Offer:
    return Offer(
        id=id,
        zone=zone.copy(),
        cpu_millis=UInt64(1000),
        memory_bytes=UInt64(1 << 30),
        disk_bytes=UInt64(1 << 30),
        accelerator=None,
        os="linux",
        arch="x86_64",
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](UInt64(100)),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )


def _key(provider: String, offer_id: String, zone: Optional[String]) raises -> OfferKey:
    return OfferKey.of(ProviderId.known(provider), _offer(offer_id, zone))


def _zoned(provider: String, offer_id: String, zone: String) raises -> OfferKey:
    return _key(provider, offer_id, Optional[String](zone))


def _unzoned(provider: String, offer_id: String) raises -> OfferKey:
    return _key(provider, offer_id, Optional[String]())


def test_a_cooled_down_offer_is_not_picked_until_the_cooldown_ends() raises:
    """A key cooled down for an hour is cooling at the start and a millisecond before the end, and not at the end or after. Catches a cool-down that never ends or ends a millisecond off."""
    var cooldowns = Cooldowns()
    var t0 = _at(1_000)
    var end = t0.saturating_add(HOUR)
    var a10 = _zoned("cloud", "gpu_1x_a10", "z1")
    assert_false(cooldowns.is_cooled_down(a10, t0))
    cooldowns.cool_down(a10, t0, HOUR)
    assert_true(cooldowns.is_cooled_down(a10, t0))
    assert_true(cooldowns.is_cooled_down(a10, _at(end.millis() - 1)))
    assert_false(cooldowns.is_cooled_down(a10, end))
    assert_false(cooldowns.is_cooled_down(a10, end.saturating_add(HOUR)))


def test_a_cooldown_is_keyed_by_provider_instance_type_and_zone() raises:
    """A cool-down covers its provider, type and zone only: another zone, no zone, another provider and another type are not cooling. Catches a key without the zone or the provider."""
    var cooldowns = Cooldowns()
    var cooled = _zoned("cloud", "gpu_1x_a10", "z1")
    cooldowns.cool_down(cooled, _at(0), HOUR)
    assert_equal(
        cooled,
        OfferKey(
            provider=ProviderId.known("cloud"),
            offer="gpu_1x_a10",
            zone=Optional[String]("z1"),
        ),
    )
    assert_true(cooldowns.is_cooled_down(cooled, _at(1)))
    var others = List[OfferKey]()
    others.append(_zoned("cloud", "gpu_1x_a10", "z2"))
    others.append(_unzoned("cloud", "gpu_1x_a10"))
    others.append(_zoned("other-cloud", "gpu_1x_a10", "z1"))
    others.append(_zoned("cloud", "gpu_8x_a100", "z1"))
    for i in range(len(others)):
        assert_false(cooldowns.is_cooled_down(others[i], _at(1)), String(others[i]))


def test_a_second_cooldown_never_shortens_the_first() raises:
    """A second shorter cool-down keeps the first end and a longer one moves it later, with one entry held. Catches a second cool-down that overwrites the first."""
    var cooldowns = Cooldowns()
    var a10 = _zoned("cloud", "gpu_1x_a10", "z1")
    cooldowns.cool_down(a10, _at(0), HOUR)
    cooldowns.cool_down(a10, _at(10), MS)
    var first_end = _at(0).saturating_add(HOUR)
    assert_true(cooldowns.is_cooled_down(a10, _at(first_end.millis() - 1)))
    assert_false(cooldowns.is_cooled_down(a10, first_end))
    cooldowns.cool_down(a10, _at(100), HOUR)
    var later_end = _at(100).saturating_add(HOUR)
    assert_true(cooldowns.is_cooled_down(a10, first_end))
    assert_true(cooldowns.is_cooled_down(a10, _at(later_end.millis() - 1)))
    assert_false(cooldowns.is_cooled_down(a10, later_end))
    assert_equal(len(cooldowns), 1)


def test_forget_expired_drops_only_ended_cooldowns() raises:
    """Forgetting drops the cool-downs ended by then, the one ending exactly then included, and keeps the running one. Catches a forget that drops a running cool-down or keeps every one."""
    var cooldowns = Cooldowns()
    assert_true(cooldowns.is_empty())
    var short = _zoned("cloud", "a", "z1")
    var exact = _zoned("cloud", "b", "z1")
    var long = _zoned("cloud", "c", "z1")
    cooldowns.cool_down(short, _at(0), UInt64(5))
    cooldowns.cool_down(exact, _at(0), UInt64(10))
    cooldowns.cool_down(long, _at(0), UInt64(11))
    assert_equal(len(cooldowns), 3)
    cooldowns.forget_expired(_at(10))
    assert_equal(len(cooldowns), 1)
    assert_false(cooldowns.is_empty())
    assert_true(cooldowns.is_cooled_down(long, _at(10)))
    assert_false(cooldowns.is_cooled_down(short, _at(10)))
    assert_false(cooldowns.is_cooled_down(exact, _at(10)))


def test_a_held_cooldown_lasts_to_its_end_and_is_never_shortened() raises:
    """A cool-down held until an end lasts to it and not past it, and holding again keeps the later end whichever comes first. Catches an end read back after a restart that is ignored or shortened."""
    var cooldowns = Cooldowns()
    var a10 = _zoned("cloud", "gpu_1x_a10", "z1")
    cooldowns.hold_until(a10, _at(100))
    assert_true(cooldowns.is_cooled_down(a10, _at(0)))
    assert_true(cooldowns.is_cooled_down(a10, _at(99)))
    assert_false(cooldowns.is_cooled_down(a10, _at(100)))
    cooldowns.hold_until(a10, _at(50))
    assert_true(cooldowns.is_cooled_down(a10, _at(99)))
    cooldowns.hold_until(a10, _at(200))
    assert_true(cooldowns.is_cooled_down(a10, _at(199)))
    assert_false(cooldowns.is_cooled_down(a10, _at(200)))
    cooldowns.cool_down(a10, _at(0), UInt64(10))
    assert_true(cooldowns.is_cooled_down(a10, _at(199)))
    assert_equal(len(cooldowns), 1)


def test_a_merge_keeps_every_key_and_the_later_end() raises:
    """A merge takes in every key of the other store, keeps the later end of a shared key from either side, and leaves the other store as it was. Catches a merge that drops a key or lets the earlier end win."""
    var a10 = _zoned("cloud", "gpu_1x_a10", "z1")
    var h100 = _zoned("cloud", "gpu_8x_h100", "z1")
    var a100 = _zoned("cloud", "gpu_8x_a100", "z1")
    var held = Cooldowns()
    held.hold_until(a10, _at(100))
    held.hold_until(h100, _at(10))
    var read = Cooldowns()
    read.hold_until(a10, _at(50))
    read.hold_until(h100, _at(70))
    read.hold_until(a100, _at(30))
    held.merge(read)
    assert_equal(len(held), 3)
    assert_true(held.is_cooled_down(a10, _at(99)))
    assert_true(held.is_cooled_down(h100, _at(69)))
    assert_false(held.is_cooled_down(h100, _at(70)))
    assert_true(held.is_cooled_down(a100, _at(29)))
    assert_false(held.is_cooled_down(a100, _at(30)))
    assert_equal(len(read), 3)
    assert_false(read.is_cooled_down(a10, _at(50)))


def test_cooldowns_stay_apart_by_key_in_any_insertion_order() raises:
    """Keys added out of order are each found with their own end and forgotten one by one. Catches a sorted store that misplaces a key."""
    var cooldowns = Cooldowns()
    var c = _zoned("cloud", "c", "z1")
    var a = _zoned("cloud", "a", "z1")
    var b = _zoned("cloud", "b", "z1")
    var p = _zoned("aaa", "z", "z9")
    cooldowns.hold_until(c, _at(30))
    cooldowns.hold_until(a, _at(10))
    cooldowns.hold_until(p, _at(40))
    cooldowns.hold_until(b, _at(20))
    assert_equal(len(cooldowns), 4)
    assert_true(cooldowns.is_cooled_down(a, _at(9)))
    assert_true(cooldowns.is_cooled_down(b, _at(19)))
    assert_true(cooldowns.is_cooled_down(c, _at(29)))
    assert_true(cooldowns.is_cooled_down(p, _at(39)))
    assert_false(cooldowns.is_cooled_down(a, _at(10)))
    cooldowns.forget_expired(_at(25))
    assert_equal(len(cooldowns), 2)
    assert_true(cooldowns.is_cooled_down(c, _at(29)))
    assert_true(cooldowns.is_cooled_down(p, _at(39)))
    cooldowns.forget_expired(_at(100))
    assert_true(cooldowns.is_empty())


def test_an_offer_key_is_the_provider_type_and_zone_of_its_offer() raises:
    """`OfferKey.of` copies the offer's id and zone, with none for an offer of no zone. Catches a key built from the wrong field."""
    var zoned = _zoned("cloud", "gpu_1x_a10", "z1")
    assert_equal(zoned.provider, ProviderId.known("cloud"))
    assert_equal(zoned.offer, "gpu_1x_a10")
    assert_equal(zoned.zone.value(), "z1")
    var bare = _unzoned("cloud", "gpu_1x_a10")
    assert_false(Bool(bare.zone))
    assert_true(zoned != bare)
    assert_true(zoned == _zoned("cloud", "gpu_1x_a10", "z1"))


def test_an_offer_key_orders_by_provider_then_offer_then_zone() raises:
    """Keys order by provider, then offer, then zone with none first, through every comparison. Catches an order that ranks the zone before the offer or none after a zone."""
    var by_provider = _zoned("aaa", "z", "z9")
    var by_offer_low = _zoned("cloud", "a", "z9")
    var by_offer_high = _zoned("cloud", "b", "z1")
    var no_zone = _unzoned("cloud", "b")
    var zone_low = _zoned("cloud", "b", "z1")
    var zone_high = _zoned("cloud", "b", "z2")
    assert_true(by_provider < by_offer_low)
    assert_true(by_offer_low < by_offer_high)
    assert_true(no_zone < zone_low)
    assert_false(zone_low < no_zone)
    assert_true(zone_low < zone_high)
    assert_false(zone_high < zone_low)
    assert_false(no_zone < _unzoned("cloud", "b"))
    assert_true(no_zone <= _unzoned("cloud", "b"))
    assert_true(no_zone <= zone_low)
    assert_false(zone_low <= no_zone)
    assert_true(zone_low > no_zone)
    assert_false(no_zone > zone_low)
    assert_false(no_zone > _unzoned("cloud", "b"))
    assert_true(zone_low >= no_zone)
    assert_true(zone_low >= _zoned("cloud", "b", "z1"))
    assert_false(no_zone >= zone_low)
    assert_true(by_offer_high > by_offer_low)
    assert_true(by_offer_low > by_provider)
    assert_true(by_offer_low != by_offer_high)
    assert_false(by_offer_low != _zoned("cloud", "a", "z9"))
    assert_true(_zoned("cloud", "b", "z1") == zone_low)


def test_an_offer_key_writes_its_provider_offer_and_zone() raises:
    """A key writes its offer and zone, `Some` for a zone and `None` for none. Catches a text that drops the zone."""
    var zoned = String(_zoned("cloud", "gpu_1x_a10", "z1"))
    assert_true(zoned.startswith("OfferKey {"))
    assert_true('offer: "gpu_1x_a10"' in zoned)
    assert_true('zone: Some("z1")' in zoned)
    var bare = String(_unzoned("cloud", "gpu_1x_a10"))
    assert_true("zone: None" in bare)


def main() raises:
    test_a_cooled_down_offer_is_not_picked_until_the_cooldown_ends()
    test_a_cooldown_is_keyed_by_provider_instance_type_and_zone()
    test_a_second_cooldown_never_shortens_the_first()
    test_forget_expired_drops_only_ended_cooldowns()
    test_a_held_cooldown_lasts_to_its_end_and_is_never_shortened()
    test_a_merge_keeps_every_key_and_the_later_end()
    test_cooldowns_stay_apart_by_key_in_any_insertion_order()
    test_an_offer_key_is_the_provider_type_and_zone_of_its_offer()
    test_an_offer_key_orders_by_provider_then_offer_then_zone()
    test_an_offer_key_writes_its_provider_offer_and_zone()
    print("test_cache_cooldowns: PASS")
