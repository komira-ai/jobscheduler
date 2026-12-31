# =============================================================================
# test_catalogs_refusals.mojo: which answers of an acquire make the cache fetch
# the catalog again.
#
# The port of `refusal_case` and the tests built on it in crates/js-lease-server/
# tests/server/catalog_cache.rs (a refusal for capacity or quota invalidates the
# cache, one for shape or denial does not, a refusal of a provider the catalogs
# do not hold invalidates nothing, an answer that is not a refusal invalidates
# nothing). The Rust tests make the answer through the real launcher; the launcher
# hands each answer to `Catalogs.acquired` (`test_launch.mojo`,
# `test_an_answer_is_handed_to_the_catalogs`), and these tests hand it directly.
#
# Catches: an offer list that outlives the capacity it described, a quota refusal
# read as a fact about the request and not about the account's catalog, a refusal
# about the request or the key that makes every launch fetch the catalog again, a
# refusal that invalidates every cache or is keyed by the wrong id, an answer
# that says nothing read as a reason to fetch, an invalidation that is not
# cleared by the one fetch it makes due, and stale offers that are not readable
# until the fetch has replaced them.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_elastic import Acquired, Instant, Offer, Reason, Refusal, RefusalCode
from js_scaler import HOUR_NS
from js_scaler.fixtures import offer as fixture_offer
from js_scaler_shell.catalogs import Catalogs
from js_scaler_shell.journal import Journal
from js_scaler_shell.testing import CountingCloud
from js_types import ProviderId


def _t0() -> Instant:
    return Instant.from_millis(10_000)


def _after(at: Instant, ms: UInt64) -> Instant:
    return Instant.from_millis(at.millis() + ms)


def _list_a() raises -> List[Offer]:
    var made = fixture_offer("type-a", 129)
    made.zone = Optional[String]("z1")
    var out = List[Offer]()
    out.append(made^)
    return out^


def _refresh(catalogs: Catalogs[CountingCloud], at: Instant) raises:
    catalogs.refresh_due(at, CancellationToken.never())


def _refusal(code: RefusalCode) -> Acquired:
    return Acquired.Refused(
        Refusal(code=code, reason=Reason.Api("refused"))
    )


def _view_is_list_a(catalogs: Catalogs[CountingCloud], id: ProviderId, at: Instant) raises -> Bool:
    var shown = catalogs.view(id, at)
    if shown.unread or len(shown.offers) != 1:
        return False
    return shown.offers[0] == _list_a()[0]


def _refusal_case(code: RefusalCode, invalidates: Bool) raises:
    """A catalog fetched at the origin, then an acquire answered with a refusal
    for `code`. The offers stay readable after the refusal, and the next call to
    refresh is due (and fetches, once) exactly when `invalidates`, and not again
    after that."""
    var cloud = CountingCloud.new("refusal-cloud")
    cloud.set(_list_a())
    var catalogs = Catalogs[CountingCloud]().with_journal(
        Journal.recording()
    ).with_provider(cloud, HOUR_NS, HOUR_NS)
    var id = cloud.id()
    _refresh(catalogs, _t0())
    assert_equal(cloud.calls(), 1)

    catalogs.acquired(id, _refusal(code))

    var next = _after(_t0(), 1)
    assert_true(_view_is_list_a(catalogs, id, next))
    _refresh(catalogs, next)
    if invalidates:
        assert_equal(cloud.calls(), 2)
        _refresh(catalogs, _after(_t0(), 2))
    assert_equal(cloud.calls(), 2 if invalidates else 1)
    assert_true(_view_is_list_a(catalogs, id, _after(_t0(), 2)))


def test_a_capacity_refusal_invalidates_the_cache() raises:
    """(ported) A provider's refusal for capacity makes the next refresh fetch
    the catalog again although the interval has not passed, the stale offers are
    readable until it has, and the one fetch clears the invalidation."""
    _refusal_case(RefusalCode.Capacity, True)


def test_a_quota_refusal_invalidates_the_cache() raises:
    """(ported) The same for a refusal for quota."""
    _refusal_case(RefusalCode.Quota, True)


def test_a_shape_refusal_does_not_invalidate_the_cache() raises:
    """(ported) A refusal for shape (the request does not fit what the provider
    knows) leaves the cache alone: the next refresh makes no call."""
    _refusal_case(RefusalCode.Shape, False)


