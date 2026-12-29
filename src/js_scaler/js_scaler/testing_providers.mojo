# =============================================================================
# testing_providers.mojo: the helpers the tests of a pool of several providers
# share.
#
# The port of the helpers of crates/js-scaler/tests/providers.rs (`FIRST`,
# `NEXT`, `two`, `rig_of`, `declined`, `named`). A test file cannot export a
# function, so they live in a public module of the package; nothing of the
# library reads it.
#
# Differences from Rust: `FIRST` and `NEXT` are the functions `first()` and
# `next_provider()`, since an id is made at run time.
#
# The public API takes and returns owned values only; no pointers.
# =============================================================================

from js_elastic import Offer, RefusalCode
from js_sched.failover import Refused
from js_types import ProviderId, RequestId

from .fixtures import request, settings
from .settings import ProviderSettings, Settings
from .input import Waiting
from .testing import Rig


def first() raises -> ProviderId:
    """The pool's first provider."""
    return ProviderId.new("first")


def next_provider() raises -> ProviderId:
    """The provider after it."""
    return ProviderId.new("next")


def two() raises -> Settings:
    """The settings of the pool "gpu" whose providers are `first` (kind `x`)
    and then `next` (kind `y`), with no shares and no limits."""
    var made = settings("gpu")
    made.provider = first()
    made.kind = String("x")
    made.later.append(ProviderSettings.new(next_provider(), "y"))
    return made^


def rig_of(
    var limits: Settings, var first_offers: List[Offer], var next_offers: List[Offer]
) raises -> Rig:
    """A rig of the pool `limits`, whose first provider offers `first_offers`
    and whose next offers `next_offers`, with the request `r1` waiting."""
    var rig = Rig(limits^)
    rig.input.pools[0].offers = first_offers^
    rig.input.pools[0].later_offers.insert(next_provider(), next_offers^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    return rig^


def declined(var provider: ProviderId, offer: String) raises -> Refused:
    """The refusal for capacity of `offer` (in zone z1) by `provider`, for
    `r1`."""
    return Refused(
        provider^,
        offer,
        Optional[String]("z1"),
        RefusalCode.Capacity,
        None,
        Optional[RequestId](RequestId.new("r1")),
    )


def named(rig: Rig) -> List[Optional[String]]:
    """The providers the records name, in order."""
    var out = List[Optional[String]]()
    for record in rig.state.records.instances:
        out.append(record.provider.copy())
    return out^


def one_of(var a: Offer) -> List[Offer]:
    """One offer as a list."""
    var out = List[Offer]()
    out.append(a^)
    return out^


def none_of() -> List[Offer]:
    """No offer."""
    return List[Offer]()
