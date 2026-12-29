# =============================================================================
# test_failover_walk.mojo: failover of pass 2 (`AcquireMemory.next`): what the
# walk asks next after a provider refuses an acquire, driven by a loop that
# plays the scaler's pass 2 over scripted answers and an injected instant.
#
# The port of the tests of crates/js-sched/tests/failover.rs that drive the
# walk (`capacity_falls_through_zone_then_offer_then_provider`,
# `quota_passes_over_that_type_for_quota_backoff`,
# `every_offer_refused_ends_the_attempt_and_waits_acquire_retry`,
# `a_wait_that_is_not_a_refusal_stays_the_picks_wait`,
# `a_followed_offer_that_left_the_catalog_falls_back_to_the_full_pick`). The
# memory's own state is in test_failover_memory.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    AcquireId,
    Acquired,
    Demand,
    Extra,
    Held,
    HostRef,
    HostStatus,
    Instant,
    Offer,
    OfferKey,
    PriceUnit,
    Reason,
    Refusal,
    RefusalCode,
)
from js_sched.acquire import (
    AcquireInput,
    ProviderView,
    Skip,
    SkipReason,
    Waiting,
)
from js_sched.failover import (
    AcquireMemory,
    Declined,
    Next,
    PassUntil,
    PassedOver,
    Refused,
)
from js_types import (
    ExecMode,
    JobNetwork,
    ProviderId,
    RequestId,
    Resources,
)

comptime GIB: UInt64 = 1 << 30
# The quota backoff (one hour) and the acquire retry (one minute), in
# milliseconds.
comptime BACKOFF: UInt64 = 3_600_000
comptime RETRY: UInt64 = 60_000


