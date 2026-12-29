# =============================================================================
# test_failover_types.mojo: the words of failover (`Next`, `Refused`,
# `PassedOver`, `PassUntil`, `Declined`): their equality, their order and their
# written text. Rust derives these; the Mojo types write them out, so each
# comparison and each text is tested here.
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



def _key(provider: String, offer: String, region: Optional[String]) raises -> PassedOver:
    return PassedOver(_id(provider), offer, region)


def test_next_is_one_of_four_variants() raises:
    """Each `Next` variant answers its own predicate, is equal to the same variant with the same fields and to no other, and writes its variant. Catches a variant compared by its tag alone, and a predicate that answers for another variant."""
    var acquire = Next.Acquire(_id("cloud"), _o("P", "z1", 100))
    var wait = Next.Wait(Waiting.PoolFull)
    var exhausted = Next.Exhausted(_ms(5))
    var retrying = Next.Retrying(_ms(5))
    assert_true(acquire.is_acquire() and not acquire.is_wait())
    assert_true(wait.is_wait() and not wait.is_exhausted())
    assert_true(exhausted.is_exhausted() and not exhausted.is_retrying())
    assert_true(retrying.is_retrying() and not retrying.is_acquire())
    assert_true(acquire != wait)
    assert_true(wait != exhausted)
    assert_true(exhausted != retrying)
    assert_true(retrying != acquire)
    assert_true(acquire == Next.Acquire(_id("cloud"), _o("P", "z1", 100)))
    assert_true(acquire != Next.Acquire(_id("other"), _o("P", "z1", 100)))
    assert_true(acquire != Next.Acquire(_id("cloud"), _o("Q", "z1", 100)))
    assert_true(wait == Next.Wait(Waiting.PoolFull))
    assert_true(wait != Next.Wait(Waiting.NoOffer))
    assert_true(exhausted == Next.Exhausted(_ms(5)))
    assert_true(exhausted != Next.Exhausted(_ms(6)))
    assert_true(retrying == Next.Retrying(_ms(5)))
    assert_true(retrying != Next.Retrying(_ms(6)))
    assert_equal(String(wait), "Wait(PoolFull)")
    assert_equal(String(exhausted), "Exhausted { at: Instant(5) }")
    assert_equal(String(retrying), "Retrying { at: Instant(5) }")
    assert_true(String(acquire).startswith("Acquire { provider: cloud, offer: Offer {"))


def test_a_passed_over_key_orders_by_provider_type_then_region() raises:
    """Keys compare by provider, then instance type, then region with none first; each comparison operator agrees with the order, and a key writes its three fields. Catches a field left out of the order, and a region with none sorted last."""
    var base = _key("b", "t", Optional[String]("r"))
    assert_true(base == _key("b", "t", Optional[String]("r")))
    assert_false(base != _key("b", "t", Optional[String]("r")))
    assert_true(_key("a", "z", Optional[String]("z")) < base)
    assert_true(_key("c", "a", Optional[String]()) > base)
    assert_true(_key("b", "s", Optional[String]("z")) < base)
    assert_true(_key("b", "u", Optional[String]()) > base)
    assert_true(_key("b", "t", Optional[String]()) < base)
    assert_true(_key("b", "t", Optional[String]("s")) > base)
    assert_true(base <= _key("b", "t", Optional[String]("r")))
    assert_true(base >= _key("b", "t", Optional[String]("r")))
    assert_true(base <= _key("b", "t", Optional[String]("s")))
    assert_true(base >= _key("b", "t", Optional[String]()))
    assert_false(base < _key("b", "t", Optional[String]("r")))
    assert_false(base > _key("b", "t", Optional[String]("r")))
    assert_equal(
        String(base),
        "PassedOver { provider: b, instance_type: t, region: Some(r) }",
    )
    assert_equal(
        String(_key("b", "t", Optional[String]())),
        "PassedOver { provider: b, instance_type: t, region: None }",
    )


