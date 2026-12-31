# =============================================================================
# test_providers.mojo: the pool's providers as the scaler's effects read them:
# the lists read as one, a release and a read by id sent to the provider that
# listed or launched the machine, and the notices of the first provider.
#
# The port of crates/js-lease-server/src/scaler/live_providers_tests.rs and of the
# provider-facing cases of `scaler/live.rs`, over `Providers` (the provider half
# of `Live`). The stand-in provider `_Owner` holds the machines it `owns`, fails
# its list when `broken`, and logs each call it is asked by the machine it names,
# in one log the test shares among its providers.
#
# `test_a_launch_goes_to_the_provider_its_plan_names` of the Rust file goes through
# the launcher and is `test_launch.mojo`'s; the part that is the providers' (a
# launched machine is located under the plan's provider) is
# `test_an_accepted_launch_is_located_under_the_provider_its_plan_names`.
#
# Catches: a release of a later provider's machine sent to the first provider,
# which refuses it and leaves it billed, a machine read gone because one
# provider does not hold it, a list that drops a provider's machines or reads a
# failed list as the first provider's machines (which would take the later
# provider's machines for gone), a release that stops at the first refusal as
# foreign, a machine counted as a later provider's when the first listed it, the
# notices of the wrong provider, and a pool with no provider.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootStep,
    Capacity,
    CapacityProvider,
    Claim,
    EventStream,
    Extra,
    Held,
    Hello,
    HostRef,
    HostStatus,
    Observed,
    Offer,
    ProviderCaps,
    ProviderError,
    ProviderEvent,
    ReadyCatalog,
    Released,
)
from js_scaler.fixtures import offer as fixture_offer
from js_scaler_shell.providers import Providers
from js_types import ProviderId


struct _Stream(EventStream, Movable):
    """The notices of a provider: one reclaim of the machine `e-<id>`, then
    none."""

    var _id: String
    var _sent: Bool

    def __init__(out self, id: String):
        self._id = id.copy()
        self._sent = False

    def next(mut self) -> Optional[ProviderEvent]:
        if self._sent:
            return Optional[ProviderEvent]()
        self._sent = True
        return Optional[ProviderEvent](
            ProviderEvent.Reclaimed(HostRef("e-" + self._id))
        )


struct _Calls(Movable):
    """The calls the providers of one test were asked, as `<id>:<call>:<machine>`."""

    var lines: List[String]

    def __init__(out self):
        self.lines = List[String]()


struct _Owner(CapacityProvider, Copyable, Movable):
    """A provider `id` that holds the machines `owns`, whose list fails when
    `broken`, and that logs each call it is asked by the machine it names."""

    comptime Catalog = ReadyCatalog
    comptime Events = _Stream

    var _id: String
    var _owns: List[String]
    var _broken: Bool
    var _calls: ArcPointer[_Calls]

    def __init__(
        out self,
        id: String,
        owns: List[String],
        calls: ArcPointer[_Calls],
        broken: Bool = False,
    ):
        self._id = id.copy()
        self._owns = owns.copy()
        self._broken = broken
        self._calls = calls

    def _note(self, call: String, id: String):
        self._calls[].lines.append(self._id + ":" + call + ":" + id)

    def _owns_it(self, id: String) -> Bool:
        for own in self._owns:
            if own == id:
                return True
        return False

    def _held(self, id: String) raises -> Held:
        var chosen = fixture_offer("a10", 60)
        return Held(
            id=HostRef(id),
            acquire=String("a1"),
            name=Optional[String](),
            offer=chosen.id.copy(),
            zone=chosen.zone.copy(),
            status=HostStatus.Active(),
            ends_unix_seconds=Optional[UInt64](),
        )

    def id(self) -> ProviderId:
        try:
            return ProviderId.new(self._id)
        except:
            return ProviderId(_checked="unnamed")

    def can_launch(self) -> Bool:
        return True

    def capabilities(self) -> ProviderCaps:
        return ProviderCaps()

    def catalog(self) -> ReadyCatalog:
        return ReadyCatalog.offers(List[Offer]())

    def capacity(self) -> Capacity:
        return Capacity(supplied=0, can_add=Optional[UInt32]())

    def host_prep(self, offer: Offer) -> List[BootStep]:
        return List[BootStep]()

    def payload_limit(self) -> Int:
        return 1 << 20

    def acquire(self, request: AcquireRequest) -> Acquired:
        """Launches the machine `i-<id>`, and reports `i-<id>-extra`, a second
        machine the launch made, as left running."""
        var id = "i-" + self._id
        self._note("acquire", id)
        var extras = List[Extra]()
        extras.append(Extra(id=HostRef(id + "-extra"), released=Released.Unknown()))
        try:
            return Acquired.Accepted(self._held(id), extras^)
        except:
            return Acquired.Unknown()

    def list(self) raises ProviderError -> List[Held]:
        if self._broken:
            raise ProviderError("the list failed")
        var out = List[Held]()
        for own in self._owns:
            try:
                out.append(self._held(own))
            except:
                raise ProviderError("the held machine could not be built")
        return out^

    def release(self, id: HostRef) -> Released:
        self._note("release", id.as_str())
        if self._owns_it(id.as_str()):
            return Released.Terminating(HostStatus.Terminating())
        return Released.Refused(Claim.Foreign)

    def unresolved(self) -> List[AcquireId]:
        var out = List[AcquireId]()
        try:
            out.append(AcquireId.new("u-" + self._id))
        except:
            pass
        return out^

    def observe(self, id: HostRef) -> Observed:
        self._note("observe", id.as_str())
        if self._owns_it(id.as_str()):
            return Observed.Present(HostStatus.Active())
        return Observed.Absent()

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        return Optional[HostRef]()

    def events(self) -> Optional[_Stream]:
        return Optional[_Stream](_Stream(self._id))


