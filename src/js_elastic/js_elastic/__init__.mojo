"""`js_elastic`: the provider-neutral contract of a scheduler for machines it launches: acquire one, list the ones
it holds, release one (docs/design/mojo-jobscheduler.md).

The port of the Rust crate `js-elastic` (crates/js-elastic), without its live-cloud runner.

- `CapacityProvider` is the trait a provider of machines implements. It takes an `AcquireRequest` whose
  `BootPayload` is rendered by the service and delivered by the provider as it is: a provider never sees a network
  mode or a boot plan. Beside acquire, list and release it says who it is (a `js_types.ProviderId`), what it could
  ever offer (`ProviderCaps`), how many machines it holds and could add (`Capacity`), what a read of one machine by
  id found (`Observed`), which of its launches an agent's first `Hello` comes from, and, if it sends any, its
  notices (`EventStream` of `ProviderEvent`).
- `CatalogCache` is what a scheduler remembers of one provider's catalog: the last catalog that came whole, read as
  `Catalog`, with when to fetch it again and an invalidation for a refusal that says it is out of date.
  `Cooldowns` holds the offers cooling down, by `OfferKey` (provider, instance type, zone). Time enters both as an
  `Instant`; neither reads a clock or calls a provider.
- `ReadHandle` is a provider seen through its reads only: code that holds one cannot acquire or release, which is
  how a pool in plan mode is kept from spending.
- `Offer` is what one launchable thing would give, and `Offer.fit` says whether it serves a `Demand` (an alias of
  `js_types.Requirements`), naming the `Dimension` it fails. An offer may say how it is bought (`Purchase`, with the
  `BlockTerms` of a reserved block) and the account's vCPU and accelerator `Quota` for it, both information the fit
  does not read.
- `Acquired`, `Released` and `Held` are the answers. A release that answers `Released.Unknown` means "not known":
  callers must retry it, never read it as "gone".
- `Secret` holds text that must not be printed: no copy, and a text form that prints `***`.
- `BootPlan` is a launch's boot steps as data, with secrets as named slots.
- `SchedulerId`, `AcquireId`, `HostName` and `HostRef` are the ids the two sides share. A `HostName` is derived
  from the scheduler and the acquire, and starts with a prefix only that scheduler's hosts carry.
- `block_on` awaits a `CatalogFuture` by polling it: `ReadyCatalog` is a call already complete.
- The conformance suite every provider runs is the package `js_elastic_conformance`.

Nothing here does I/O or reads a clock.
"""

from .answer import (
    Acquired,
    Claim,
    Extra,
    Held,
    HostStatus,
    Observed,
    Reason,
    Refusal,
    RefusalCode,
    Released,
)
from .boot import (
    Artifact,
    BootPlan,
    BootStep,
    CONTAINER_BIN,
    ENGINE_OPT_IN,
    SCRATCH_ROOT,
    STATE_ROOT,
    SlotName,
)
from .cache import (
    Catalog,
    CatalogCache,
    Cooldowns,
    Fetched,
    Instant,
    OfferKey,
    Recorded,
)
from .caps import Capacity, ProviderCaps
from .ids import (
    AcquireId,
    Hello,
    HostName,
    HostRef,
    InvalidId,
    SchedulerId,
    SignedIdentity,
)
from .offer import (
    BlockTerms,
    Demand,
    Dimension,
    Offer,
    PriceUnit,
    Purchase,
    Quota,
    QuotaLimit,
)
from .provider import (
    AcquireRequest,
    CapacityProvider,
    CatalogFuture,
    CheckResult,
    EventStream,
    NoEvents,
    ProviderError,
    ProviderEvent,
    ReadyCatalog,
    block_on,
)
from .read import ReadHandle
from .secret import BootPayload, Secret
