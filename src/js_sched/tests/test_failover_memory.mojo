# =============================================================================
# test_failover_memory.mojo: what `AcquireMemory` remembers of answers: the
# answers that are no answer, `shape` and `denied`, the bounds of the memory,
# regions, the end of a pass-over, an answer for an acquire never launched
# through the memory, and the read accessors.
#
# The port of the tests of crates/js-sched/tests/failover.rs that read the
# memory (`an_unknown_or_deferred_answer_records_nothing`,
# `shape_and_denied_are_not_failed_over_here`, `acquire_memory_is_bounded`,
# `regions_name_zones_per_provider`,
# `a_pass_over_ends_at_its_time_and_is_not_shortened`,
# `an_answer_for_an_unknown_acquire_is_charged_to_no_request`,
# `the_read_accessors_show_declines_and_pass_overs`).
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



def _two_offers() -> List[Offer]:
    return _two(_o("P", "z1", 100), _o("Q", "z1", 200))


def test_an_unknown_or_deferred_answer_records_nothing() raises:
    """(ported) An `Unknown` or `Deferred` answer returns nothing and records nothing: the next call still offers the same first offer, and a later accepted answer under the same acquire id clears the request's attempt. Catches an answer that is no answer treated as a refusal and failed over, which could launch a second machine."""
    var offers = _two_offers()
    var providers = _views(_provider("cloud", offers))
    var cloud = _id("cloud")
    var memory = AcquireMemory.new()
    var req = _request("r")
    var acquire = _acq(1)

    assert_equal(_next_offer(memory, req, providers, _ms(1000)), "P/z1")
    memory.launched(req, acquire)
    var unknown = memory.answered(
        acquire, cloud, offers[0], Acquired.Unknown(), _ms(1000), BACKOFF
    )
    assert_false(Bool(unknown))
    assert_equal(_next_offer(memory, req, providers, _ms(1001)), "P/z1")

    var held = memory.answered(
        acquire, cloud, offers[0], Acquired.Deferred(5_000), _ms(1002), BACKOFF
    )
    assert_false(Bool(held))
    assert_equal(_next_offer(memory, req, providers, _ms(1003)), "P/z1")
    assert_equal(memory.passed_over_len(), 0)

    assert_equal(memory.attempts_len(), 1)
    var done = memory.answered(
        acquire, cloud, offers[0], _accepted(), _ms(1004), BACKOFF
    )
    assert_false(Bool(done))
    assert_equal(memory.attempts_len(), 0)


def test_shape_and_denied_are_not_failed_over_here() raises:
    """(ported) A `shape` or `denied` answer returns nothing, and declines and passes over nothing: the next call offers the same first offer. Catches those answers failed over here, where the caller owns them."""
    var offers = _two_offers()
    var providers = _views(_provider("cloud", offers))
    var cloud = _id("cloud")
    var memory = AcquireMemory.new()
    var req = _request("r")
    var codes = List[RefusalCode]()
    codes.append(RefusalCode.Shape)
    codes.append(RefusalCode.Denied)
    for n in range(2):
        assert_equal(_next_offer(memory, req, providers, _ms(1000)), "P/z1")
        var acquire = _acq(n)
        memory.launched(req, acquire)
        var out = memory.answered(
            acquire, cloud, offers[0], _refuse(codes[n]), _ms(1000), BACKOFF
        )
        assert_false(Bool(out))
        assert_equal(_next_offer(memory, req, providers, _ms(1000)), "P/z1")
        assert_equal(memory.passed_over_len(), 0)


def test_acquire_memory_is_bounded() raises:
    """(ported) 500 distinct quota answers are 500 pass-overs; a call after the backoff has ended leaves none; `retain` drops the attempts of requests no longer waiting and the launches no longer pending (an answer to a dropped launch declines nothing) and keeps those still held. Catches pass-overs, attempts or launches that grow without end."""
    var offers = _two_offers()
    var providers = _views(_provider("cloud", offers))
    var cloud = _id("cloud")
    var memory = AcquireMemory.new()
    for n in range(500):
        var each = _o(String("type-", n), "z1", 100)
        var out = memory.answered(
            _acq(n), cloud, each, _quota(), _ms(0), BACKOFF
        )
        assert_true(Bool(out))
    assert_equal(memory.passed_over_len(), 500)
    var req = _request("r")
    assert_equal(_next_offer(memory, req, providers, _ms(3_599_999)), "P/z1")
    assert_equal(memory.passed_over_len(), 500)
    _ = _next_offer(memory, req, providers, _ms(3_600_000))
    assert_equal(memory.passed_over_len(), 0)

    var kept = _acq(900)
    var dropped = _acq(901)
    memory.launched(req, kept)
    memory.launched(req, dropped)
    var waiting = List[RequestId]()
    waiting.append(req.copy())
    var pending = List[AcquireId]()
    pending.append(kept.copy())
    memory.retain(waiting, pending)
    assert_true(
        Bool(
            memory.answered(
                dropped, cloud, offers[0], _capacity(), _ms(3_600_000), BACKOFF
            )
        )
    )
    assert_equal(_next_offer(memory, req, providers, _ms(3_600_000)), "P/z1")
    assert_true(
        Bool(
            memory.answered(
                kept, cloud, offers[0], _capacity(), _ms(3_600_000), BACKOFF
            )
        )
    )
    assert_equal(_next_offer(memory, req, providers, _ms(3_600_000)), "Q/z1")

    assert_equal(memory.attempts_len(), 1)
    memory.retain(List[RequestId](), List[AcquireId]())
    assert_equal(memory.attempts_len(), 0)


