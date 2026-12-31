# =============================================================================
# test_catalogs.mojo: the cache of the launching providers' catalogs, as the
# scaler's shell reads and fills it.
#
# The port of the part of crates/js-lease-server/tests/server/catalog_cache.rs
# that calls `Catalogs` directly (the interval, a failed fetch, the count and the
# time of the fetches, a catalog never fetched, a catalog fetched and empty, a
# provider the cache does not hold, a second provider under one id) and of the
# test that the provider is not called with the cache's lock held.
#
# The provider is `CountingCloud` of `js_scaler_shell.testing`: a handle whose
# catalog the test sets, that counts the catalog calls and that, once given a
# `CacheProbe`, notes whether the cache of its own id was free during each call.
# Time is an explicit `Instant`; nothing sleeps.
#
# Not ported: `a_catalog_call_that_panics_is_a_failed_fetch` (a Mojo provider
# cannot panic; a call that raises is a failed fetch, which
# `test_a_failed_refresh_keeps_the_last_good_catalog` covers),
# `admission_reads_the_cache_and_never_calls_the_provider` (it goes through
# `POST /v1/jobs`, step J29), and the pool of the harness
# (`a_never_fetched_catalog_is_may_offer` keeps its cache half).
#
# The step's "catalogs of fixture answers" is
# `test_a_catalog_of_a_fake_clouds_answers_fills_the_cache`: the offers a cloud
# answers are the cache's view, in the catalog's order, and `fetched` counts them.
# The pricing and quota answer files of the cloud providers are those providers'
# own tests.
#
# Catches: a cache that fetches at each call, one that never fetches again, an
# interval off by a tick, a failure that empties or unreads the catalog, one that
# waits out the interval, a warning at each failed tick, a count that moves on a
# failed fetch, a fetch time taken from a failed attempt, a read that calls the
# provider, an unfetched or failed catalog read as an empty one (which would
# refuse work a cloud could serve), an empty catalog read as none, a read of an
# unknown provider that fails or reads as empty, a provider kept beside the one
# it replaces, and a refresh that holds the lock across the provider's call.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_elastic import Instant, Offer, OfferKey
from js_elastic_fake import Billing, ElasticFake, FakeClock
from js_scaler import HOUR_NS
from js_scaler.fixtures import offer as fixture_offer
from js_scaler_shell.catalogs import CatalogView, Catalogs
from js_scaler_shell.journal import Journal
from js_scaler_shell.testing import CountingCloud
from js_types import ProviderId

comptime HOUR_MS: UInt64 = 3_600_000

# The text every warning of a failed catalog read starts with.
comptime WARNING = "cannot read the provider's catalog"


def _t0() -> Instant:
    """The origin of the tests' explicit clock."""
    return Instant.from_millis(10_000)


def _after(at: Instant, ms: UInt64) -> Instant:
    return Instant.from_millis(at.millis() + ms)


def _offer(id: String, zone: String) raises -> Offer:
    """An offer of the type `id` in `zone`, at 129 cents an hour."""
    var made = fixture_offer(id, 129)
    made.zone = Optional[String](zone.copy())
    return made^


def _list_a() raises -> List[Offer]:
    var out = List[Offer]()
    out.append(_offer("type-a", "z1"))
    return out^


def _list_b() raises -> List[Offer]:
    var out = List[Offer]()
    out.append(_offer("type-b", "z1"))
    return out^


def _refresh(catalogs: Catalogs[CountingCloud], at: Instant) raises:
    catalogs.refresh_due(at, CancellationToken.never())


def _shows(shown: CatalogView, want: List[Offer]) -> Bool:
    """Whether `shown` is a read catalog of exactly `want`, in order."""
    if shown.unread or len(shown.offers) != len(want):
        return False
    for i in range(len(want)):
        if shown.offers[i] != want[i]:
            return False
    return True


def _warnings(journal: Journal) -> Int:
    var count = 0
    for line in journal.lines():
        if WARNING in line:
            count += 1
    return count


