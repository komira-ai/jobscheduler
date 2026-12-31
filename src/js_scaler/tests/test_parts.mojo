# =============================================================================
# test_parts.mojo: the small parts of the scaler that the step tests reach only
# in passing: the names the modes and reasons write, the equality of the records,
# the instant arithmetic, the ordered map, the providers of a pool and the
# offers of each.
#
# These are tests of the Mojo port alone: the Rust crate shows the same through
# `Debug`, `PartialEq` and its own helpers, which its step tests use without
# naming.
#
# Catches: a name written for the wrong variant, an equality that ignores a
# member, an instant that wraps below the epoch, a map that is equal to one with
# another key or value, a later provider read as the first, and an unknown
# provider that is not the first's.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Offer
from js_scaler import (
    Blocked,
    Brake,
    Cooldown,
    CooldownReason,
    HelloDimension,
    LaunchMode,
    Millis,
    OfferCooldown,
    Phase,
    PlanLine,
    Record,
    Records,
    Settings,
    StoredExec,
)
from js_scaler.fixtures import HOUR, MINUTE, at, offer, pool, record, request, settings
from js_scaler.ordered import OrderedMap, map_eq, set_contains, set_insert
from js_scaler.settings import ProviderSettings
from js_types import ProviderId, RequestId


# (new)
def test_the_modes_and_reasons_write_their_names() raises:
    assert_equal(String(LaunchMode.Plan), "Plan")
    assert_equal(String(LaunchMode.Live), "Live")
    assert_equal(String(StoredExec.Container), "Container")
    assert_equal(String(StoredExec.SandboxExec), "SandboxExec")
    assert_equal(String(CooldownReason.BootFailed), "BootFailed")
    assert_equal(String(CooldownReason.Quota), "Quota")
    assert_equal(String(CooldownReason.Denied), "Denied")
    assert_equal(String(CooldownReason.Shape), "Shape")
    var names = List[String]()
    names.append("Checking")
    names.append("Unavailable")
    names.append("Plan")
    names.append("Tripped")
    names.append("PoolName")
    names.append("ListFailed")
    names.append("BootFailed")
    names.append("Quota")
    names.append("Denied")
    names.append("Shape")
    names.append("Deferred")
    names.append("Entropy")
    names.append("Unpriced")
    names.append("MaxInstances")
    names.append("MaxSpend")
    names.append("MaxSpendDay")
    names.append("MaxSpendTotal")
    var all = List[Blocked]()
    all.append(Blocked.Checking)
    all.append(Blocked.Unavailable)
    all.append(Blocked.Plan)
    all.append(Blocked.Tripped)
    all.append(Blocked.PoolName)
    all.append(Blocked.ListFailed)
    all.append(Blocked.BootFailed)
    all.append(Blocked.Quota)
    all.append(Blocked.Denied)
    all.append(Blocked.Shape)
    all.append(Blocked.Deferred)
    all.append(Blocked.Entropy)
    all.append(Blocked.Unpriced)
    all.append(Blocked.MaxInstances)
    all.append(Blocked.MaxSpend)
    all.append(Blocked.MaxSpendDay)
    all.append(Blocked.MaxSpendTotal)
    for i in range(len(all)):
        assert_equal(String(all[i]), names[i])


# (new)
def test_a_brake_writes_its_count_and_its_trip() raises:
    var plain = Brake(failures=2, tripped_at=Optional[Millis]())
    assert_equal(String(plain), "Brake { failures: 2, tripped_at: None }")
    var tripped = Brake(failures=3, tripped_at=Optional[Millis](at(5)))
    assert_true(String(tripped).find("tripped_at: Some(").or_else(-1) >= 0)
    assert_true(tripped != plain)


# (new)
def test_an_instant_goes_back_but_never_below_the_epoch() raises:
    var now = Millis.new(5000)
    assert_equal(now.back(2_000_000_000).as_millis(), 3000)
    assert_equal(now.back(5_000_000_000).as_millis(), 0)
    assert_equal(now.back(9_000_000_000).as_millis(), 0)
    assert_equal(String(now), "Millis(5000)")


# (new)
def test_maps_are_equal_only_with_the_same_keys_and_values() raises:
    var a = OrderedMap[String, UInt64]()
    var b = OrderedMap[String, UInt64]()
    assert_true(map_eq(a, b))
    a.insert(String("x"), 1)
    assert_false(map_eq(a, b))
    b.insert(String("y"), 1)
    assert_false(map_eq(a, b))
    var c = OrderedMap[String, UInt64]()
    c.insert(String("x"), 2)
    assert_false(map_eq(a, c))
    var d = OrderedMap[String, UInt64]()
    d.insert(String("x"), 1)
    assert_true(map_eq(a, d))
    var set = List[String]()
    assert_false(set_contains(set, String("x")))
    assert_true(set_insert(set, String("x")))
    assert_false(set_insert(set, String("x")))
    assert_true(set_contains(set, String("x")))