def _owns(*ids: String) -> List[String]:
    var out = List[String]()
    for id in ids:
        out.append(id.copy())
    return out^


def _taken(calls: ArcPointer[_Calls]) -> List[String]:
    """The calls logged since the last read, which it clears."""
    var out = calls[].lines.copy()
    calls[].lines = List[String]()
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


def _two(calls: ArcPointer[_Calls], broken_b: Bool = False) raises -> Providers[_Owner]:
    var providers = List[_Owner]()
    providers.append(_Owner("a", _owns("i-a"), calls))
    providers.append(_Owner("b", _owns("i-b"), calls, broken_b))
    return Providers[_Owner](providers^)


def test_a_machine_goes_to_the_provider_that_holds_it() raises:
    """(ported) Before any list nothing is known to be a later provider's: a
    release of `i-b` asks `a`, which refuses it as another's, and then `b`, which
    ends it; a read by id of `i-b` is gone only if both say so, so not gone; a
    machine neither holds is gone, and its release is refused as another's after
    both are asked. Once the lists have been read, which name `i-b` as `b`'s (and
    `i-a`, the first provider's, not at all), a release and a read by id of `i-b`
    go to `b` alone."""
    var calls = ArcPointer[_Calls](_Calls())
    var providers = _two(calls)
    var b_machine = HostRef("i-b")
    var terminating = Released.Terminating(HostStatus.Terminating())
    assert_true(providers.release(b_machine) == terminating)
    var asked = _taken(calls)
    assert_true(_is(asked, "a:release:i-b", "b:release:i-b"), _text(asked))
    assert_false(providers.is_gone(b_machine))
    var nobody = HostRef("i-nobody")
    assert_true(providers.is_gone(nobody))
    assert_true(providers.release(nobody) == Released.Refused(Claim.Foreign))
    _ = _taken(calls)

    assert_equal(len(providers.listed_by()), 0)
    var listed = providers.list()
    assert_equal(len(listed), 2)
    assert_equal(listed[0].id.as_str(), "i-a")
    assert_equal(listed[1].id.as_str(), "i-b")
    var by = providers.listed_by()
    assert_equal(len(by), 1)
    assert_true(by.get(String("i-b")).value() == ProviderId.new("b"))
    assert_false(by.contains(String("i-a")))
    assert_true(providers.release(b_machine) == terminating)
    assert_false(providers.is_gone(b_machine))
    var later = _taken(calls)
    assert_true(_is(later, "b:release:i-b", "b:observe:i-b"), _text(later))


def test_a_failed_list_of_any_provider_fails_the_whole() raises:
    """(ported) When the later provider's list fails, the whole list fails,
    never the first provider's alone; it raises the provider's own error."""
    var calls = ArcPointer[_Calls](_Calls())
    var providers = _two(calls, True)
    var text = String("")
    try:
        _ = providers.list()
    except e:
        text = String(e)
    assert_equal(text, "the list failed")
    assert_equal(len(providers.listed_by()), 0)