def _catalogs(
    cloud: CountingCloud, journal: Journal, refresh_ns: UInt64
) -> Catalogs[CountingCloud]:
    return Catalogs[CountingCloud]().with_journal(journal).with_provider(
        cloud, refresh_ns, HOUR_NS
    )


def test_the_cache_refreshes_on_the_interval() raises:
    """(ported) The cache fetches a provider's catalog on the first call, not
    again one millisecond before `catalog_refresh` has passed since the fetch,
    and again at exactly that time, where the view shows the new list."""
    var cloud = CountingCloud.new("interval-cloud")
    cloud.set(_list_a())
    var catalogs = _catalogs(cloud, Journal.recording(), 600 * 1_000_000_000)
    var id = cloud.id()
    _refresh(catalogs, _t0())
    assert_equal(cloud.calls(), 1)
    assert_true(_shows(catalogs.view(id, _t0()), _list_a()))
    cloud.set(_list_b())
    var just_before = _after(_t0(), 600_000 - 1)
    _refresh(catalogs, just_before)
    assert_equal(cloud.calls(), 1)
    assert_true(_shows(catalogs.view(id, just_before), _list_a()))
    var due = _t0().saturating_add(600_000)
    _refresh(catalogs, due)
    assert_equal(cloud.calls(), 2)
    assert_true(_shows(catalogs.view(id, due), _list_b()))


def test_a_failed_refresh_keeps_the_last_good_catalog() raises:
    """(ported) A fetch that fails keeps the last good catalog in view (offers,
    not unread), is tried again at the very next call and not after another
    interval, warns once for an outage however many fetches fail in it, and
    warns again for a failure after a fetch that worked."""
    var journal = Journal.recording()
    var cloud = CountingCloud.new("failing-cloud")
    cloud.set(_list_a())
    var catalogs = _catalogs(cloud, journal, HOUR_NS)
    var id = cloud.id()
    _refresh(catalogs, _t0())
    assert_equal(cloud.calls(), 1)
    assert_equal(_warnings(journal), 0)

    cloud.fail("the cloud is down")
    var due = _after(_t0(), HOUR_MS)
    _refresh(catalogs, due)
    assert_equal(cloud.calls(), 2)
    assert_true(_shows(catalogs.view(id, due), _list_a()))
    assert_equal(_warnings(journal), 1)

    var next = _after(due, 1)
    _refresh(catalogs, next)
    assert_equal(cloud.calls(), 3)
    assert_true(_shows(catalogs.view(id, next), _list_a()))
    assert_equal(_warnings(journal), 1)
    assert_true(journal.contains("the cloud is down"))
    assert_true(
        journal.contains(
            "cannot read the provider's catalog; the last one read stays in use"
            " and the read is tried again at each tick"
        )
    )

    cloud.set(_list_b())
    var recovered = _after(due, 2)
    _refresh(catalogs, recovered)
    assert_equal(cloud.calls(), 4)
    assert_true(_shows(catalogs.view(id, recovered), _list_b()))

    cloud.fail("the cloud is down again")
    var again = _after(recovered, HOUR_MS)
    _refresh(catalogs, again)
    assert_equal(cloud.calls(), 5)
    assert_true(_shows(catalogs.view(id, again), _list_b()))
    assert_equal(_warnings(journal), 2)


def test_the_first_failure_of_an_outage_is_logged_once() raises:
    """(ported) The warning of a failed read has the words an operator is told
    and is a warning, once for the first failure of an outage, with the
    provider's own error in it."""
    var journal = Journal.recording()
    var cloud = CountingCloud.new("outage-cloud")
    cloud.fail("the cloud's API did not answer")
    var catalogs = _catalogs(cloud, journal, HOUR_NS)
    _refresh(catalogs, _t0())
    _refresh(catalogs, _after(_t0(), 1))
    _refresh(catalogs, _after(_t0(), 2))
    assert_equal(cloud.calls(), 3)
    assert_equal(_warnings(journal), 1)
    var lines = journal.lines()
    var found = False
    for line in lines:
        if WARNING in line:
            found = True
            assert_true(line.startswith("WARN "), line)
            assert_true("the cloud's API did not answer" in line, line)
            assert_true(
                "the last one read stays in use and the read is tried again at"
                " each tick" in line,
                line,
            )
    assert_true(found)


