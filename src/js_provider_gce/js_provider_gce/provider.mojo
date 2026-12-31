# =============================================================================
# provider.mojo: the provider: `CapacityProvider` over `GceApi`, with the
# launch guard.
#
# The port of `provider.rs` of the Rust crate js-provider-gce. The state is in
# `provider_state.mojo`, the launch guard and the reads in
# `provider_launch.mojo`, what it remembers in `records.mojo`.
#
# What differs from the Rust crate: the provider is generic over its API, its
# clock and its identity check (`GceProvider[A, K, V]`) where Rust holds trait
# objects, and is a handle over one shared state (`ArcPointer`), so a copy is
# the same provider. The identity check is an argument of the constructor.
# `catalog` answers a future whose first poll makes the catalog calls (Rust ran
# them on tokio's blocking pool); a poll after that raises `the catalog was
# already taken`. A catalog call that panics has no Mojo form.
# =============================================================================

from async_api.token import CancellationToken
from clock import Clock
from std.memory import ArcPointer

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootStep,
    Capacity,
    CapacityProvider,
    CatalogFuture,
    Claim,
    Held,
    Hello,
    HostName,
    HostRef,
    HostStatus,
    NoEvents,
    Observed,
    Offer,
    ProviderCaps,
    ProviderError,
    Reason,
    RefusalCode,
    Released,
)
from js_types import Model, ProviderId, accelerator_of

from .api import GceApi
from .catalog import GceCatalogSettings
from .config import GceConfig, Mode
from .gpu import accelerator_rows
from .identity import IdentityVerifier
from .launch import (
    InsertRequest,
    Instance,
    InstanceKey,
    InstanceName,
    Label,
    Payload,
    RequestId,
    parse_host_ref,
)
from .log import GceLog, LogLevel
from .provider_launch import (
    find,
    instance_ref,
    launch_locked,
    refuse,
    release_instance,
    scheduling,
    walk,
)
from .provider_state import ProviderState, Unknown, field, fields_of, held_of

comptime PROVIDER_ID = ProviderId(_checked="gce")
"""The provider's name: the kind a configuration names it by."""

comptime PAYLOAD_LIMIT: Int = 256 * 1024
"""The most bytes of boot payload this provider carries: one metadata value,
which Compute Engine limits to 256 KB (the Compute Engine documentation,
"About VM metadata": "the size limit of a single metadata value is 256 KB")."""

# Bytes in a GiB: a boot disk is sized in whole GiB (`diskSizeGb`).
comptime _GIB: UInt64 = 1 << 30

# What a catalog future says when it is polled again.
comptime _TAKEN = "the catalog was already taken"


struct GceCatalogFuture[A: GceApi, K: Clock & Copyable, V: IdentityVerifier](CatalogFuture, Movable):
    """The answer of `GceProvider.catalog`: its first poll makes the catalog
    calls and answers the offers or raises the call's error; a poll after that
    raises `the catalog was already taken`."""

    var _state: ArcPointer[ProviderState[Self.A, Self.K, Self.V]]
    var _taken: Bool

    def __init__(out self, var state: ArcPointer[ProviderState[Self.A, Self.K, Self.V]]):
        self._state = state^
        self._taken = False

    def poll(mut self, cancel: CancellationToken) raises ProviderError -> Optional[List[Offer]]:
        """The offers, after a read of every catalog the settings name. The
        quota reads that failed are logged and the offers stand without a
        quota."""
        if self._taken:
            raise ProviderError(_TAKEN)
        self._taken = True
        ref state = self._state[]
        var answer = state.catalog.catalog()
        for note in answer.notes:
            state.say(
                LogLevel.Warn,
                "a quota read failed",
                fields_of(field("region", note.region.as_str()), field("error", String(note.error))),
            )
        state.records_lock.lock()
        state.records.offered(answer.offers)
        state.records_lock.unlock()
        return Optional[List[Offer]](answer.offers.copy())


