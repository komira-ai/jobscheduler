# =============================================================================
# test_cache.mojo: the catalog cache with explicit instants as the clock: when
# a refresh is due, what a read gives before and after a fetch, what a failure
# keeps, what an invalidation does, the arithmetic of an `Instant`, and the
# text of `Catalog`, `Recorded` and `Fetched`.
#
# The port of the tests of crates/js-elastic/src/cache_tests.rs that concern
# `CatalogCache`, `Instant`, `Catalog` and `Recorded`, with the tests that run
# every function and branch of them. Rust's `record(now, Ok(v))` is
# `record(now, v)` and `record(now, Err(e))` is `record_error(now, e)`; a
# `Duration` is a `UInt64` of milliseconds.
# =============================================================================

from std.testing import (
    assert_equal,
    assert_false,
    assert_not_equal,
    assert_true,
)

from js_elastic import (
    Catalog,
    CatalogCache,
    Fetched,
    Instant,
    Offer,
    PriceUnit,
    ProviderError,
    Recorded,
)
from js_types import ExecMode

comptime HOUR: UInt64 = 3_600_000
comptime MS: UInt64 = 1
comptime SECOND: UInt64 = 1_000
comptime U64_MAX: UInt64 = 18446744073709551615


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


def _zoned(id: String, zone: String) -> Offer:
    return _offer(id, Optional[String](zone))


def _unzoned(id: String) -> Offer:
    return _offer(id, Optional[String]())


def _failure() -> ProviderError:
    return ProviderError("the cloud did not answer")


def _error_of(cache: CatalogCache) -> String:
    """The last error of `cache`, or a marker no error equals."""
    var error = cache.last_error()
    if error:
        return error.value().copy()
    return "<no error>"


def _offers_of(
    offers: List[Offer], age_ms: UInt64, stale: Bool
) -> Catalog:
    return Catalog.Offers(offers.copy(), age_ms, stale)


def _only(offer: Offer) -> List[Offer]:
    var out = List[Offer]()
    out.append(offer.copy())
    return out^


def test_the_cache_refreshes_on_the_interval() raises:
    """A refresh is due at once and at the interval's edge and not a millisecond before; a read gives the age and the stale flag; a second fetch replaces the offers. Catches an ignored interval or an edge off by a millisecond."""
    var t0 = UInt64(5_000)
    var cache = CatalogCache(HOUR)
    assert_true(cache.refresh_due(_at(t0)))
    var first = _only(_zoned("a", "z1"))
    assert_equal(cache.record(_at(t0), first.copy()), Recorded.Fetched())
    var before = _at(t0).saturating_add(HOUR - MS)
    assert_false(cache.refresh_due(before))
    assert_equal(cache.read(before), _offers_of(first, HOUR - MS, False))
    var due = _at(t0).saturating_add(HOUR)
    assert_true(cache.refresh_due(due))
    assert_equal(cache.read(due), _offers_of(first, HOUR, True))
    var second = List[Offer]()
    second.append(_zoned("b", "z2"))
    second.append(_unzoned("c"))
    assert_equal(cache.record(due, second.copy()), Recorded.Fetched())
    assert_false(cache.refresh_due(due))
    assert_equal(cache.read(due), _offers_of(second, UInt64(0), False))


def test_a_failed_refresh_keeps_the_last_good_catalog() raises:
    """A failed fetch keeps the good catalog readable, stays due at the next tick, is first only at the start of an outage, and a success clears the error. Catches a failure that empties the catalog or a retry that waits an interval."""
    var cache = CatalogCache(HOUR)
    var good = _only(_zoned("a", "z1"))
    _ = cache.record(_at(0), good.copy())
    var due = _at(0).saturating_add(HOUR)
    assert_equal(cache.record_error(due, _failure()), Recorded.Failed(True))
    assert_equal(_error_of(cache), "the cloud did not answer")
    assert_equal(cache.read(due), _offers_of(good, HOUR, True))
    var next_tick = due.saturating_add(SECOND)
    assert_true(cache.refresh_due(next_tick))
    assert_equal(
        cache.record_error(next_tick, _failure()), Recorded.Failed(False)
    )
    assert_equal(cache.read(next_tick), _offers_of(good, HOUR + SECOND, True))
    var fresh = _only(_unzoned("b"))
    assert_equal(cache.record(next_tick, fresh.copy()), Recorded.Fetched())
    assert_equal(_error_of(cache), "<no error>")
    assert_equal(cache.read(next_tick), _offers_of(fresh, UInt64(0), False))
    assert_false(cache.refresh_due(next_tick))
    assert_equal(
        cache.record_error(next_tick, _failure()), Recorded.Failed(True)
    )