def test_a_completed_fetch_is_counted_and_a_failed_one_is_not() raises:
    """(ported) `fetches` counts the fetches that completed: zero before any,
    one after a refresh that fetched, unchanged by a refresh that was not due,
    unchanged by a fetch that failed (the provider was called all the same),
    one more after a fetch that worked again, and zero for a provider the
    catalogs do not hold."""
    var cloud = CountingCloud.new("counted-cloud")
    cloud.set(_list_a())
    var catalogs = _catalogs(cloud, Journal.recording(), HOUR_NS)
    var id = cloud.id()
    assert_equal(catalogs.fetches(id), 0)

    _refresh(catalogs, _t0())
    assert_equal(cloud.calls(), 1)
    assert_equal(catalogs.fetches(id), 1)

    _refresh(catalogs, _after(_t0(), 1))
    assert_equal(cloud.calls(), 1)
    assert_equal(catalogs.fetches(id), 1)

    cloud.fail("the cloud is down")
    _refresh(catalogs, _after(_t0(), HOUR_MS))
    assert_equal(cloud.calls(), 2)
    assert_equal(catalogs.fetches(id), 1)

    cloud.set(_list_b())
    _refresh(catalogs, _after(_t0(), HOUR_MS + 1))
    assert_equal(cloud.calls(), 3)
    assert_equal(catalogs.fetches(id), 2)

    assert_equal(catalogs.fetches(ProviderId.new("stranger-cloud")), 0)


def test_the_fetch_time_and_offer_count_are_read_without_a_call() raises:
    """(ported) `fetched` names no fetch before the first, then the instant of
    the fetch that worked and the count of its offers; a failed fetch after it
    moves neither; reading it calls no provider; a provider the catalogs do not
    hold has none."""
    var cloud = CountingCloud.new("fetched-cloud")
    cloud.set(_list_a())
    var catalogs = _catalogs(cloud, Journal.recording(), HOUR_NS)
    var id = cloud.id()
    assert_false(Bool(catalogs.fetched(id)))
    _refresh(catalogs, _t0())
    var first = catalogs.fetched(id)
    assert_true(Bool(first))
    assert_true(first.value().at == _t0())
    assert_equal(first.value().offers, len(_list_a()))
    cloud.fail("the cloud is down")
    _refresh(catalogs, _after(_t0(), HOUR_MS))
    var kept = catalogs.fetched(id)
    assert_true(Bool(kept))
    assert_true(kept.value().at == _t0())
    assert_equal(kept.value().offers, len(_list_a()))
    assert_equal(cloud.calls(), 2)
    var reads = cloud.calls()
    _ = catalogs.fetched(id)
    _ = catalogs.view(id, _t0())
    assert_equal(cloud.calls(), reads)
    assert_false(Bool(catalogs.fetched(ProviderId.new("stranger-cloud"))))


def test_a_never_fetched_catalog_is_may_offer() raises:
    """(ported) A catalog never fetched, and one whose first fetch failed, read
    as unread ('may offer'); one that was fetched and is empty reads as an
    empty list."""
    var cloud = CountingCloud.new("unread-cloud")
    cloud.fail("the cloud is down")
    var catalogs = _catalogs(cloud, Journal.recording(), HOUR_NS)
    var id = cloud.id()
    assert_true(catalogs.view(id, _t0()).unread)
    _refresh(catalogs, _t0())
    assert_equal(cloud.calls(), 1)
    assert_true(catalogs.view(id, _t0()).unread)
    cloud.set(List[Offer]())
    _refresh(catalogs, _after(_t0(), 1))
    assert_equal(cloud.calls(), 2)
    var shown = catalogs.view(id, _after(_t0(), 1))
    assert_false(shown.unread)
    assert_equal(len(shown.offers), 0)


