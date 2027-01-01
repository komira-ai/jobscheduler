# =============================================================================
# test_catalogs_cooldowns.mojo: the offers cooling down, as the cache hides them
# from pass 2 and shows them to admission.
#
# The port of the cool-down tests of crates/js-lease-server/tests/server/
# catalog_cache.rs: an offer cooled down is not picked until its cool-down ends
# (and admission still sees it), a cool-down belongs to one provider, one
# instance type and one zone, a later cool-down never shortens the first, a
# cool-down ends offers by their own ends, and cool-downs read back from the
# scaler's records last to their ends.
#
# Catches: a cool-down that ends early or late, one that hides the offer from
# admission (which would refuse work the offer can serve once it cools off), a key
# that leaves out the provider, the zone or the type, a later call, however early
# its own end, that replaces the end instead of keeping the later one, a
# forgetting that drops a cool-down still running (an offer put back too soon),
# and a cool-down read back after a restart that is dropped, moved to a fresh
# `offer_cooldown` from the restart, or shortened.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_elastic import Cooldowns, Instant, Offer, OfferKey
from js_scaler import HOUR_NS, MINUTE_NS
from js_scaler.fixtures import offer as fixture_offer
from js_scaler_shell.catalogs import Catalogs
from js_scaler_shell.journal import Journal
from js_scaler_shell.testing import CountingCloud
from js_types import ProviderId

comptime HOUR_MS: UInt64 = 3_600_000
comptime DAY_NS: UInt64 = 24 * HOUR_NS


def _t0() -> Instant:
    return Instant.from_millis(10_000)


def _after(at: Instant, ms: UInt64) -> Instant:
    return Instant.from_millis(at.millis() + ms)


def _offer(id: String, zone: String) raises -> Offer:
    var made = fixture_offer(id, 129)
    made.zone = Optional[String](zone.copy())
    return made^


def _list(a: Offer, b: Offer) -> List[Offer]:
    var out = List[Offer]()
    out.append(a.copy())
    out.append(b.copy())
    return out^


def _refresh(catalogs: Catalogs[CountingCloud], at: Instant) raises:
    catalogs.refresh_due(at, CancellationToken.never())


