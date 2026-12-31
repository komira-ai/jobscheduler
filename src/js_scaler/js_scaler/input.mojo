# =============================================================================
# input.mojo: what one step reads: demand, pools and their offers, hosts, and
# the answers the caller got from the provider since the last step.
#
# The port of crates/js-scaler/src/input.rs. `HostState` and `HostMark` are the
# `js_types` ones, which Rust re-exports from here.
#
# Differences from Rust: the 16 random bytes of a draw are a `List[UInt8]` of
# 16, and `entropy` a list of them; durations are `UInt64` nanoseconds;
# `offers_of` answers a copy of the offers; `Input` and `PoolInput` are
# copyable but not compared for equality, nothing reads a whole input twice.
# =============================================================================

from js_elastic import AcquireId, Acquired, Demand, Held, Offer, Released, SchedulerId
from js_types import HostId, HostMark, HostState, ProviderId, RequestId
from js_types.accel_vocab import same_optional

from .budget import Budgets
from .ordered import OrderedMap
from .settings import Health, Settings


@fieldwise_init
struct Waiting(Copyable, Movable, Equatable):
    """One request waiting for a host, in queue order: the server's shell gives
    one for each queued job that holds no allocation. No rule of the step reads
    how long a request has waited."""

    # The request id.
    var id: RequestId
    # What the request needs of a host.
    var demand: Demand
    # The host set aside for it, free or busy, or the name of the machine on its
    # way that was launched for it (`State.launched`), if it holds one. Such a
    # request already has a host coming and is never given a machine; the host
    # or machine so named is matched to no other request, and the host is not
    # drained as idle.
    var reserved: Optional[HostId]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.demand == other.demand
            and same_optional(self.reserved, other.reserved)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct HostFacts(Copyable, Movable, Equatable):
    """One host the registry knows, as the scaler needs it."""

    # The host id. A launched machine registers under the name given to it, so a
    # record is found by this.
    var id: HostId
    # The pool the host belongs to.
    var pool: String
    # Whether the host is live. Only `Live` is acted on: a host in either other
    # state covers no request, is never drained and is never released on its
    # silence. The registry keeps the host's booking in both, and so does the
    # scaler. The host covers nothing, but the machine it stands for does while
    # the scaler is new and the host has not said hello since the restart.
    var state: HostState
    # The shape the host announced, in the form of an offer so one rule
    # (`Offer.fit`) judges a host and an offer alike. Its price and availability
    # are not read. None when the shell does not know it. A host with no shape
    # covers no request, and its first hello is registered without being judged
    # against the offer.
    var shape: Optional[Offer]
    # How the host is set aside, if it is.
    var mark: Optional[HostMark]
    # Whether the host holds work: the server's shell sets it when a live
    # (booked or releasing) job allocation is on the host, a whole-host one
    # included, or the registry still has runs of it to finish. A lease the
    # registry books on the host does not set it.
    var busy: Bool
    # Whether nothing is booked on a silent host: no live job allocation is on
    # it and the host is not heard from. It is False for a host that still holds
    # an allocation, and never holds together with `busy` on a silent host.
    var lease_given_up: Bool
    # Whether the registry has heard a heartbeat from the host since its latest
    # hello.
    var heard_since_hello: Bool

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.pool == other.pool
            and self.state == other.state
            and same_optional(self.shape, other.shape)
            and same_optional(self.mark, other.mark)
            and self.busy == other.busy
            and self.lease_given_up == other.lease_given_up
            and self.heard_since_hello == other.heard_since_hello
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct PoolInput(Copyable, Movable):
    """One pool: its settings, the state of its checks, its offers and what its
    provider holds."""

    # The pool's settings.
    var settings: Settings
    # What the pool's checks say.
    var health: Health
    # What the pool's first provider could launch now.
    var offers: List[Offer]
    # What each of the pool's later providers (`Settings.later`) could launch
    # now, by provider; one with no entry offers nothing.
    var later_offers: OrderedMap[ProviderId, List[Offer]]
    # The machines the pool's providers list, every provider's. None when a list
    # failed: that is never read as an empty list.
    var held: Optional[List[Held]]
    # The provider that listed each machine of `held` that is not the first
    # provider's, by the provider's id for the machine (`Held.id`); a machine
    # with no entry is the first provider's.
    var listed_by: OrderedMap[String, ProviderId]
    # The acquire ids the provider holds an unresolved call for.
    var unresolved: List[AcquireId]
    # Whether a fetch of a catalog of one of the pool's providers completed since
    # the last step.
    var catalog_refreshed: Bool

    def offers_of(self, provider: Optional[ProviderId]) -> List[Offer]:
        """The offers of the pool's provider `provider`: the first's (`offers`)
        for None or the first's id, a later one's from `later_offers`, and none
        for a provider the pool does not have."""
        if provider:
            if provider.value() != self.settings.provider:
                var later = self.later_offers.get(provider.value())
                if later:
                    return later.value().copy()
                return List[Offer]()
        return self.offers.copy()