def test_an_empty_catalog_that_was_read_is_not_never() raises:
    """(ported) A catalog that was fetched and is empty reads as an empty list
    (no offers, none for pass 2) and is kept as that until the interval has
    passed, where one never fetched reads as unread."""
    var cloud = CountingCloud.new("empty-cloud")
    var catalogs = _catalogs(cloud, Journal.recording(), HOUR_NS)
    var id = cloud.id()
    assert_true(catalogs.view(id, _t0()).unread)
    _refresh(catalogs, _t0())
    assert_equal(cloud.calls(), 1)
    var shown = catalogs.view(id, _t0())
    assert_false(shown.unread)
    assert_equal(len(shown.offers), 0)
    assert_equal(len(catalogs.offers_for_pass2(id, _t0())), 0)
    _refresh(catalogs, _after(_t0(), HOUR_MS - 1))
    assert_equal(cloud.calls(), 1)


def test_a_provider_the_catalogs_do_not_hold_reads_as_unread() raises:
    """(ported) A provider id the catalogs do not hold reads as unread, offers
    pass 2 nothing, keeps no cool-down (an offer of a held provider is not
    hidden by it); catalogs with no provider refresh nothing."""
    var cloud = CountingCloud.new("known-cloud")
    var held = _offer("type-1", "z1")
    var one = List[Offer]()
    one.append(held.copy())
    cloud.set(one^)
    var catalogs = _catalogs(cloud, Journal.recording(), 24 * HOUR_NS)
    _refresh(catalogs, _t0())
    var stranger = ProviderId.new("stranger-cloud")
    assert_true(catalogs.view(stranger, _t0()).unread)
    assert_equal(len(catalogs.offers_for_pass2(stranger, _t0())), 0)
    catalogs.cool_down(OfferKey.of(stranger, held), _t0())
    var shown = catalogs.offers_for_pass2(cloud.id(), _t0())
    assert_equal(len(shown), 1)
    assert_true(shown[0] == held)

    var none = Catalogs[CountingCloud]()
    _refresh(none, _t0())
    assert_true(none.view(cloud.id(), _t0()).unread)
    assert_equal(cloud.calls(), 1)


def test_a_second_provider_with_the_same_id_replaces_the_first() raises:
    """(ported) A second provider given under the id of the first takes its
    place: a refresh calls only the second, and the view holds the second's
    catalog."""
    var first = CountingCloud.new("twin-cloud")
    var second = CountingCloud.new("twin-cloud")
    first.set(_list_a())
    second.set(_list_b())
    var catalogs = Catalogs[CountingCloud]().with_journal(
        Journal.recording()
    ).with_provider(first, HOUR_NS, HOUR_NS).with_provider(
        second, HOUR_NS, HOUR_NS
    )
    _refresh(catalogs, _t0())
    assert_equal(first.calls(), 0)
    assert_equal(second.calls(), 1)
    assert_true(_shows(catalogs.view(first.id(), _t0()), _list_b()))


def test_providers_are_held_in_the_order_of_their_ids_whatever_the_order_given() raises:
    """(new) Providers given by descending id are all held and each reads its own
    catalog; the probe of a provider the catalogs do not hold says its lock is free."""
    var later = CountingCloud.new("zz-cloud")
    var earlier = CountingCloud.new("aa-cloud")
    later.set(_list_a())
    earlier.set(_list_b())
    var catalogs = Catalogs[CountingCloud]().with_journal(
        Journal.recording()
    ).with_provider(later, HOUR_NS, HOUR_NS).with_provider(earlier, HOUR_NS, HOUR_NS)
    _refresh(catalogs, _t0())
    assert_true(_shows(catalogs.view(later.id(), _t0()), _list_a()))
    assert_true(_shows(catalogs.view(earlier.id(), _t0()), _list_b()))
    assert_true(catalogs.cache_is_free(ProviderId.new("stranger-cloud")))