def test_a_never_fetched_catalog_is_may_offer() raises:
    """A cache that never fetched reads as never, also after failed fetches, with the error kept and the fetch due. Catches a failure read as an empty catalog."""
    var cache = CatalogCache(HOUR)
    assert_equal(cache.read(_at(0)), Catalog.Never())
    assert_equal(_error_of(cache), "<no error>")
    assert_equal(cache.record_error(_at(0), _failure()), Recorded.Failed(True))
    assert_equal(cache.read(_at(1)), Catalog.Never())
    assert_equal(_error_of(cache), "the cloud did not answer")
    assert_true(cache.refresh_due(_at(1)))
    assert_equal(
        cache.record_error(_at(1), _failure()), Recorded.Failed(False)
    )
    assert_equal(cache.read(_at(2)), Catalog.Never())


def test_an_empty_catalog_that_was_read_is_not_never() raises:
    """A catalog that came empty reads as an empty list of offers, not as never. Catches an empty answer folded into never fetched."""
    var cache = CatalogCache(HOUR)
    _ = cache.record(_at(0), List[Offer]())
    assert_equal(
        cache.read(_at(0)), _offers_of(List[Offer](), UInt64(0), False)
    )
    assert_not_equal(cache.read(_at(0)), Catalog.Never())


def test_an_invalidation_makes_a_refresh_due_and_keeps_the_offers() raises:
    """An invalidation makes a refresh due and the offers stay readable and stale; the next fetch clears it and a failed fetch does not. Catches an invalidation that drops the offers or outlives its fetch."""
    var cache = CatalogCache(HOUR)
    var held = _only(_zoned("a", "z1"))
    _ = cache.record(_at(0), held.copy())
    cache.invalidate()
    assert_true(cache.refresh_due(_at(1)))
    assert_equal(cache.read(_at(1)), _offers_of(held, MS, True))
    _ = cache.record_error(_at(2), _failure())
    assert_true(cache.refresh_due(_at(3)))
    _ = cache.record(_at(3), held.copy())
    assert_false(cache.refresh_due(_at(4)))
    assert_equal(cache.read(_at(4)), _offers_of(held, MS, False))


def test_an_invalidation_before_any_fetch_reads_as_never() raises:
    """Invalidating a cache that never fetched leaves it never fetched and due. Catches an invalidation that makes up an empty catalog."""
    var cache = CatalogCache(HOUR)
    cache.invalidate()
    assert_equal(cache.read(_at(0)), Catalog.Never())
    assert_true(cache.refresh_due(_at(0)))


def test_an_instant_adds_and_saturates() raises:
    """An instant keeps its milliseconds, adds, saturates past the last instant, orders by time, and a read before the fetch has age zero. Catches an overflow that wraps a far end into the past."""
    assert_equal(_at(7).millis(), UInt64(7))
    assert_equal(_at(7).saturating_add(UInt64(3)), _at(10))
    assert_equal(_at(U64_MAX - 1).saturating_add(HOUR), _at(U64_MAX))
    assert_equal(_at(0).saturating_add(U64_MAX), _at(U64_MAX))
    assert_true(_at(1) < _at(2))
    var cache = CatalogCache(HOUR)
    _ = cache.record(_at(10), List[Offer]())
    assert_equal(
        cache.read(_at(5)), _offers_of(List[Offer](), UInt64(0), False)
    )


def test_the_fetch_time_and_offer_count_are_those_of_the_catalog_read() raises:
    """The fetch time and count are none before a catalog, those of the last catalog after a failure, and replaced by an empty one. Catches a time taken from a failed attempt or an empty catalog read as none."""
    var cache = CatalogCache(HOUR)
    assert_false(Bool(cache.fetched()))
    _ = cache.record_error(_at(5), _failure())
    assert_false(Bool(cache.fetched()))
    var two = List[Offer]()
    two.append(_zoned("a", "z1"))
    two.append(_unzoned("b"))
    _ = cache.record(_at(10), two^)
    assert_equal(cache.fetched().value(), Fetched(_at(10), 2))
    _ = cache.record_error(_at(20), _failure())
    assert_equal(cache.fetched().value(), Fetched(_at(10), 2))
    _ = cache.record(_at(30), List[Offer]())
    assert_equal(cache.fetched().value(), Fetched(_at(30), 0))


def test_an_instant_compares_in_every_direction() raises:
    """Every comparison of two instants follows their milliseconds, the equal pair included. Catches a comparison written the wrong way round."""
    var low = _at(1)
    var high = _at(2)
    assert_true(low < high)
    assert_false(high < low)
    assert_false(low < _at(1))
    assert_true(low <= high)
    assert_true(low <= _at(1))
    assert_false(high <= low)
    assert_true(high > low)
    assert_false(low > high)
    assert_false(low > _at(1))
    assert_true(high >= low)
    assert_true(low >= _at(1))
    assert_false(low >= high)
    assert_true(low == _at(1))
    assert_true(low != high)
    assert_false(low != _at(1))
    assert_equal(String(_at(5)), "Instant(5)")


def test_saturating_add_stops_at_the_last_instant() raises:
    """Adding to the last instant, or past it by the most, stays at the last instant. Catches a wrap to the origin."""
    assert_equal(_at(U64_MAX).saturating_add(UInt64(1)), _at(U64_MAX))
    assert_equal(_at(U64_MAX).saturating_add(U64_MAX), _at(U64_MAX))
    assert_equal(_at(U64_MAX - 5).saturating_add(UInt64(5)), _at(U64_MAX))
    assert_equal(_at(U64_MAX - 5).saturating_add(UInt64(4)), _at(U64_MAX - 1))
    assert_equal(_at(3).saturating_add(UInt64(0)), _at(3))


