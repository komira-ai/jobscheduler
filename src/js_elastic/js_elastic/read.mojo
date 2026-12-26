# =============================================================================
# read.mojo: the read half of a provider: a handle that can look and cannot
# buy.
#
# The port of `crates/js-elastic/src/read.rs`.
#
# `CapacityProvider` holds both halves, the reads and the calls that make or end
# a machine. A pool in plan mode must launch nothing, and "nothing calls
# `acquire`" is a property of the code that holds the provider. `ReadHandle`
# makes it a property of the type: it offers the catalog, the checks, the host
# preparation, the payload limit, the list, the unresolved acquire ids and the
# read by id, and has no `acquire` and no `release`.
#
# The field is private and no method returns the provider, so a `ReadHandle`
# cannot be turned back into a spend handle.
# =============================================================================

from .answer import Held
from .boot import BootStep
from .ids import AcquireId, HostRef
from .offer import Offer
from .provider import CapacityProvider, CheckResult, ProviderError


struct ReadHandle[P: CapacityProvider](Copyable, Movable):
    """A provider seen through its reads only. A copy is the same provider."""

    var _p: Self.P

    def __init__(out self, provider: Self.P):
        """The read half of `provider`."""
        self._p = provider.copy()

    def catalog(self) -> Self.P.Catalog:
        """`CapacityProvider.catalog`: a future whose poll raises
        `ProviderError` when the catalog cannot be had whole."""
        return self._p.catalog()

    def checks(self) -> List[CheckResult]:
        """`CapacityProvider.checks`."""
        return self._p.checks()

    def host_prep(self, offer: Offer) -> List[BootStep]:
        """`CapacityProvider.host_prep`."""
        return self._p.host_prep(offer)

    def payload_limit(self) -> Int:
        """`CapacityProvider.payload_limit`."""
        return self._p.payload_limit()

    def list(self) raises ProviderError -> List[Held]:
        """`CapacityProvider.list`. Raises `ProviderError` when the list cannot
        be had whole."""
        return self._p.list()

    def unresolved(self) -> List[AcquireId]:
        """`CapacityProvider.unresolved`."""
        return self._p.unresolved()

    def is_gone(self, id: HostRef) -> Bool:
        """`CapacityProvider.is_gone`."""
        return self._p.is_gone(id)