def test_the_provider_is_not_called_while_the_cache_lock_is_held() raises:
    """(ported) The provider is not called with the cache's lock held: during
    the provider's catalog call a probe of the cache of the provider's own id
    says it is free, and once the call has answered the view shows the
    catalog."""
    var cloud = CountingCloud.new("probed-cloud")
    cloud.set(_list_a())
    var catalogs = _catalogs(cloud, Journal.recording(), HOUR_NS)
    cloud.watch(catalogs.probe())
    var id = cloud.id()
    assert_true(catalogs.cache_is_free(id))
    _refresh(catalogs, _t0())
    assert_equal(cloud.calls(), 1)
    var seen = cloud.free_during_calls()
    assert_equal(len(seen), 1)
    assert_true(seen[0])
    assert_true(catalogs.cache_is_free(id))
    assert_true(_shows(catalogs.view(id, _t0()), _list_a()))


def test_a_catalog_of_a_fake_clouds_answers_fills_the_cache() raises:
    """(new, the step's catalogs of fixture answers) The offers a cloud answers
    are the cache's view in the catalog's order, `fetched` counts them and the
    fetch is counted once; a second refresh before the interval calls nothing.
    The cloud is the in-memory elastic fake, which answers the offers it was
    given."""
    var offers = List[Offer]()
    offers.append(_offer("type-a", "z1"))
    offers.append(_offer("type-b", "z2"))
    offers.append(_offer("type-c", "z1"))
    var cloud = ElasticFake(FakeClock(1_000_000_000_000), Billing.Lambda, offers.copy())
    var catalogs = Catalogs[ElasticFake]().with_journal(
        Journal.recording()
    ).with_provider(cloud, HOUR_NS, HOUR_NS)
    var id = cloud.id()
    assert_true(catalogs.view(id, _t0()).unread)
    catalogs.refresh_due(_t0(), CancellationToken.never())
    var shown = catalogs.view(id, _t0())
    assert_false(shown.unread)
    assert_equal(len(shown.offers), 3)
    for i in range(3):
        assert_true(shown.offers[i] == offers[i])
    assert_equal(catalogs.fetches(id), 1)
    var fetched = catalogs.fetched(id)
    assert_true(Bool(fetched))
    assert_equal(fetched.value().offers, 3)
    catalogs.refresh_due(_after(_t0(), 1), CancellationToken.never())
    assert_equal(catalogs.fetches(id), 1)


def main() raises:
    test_the_cache_refreshes_on_the_interval()
    print("test_the_cache_refreshes_on_the_interval: PASS")
    test_a_failed_refresh_keeps_the_last_good_catalog()
    print("test_a_failed_refresh_keeps_the_last_good_catalog: PASS")
    test_the_first_failure_of_an_outage_is_logged_once()
    print("test_the_first_failure_of_an_outage_is_logged_once: PASS")
    test_a_completed_fetch_is_counted_and_a_failed_one_is_not()
    print("test_a_completed_fetch_is_counted_and_a_failed_one_is_not: PASS")
    test_the_fetch_time_and_offer_count_are_read_without_a_call()
    print("test_the_fetch_time_and_offer_count_are_read_without_a_call: PASS")
    test_a_never_fetched_catalog_is_may_offer()
    print("test_a_never_fetched_catalog_is_may_offer: PASS")
    test_an_empty_catalog_that_was_read_is_not_never()
    print("test_an_empty_catalog_that_was_read_is_not_never: PASS")
    test_a_provider_the_catalogs_do_not_hold_reads_as_unread()
    print("test_a_provider_the_catalogs_do_not_hold_reads_as_unread: PASS")
    test_a_second_provider_with_the_same_id_replaces_the_first()
    print("test_a_second_provider_with_the_same_id_replaces_the_first: PASS")
    test_the_provider_is_not_called_while_the_cache_lock_is_held()
    print("test_the_provider_is_not_called_while_the_cache_lock_is_held: PASS")
    test_a_catalog_of_a_fake_clouds_answers_fills_the_cache()
    print("test_a_catalog_of_a_fake_clouds_answers_fills_the_cache: PASS")
    test_providers_are_held_in_the_order_of_their_ids_whatever_the_order_given()
    print("test_providers_are_held_in_the_order_of_their_ids_whatever_the_order_given: PASS")