# (new)
def test_a_plan_line_is_equal_to_the_same_line_only() raises:
    var first = PlanLine(
        pool="gpu",
        request=RequestId.new("r1"),
        offer="a10",
        zone=Optional[String]("z1"),
        price_cents_per_hour=60,
    )
    var same = first.copy()
    assert_true(first == same)
    assert_false(first != same)
    var other = first.copy()
    other.price_cents_per_hour = 61
    assert_true(first != other)
    var elsewhere = first.copy()
    elsewhere.zone = Optional[String]()
    assert_true(first != elsewhere)


# (new)
def test_a_record_names_its_provider_only_when_it_is_an_id() raises:
    var none = record(Phase.Booting, 60, 0)
    assert_false(Bool(none.provider_id()))
    var named = record(Phase.Booting, 60, 0)
    named.provider = Optional[String]("cloud")
    assert_true(named.provider_id().value() == ProviderId.new("cloud"))
    var odd = record(Phase.Booting, 60, 0)
    odd.provider = Optional[String]("not an id")
    assert_false(Bool(odd.provider_id()))


# (new)
def test_offer_cooldowns_and_records_are_equal_member_by_member() raises:
    var a = OfferCooldown(
        provider="cloud",
        offer="a10",
        zone=Optional[String]("z1"),
        until=at(HOUR),
        pool="gpu",
        host="h1",
        failed=List[HelloDimension](),
    )
    var b = a.copy()
    assert_true(a == b)
    b.failed.append(HelloDimension.Cpu)
    assert_true(a != b)
    var c = b.copy()
    c.failed[0] = HelloDimension.Memory
    assert_true(b != c)

    var one = Records()
    var two = Records()
    assert_true(one == two)
    two.cooled_offers.append(a.copy())
    assert_true(one != two)
    one.cooled_offers.append(b^)
    assert_true(one != two)


# (new)
def test_the_providers_of_a_pool_are_the_first_then_the_later() raises:
    var limits = settings("gpu")
    limits.provider = ProviderId.new("first")
    limits.later.append(ProviderSettings.new(ProviderId.new("second"), "kind-b"))
    var providers = limits.providers()
    assert_equal(len(providers), 2)
    assert_true(providers[1].provider == ProviderId.new("second"))
    assert_true(
        limits.provider_of(Optional[ProviderId](ProviderId.new("second"))).provider
        == ProviderId.new("second")
    )
    assert_true(
        limits.provider_of(Optional[ProviderId](ProviderId.new("absent"))).provider
        == ProviderId.new("first")
    )
    assert_true(limits.provider_of(Optional[ProviderId]()).provider == ProviderId.new("first"))
    assert_true(limits.several())


# (new)
def test_the_offers_of_a_pool_are_those_of_the_provider_asked() raises:
    var limits = settings("gpu")
    limits.provider = ProviderId.new("first")
    var input_pool = pool(limits^)
    input_pool.offers = List[Offer]()
    input_pool.offers.append(offer("a10", 60))
    var later = List[Offer]()
    later.append(offer("b200", 90))
    later.append(offer("b300", 95))
    input_pool.later_offers.insert(ProviderId.new("second"), later^)
    assert_equal(len(input_pool.offers_of(Optional[ProviderId]())), 1)
    assert_equal(len(input_pool.offers_of(Optional[ProviderId](ProviderId.new("first")))), 1)
    assert_equal(len(input_pool.offers_of(Optional[ProviderId](ProviderId.new("second")))), 2)
    assert_equal(len(input_pool.offers_of(Optional[ProviderId](ProviderId.new("absent")))), 0)


# (new)
def test_a_boot_hold_is_a_third_of_the_boot_timeout_and_never_more_than_the_unknown_hold() raises:
    var limits = settings("gpu")
    assert_equal(limits.boot_hold(), limits.boot_timeout // 3)
    limits.unknown_hold = 60_000_000_000
    assert_equal(limits.boot_hold(), 60_000_000_000)


def main() raises:
    test_the_modes_and_reasons_write_their_names()
    test_a_brake_writes_its_count_and_its_trip()
    test_an_instant_goes_back_but_never_below_the_epoch()
    test_maps_are_equal_only_with_the_same_keys_and_values()
    test_a_plan_line_is_equal_to_the_same_line_only()
    test_a_record_names_its_provider_only_when_it_is_an_id()
    test_offer_cooldowns_and_records_are_equal_member_by_member()
    test_the_providers_of_a_pool_are_the_first_then_the_later()
    test_the_offers_of_a_pool_are_those_of_the_provider_asked()
    test_a_boot_hold_is_a_third_of_the_boot_timeout_and_never_more_than_the_unknown_hold()
    print("test_parts: PASS")