def _demand() raises -> Demand:
    """A demand for four cores and 16 GiB, with no accelerator."""
    return Demand(
        resources=Resources.new(UInt64(4000), UInt64(16) * GIB, UInt64(0), None),
        disk_bytes=None,
        os=None,
        arch=None,
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=None,
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _offer(id: String, zone: Optional[String], price: Optional[UInt64]) -> Offer:
    """An available Linux offer `id` in `zone` of eight cores and 32 GiB, at
    `price` cents an hour."""
    return Offer(
        id=id,
        zone=zone,
        cpu_millis=UInt64(8000),
        memory_bytes=UInt64(32) * GIB,
        disk_bytes=UInt64(100) * GIB,
        accelerator=None,
        os="linux",
        arch="x86_64",
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=price,
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )


def _o(id: String, zone: String, price: UInt64) -> Offer:
    return _offer(id, Optional[String](zone), Optional[UInt64](price))


def _id(name: String) raises -> ProviderId:
    return ProviderId.new(name)


def _request(name: String) raises -> RequestId:
    return RequestId.new(name)


def _acq(n: Int) raises -> AcquireId:
    return AcquireId.new(String("acq-", n))


def _ms(millis: UInt64) -> Instant:
    return Instant.from_millis(millis)


def _provider(name: String, offers: List[Offer]) raises -> ProviderView:
    """The provider `name` with `offers`, enabled and holding nothing."""
    return ProviderView(_id(name), offers.copy())


def _one(var a: Offer) -> List[Offer]:
    var out = List[Offer]()
    out.append(a^)
    return out^


def _two(var a: Offer, var b: Offer) -> List[Offer]:
    var out = List[Offer]()
    out.append(a^)
    out.append(b^)
    return out^


def _three(var a: Offer, var b: Offer, var c: Offer) -> List[Offer]:
    var out = List[Offer]()
    out.append(a^)
    out.append(b^)
    out.append(c^)
    return out^


def _views(var a: ProviderView) -> List[ProviderView]:
    var out = List[ProviderView]()
    out.append(a^)
    return out^


def _views2(var a: ProviderView, var b: ProviderView) -> List[ProviderView]:
    var out = List[ProviderView]()
    out.append(a^)
    out.append(b^)
    return out^


def _input(job: Demand, providers: List[ProviderView]) -> AcquireInput:
    return AcquireInput(job.copy(), providers.copy())


def _refuse(code: RefusalCode) -> Acquired:
    return Acquired.Refused(Refusal(code, Reason.Api("scripted")))


def _capacity() -> Acquired:
    return _refuse(RefusalCode.Capacity)


def _quota() -> Acquired:
    return _refuse(RefusalCode.Quota)


def _accepted() -> Acquired:
    return Acquired.Accepted(
        Held(
            id=HostRef("i-1"),
            acquire="acq",
            name=None,
            offer="x",
            zone=None,
            status=HostStatus.Booting(),
            ends_unix_seconds=None,
        ),
        List[Extra](),
    )


def _asked(provider: String, offer: String, zone: String) -> String:
    """One offer asked, as the walk prints it."""
    return String(provider, "/", offer, "/", zone)


def _zone_text(zone: Optional[String]) -> String:
    if zone:
        return zone.value()
    return String("-")


struct _Script(Copyable, Movable):
    """What the provider answers, by a rule: 0 refuses everything for
    capacity; 1 accepts the provider `name` and refuses the rest for
    capacity; 2 refuses the offer `name` for quota and accepts the rest; 3
    refuses the offer `name` for capacity and accepts the rest."""

    var rule: Int
    var name: String

    def __init__(out self, rule: Int, name: String):
        self.rule = rule
        self.name = name

    def answer(self, provider: String, offer: String) -> Acquired:
        if self.rule == 0:
            return _capacity()
        if self.rule == 1:
            if provider == self.name:
                return _accepted()
            return _capacity()
        if self.rule == 2:
            if offer == self.name:
                return _quota()
            return _accepted()
        if offer == self.name:
            return _capacity()
        return _accepted()


struct _Run(Copyable, Movable):
    """What a driven request asked, what was refused, and the `Next` that ended
    it (None when an acquire was accepted)."""

    var asked: List[String]
    var refused: List[Refused]
    var end: Optional[Next]

    def __init__(out self):
        self.asked = List[String]()
        self.refused = List[Refused]()
        self.end = Optional[Next]()


def _drive(
    mut memory: AcquireMemory,
    request: RequestId,
    providers: List[ProviderView],
    now: Instant,
    refreshed: Bool,
    script: _Script,
) raises -> _Run:
    """Plays pass 2 for `request` at `now` (`refreshed`: a catalog refresh
    completed): asks `memory.next`, launches, and answers by `script`, until
    the request is accepted or the walk acquires nothing."""
    var job = _demand()
    var run = _Run()
    for n in range(64):
        var step = memory.next(request, _input(job, providers), now, RETRY, refreshed)
        if not step.next.is_acquire():
            run.end = Optional[Next](step.next.copy())
            return run^
        var provider = step.next.provider.value().copy()
        var offer = step.next.offer.value().copy()
        run.asked.append(
            _asked(provider.as_str(), offer.id, _zone_text(offer.zone))
        )
        var acquire = _acq(n)
        memory.launched(request, acquire)
        var answer = script.answer(provider.as_str(), offer.id)
        var done = answer.is_accepted()
        var refused = memory.answered(acquire, provider, offer, answer, now, BACKOFF)
        if refused:
            run.refused.append(refused.take())
        if done:
            return run^
    raise Error("the walk did not end")


def _next_offer(
    mut memory: AcquireMemory,
    request: RequestId,
    providers: List[ProviderView],
    now: Instant,
) raises -> String:
    """The offer the next call asks for, as `id/zone`, or `none`."""
    var job = _demand()
    var step = memory.next(request, _input(job, providers), now, RETRY, False)
    if step.next.is_acquire():
        var offer = step.next.offer.value().copy()
        return String(offer.id, "/", _zone_text(offer.zone))
    return String("none")


def _check_asked(got: List[String], *expected: String) raises:
    var want = List[String]()
    for each in expected:
        want.append(each)
    assert_equal(len(got), len(want))
    for i in range(len(got)):
        assert_equal(got[i], want[i])



def test_capacity_falls_through_zone_then_offer_then_provider() raises:
    """(ported) With provider `alpha` listing X in z1 (100) and z2 (300) and Y in z1 (200), and `beta` listing W (50, the cheapest of all), and a capacity answer for X/z1, X/z2 and Y/z1, the walk asks X/z1, X/z2 (the other zone of the same offer before the cheaper Y/z1), Y/z1, then W of the second provider, and nothing else; the accepted answer leaves no attempt. Catches zones tried in plain price order, a later provider asked before an earlier one's offers are refused, a refused offer asked twice, or an attempt kept after its end."""
    var alpha = _three(_o("X", "z1", 100), _o("X", "z2", 300), _o("Y", "z1", 200))
    var beta = _one(_o("W", "zb", 50))
    var providers = _views2(_provider("alpha", alpha), _provider("beta", beta))
    var memory = AcquireMemory.new()
    var run = _drive(
        memory, _request("r1"), providers, _ms(1000), False, _Script(1, "beta")
    )
    _check_asked(
        run.asked, "alpha/X/z1", "alpha/X/z2", "alpha/Y/z1", "beta/W/zb"
    )
    assert_false(Bool(run.end))
    assert_equal(len(run.refused), 3)
    for each in run.refused:
        assert_true(each.code == RefusalCode.Capacity)
    assert_equal(_zone_text(run.refused[1].zone), "z2")
    assert_false(Bool(run.refused[0].passed_over))
    assert_equal(memory.attempts_len(), 0)


def test_quota_passes_over_that_type_for_quota_backoff() raises:
    """(ported) A quota answer for type `a` in region `r` (zones r-a and r-b) passes over `a` in both zones for the quota backoff, for every request: the first request goes on to the next cheapest type, the second never asks `a` in region `r` and reaches `a` in region `s` only when it is the cheapest left, and once the backoff has ended `a` in r-a is asked first again. The refusal carries the pass-over key and its end, and type `b` is not passed over. Catches a quota answer treated as one zone, one request, another type, or as permanent, and a region confused with its neighbour."""
    var cloud = _id("cloud")
    var offers = List[Offer]()
    offers.append(_o("a", "r-a", 100))
    offers.append(_o("a", "r-b", 110))
    offers.append(_o("a", "s-a", 400))
    offers.append(_o("b", "r-a", 200))
    var providers = _views(_provider("cloud", offers))
    var memory = (
        AcquireMemory.new()
        .with_region(cloud, "r-a", "r")
        .with_region(cloud, "r-b", "r")
        .with_region(cloud, "s-a", "s")
    )

    var first = _drive(
        memory, _request("one"), providers, _ms(1000), False, _Script(2, "a")
    )
    _check_asked(first.asked, "cloud/a/r-a", "cloud/b/r-a")
    var key = PassedOver(cloud.copy(), "a", Optional[String]("r"))
    var until = _ms(1000).saturating_add(BACKOFF)
    assert_equal(len(first.refused), 1)
    assert_true(
        first.refused[0]
        == Refused(
            cloud.copy(),
            "a",
            Optional[String]("r-a"),
            RefusalCode.Quota,
            Optional[PassUntil](PassUntil(key^, until)),
            Optional[RequestId](_request("one")),
        )
    )
    assert_equal(memory.passed_over_len(), 1)
    assert_true(memory.is_passed_over(cloud, offers[1], _ms(2000)))
    assert_false(memory.is_passed_over(cloud, offers[2], _ms(2000)))
    assert_false(memory.is_passed_over(cloud, offers[3], _ms(2000)))

    var second = _drive(
        memory, _request("two"), providers, _ms(2000), False, _Script(3, "b")
    )
    _check_asked(second.asked, "cloud/b/r-a", "cloud/a/s-a")

    var after = _ms(1000 + 3_600_000)
    assert_equal(
        _next_offer(memory, _request("three"), providers, after), "a/r-a"
    )
    assert_equal(memory.passed_over_len(), 0)


def test_every_offer_refused_ends_the_attempt_and_waits_acquire_retry() raises:
    """(ported) When every offer is refused the walk ends with `Exhausted` at now plus the retry; a call before that time is `Retrying` with the same time; a completed catalog refresh asks again at once, with the refused offers forgotten (the first offer is asked first); and a call at the time asks again; each repeat ends the same way. Catches a retry that never waits, that waits past a refresh, that does not wait the full retry, or that remembers the declined offers into the next attempt."""
    var offers = _two(_o("P", "z1", 100), _o("Q", "z1", 200))
    var providers = _views(_provider("cloud", offers))
    var memory = AcquireMemory.new()
    var req = _request("r")
    var all = _Script(0, "")

    var run = _drive(memory, req, providers, _ms(1000), False, all)
    _check_asked(run.asked, "cloud/P/z1", "cloud/Q/z1")
    assert_true(run.end.value() == Next.Exhausted(_ms(61_000)))

    var job = _demand()
    var step = memory.next(req, _input(job, providers), _ms(60_999), RETRY, False)
    assert_true(step.next == Next.Retrying(_ms(61_000)))
    assert_equal(len(step.skips), 0)
    assert_equal(memory.attempts_len(), 1)

    var again = _drive(memory, req, providers, _ms(60_999), True, all)
    _check_asked(again.asked, "cloud/P/z1", "cloud/Q/z1")
    assert_true(again.end.value() == Next.Exhausted(_ms(120_999)))

    var last = _drive(memory, req, providers, _ms(120_999), False, all)
    _check_asked(last.asked, "cloud/P/z1", "cloud/Q/z1")
    assert_true(last.end.value() == Next.Exhausted(_ms(180_999)))


def test_a_wait_that_is_not_a_refusal_stays_the_picks_wait() raises:
    """(ported) A pick that acquires nothing even with nothing left out stays the pick's wait: no offer at all is `NoOffer` with the provider's skip, an unpriced offer is `Unpriced`, and a full pool is `PoolFull`; none is `Exhausted`. Catches a wait that was not caused by a refusal reported as an exhausted attempt."""
    var job = _demand()
    var memory = AcquireMemory.new()
    var req = _request("r")
    var now = _ms(1000)

    var none = _views(_provider("cloud", List[Offer]()))
    var first = memory.next(req, _input(job, none), now, RETRY, False)
    assert_true(first.next == Next.Wait(Waiting.NoOffer))
    assert_equal(len(first.skips), 1)
    assert_true(
        first.skips[0] == Skip(_id("cloud"), SkipReason.NoUsableOffer)
    )

    var unpriced = _views(
        _provider("cloud", _one(_offer("P", Optional[String]("z1"), Optional[UInt64]())))
    )
    var second = memory.next(req, _input(job, unpriced), now, RETRY, False)
    assert_true(second.next == Next.Wait(Waiting.Unpriced))

    var priced = _views(_provider("cloud", _one(_o("P", "z1", 100))))
    var full = AcquireInput(
        job.copy(), priced^, max_machines=Optional[UInt32](UInt32(0))
    )
    var third = memory.next(req, full, now, RETRY, False)
    assert_true(third.next == Next.Wait(Waiting.PoolFull))


def test_a_followed_offer_that_left_the_catalog_falls_back_to_the_full_pick() raises:
    """(ported) When the offer whose other zones come next has left the provider's catalog, the walk falls back to the full pick over what is left. Catches a walk that waits, or ends the attempt, because the followed offer is gone."""
    var before = _two(_o("X", "z1", 100), _o("Y", "z1", 200))
    var after = _one(_o("Y", "z1", 200))
    var cloud = _id("cloud")
    var memory = AcquireMemory.new()
    var req = _request("r")
    assert_equal(
        _next_offer(memory, req, _views(_provider("cloud", before)), _ms(0)),
        "X/z1",
    )
    memory.launched(req, _acq(1))
    _ = memory.answered(
        _acq(1), cloud, before[0], _capacity(), _ms(0), BACKOFF
    )
    assert_equal(
        _next_offer(memory, req, _views(_provider("cloud", after)), _ms(1)),
        "Y/z1",
    )


def main() raises:
    test_capacity_falls_through_zone_then_offer_then_provider()
    test_quota_passes_over_that_type_for_quota_backoff()
    test_every_offer_refused_ends_the_attempt_and_waits_acquire_retry()
    test_a_wait_that_is_not_a_refusal_stays_the_picks_wait()
    test_a_followed_offer_that_left_the_catalog_falls_back_to_the_full_pick()
    print("test_failover_walk: PASS")
