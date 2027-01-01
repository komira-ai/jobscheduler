# =============================================================================
# test_any_provider.mojo: `AnyProvider`, the one type that stands for the
# provider a pool's kind chooses at run time (Rust holds a `Box<dyn
# CapacityProvider>`; Mojo has no dynamic dispatch). It holds one of the three
# providers (`lambdalabs`, `ec2`, `gce`) and forwards each call to it, its
# catalog future and its event stream included.
#
# New tests: the Rust crate has no type of this kind. Each variant here is a
# stand-in `_Tag` that logs the call it was asked as `<tag>:<call>` in a log the
# test shares among the three and answers something that names its tag, so that
# a call sent to the wrong variant, or answered with a default instead of the
# variant's word, is seen. The cases of the provider contract over each variant's
# own in-memory cloud are `test_any_conformance.mojo`.
#
# The API assumed of `js_scaler_shell.any_provider`:
#   - `struct AnyProvider[L, E, G: CapacityProvider](CapacityProvider, Copyable,
#     Movable)`: the type of the three providers a pool of that kind holds is
#     a parameter, so a test can hold providers over fake clouds; it is made by
#     `AnyProvider[L, E, G].lambdalabs(provider: L)`, `.ec2(provider: E)` and
#     `.gce(provider: G)`; a copy is the same provider; `Catalog` and `Events` are
#     its own types (`AnyCatalog`, `AnyEvents`), which forward to the variant's.
#   - Every method of the trait forwards to the variant, those with a default
#     in the trait included (`checks`, `unresolved`, `is_gone`, `events`).
#
# Catches: a call that is sent to the wrong variant or to none, a default of the
# trait answered where the variant has its own (a provider's checks that vanish
# behind a kind, an unresolved launch that is forgotten, a machine read gone that
# the provider holds), a catalog future that is polled more than the variant's own
# says or whose error is lost, a stream that opens for a provider that sends no
# notices, and a copy that is another provider.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootPayload,
    BootStep,
    Capacity,
    CapacityProvider,
    CatalogFuture,
    CheckResult,
    EventStream,
    Held,
    Hello,
    HostName,
    HostRef,
    HostStatus,
    Observed,
    Offer,
    ProviderCaps,
    ProviderError,
    ProviderEvent,
    Released,
    SchedulerId,
    SignedIdentity,
    block_on,
)
from js_scaler.fixtures import offer as fixture_offer
from js_scaler_shell.any_provider import AnyProvider
from js_types import Model, ProviderId


struct _Log(Movable):
    var lines: List[String]

    def __init__(out self):
        self.lines = List[String]()


struct _Offers(CatalogFuture, Movable):
    """A catalog call that is not ready for `pending` polls, then answers one
    offer named for its tag, or fails."""

    var tag: String
    var pending: Int
    var fails: Bool

    def __init__(out self, tag: String, pending: Int, fails: Bool):
        self.tag = tag.copy()
        self.pending = pending
        self.fails = fails

    def poll(
        mut self, cancel: CancellationToken
    ) raises ProviderError -> Optional[List[Offer]]:
        if self.pending > 0:
            self.pending -= 1
            return Optional[List[Offer]]()
        if self.fails:
            raise ProviderError("the catalog of " + self.tag + " failed")
        var offers = List[Offer]()
        try:
            offers.append(fixture_offer("of-" + self.tag, 100))
        except:
            raise ProviderError("the offer could not be built")
        return Optional[List[Offer]](offers^)


struct _Notices(EventStream, Movable):
    """One reclaim of the machine `e-<tag>`, then none."""

    var tag: String
    var sent: Bool

    def __init__(out self, tag: String):
        self.tag = tag.copy()
        self.sent = False

    def next(mut self) -> Optional[ProviderEvent]:
        if self.sent:
            return Optional[ProviderEvent]()
        self.sent = True
        return Optional[ProviderEvent](ProviderEvent.Reclaimed(HostRef("e-" + self.tag)))


