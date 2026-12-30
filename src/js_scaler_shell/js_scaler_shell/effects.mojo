# =============================================================================
# effects.mojo: what the scaler's shell reads and does to the world, behind one
# trait, so the shell's rules (what it writes first, what it does when a call
# fails, what it keeps for the next tick) are tested with a fake that records every
# call and the real thing is tested through a server.
#
# The port of crates/js-lease-server/src/scaler/effects.rs. Every method blocks and
# none holds a lock of the registry or of the shell's memory across a provider call (a
# tick holds `one_tick` throughout, and only another tick waits for it). A
# copy of an `Effects` is the same effects (its state is shared), as a copy of a
# `CapacityProvider` is the same provider.
# =============================================================================

from js_elastic import (
    AcquireId,
    Acquired,
    Demand,
    EventStream,
    Held,
    HostRef,
    Offer,
    ProviderError,
    Released,
)
from js_jobs import AllocationRecord, JobRecord, JobStoreError
from js_registry import Busy, HostView
from js_scaler import AcquirePlan, Health, Millis, OrderedMap, Records
from js_types import ProviderId

from .jobs import JobOutcome


struct JobTables(Copyable, Movable):
    """What the scaler reads of the job tables at a tick: the demand and the hosts
    in use."""

    # Every queued job, in queue order. A job read here that is also among `live`
    # (it was placed between the two reads) is taken as placed.
    var queued: List[JobRecord]
    # Every live (booked or releasing) allocation, a whole-host one included, read
    # after `queued`.
    var live: List[AllocationRecord]

    def __init__(out self):
        """No job and no allocation: a server that holds no job tables."""
        self.queued = List[JobRecord]()
        self.live = List[AllocationRecord]()

    def __init__(out self, var queued: List[JobRecord], var live: List[AllocationRecord]):
        self.queued = queued^
        self.live = live^


@fieldwise_init
struct Call(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """A call on the registry that names one host, other than the removal of a host.
    None of them returns anything the scaler acts on: it reads the registry's marks
    back at its next step."""

    var _v: UInt8

    # `Registry.drain`.
    comptime Drain = Call(_v=0)
    # `Registry.retire`.
    comptime Retire = Call(_v=1)
    # `Registry.undrain`.
    comptime Undrain = Call(_v=2)
    # `Registry.release_host`.
    comptime ReleaseHost = Call(_v=3)
    # `Registry.mark_ending`.
    comptime MarkEnding = Call(_v=4)
    # `Registry.cordon`, for the server's default cordon length: the host of a
    # machine the provider reclaimed takes no new work.
    comptime Cordon = Call(_v=5)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name, as the Rust `Debug` does."""
        var names = List[String]()
        names.append("Drain")
        names.append("Retire")
        names.append("Undrain")
        names.append("ReleaseHost")
        names.append("MarkEnding")
        names.append("Cordon")
        writer.write(names[Int(self._v)])


@fieldwise_init
struct SaveError(Copyable, Movable, Equatable, Writable):
    """Why a save could not be made."""

    var text: String

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


@fieldwise_init
struct Checked(Copyable, Movable):
    """What the pool's checks say, and the offers they read: the scaler launches
    only while the checks pass, and only from these offers."""

    var health: Health
    var offers: List[Offer]


trait Effects(Copyable, Movable, Deinitable):
    """The shell's whole interface to the registry, the provider, the network and
    the disk."""

    comptime Events: EventStream

    def hosts(self) -> List[HostView]:
        """The hosts the registry holds, as of one moment. Read beside the job
        tables (`jobs`): demand is the queued jobs, and a host is busy with a live
        allocation."""
        ...

    def jobs(self) raises JobStoreError -> JobTables:
        """The queued jobs and then the live allocations of the job tables; both
        empty for a server that holds no job tables.

        Raises:
            `JobStoreError` of a read that failed: the tables are never read as
            empty.
        """
        ...

    def whole_host(self) -> Demand:
        """What a queued job that books the whole host asks a machine to bring,
        besides its own constraints: the least every host of the pool brings (its
        floor)."""
        ...

    def holds_work(self, host: String) -> Bool:
        """Whether the host `host` holds work its machine must not be released
        under, read at the moment of the release: a live job allocation. A read of
        the job tables that fails counts as work."""
        ...

    def checks(self) -> Checked:
        """What the pool's checks say, and the offers they read."""
        ...

    def list(self) raises ProviderError -> List[Held]:
        """The machines the pool's providers list as ours, every provider's.

        Raises:
            `ProviderError` when the list cannot be had whole; it is never read as
            empty.
        """
        ...

    def listed_by(self) -> OrderedMap[String, ProviderId]:
        """The provider that listed or launched each machine of a provider after the
        pool's first, by the provider's id for the machine (`PoolInput.listed_by`),
        as of the last `list`. None by default: the pool has one provider."""
        return OrderedMap[String, ProviderId]()

    def unresolved(self) -> List[AcquireId]:
        """The acquire ids the pool's providers hold an unresolved call for."""
        ...

    def later_offers(self, now: Millis) -> OrderedMap[ProviderId, List[Offer]]:
        """The offers each of the pool's providers after the first may launch at
        `now`, by provider (`PoolInput.later_offers`); the first's are those of
        `checks`. None by default: the pool has one provider."""
        return OrderedMap[ProviderId, List[Offer]]()

    def catalog_fetches(self) -> UInt64:
        """How many fetches of the pool's providers' catalogs have completed in this
        process (`Catalogs.fetches`). A count that moved since the last tick tells
        the scaler a catalog refresh completed, which ends the `acquire_retry` wait
        of a request every offer was refused for. Zero by default: no catalog is
        fetched."""
        return 0

    def pass_two(self, outcomes: List[JobOutcome]):
        """Hands what a step reached for queued jobs (a refused acquire made for a
        job's request, a machine launched for one) to the placement pass, which
        records it on each job's queue status. Called once a tick, after the step.
        Nothing by default: a server that places no jobs records none."""
        pass

    def is_gone(self, id: HostRef) -> Bool:
        """Whether a read of the machine `id` by id says the provider no longer has
        it."""
        ...

    def save(self, records: Records) raises SaveError:
        """Writes `records`, all of them, so that they survive a crash.

        Raises:
            `SaveError` saying why they could not be written.
        """
        ...

    def acquire(self, plan: AcquirePlan) -> Acquired:
        """Launches the machine `plan` describes, through the provider it names."""
        ...

    def release(self, id: HostRef) -> Released:
        """Terminates the machine `id` and reads it back."""
        ...

    def save_unremoved(self, hosts: List[String]) raises SaveError:
        """Writes the hosts the registry refused to remove, all of them, so that
        they survive a restart.

        Raises:
            `SaveError` saying why they could not be written.
        """
        ...

    def remove(self, host: String) raises Busy:
        """Takes the host `host` out of the registry, for a machine that is
        confirmed gone: the host is marked ending first, since nothing is left to
        protect, and then removed.

        Raises:
            `Busy` when the registry refused; the host is asked again at the next
            tick.
        """
        ...

    def forget(self, host: String):
        """Forgets the host's network device, if its network mode has one. Best
        effort."""
        ...

    def call(self, call: Call, host: String):
        """Makes `call` on the registry for `host`."""
        ...

    def events(self) -> Optional[Self.Events]:
        """The provider's notices (`CapacityProvider.events`): none (the default)
        for a provider that sends none."""
        return Optional[Self.Events]()