def test_a_denied_refusal_does_not_invalidate_the_cache() raises:
    """(ported) A refusal for denial (the key is refused) leaves the cache
    alone: the next refresh makes no call."""
    _refusal_case(RefusalCode.Denied, False)


def test_a_refusal_of_an_unknown_provider_invalidates_nothing() raises:
    """(ported) A refusal for capacity reported for a provider id the catalogs do
    not hold invalidates none of the caches they do hold."""
    var cloud = CountingCloud.new("held-cloud")
    cloud.set(_list_a())
    var catalogs = Catalogs[CountingCloud]().with_journal(
        Journal.recording()
    ).with_provider(cloud, HOUR_NS, HOUR_NS)
    _refresh(catalogs, _t0())
    var stranger = ProviderId.new("stranger-cloud")
    catalogs.acquired(stranger, _refusal(RefusalCode.Capacity))
    _refresh(catalogs, _after(_t0(), 1))
    assert_equal(cloud.calls(), 1)


def test_an_answer_that_is_not_a_refusal_invalidates_nothing() raises:
    """(ported) Answers that are not refusals (no answer, a deferred launch)
    invalidate nothing."""
    var cloud = CountingCloud.new("silent-cloud")
    cloud.set(_list_a())
    var catalogs = Catalogs[CountingCloud]().with_journal(
        Journal.recording()
    ).with_provider(cloud, HOUR_NS, HOUR_NS)
    var id = cloud.id()
    _refresh(catalogs, _t0())
    catalogs.acquired(id, Acquired.Unknown())
    catalogs.acquired(id, Acquired.Deferred(30_000))
    _refresh(catalogs, _after(_t0(), 1))
    assert_equal(cloud.calls(), 1)


def test_invalidated_offers_stay_readable_until_the_fetch_replaces_them() raises:
    """(ported) After a capacity refusal the offers read are still the old ones
    (for admission and for pass 2) until the fetch that the refusal made due has
    replaced them with the new list; the fetch is made by the first refresh,
    not by the refusal."""
    var cloud = CountingCloud.new("stale-cloud")
    cloud.set(_list_a())
    var catalogs = Catalogs[CountingCloud]().with_journal(
        Journal.recording()
    ).with_provider(cloud, HOUR_NS, HOUR_NS)
    var id = cloud.id()
    _refresh(catalogs, _t0())
    var other = fixture_offer("type-b", 129)
    other.zone = Optional[String]("z1")
    var replaced = List[Offer]()
    replaced.append(other.copy())
    cloud.set(replaced^)

    catalogs.acquired(id, _refusal(RefusalCode.Capacity))
    assert_equal(cloud.calls(), 1)
    var now = _after(_t0(), 1)
    assert_true(_view_is_list_a(catalogs, id, now))
    var pass2 = catalogs.offers_for_pass2(id, now)
    assert_equal(len(pass2), 1)
    assert_true(pass2[0] == _list_a()[0])

    _refresh(catalogs, now)
    assert_equal(cloud.calls(), 2)
    var after = catalogs.view(id, now)
    assert_false(after.unread)
    assert_equal(len(after.offers), 1)
    assert_true(after.offers[0] == other)


def main() raises:
    test_a_capacity_refusal_invalidates_the_cache()
    print("test_a_capacity_refusal_invalidates_the_cache: PASS")
    test_a_quota_refusal_invalidates_the_cache()
    print("test_a_quota_refusal_invalidates_the_cache: PASS")
    test_a_shape_refusal_does_not_invalidate_the_cache()
    print("test_a_shape_refusal_does_not_invalidate_the_cache: PASS")
    test_a_denied_refusal_does_not_invalidate_the_cache()
    print("test_a_denied_refusal_does_not_invalidate_the_cache: PASS")
    test_a_refusal_of_an_unknown_provider_invalidates_nothing()
    print("test_a_refusal_of_an_unknown_provider_invalidates_nothing: PASS")
    test_an_answer_that_is_not_a_refusal_invalidates_nothing()
    print("test_an_answer_that_is_not_a_refusal_invalidates_nothing: PASS")
    test_invalidated_offers_stay_readable_until_the_fetch_replaces_them()
    print("test_invalidated_offers_stay_readable_until_the_fetch_replaces_them: PASS")