struct _Tag(CapacityProvider, Copyable, Movable):
    """A provider `tag` that logs each call and answers a word of its own: `a`
    cannot send notices, `b` cannot launch, `c` has a catalog that fails."""

    comptime Catalog = _Offers
    comptime Events = _Notices

    var tag: String
    var log: ArcPointer[_Log]

    def __init__(out self, tag: String, log: ArcPointer[_Log]):
        self.tag = tag.copy()
        self.log = log

    def _note(self, call: String):
        self.log[].lines.append(self.tag + ":" + call)

    def id(self) -> ProviderId:
        self._note("id")
        return ProviderId(_checked=self.tag)

    def can_launch(self) -> Bool:
        self._note("can_launch")
        return self.tag != "b"

    def capabilities(self) -> ProviderCaps:
        self._note("capabilities")
        var os = List[String]()
        os.append(self.tag.copy())
        return ProviderCaps.new(os^, List[String](), List[Model](), self.tag == "b", False)

    def catalog(self) -> _Offers:
        self._note("catalog")
        return _Offers(self.tag, 2, self.tag == "c")

    def capacity(self) -> Capacity:
        self._note("capacity")
        return Capacity(supplied=UInt32(self.tag.byte_length() + (1 if self.tag == "b" else 0)), can_add=Optional[UInt32]())

    def checks(self) -> List[CheckResult]:
        self._note("checks")
        var out = List[CheckResult]()
        out.append(CheckResult.held("check-" + self.tag))
        return out^

    def host_prep(self, offer: Offer) -> List[BootStep]:
        self._note("host_prep")
        var args = List[String]()
        args.append("prepare-" + self.tag)
        var out = List[BootStep]()
        out.append(BootStep.Run(args^))
        return out^

    def payload_limit(self) -> Int:
        self._note("payload_limit")
        return 100 * (1 + (Int(self.tag.as_bytes()[0]) - ord("a")))

    def acquire(self, request: AcquireRequest) -> Acquired:
        self._note("acquire:" + String(request.acquire))
        return Acquired.Deferred(UInt64(1 + (Int(self.tag.as_bytes()[0]) - ord("a"))))

    def list(self) raises ProviderError -> List[Held]:
        self._note("list")
        if self.tag == "c":
            raise ProviderError("the list of c failed")
        var chosen: Offer
        try:
            chosen = fixture_offer("a10", 60)
        except:
            raise ProviderError("the offer could not be built")
        var out = List[Held]()
        out.append(
            Held(
                id=HostRef("h-" + self.tag),
                acquire=String("a1"),
                name=Optional[String](),
                offer=chosen.id.copy(),
                zone=chosen.zone.copy(),
                status=HostStatus.Active(),
                ends_unix_seconds=Optional[UInt64](),
            )
        )
        return out^

    def release(self, id: HostRef) -> Released:
        self._note("release:" + id.as_str())
        return Released.Terminating(HostStatus.Unknown(self.tag.copy()))

    def unresolved(self) -> List[AcquireId]:
        self._note("unresolved")
        var out = List[AcquireId]()
        try:
            out.append(AcquireId.new("u-" + self.tag))
        except:
            pass
        return out^

    def observe(self, id: HostRef) -> Observed:
        self._note("observe:" + id.as_str())
        return Observed.Present(HostStatus.Unknown(self.tag.copy()))

    def is_gone(self, id: HostRef) -> Bool:
        self._note("is_gone:" + id.as_str())
        return self.tag == "b"

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        self._note("verify_instance")
        return Optional[HostRef](HostRef("v-" + self.tag))

    def events(self) -> Optional[_Notices]:
        self._note("events")
        if self.tag == "a":
            return Optional[_Notices]()
        return Optional[_Notices](_Notices(self.tag))


comptime _Any = AnyProvider[_Tag, _Tag, _Tag]


def _lambda(log: ArcPointer[_Log]) -> _Any:
    return _Any.lambdalabs(_Tag("a", log))


def _ec2(log: ArcPointer[_Log]) -> _Any:
    return _Any.ec2(_Tag("b", log))


def _gce(log: ArcPointer[_Log]) -> _Any:
    return _Any.gce(_Tag("c", log))