@fieldwise_init
struct AcquireResult(Copyable, Movable):
    """The provider's answer to an acquire the caller ran for an earlier step."""

    # The acquire it answers.
    var acquire: AcquireId
    # The attempt it answers: `AcquirePlan.attempt` of the call that was made. A
    # `Deferred` for an earlier attempt than the record's is a replay and is
    # ignored.
    var attempt: UInt32
    # The answer.
    var answer: Acquired


@fieldwise_init
struct ReleaseResult(Copyable, Movable):
    """The provider's answer to a release the caller ran for an earlier step."""

    # The host name of the machine that was released.
    var host: String
    # The answer, read back.
    var answer: Released


@fieldwise_init
struct Input(Copyable, Movable):
    """Everything one step reads, except the clock and the state."""

    # The scheduler's id, which names the hosts it launches.
    var scheduler: SchedulerId
    # The elastic pools, in the order requests fall through them.
    var pools: List[PoolInput]
    # The requests waiting for a host (the queued jobs without an allocation),
    # in queue order.
    var waiting: List[Waiting]
    # The hosts the registry knows.
    var hosts: List[HostFacts]
    # Whether `hosts` is the registry's whole, settled view: every host it
    # holds, read after it finished loading its state. The shell sets it False
    # for a view it cannot vouch for. An incomplete view leaves the counts of
    # missing hosts as they were and adds nothing to them; everything is held
    # and counted.
    var registry_complete: Bool
    # Answers to acquires.
    var acquired: List[AcquireResult]
    # Answers to releases.
    var released: List[ReleaseResult]
    # Host names of machines a read by id found the provider no longer has.
    var not_found: List[String]
    # Random bytes for the acquire ids of this step's launches, one value (16
    # bytes) for each launch the step may make. The step has no randomness of
    # its own; the caller draws these from a source of entropy and never repeats
    # one.
    var entropy: List[List[UInt8]]
    # The server-wide totals; none by default.
    var budgets: Budgets
    # The pools whose failure brake an operator has asked to reset.
    var brake_resets: List[String]
    # Provider ids of machines the provider said it reclaimed, by a notice of its
    # own rather than in a list.
    var reclaimed: List[String]

    def boot_timeout(self, pool: String) -> UInt64:
        """The `boot_timeout` of the pool named `pool`, or zero for a pool this
        input does not have (its records are billed the minimum)."""
        for each in self.pools:
            if each.settings.pool == pool:
                return each.settings.boot_timeout
        return 0

    def kinds_of(self, pool: String) -> Optional[List[String]]:
        """The provider kinds of the pool named `pool`, one for each of its
        providers, if this input has the pool."""
        for each in self.pools:
            if each.settings.pool == pool:
                var kinds = List[String]()
                for provider in each.settings.providers():
                    kinds.append(provider.kind.copy())
                return Optional[List[String]](kinds^)
        return Optional[List[String]]()