def test_a_pass_until_and_a_decline_compare_every_field() raises:
    """A pass-until is equal only with the same key and end, a decline only with the same request, offer and time; each writes its fields. Catches a field left out of either comparison."""
    var key = _key("a", "t", Optional[String]("r"))
    var until = PassUntil(key.copy(), _ms(9))
    assert_true(until == PassUntil(key.copy(), _ms(9)))
    assert_true(until != PassUntil(key.copy(), _ms(8)))
    assert_true(until != PassUntil(_key("b", "t", Optional[String]("r")), _ms(9)))
    assert_equal(
        String(until),
        "(PassedOver { provider: a, instance_type: t, region: Some(r) }, Instant(9))",
    )
    var offer = _o("X", "z1", 1)
    var decline = Declined(_request("r"), OfferKey.of(_id("a"), offer), _ms(3))
    assert_true(decline == Declined(_request("r"), OfferKey.of(_id("a"), offer), _ms(3)))
    assert_true(decline != Declined(_request("s"), OfferKey.of(_id("a"), offer), _ms(3)))
    assert_true(decline != Declined(_request("r"), OfferKey.of(_id("b"), offer), _ms(3)))
    assert_true(decline != Declined(_request("r"), OfferKey.of(_id("a"), offer), _ms(4)))
    assert_true(String(decline).startswith("(r, OfferKey {"))


def _refused(code: RefusalCode) raises -> Refused:
    return Refused(
        _id("cloud"),
        "P",
        Optional[String]("z1"),
        code,
        Optional[PassUntil](),
        Optional[RequestId](),
    )


def test_a_refused_compares_every_field() raises:
    """A refusal is equal to another only when the provider, offer, zone, code, pass-over and request all are; it writes the fields a log line names. Catches a field left out of the comparison."""
    var base = _refused(RefusalCode.Capacity)
    assert_true(base == _refused(RefusalCode.Capacity))
    assert_false(base != _refused(RefusalCode.Capacity))
    assert_true(base != _refused(RefusalCode.Quota))
    var provider = _refused(RefusalCode.Capacity)
    provider.provider = _id("other")
    assert_true(base != provider)
    var offer = _refused(RefusalCode.Capacity)
    offer.offer = "Q"
    assert_true(base != offer)
    var zone = _refused(RefusalCode.Capacity)
    zone.zone = Optional[String]("z2")
    assert_true(base != zone)
    var no_zone = _refused(RefusalCode.Capacity)
    no_zone.zone = Optional[String]()
    assert_true(base != no_zone)
    var passed = _refused(RefusalCode.Capacity)
    passed.passed_over = Optional[PassUntil](
        PassUntil(_key("cloud", "P", Optional[String]("z1")), _ms(1))
    )
    assert_true(base != passed)
    var same_passed = passed.copy()
    assert_true(passed == same_passed)
    same_passed.passed_over = Optional[PassUntil](
        PassUntil(_key("cloud", "P", Optional[String]("z1")), _ms(2))
    )
    assert_true(passed != same_passed)
    var asked = _refused(RefusalCode.Capacity)
    asked.request = Optional[RequestId](_request("r"))
    assert_true(base != asked)
    var other_asked = asked.copy()
    assert_true(asked == other_asked)
    other_asked.request = Optional[RequestId](_request("s"))
    assert_true(asked != other_asked)
    assert_equal(
        String(base),
        "Refused { provider: cloud, offer: P, zone: Some(z1), code: Capacity,"
        " passed_over: None, request: None }",
    )
    assert_equal(
        String(asked),
        "Refused { provider: cloud, offer: P, zone: Some(z1), code: Capacity,"
        " passed_over: None, request: Some }",
    )


def test_a_new_memory_holds_nothing() raises:
    """A new memory has no pass-over, no attempt and no decline, and is the same as one built by its constructor. Catches a memory that starts with state."""
    var memory = AcquireMemory.new()
    assert_equal(memory.passed_over_len(), 0)
    assert_equal(memory.attempts_len(), 0)
    assert_equal(len(memory.declined()), 0)
    assert_equal(len(AcquireMemory().passed_over(_ms(0))), 0)


def main() raises:
    test_next_is_one_of_four_variants()
    test_a_passed_over_key_orders_by_provider_type_then_region()
    test_a_pass_until_and_a_decline_compare_every_field()
    test_a_refused_compares_every_field()
    test_a_new_memory_holds_nothing()
    print("test_failover_types: PASS")