def test_regions_name_zones_per_provider() raises:
    """(ported) `region` is the zone named by `with_region`, else the zone itself, per provider, and None for no zone; the pass-over key of an offer with no zone has no region and so covers the provider's whole type. Catches a region mapping shared across providers, a zone-less offer given a region, or an unmapped zone lost."""
    var alpha = _id("alpha")
    var beta = _id("beta")
    var memory = AcquireMemory.new().with_region(alpha, "z-a", "z")
    assert_equal(
        memory.region(alpha, Optional[String]("z-a")).value(), "z"
    )
    assert_equal(
        memory.region(alpha, Optional[String]("y-a")).value(), "y-a"
    )
    assert_equal(
        memory.region(beta, Optional[String]("z-a")).value(), "z-a"
    )
    assert_false(Bool(memory.region(alpha, Optional[String]())))
    var bare = _offer("T", Optional[String](), Optional[UInt64](UInt64(100)))
    assert_true(
        memory.passed_over_key(alpha, bare)
        == PassedOver(alpha.copy(), "T", Optional[String]())
    )


def test_a_pass_over_ends_at_its_time_and_is_not_shortened() raises:
    """(ported) A pass-over ends exactly at `now + backoff`: `forget_expired` drops it from then on and not before, and a later, shorter quota answer does not shorten it. Catches an early or late end, an expired entry kept, and a pass-over shortened by a newer answer."""
    var cloud = _id("cloud")
    var one = _o("T", "z1", 100)
    var memory = AcquireMemory.new()
    _ = memory.answered(_acq(1), cloud, one, _quota(), _ms(0), 10_000)
    _ = memory.answered(_acq(2), cloud, one, _quota(), _ms(0), 5_000)
    assert_true(memory.is_passed_over(cloud, one, _ms(9_999)))
    assert_false(memory.is_passed_over(cloud, one, _ms(10_000)))
    memory.forget_expired(_ms(9_999))
    assert_equal(memory.passed_over_len(), 1)
    memory.forget_expired(_ms(10_000))
    assert_equal(memory.passed_over_len(), 0)


def test_an_answer_for_an_unknown_acquire_is_charged_to_no_request() raises:
    """(ported) An answer for an acquire never launched through the memory still passes over on quota and records the refusal on capacity, but declines nothing (no attempt), and an accepted one changes nothing. Catches an answer without a known request that is lost, or declines the offer for some other request."""
    var offers = _two_offers()
    var providers = _views(_provider("cloud", offers))
    var cloud = _id("cloud")
    var memory = AcquireMemory.new()

    var first = memory.answered(
        _acq(1), cloud, offers[0], _capacity(), _ms(0), BACKOFF
    )
    var out = first.take()
    assert_true(out.code == RefusalCode.Capacity)
    assert_false(Bool(out.passed_over))
    assert_false(Bool(out.request))
    assert_equal(memory.attempts_len(), 0)

    var second = memory.answered(
        _acq(2), cloud, offers[0], _quota(), _ms(0), BACKOFF
    )
    var quota = second.take()
    assert_true(Bool(quota.passed_over))
    assert_equal(memory.passed_over_len(), 1)

    var done = memory.answered(
        _acq(3), cloud, offers[1], _accepted(), _ms(0), BACKOFF
    )
    assert_false(Bool(done))
    assert_equal(memory.attempts_len(), 0)
    assert_equal(
        _next_offer(memory, _request("r"), providers, _ms(1)), "Q/z1"
    )


def test_the_read_accessors_show_declines_and_pass_overs() raises:
    """(ported) Before any answer, nothing passed over and nothing declined; after a capacity answer for X/z1 at 10 ms and a quota answer for Y/z2 at 20 ms for request `r1`, the declined list holds X/z1 for `r1` at 10 ms and the passed-over list holds Y in region z2 until 20 ms plus the backoff; at the pass-over's end it is left out although not yet forgotten; and once the request's attempt ends (every offer refused) its declines are gone. Catches a decline without its request or time, a pass-over shown past its end, and declines of an ended attempt still shown."""
    var offers = _two(_o("X", "z1", 100), _o("Y", "z2", 200))
    var providers = _views(_provider("alpha", offers))
    var alpha = _id("alpha")
    var r1 = _request("r1")
    var memory = AcquireMemory.new()
    assert_equal(len(memory.passed_over(_ms(0))), 0)
    assert_equal(len(memory.declined()), 0)

    memory.launched(r1, _acq(1))
    _ = memory.answered(_acq(1), alpha, offers[0], _capacity(), _ms(10), BACKOFF)
    memory.launched(r1, _acq(2))
    _ = memory.answered(_acq(2), alpha, offers[1], _quota(), _ms(20), BACKOFF)

    var declined = memory.declined()
    assert_equal(len(declined), 1)
    assert_true(
        declined[0]
        == Declined(r1.copy(), OfferKey.of(alpha, offers[0]), _ms(10))
    )
    var until = _ms(20).saturating_add(BACKOFF)
    var passed = memory.passed_over(_ms(20))
    assert_equal(len(passed), 1)
    assert_true(
        passed[0]
        == PassUntil(
            PassedOver(alpha.copy(), "Y", Optional[String]("z2")), until
        )
    )
    assert_equal(len(memory.passed_over(until)), 0)
    assert_equal(memory.passed_over_len(), 1)

    assert_equal(_next_offer(memory, r1, providers, _ms(30)), "none")
    assert_equal(len(memory.declined()), 0)


def main() raises:
    test_an_unknown_or_deferred_answer_records_nothing()
    test_shape_and_denied_are_not_failed_over_here()
    test_acquire_memory_is_bounded()
    test_regions_name_zones_per_provider()
    test_a_pass_over_ends_at_its_time_and_is_not_shortened()
    test_an_answer_for_an_unknown_acquire_is_charged_to_no_request()
    test_the_read_accessors_show_declines_and_pass_overs()
    print("test_failover_memory: PASS")