def _same(got: List[Offer], want: List[Offer]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def _one(offer: Offer) -> List[Offer]:
    var out = List[Offer]()
    out.append(offer.copy())
    return out^


def _single(cloud: CountingCloud, refresh_ns: UInt64, cooldown_ns: UInt64) -> Catalogs[CountingCloud]:
    return Catalogs[CountingCloud]().with_journal(Journal.recording()).with_provider(
        cloud, refresh_ns, cooldown_ns
    )


def test_a_cooled_down_offer_is_not_picked_until_the_cooldown_ends() raises:
    """(ported) An offer cooled down at the origin is left out of the offers
    pass 2 may pick from until its provider's `offer_cooldown` has passed (one
    millisecond short of it it is still out, at it the offer is back), while the
    view admission reads holds it throughout."""
    var cloud = CountingCloud.new("cooling-cloud")
    var one = _offer("type-1", "z1")
    var two = _offer("type-2", "z1")
    cloud.set(_list(one, two))
    var catalogs = _single(cloud, DAY_NS, HOUR_NS)
    var id = cloud.id()
    _refresh(catalogs, _t0())
    catalogs.cool_down(OfferKey.of(id, one), _t0())
    var instants = List[Instant]()
    instants.append(_t0())
    instants.append(_after(_t0(), HOUR_MS - 1))
    for at in instants:
        assert_true(_same(catalogs.offers_for_pass2(id, at), _one(two)))
        assert_true(_same(catalogs.view(id, at).offers, _list(one, two)))
    var ended = _after(_t0(), HOUR_MS)
    assert_true(_same(catalogs.offers_for_pass2(id, ended), _list(one, two)))
    assert_true(_same(catalogs.view(id, ended).offers, _list(one, two)))


def test_a_cooldown_is_keyed_by_provider_instance_type_and_zone() raises:
    """(ported) A cool-down belongs to one provider, one instance type and one
    zone: of two providers offering the same three offers, cooling down one type
    in one zone of the first leaves that type in the other zone, the other type,
    and all of the second provider's offers in."""
    var first = CountingCloud.new("keyed-a")
    var second = CountingCloud.new("keyed-b")
    var cooled = _offer("t1", "z1")
    var other_zone = _offer("t1", "z2")
    var other_type = _offer("t2", "z1")
    var all = List[Offer]()
    all.append(cooled.copy())
    all.append(other_zone.copy())
    all.append(other_type.copy())
    first.set(all.copy())
    second.set(all.copy())
    var catalogs = Catalogs[CountingCloud]().with_journal(
        Journal.recording()
    ).with_provider(first, DAY_NS, HOUR_NS).with_provider(second, DAY_NS, HOUR_NS)
    _refresh(catalogs, _t0())
    assert_equal(first.calls(), 1)
    assert_equal(second.calls(), 1)
    catalogs.cool_down(OfferKey.of(first.id(), cooled), _t0())
    assert_true(
        _same(catalogs.offers_for_pass2(first.id(), _t0()), _list(other_zone, other_type))
    )
    assert_true(_same(catalogs.offers_for_pass2(second.id(), _t0()), all))


def test_a_second_cooldown_never_shortens_the_first() raises:
    """(ported) Cooling an offer down again never shortens the cool-down it has:
    one started half an hour in, then one started at the origin, still ends the
    offer's cool-down at an hour and a half."""
    var cloud = CountingCloud.new("lengthening-cloud")
    var one = _offer("type-1", "z1")
    var two = _offer("type-2", "z1")
    cloud.set(_list(one, two))
    var catalogs = _single(cloud, DAY_NS, HOUR_NS)
    var id = cloud.id()
    _refresh(catalogs, _t0())
    var key = OfferKey.of(id, one)
    catalogs.cool_down(key.copy(), _after(_t0(), HOUR_MS // 2))
    catalogs.cool_down(key.copy(), _t0())
    var still = _after(_t0(), HOUR_MS + HOUR_MS // 2 - 1)
    assert_true(_same(catalogs.offers_for_pass2(id, still), _one(two)))
    var ended = _after(_t0(), HOUR_MS + HOUR_MS // 2)
    assert_true(_same(catalogs.offers_for_pass2(id, ended), _list(one, two)))


def test_forget_expired_drops_only_ended_cooldowns() raises:
    """(ported) Cooling an offer down forgets only the cool-downs that have
    ended: with a long cool-down (an hour) and a short one (ten minutes) started
    at the origin, cooling a third offer down once the short one has ended leaves
    the long one in force until its own end, the short one's offer back in, and
    the third offer out."""
    var long = CountingCloud.new("long-cloud")
    var short = CountingCloud.new("short-cloud")
    var one = _offer("type-1", "z1")
    var two = _offer("type-2", "z1")
    long.set(_list(one, two))
    short.set(_list(one, two))
    var catalogs = Catalogs[CountingCloud]().with_journal(
        Journal.recording()
    ).with_provider(long, DAY_NS, HOUR_NS).with_provider(short, DAY_NS, 10 * MINUTE_NS)
    _refresh(catalogs, _t0())
    catalogs.cool_down(OfferKey.of(long.id(), one), _t0())
    catalogs.cool_down(OfferKey.of(short.id(), one), _t0())
    var ten_minutes = _after(_t0(), 600_000)
    catalogs.cool_down(OfferKey.of(long.id(), two), ten_minutes)
    assert_equal(len(catalogs.offers_for_pass2(long.id(), ten_minutes)), 0)
    assert_true(_same(catalogs.offers_for_pass2(short.id(), ten_minutes), _list(one, two)))
    var almost = _after(_t0(), HOUR_MS - 1)
    assert_equal(len(catalogs.offers_for_pass2(long.id(), almost)), 0)
    var ended = _after(_t0(), HOUR_MS)
    assert_true(_same(catalogs.offers_for_pass2(long.id(), ended), _one(one)))


def test_cooldowns_held_from_the_records_last_to_their_ends() raises:
    """(ported) Cool-downs read back from the scaler's records and held by the
    catalogs leave each offer out of pass 2's offers up to its own end and not
    past it, whatever the provider's `offer_cooldown`; a later hold with an
    earlier end does not bring the end forward; and a cool-down of a provider the
    catalogs do not hold hides none of the held provider's offers."""
    var cloud = CountingCloud.new("held-cloud")
    var one = _offer("type-1", "z1")
    var two = _offer("type-2", "z1")
    cloud.set(_list(one, two))
    var catalogs = _single(cloud, DAY_NS, HOUR_NS)
    var id = cloud.id()
    _refresh(catalogs, _t0())
    var end = _after(_t0(), 3 * HOUR_MS)
    var stranger = ProviderId.new("stranger-cloud")
    var read = Cooldowns()
    read.hold_until(OfferKey.of(id, one), end)
    read.hold_until(OfferKey.of(stranger, two), end)
    catalogs.hold(read)
    var earlier = Cooldowns()
    earlier.hold_until(OfferKey.of(id, one), _after(_t0(), 10))
    catalogs.hold(earlier)
    var instants = List[Instant]()
    instants.append(_t0())
    instants.append(_after(_t0(), 3 * HOUR_MS - 1))
    for at in instants:
        assert_true(_same(catalogs.offers_for_pass2(id, at), _one(two)))
    assert_true(_same(catalogs.offers_for_pass2(id, end), _list(one, two)))


def test_a_cooldown_of_a_provider_that_is_not_held_is_not_kept_but_hold_keeps_it() raises:
    """(new) A cool-down of a provider the catalogs do not hold hides none of
    the held provider's offers, when it is made directly and when it is held
    from the records, and such a provider reads as unread with nothing for
    pass 2."""
    var cloud = CountingCloud.new("only-cloud")
    var one = _offer("type-1", "z1")
    cloud.set(_one(one))
    var catalogs = _single(cloud, DAY_NS, HOUR_NS)
    var id = cloud.id()
    _refresh(catalogs, _t0())
    var stranger = ProviderId.new("stranger-cloud")
    catalogs.cool_down(OfferKey.of(stranger, one), _t0())
    var held = Cooldowns()
    held.hold_until(OfferKey.of(stranger, one), _after(_t0(), HOUR_MS))
    catalogs.hold(held)
    assert_true(_same(catalogs.offers_for_pass2(id, _t0()), _one(one)))
    assert_equal(len(catalogs.offers_for_pass2(stranger, _t0())), 0)
    assert_true(catalogs.view(stranger, _t0()).unread)
    assert_true(_same(catalogs.view(id, _t0()).offers, _one(one)))


def main() raises:
    test_a_cooled_down_offer_is_not_picked_until_the_cooldown_ends()
    print("test_a_cooled_down_offer_is_not_picked_until_the_cooldown_ends: PASS")
    test_a_cooldown_is_keyed_by_provider_instance_type_and_zone()
    print("test_a_cooldown_is_keyed_by_provider_instance_type_and_zone: PASS")
    test_a_second_cooldown_never_shortens_the_first()
    print("test_a_second_cooldown_never_shortens_the_first: PASS")
    test_forget_expired_drops_only_ended_cooldowns()
    print("test_forget_expired_drops_only_ended_cooldowns: PASS")
    test_cooldowns_held_from_the_records_last_to_their_ends()
    print("test_cooldowns_held_from_the_records_last_to_their_ends: PASS")
    test_a_cooldown_of_a_provider_that_is_not_held_is_not_kept_but_hold_keeps_it()
    print("test_a_cooldown_of_a_provider_that_is_not_held_is_not_kept_but_hold_keeps_it: PASS")