def test_unresolved_is_every_providers() raises:
    """(ported) The unresolved acquires are those of every provider, the first
    provider's first."""
    var calls = ArcPointer[_Calls](_Calls())
    var providers = _two(calls)
    var unresolved = providers.unresolved()
    assert_equal(len(unresolved), 2)
    assert_equal(unresolved[0].as_str(), "u-a")
    assert_equal(unresolved[1].as_str(), "u-b")


def test_a_machine_no_provider_listed_is_released_by_the_first_that_does_not_refuse_it_as_foreign() raises:
    """(ported) A machine no provider has listed goes to each provider in turn
    until one does not refuse it as another's: `a` holds it and ends it, so `b`
    is not asked; when `a` refuses it as another's and `b` ends it, both were
    asked in order; a machine nobody holds is refused as another's after every
    provider was asked."""
    var calls = ArcPointer[_Calls](_Calls())
    var providers = _two(calls)
    var terminating = Released.Terminating(HostStatus.Terminating())
    assert_true(providers.release(HostRef("i-a")) == terminating)
    var first = _taken(calls)
    assert_true(_is(first, "a:release:i-a"), _text(first))
    assert_true(providers.release(HostRef("i-b")) == terminating)
    var second = _taken(calls)
    assert_true(_is(second, "a:release:i-b", "b:release:i-b"), _text(second))
    assert_true(
        providers.release(HostRef("i-nobody")) == Released.Refused(Claim.Foreign)
    )
    var third = _taken(calls)
    assert_true(
        _is(third, "a:release:i-nobody", "b:release:i-nobody"), _text(third)
    )


def test_a_machine_no_provider_listed_is_gone_only_when_every_provider_says_so() raises:
    """(ported) A read by id of a machine no provider has listed asks every
    provider: it is gone only when all say absent, and a machine one provider
    holds is not gone however the other answers."""
    var calls = ArcPointer[_Calls](_Calls())
    var providers = _two(calls)
    assert_false(providers.is_gone(HostRef("i-b")))
    var held = _taken(calls)
    assert_true(_is(held, "a:observe:i-b", "b:observe:i-b"), _text(held))
    assert_true(providers.is_gone(HostRef("i-nobody")))
    var none = _taken(calls)
    assert_true(_is(none, "a:observe:i-nobody", "b:observe:i-nobody"), _text(none))


def test_listed_by_names_only_machines_of_later_providers() raises:
    """(ported) After a list, `listed_by` names the machines a provider after
    the first listed, by their ids, with that provider's id; the first
    provider's machines are not named."""
    var calls = ArcPointer[_Calls](_Calls())
    var only_first = List[_Owner]()
    only_first.append(_Owner("a", _owns("i-a1", "i-a2"), calls))
    only_first.append(_Owner("b", _owns(), calls))
    var providers = Providers[_Owner](only_first^)
    _ = providers.list()
    assert_equal(len(providers.listed_by()), 0)

    var three = List[_Owner]()
    three.append(_Owner("a", _owns("i-a"), calls))
    three.append(_Owner("b", _owns("i-b1", "i-b2"), calls))
    three.append(_Owner("c", _owns("i-c"), calls))
    var more = Providers[_Owner](three^)
    var listed = more.list()
    assert_equal(len(listed), 4)
    var by = more.listed_by()
    assert_equal(len(by), 3)
    assert_true(by.get(String("i-b1")).value() == ProviderId.new("b"))
    assert_true(by.get(String("i-b2")).value() == ProviderId.new("b"))
    assert_true(by.get(String("i-c")).value() == ProviderId.new("c"))


def test_an_accepted_launch_is_located_under_the_provider_its_plan_names() raises:
    """(ported) A machine a launch made, and the second machine it reported, are
    held by the provider the plan named (`b` here, though `a` would take a
    release too): the release of the launched machine and the read by id of the
    second go to `b` alone, and both are named as `b`'s."""
    var calls = ArcPointer[_Calls](_Calls())
    var providers = List[_Owner]()
    providers.append(_Owner("a", _owns("i-b"), calls))
    providers.append(_Owner("b", _owns("i-b"), calls))
    var pool = Providers[_Owner](providers^)
    var held = _Owner("b", _owns("i-b"), calls)._held("i-b")
    var extras = List[Extra]()
    extras.append(Extra(id=HostRef("i-b-extra"), released=Released.Unknown()))
    pool.locate_acquired(ProviderId.new("b"), Acquired.Accepted(held^, extras^))
    var terminating = Released.Terminating(HostStatus.Terminating())
    assert_true(pool.release(HostRef("i-b")) == terminating)
    assert_true(pool.is_gone(HostRef("i-b-extra")))
    var by = pool.listed_by()
    assert_equal(len(by), 2)
    assert_true(by.get(String("i-b")).value() == ProviderId.new("b"))
    assert_true(by.get(String("i-b-extra")).value() == ProviderId.new("b"))
    var asked = _taken(calls)
    assert_true(_is(asked, "b:release:i-b", "b:observe:i-b-extra"), _text(asked))


