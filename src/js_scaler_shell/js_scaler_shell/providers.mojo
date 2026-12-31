# =============================================================================
# providers.mojo: the pool's providers as the scaler's effects read them.
#
# The provider half of crates/js-lease-server/src/scaler/live.rs. A pool may launch
# with several providers. Their lists are read as one list, which fails when any of
# them fails, and the shell keeps which provider listed (or launched) each machine,
# so that a release or a read by id goes to that provider. A machine no provider has
# listed since the start is released by the first provider that does not refuse it
# as another's, and is gone only when every provider says so. The provider's notices
# are the first provider's; a later provider's reclaimed machine shows in its list.
#
# The providers are fixed when the handle is built, first to last, never none. A
# copy of `Providers` shares the table of which provider holds which machine.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from js_elastic import (
    AcquireId,
    Acquired,
    CapacityProvider,
    Claim,
    Held,
    HostRef,
    ProviderError,
    Released,
)
from js_scaler import OrderedMap
from js_types import ProviderId


struct _Located(Movable):
    """Which provider listed or launched each machine, by the provider's id for
    it, under `mutex`."""

    var mutex: SpinMutex
    var at: OrderedMap[String, Int]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.at = OrderedMap[String, Int]()


struct Providers[P: CapacityProvider](Copyable, Movable):
    """The providers of one pool, first to last."""

    var _providers: List[Self.P]
    var _located: ArcPointer[_Located]

    def __init__(out self, var providers: List[Self.P]) raises:
        """The providers `providers`.

        Raises:
            An error that reads `a pool has no provider` when `providers` is
            empty.
        """
        if len(providers) == 0:
            raise Error("a pool has no provider")
        self._providers = providers^
        self._located = ArcPointer[_Located](_Located())

    def __init__(out self, *, copy: Self):
        """A handle on the same providers and the same table of machines."""
        self._providers = copy._providers.copy()
        self._located = copy._located

    def _locate(self, at: Int, ids: List[HostRef]):
        """Notes that the provider at `at` holds the machines `ids`."""
        ref located = self._located[]
        located.mutex.lock()
        for ref id in ids:
            located.at.insert(id.as_str(), at)
        located.mutex.unlock()

    def _located_at(self, id: HostRef) -> Int:
        """The index of the provider that listed or launched the machine `id`, or
        -1 when none has."""
        ref located = self._located[]
        located.mutex.lock()
        var at = located.at.get(id.as_str())
        located.mutex.unlock()
        if at:
            return at.value()
        return -1

    def list(self) raises ProviderError -> List[Held]:
        """Every provider's list, first to last; a list that fails fails the
        whole.

        Raises:
            The `ProviderError` of the first provider whose list failed.
        """
        var all = List[Held]()
        for at in range(len(self._providers)):
            var held = self._providers[at].list()
            var ids = List[HostRef]()
            for ref each in held:
                ids.append(each.id.copy())
            self._locate(at, ids)
            all.extend(held^)
        return all^

    def unresolved(self) -> List[AcquireId]:
        """The acquire ids every provider holds an unresolved call for, the first
        provider's first."""
        var out = List[AcquireId]()
        for ref provider in self._providers:
            out.extend(provider.unresolved())
        return out^

    def is_gone(self, id: HostRef) -> Bool:
        """What the provider that holds `id` says; for a machine no provider has
        listed since the start, gone only when every provider says it is. A
        provider may read another's reference as unknown rather than absent, so
        such a machine of a pool of several providers may not be read gone here;
        its release, which each provider is asked in turn, settles it."""
        var at = self._located_at(id)
        if at >= 0:
            return self._providers[at].is_gone(id)
        for ref provider in self._providers:
            if not provider.is_gone(id):
                return False
        return True

    def listed_by(self) -> OrderedMap[String, ProviderId]:
        """The provider that listed or launched each machine of a provider after
        the first, by the provider's id for the machine."""
        var out = OrderedMap[String, ProviderId]()
        ref located = self._located[]
        located.mutex.lock()
        for i in range(len(located.at)):
            var at = located.at.value_at(i)
            if at > 0 and at < len(self._providers):
                out.insert(located.at.key_at(i), self._providers[at].id())
        located.mutex.unlock()
        return out^

    def release(self, id: HostRef) -> Released:
        """Releases through the provider that holds `id`; a machine no provider
        has listed since the start goes to each provider in turn until one does
        not refuse it as another's."""
        var at = self._located_at(id)
        if at >= 0:
            return self._providers[at].release(id)
        var answer = Released.Refused(Claim.Foreign)
        for ref provider in self._providers:
            answer = provider.release(id)
            if answer != Released.Refused(Claim.Foreign):
                break
        return answer^

    def locate_acquired(self, plan_provider: ProviderId, answer: Acquired):
        """Notes the provider `plan_provider` as the one that holds every machine
        an accepted `answer` names (the first provider when the plan names none of
        the pool's)."""
        if not answer.is_accepted():
            return
        var at = 0
        for i in range(len(self._providers)):
            if self._providers[i].id() == plan_provider:
                at = i
                break
        var ids = List[HostRef]()
        ids.append(answer.held.value().id.copy())
        for ref extra in answer.extras:
            ids.append(extra.id.copy())
        self._locate(at, ids)

    def events(self) -> Optional[Self.P.Events]:
        """The pool's notices: the first provider's."""
        return self._providers[0].events()