def test_a_catalog_knows_whether_it_is_never() raises:
    """`is_never` is true for the never fetched catalog and false for one with offers, empty or not, and the two differ by kind and by field. Catches a predicate that ignores the kind."""
    var never = Catalog.Never()
    var empty = Catalog.Offers(List[Offer](), UInt64(0), False)
    assert_true(never.is_never())
    assert_false(empty.is_never())
    assert_true(never == Catalog.Never())
    assert_true(never != empty)
    assert_true(empty != never)
    assert_true(empty == Catalog.Offers(List[Offer](), UInt64(0), False))
    assert_true(empty != Catalog.Offers(List[Offer](), UInt64(1), False))
    assert_true(empty != Catalog.Offers(List[Offer](), UInt64(0), True))
    var one = Catalog.Offers(_only(_unzoned("a")), UInt64(0), False)
    assert_true(empty != one)
    assert_true(one == Catalog.Offers(_only(_unzoned("a")), UInt64(0), False))
    assert_true(one != Catalog.Offers(_only(_unzoned("b")), UInt64(0), False))
    assert_equal(len(one.offers), 1)
    assert_equal(one.age_ms, UInt64(0))
    assert_false(one.stale)


def test_a_catalog_writes_its_kind() raises:
    """A never fetched catalog writes `Never` and one with offers writes its offers, age and stale flag. Catches a text that hides the offers."""
    assert_equal(String(Catalog.Never()), "Never")
    var text = String(Catalog.Offers(_only(_unzoned("a")), UInt64(5), True))
    assert_true(text.startswith("Offers { offers: ["))
    assert_true('id: "a"' in text)
    assert_true(text.endswith("stale: true }"))
    var empty = String(Catalog.Offers(List[Offer](), UInt64(5), False))
    assert_true(empty.startswith("Offers { offers: []"))
    assert_true(empty.endswith("stale: false }"))


def test_a_recorded_fetch_knows_its_kind() raises:
    """`Recorded` tells a fetch from a failure, a failure by whether it starts an outage, and writes its Debug text. Catches a predicate or text that mixes the two kinds."""
    var fetched = Recorded.Fetched()
    var first = Recorded.Failed(True)
    var later = Recorded.Failed(False)
    assert_true(fetched.is_fetched())
    assert_false(fetched.is_failed())
    assert_false(first.is_fetched())
    assert_true(first.is_failed())
    assert_true(first.first)
    assert_false(later.first)
    assert_true(fetched == Recorded.Fetched())
    assert_true(first == Recorded.Failed(True))
    assert_true(first != later)
    assert_true(fetched != first)
    assert_true(first != fetched)
    assert_equal(String(fetched), "Fetched")
    assert_equal(String(first), "Failed { first: true }")
    assert_equal(String(later), "Failed { first: false }")


def test_a_fetched_pair_compares_and_writes() raises:
    """`Fetched` compares by instant and count and writes both. Catches a comparison that looks at one field only."""
    var pair = Fetched(_at(10), 2)
    assert_true(pair == Fetched(_at(10), 2))
    assert_true(pair != Fetched(_at(11), 2))
    assert_true(pair != Fetched(_at(10), 3))
    var text = String(pair)
    assert_true(text.startswith("Fetched"))
    assert_true("Instant(10)" in text)
    assert_true("2" in text)


def test_a_catalog_writes_every_offer_in_order() raises:
    """A catalog of two offers writes both, separated by a comma. Catches a text that stops after the first offer."""
    var offers = _only(_unzoned("a"))
    offers.append(_unzoned("b"))
    var text = String(Catalog.Offers(offers^, UInt64(5), False))
    assert_true(
        String(_unzoned("a")) + ", " + String(_unzoned("b")) + "], age_ms: 5, stale: false }"
        in text
    )


def main() raises:
    test_the_cache_refreshes_on_the_interval()
    test_a_failed_refresh_keeps_the_last_good_catalog()
    test_a_never_fetched_catalog_is_may_offer()
    test_an_empty_catalog_that_was_read_is_not_never()
    test_an_invalidation_makes_a_refresh_due_and_keeps_the_offers()
    test_an_invalidation_before_any_fetch_reads_as_never()
    test_an_instant_adds_and_saturates()
    test_the_fetch_time_and_offer_count_are_those_of_the_catalog_read()
    test_an_instant_compares_in_every_direction()
    test_saturating_add_stops_at_the_last_instant()
    test_a_catalog_knows_whether_it_is_never()
    test_a_catalog_writes_its_kind()
    test_a_recorded_fetch_knows_its_kind()
    test_a_fetched_pair_compares_and_writes()
    test_a_catalog_writes_every_offer_in_order()
    print("test_cache: PASS")