def _taken(log: ArcPointer[_Log]) -> List[String]:
    var out = log[].lines.copy()
    log[].lines = List[String]()
    return out^


def _texts(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _is(got: List[String], *want: String) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def _text(lines: List[String]) -> String:
    var out = String("[")
    for line in lines:
        out += line + ", "
    return out + "]"


def _request(acquire: String) raises -> AcquireRequest:
    var id = AcquireId.new(acquire)
    return AcquireRequest(
        acquire=id.copy(),
        pool=String("pool"),
        name=HostName.derive(SchedulerId.new("sched"), id),
        offer=fixture_offer("a10", 60),
        lifetime_ms=Optional[UInt64](),
        labels=List[Tuple[String, String]](),
        payload=BootPayload("payload"),
    )


def _hello() raises -> Hello:
    return Hello(
        name=String("js-host"),
        instance_id=Optional[String](),
        identity=Optional[SignedIdentity](),
    )


def test_each_call_forwards_to_the_variant_it_holds() raises:
    """(new) Every call of the provider contract is sent to the one variant the
    value holds, whichever it is, and its answer comes back as the variant gave it:
    the id, whether it can launch, its capabilities, its capacity, its checks, its
    host preparation, its payload limit, an acquire (with its acquire id), a list, a
    release and an observe of a machine, the unresolved acquires, whether a machine
    is gone, which machine a hello comes from."""
    var log = ArcPointer[_Log](_Log())
    var variants = List[_Any]()
    variants.append(_lambda(log))
    variants.append(_ec2(log))
    variants.append(_gce(log))
    var tags: List[String] = ["a", "b", "c"]
    for i in range(3):
        var tag = tags[i]
        var any = variants[i].copy()
        var n = Int(ord(tag) - ord("a")) + 1
        assert_equal(any.id().as_str(), tag)
        assert_equal(any.can_launch(), tag != "b")
        var caps = any.capabilities()
        assert_equal(len(caps.os()), 1)
        assert_equal(caps.os()[0], tag)
        assert_equal(caps.whole_host, tag == "b")
        assert_equal(any.capacity().supplied, UInt32(1 + (1 if tag == "b" else 0)))
        var checks = any.checks()
        assert_equal(len(checks), 1)
        assert_true(checks[0] == CheckResult.held("check-" + tag))
        var prep = any.host_prep(fixture_offer("a10", 60))
        assert_equal(len(prep), 1)
        assert_true(prep[0].is_run())
        assert_equal(any.payload_limit(), 100 * n)
        assert_true(any.acquire(_request("acq-" + tag)) == Acquired.Deferred(UInt64(n)))
        if tag != "c":
            var held = any.list()
            assert_equal(len(held), 1)
            assert_equal(held[0].id.as_str(), "h-" + tag)
        assert_true(
            any.release(HostRef("m-" + tag)) == Released.Terminating(HostStatus.Unknown(tag.copy()))
        )
        assert_true(
            any.observe(HostRef("m-" + tag)) == Observed.Present(HostStatus.Unknown(tag.copy()))
        )
        var unresolved = any.unresolved()
        assert_equal(len(unresolved), 1)
        assert_equal(String(unresolved[0]), "u-" + tag)
        assert_equal(any.is_gone(HostRef("m-" + tag)), tag == "b")
        assert_equal(any.verify_instance(_hello()).value().as_str(), "v-" + tag)
        var want = _texts("id", "can_launch", "capabilities", "capacity", "checks", "host_prep", "payload_limit")
        want.append("acquire:acq-" + tag)
        if tag != "c":
            want.append("list")
        want.append("release:m-" + tag)
        want.append("observe:m-" + tag)
        want.append("unresolved")
        want.append("is_gone:m-" + tag)
        want.append("verify_instance")
        var asked = _taken(log)
        assert_equal(len(asked), len(want), _text(asked))
        for j in range(len(want)):
            assert_equal(asked[j], tag + ":" + want[j])


def test_a_failed_list_is_the_variants_error() raises:
    """(new) A list that fails fails with the variant's own words, not an empty
    list: an error is never read as no machines."""
    var log = ArcPointer[_Log](_Log())
    var any = _gce(log)
    var failed = Optional[ProviderError]()
    try:
        _ = any.list()
    except e:
        failed = Optional[ProviderError](e^)
    assert_true(Bool(failed))
    assert_equal(failed.value().message, "the list of c failed")


def test_events_are_the_variants_stream_or_none() raises:
    """(new) A variant that sends no notices has no stream; one that does has its
    own: the notices come in its order and then none, and the stream is that of the
    variant held."""
    var log = ArcPointer[_Log](_Log())
    assert_false(Bool(_lambda(log).events()))
    var stream = _ec2(log).events()
    assert_true(Bool(stream))
    var first = stream.value().next()
    assert_true(Bool(first))
    assert_true(first.value() == ProviderEvent.Reclaimed(HostRef("e-b")))
    assert_false(Bool(stream.value().next()))
    var other_stream = _gce(log).events()
    var other = other_stream.value().next()
    assert_true(other.value() == ProviderEvent.Reclaimed(HostRef("e-c")))


def test_the_catalog_future_polls_the_variants_future() raises:
    """(new) The catalog of the variant is polled as the variant's own future is:
    two polls that are not ready answer nothing, the third answers the variant's
    offers; a failure of the variant's catalog is raised with its words; the call
    is made once, as the future is made."""
    var log = ArcPointer[_Log](_Log())
    var any = _ec2(log)
    var future = any.catalog()
    var token = CancellationToken.never()
    assert_false(Bool(future.poll(token)))
    assert_false(Bool(future.poll(token)))
    var offers = future.poll(token)
    assert_true(Bool(offers))
    assert_equal(len(offers.value()), 1)
    assert_equal(offers.value()[0].id, "of-b")
    assert_equal(len(_taken(log)), 1)

    var blocked = block_on(_lambda(log).catalog(), CancellationToken.never())
    assert_equal(blocked[0].id, "of-a")
    var failed = Optional[ProviderError]()
    try:
        _ = block_on(_gce(log).catalog(), CancellationToken.never())
    except e:
        failed = Optional[ProviderError](e^)
    assert_equal(failed.value().message, "the catalog of c failed")


def test_a_copy_is_the_same_provider() raises:
    """(new) A copy of the provider is the same provider: it asks the same
    variant, which shares its state with the original."""
    var log = ArcPointer[_Log](_Log())
    var any = _ec2(log)
    var copy = any.copy()
    _ = copy.payload_limit()
    _ = any.payload_limit()
    assert_true(_is(_taken(log), "b:payload_limit", "b:payload_limit"))


def test_a_variant_with_notices_has_a_stream_in_whichever_slot_holds_it() raises:
    """(new) The stream of the variant held is its own whichever of the three it
    is: a Lambda provider that sends notices has a stream of them, and the EC2 and
    Compute Engine providers that send none have no stream."""
    var log = ArcPointer[_Log](_Log())
    var stream = _Any.lambdalabs(_Tag("d", log)).events()
    assert_true(Bool(stream))
    var first = stream.value().next()
    assert_true(first.value() == ProviderEvent.Reclaimed(HostRef("e-d")))
    assert_false(Bool(stream.value().next()))
    assert_false(Bool(_Any.ec2(_Tag("a", log)).events()))
    assert_false(Bool(_Any.gce(_Tag("a", log)).events()))


def main() raises:
    test_each_call_forwards_to_the_variant_it_holds()
    print("test_each_call_forwards_to_the_variant_it_holds: PASS")
    test_a_failed_list_is_the_variants_error()
    print("test_a_failed_list_is_the_variants_error: PASS")
    test_events_are_the_variants_stream_or_none()
    print("test_events_are_the_variants_stream_or_none: PASS")
    test_the_catalog_future_polls_the_variants_future()
    print("test_the_catalog_future_polls_the_variants_future: PASS")
    test_a_copy_is_the_same_provider()
    print("test_a_copy_is_the_same_provider: PASS")
    test_a_variant_with_notices_has_a_stream_in_whichever_slot_holds_it()
    print("test_a_variant_with_notices_has_a_stream_in_whichever_slot_holds_it: PASS")