struct GceProvider[A: GceApi, K: Clock & Copyable, V: IdentityVerifier](CapacityProvider, Copyable, Movable):
    """The Compute Engine provider for one scheduler. A copy of it is the same
    provider."""

    comptime Catalog = GceCatalogFuture[Self.A, Self.K, Self.V]
    comptime Events = NoEvents

    var _state: ArcPointer[ProviderState[Self.A, Self.K, Self.V]]

    @staticmethod
    def new(
        var api: Self.A,
        var clock: Self.K,
        var catalog: GceCatalogSettings,
        var config: GceConfig,
        var verifier: Self.V,
        var log: GceLog,
    ) -> Self:
        """A provider that calls `api`, reads time from `clock`, offers what
        `catalog` selects, obeys `config`, checks the identity of a machine
        with `verifier` and says what it passes over to `log`."""
        return Self(
            _state=ArcPointer[ProviderState[Self.A, Self.K, Self.V]](
                ProviderState[Self.A, Self.K, Self.V](api^, clock^, catalog^, config^, verifier^, log^)
            )
        )

    def __init__(out self, *, _state: ArcPointer[ProviderState[Self.A, Self.K, Self.V]]):
        self._state = _state

    def id(self) -> ProviderId:
        """The provider's name: `gce`."""
        return materialize[PROVIDER_ID]()

    def can_launch(self) -> Bool:
        """Always `True`."""
        return True

    def capabilities(self) -> ProviderCaps:
        """Linux, `x86_64` and `arm64`, and the canonical accelerator model of
        each accelerator the translation table of the crate names. An
        accelerator the table does not name passes through as its own spelling
        and reaches the catalog as such; once a catalog has carried it, it is
        in the capabilities too, so every offer the catalog has returned is
        inside them. No call is made."""
        ref state = self._state[]
        state.records_lock.lock()
        var arch = state.records.arches()
        var accelerators = state.records.models()
        state.records_lock.unlock()
        arch.append("x86_64")
        arch.append("arm64")
        for row in accelerator_rows():
            try:
                accelerators.append(accelerator_of(Model.parse(row.spelling), 1, None).model.copy())
            except:
                pass
        var os = List[String]()
        os.append("linux")
        # A machine runs the agent, so it can be had whole and its jobs may
        # declare host ports.
        return ProviderCaps.new(os^, arch^, accelerators^, True, True)

    def catalog(self) -> Self.Catalog:
        """The catalog as a future whose first poll makes the calls."""
        return GceCatalogFuture[Self.A, Self.K, Self.V](self._state)

    def capacity(self) -> Capacity:
        """From what the provider last listed, launched, released and read;
        `can_add` is what `max_machines` leaves once the launch guard's count
        is taken off it (ours and not terminated, the suspects and the inserts
        with no answer)."""
        ref state = self._state[]
        state.records_lock.lock()
        var found = state.records.capacity(state.config.max_machines)
        state.records_lock.unlock()
        return found^

    def host_prep(self, offer: Offer) -> List[BootStep]:
        """Nothing: the machine image carries the agent's requirements, so the
        boot payload has no step to add for an offer."""
        return List[BootStep]()

    def payload_limit(self) -> Int:
        """`PAYLOAD_LIMIT`."""
        return PAYLOAD_LIMIT

    def acquire(self, request: AcquireRequest) -> Acquired:
        """Launches one instance for `request`, or finds the one an earlier
        acquire of its id launched: the checks that need no call, then the
        launch under the launch lock."""
        ref state = self._state[]
        if not state.config.enabled:
            return refuse(RefusalCode.Denied, Reason.Disabled())
        var launch = state.launchable(request.offer)
        if not launch:
            return refuse(RefusalCode.Shape, Reason.NotAllowed())
        var name = InstanceName.new(request.name.as_str())
        if not name or not state.owner.owns_name(request.name.as_str()):
            return refuse(RefusalCode.Shape, Reason.Name())
        var size = request.payload.byte_length()
        var limit = self.payload_limit()
        if size > limit:
            return refuse(RefusalCode.Shape, Reason.PayloadTooLarge(size, limit))
        var chosen = launch.take()
        var image = state.config.images.get(request.offer.arch)
        if not image:
            state.say(
                LogLevel.Warn,
                "no image is configured for this architecture",
                fields_of(
                    field("arch", request.offer.arch),
                    field("machine_type", chosen.machine_type.as_str()),
                ),
            )
            return refuse(RefusalCode.Shape, Reason.NotAllowed())
        var asked = List[Label]()
        for each in request.labels:
            asked.append(Label(key=each[0], value=each[1]))
        var labels = List[Label]()
        try:
            labels = state.owner.labels(request.acquire, asked)
        except why:
            return refuse(RefusalCode.Shape, Reason.Label(String(why)))
        var made = name.take()
        if state.config.mode == Mode.DryRun:
            # Once at info level, then quietly: a pool asks again every tick.
            var first = not state.dry_run_logged
            state.dry_run_logged = True
            if first:
                state.say(
                    LogLevel.Info,
                    "dry run: an insert would be sent",
                    fields_of(
                        field("machine_type", chosen.machine_type.as_str()),
                        field("zone", chosen.zone.as_str()),
                        field("name", made.as_str()),
                        field("labels", String(len(labels))),
                    ),
                )
            else:
                state.say(
                    LogLevel.Debug,
                    "dry run: an insert would be sent",
                    fields_of(field("name", made.as_str())),
                )
            return refuse(RefusalCode.Denied, Reason.DryRun())
        var disk = request.offer.disk_bytes
        var disk_gb = Optional[UInt64]()
        if disk > 0:
            disk_gb = Optional[UInt64]((disk + _GIB - 1) // _GIB)
        var insert = InsertRequest(
            project=state.config.project.copy(),
            zone=chosen.zone.copy(),
            name=made^,
            machine_type=chosen.machine_type.copy(),
            scheduling=scheduling(chosen.model, request.lifetime_ms),
            image=image.take(),
            disk_size_gb=disk_gb,
            accelerators=chosen.accelerators.copy(),
            labels=labels^,
            payload=Payload(request.payload.expose()),
            network=state.config.network.copy(),
            request_id=RequestId.derive(request.acquire, state.config.scheduler),
        )
        state.launch_lock.lock()
        var unknown = Unknown()
        swap(unknown, state.unknown)
        var answer = launch_locked(state, unknown, request, insert)
        state.note_unresolved(state.unresolved_names(unknown))
        swap(unknown, state.unknown)
        state.launch_lock.unlock()
        return answer^

    def list(self) raises ProviderError -> List[Held]:
        """The instances that are wholly ours and not terminated, with their
        states. A list that cannot be had is an error, never an empty list."""
        ref state = self._state[]
        var rows = List[Instance]()
        var labels = state.selecting(Optional[AcquireId]())
        try:
            rows = walk(state, labels^)
        except error:
            raise ProviderError(String(error))
        var claimed = state.claimed(rows)
        var ours = List[Held]()
        for entry in claimed:
            if entry[0] == Claim.Ours and entry[1].status != HostStatus.Terminated():
                ours.append(entry[1].copy())
        state.records_lock.lock()
        state.records.listed(claimed^)
        state.records_lock.unlock()
        return ours^

    def release(self, id: HostRef) -> Released:
        """Deletes one instance, if it is ours, and reads it back. A reference
        that is no reference of this cloud is `Refused(Foreign)` and nothing is
        asked of the cloud."""
        ref state = self._state[]
        var released = Released.Refused(Claim.Foreign)
        var parsed = parse_host_ref(id)
        if parsed:
            var pair = parsed.take()
            released = release_instance(state, pair[0].copy(), pair[1].copy())
        state.records_lock.lock()
        state.records.released(id, released)
        state.records_lock.unlock()
        return released^

    def unresolved(self) -> List[AcquireId]:
        """The acquire ids of inserts that got no answer and may have
        landed."""
        ref state = self._state[]
        state.launch_lock.lock()
        var ids = List[AcquireId]()
        for row in state.unknown.rows:
            try:
                ids.append(AcquireId.new(row.acquire))
            except:
                pass
        state.launch_lock.unlock()
        return ids^

    def observe(self, id: HostRef) -> Observed:
        """A reference that is no reference of the cloud is not read and is
        `Unknown`; only a `notFound` answer is `Absent`."""
        ref state = self._state[]
        var parsed = parse_host_ref(id)
        if not parsed:
            return Observed.Unknown()
        var pair = parsed.take()
        var read = find(state, instance_ref(state, pair[0].copy(), InstanceKey.Id(pair[1].copy())))
        var observed = read.observed()
        state.records_lock.lock()
        state.records.observed(id, observed)
        state.records_lock.unlock()
        return observed^

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        """The instance launched, or listed, under the hello's name, which must
        be one this scheduler derives: with the hello's instance id when it
        carries one (the reference `<zone>/<id>`, or the id alone), else the one
        such instance that is not ending (none when several are). A hello that
        carries a signed identity must also carry one the verifier accepts,
        whose claims name the configured project and that instance's zone, id
        and name."""
        ref state = self._state[]
        var name = HostName.parse(state.config.scheduler, hello.name)
        if not name:
            return None
        state.records_lock.lock()
        var found = state.records.verify(name.value(), hello.instance_id)
        state.records_lock.unlock()
        if not found:
            return None
        if not hello.identity:
            return found^
        var claims = state.verifier.verify(hello.identity.value())
        if not claims:
            return None
        var claim = claims.take()
        # The reference is `<zone>/<id>` with neither part holding a `/`, so
        # the claimed pair written the same way is the reference only when both
        # parts are.
        var claimed = claim.zone + "/" + claim.instance_id
        if (
            claim.project_id == state.config.project.as_str()
            and claimed == found.value().as_str()
            and claim.instance_name == name.value().as_str()
        ):
            return found^
        return None