def test_a_launch_that_names_no_provider_of_the_pool_is_located_under_the_first() raises:
    """(new) A launch whose plan names a provider the pool does not hold (the
    unnamed provider of a one-provider pool) is located under the first
    provider, as its machines would otherwise have no provider to release
    them."""
    var calls = ArcPointer[_Calls](_Calls())
    var providers = List[_Owner]()
    providers.append(_Owner("a", _owns("i-a"), calls))
    providers.append(_Owner("b", _owns("i-b"), calls))
    var pool = Providers[_Owner](providers^)
    var held = _Owner("a", _owns("i-a"), calls)._held("i-a")
    pool.locate_acquired(
        ProviderId.new("stranger"), Acquired.Accepted(held^, List[Extra]())
    )
    assert_true(
        pool.release(HostRef("i-a")) == Released.Terminating(HostStatus.Terminating())
    )
    var asked = _taken(calls)
    assert_true(_is(asked, "a:release:i-a"), _text(asked))
    assert_equal(len(pool.listed_by()), 0)
    pool.locate_acquired(ProviderId.new("b"), Acquired.Unknown())
    assert_equal(len(pool.listed_by()), 0)


def test_the_notices_are_the_first_providers() raises:
    """(ported) The pool's notices are the first provider's stream: its reclaim
    is the one read, and the later providers' streams are not."""
    var calls = ArcPointer[_Calls](_Calls())
    var providers = _two(calls)
    var stream = providers.events()
    assert_true(Bool(stream))
    var one = stream.value().next()
    assert_true(Bool(one))
    assert_equal(one.value().reclaimed().as_str(), "e-a")
    assert_false(Bool(stream.value().next()))


def test_an_empty_provider_list_is_refused() raises:
    """(new) A pool of no provider is refused at the start, with a word an
    operator can act on, and the same call with one provider is not."""
    var text = String("")
    try:
        _ = Providers[_Owner](List[_Owner]())
    except e:
        text = String(e)
    assert_equal(text, "a pool has no provider")
    var calls = ArcPointer[_Calls](_Calls())
    var one = List[_Owner]()
    one.append(_Owner("a", _owns("i-a"), calls))
    var pool = Providers[_Owner](one^)
    assert_equal(len(pool.list()), 1)


def main() raises:
    test_a_machine_goes_to_the_provider_that_holds_it()
    print("test_a_machine_goes_to_the_provider_that_holds_it: PASS")
    test_a_failed_list_of_any_provider_fails_the_whole()
    print("test_a_failed_list_of_any_provider_fails_the_whole: PASS")
    test_unresolved_is_every_providers()
    print("test_unresolved_is_every_providers: PASS")
    test_a_machine_no_provider_listed_is_released_by_the_first_that_does_not_refuse_it_as_foreign()
    print("test_a_machine_no_provider_listed_is_released_by_the_first_that_does_not_refuse_it_as_foreign: PASS")
    test_a_machine_no_provider_listed_is_gone_only_when_every_provider_says_so()
    print("test_a_machine_no_provider_listed_is_gone_only_when_every_provider_says_so: PASS")
    test_listed_by_names_only_machines_of_later_providers()
    print("test_listed_by_names_only_machines_of_later_providers: PASS")
    test_an_accepted_launch_is_located_under_the_provider_its_plan_names()
    print("test_an_accepted_launch_is_located_under_the_provider_its_plan_names: PASS")
    test_a_launch_that_names_no_provider_of_the_pool_is_located_under_the_first()
    print("test_a_launch_that_names_no_provider_of_the_pool_is_located_under_the_first: PASS")
    test_the_notices_are_the_first_providers()
    print("test_the_notices_are_the_first_providers: PASS")
    test_an_empty_provider_list_is_refused()
    print("test_an_empty_provider_list_is_refused: PASS")
