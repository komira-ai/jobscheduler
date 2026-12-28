# =============================================================================
# provider.mojo: the contract of a provider that launches machines: the
# `CapacityProvider` trait, the request it takes (`AcquireRequest`), the notices
# it sends (`ProviderEvent`, `EventStream`), what a failed call says
# (`ProviderError`), what a check found (`CheckResult`), and the catalog future
# with the wait that awaits it (`CatalogFuture`, `ReadyCatalog`, `block_on`).
#
# The port of `crates/js-elastic/src/provider.rs` and
# `crates/js-elastic/src/wait.rs`.
#
# Rust's `block_on` parks a thread until a waker unparks it. Here a future is
# polled: `poll` answers the offers, answers `None` when the call is not ready
# yet, or raises the call's error; `block_on` polls until it is ready and gives
# up with an error once the token is cancelled while the call is pending. A
# `CatalogFuture` that reaches no pointer and no thread is all this package
# needs: nothing here reads a clock or sleeps.
# =============================================================================

from async_api.token import CancellationToken
from js_types import ProviderId
from js_types._debug import debug_quoted

from .answer import Acquired, Held, Observed, Released
from .boot import BootStep
from .caps import Capacity, ProviderCaps
from .ids import AcquireId, Hello, HostName, HostRef
from .offer import Offer
from .secret import BootPayload


def _write_opt_text(mut writer: Some[Writer], value: Optional[String]):
    if value:
        writer.write("Some(", debug_quoted(value.value()), ")")
    else:
        writer.write("None")


@fieldwise_init
struct ProviderError(Copyable, Movable, Equatable, Writable):
    """A call to a provider failed, so what it would have said is not known. An
    error is never an empty answer. It reads as the provider's own words, with
    nothing secret in them."""

    # The provider's own words.
    var message: String

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return self.message != other.message

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct CheckResult(Copyable, Movable, Equatable, Writable):
    """What one named check of a provider found. A check is a read: it never
    makes anything on the provider's side."""

    # The name of the check, such as `ssh_key`.
    var name: String
    # Why it failed, in words written to be shown; `None` when it held. The
    # words hold no secret.
    var failure: Optional[String]
    # Something worth showing about a check that held, such as what a launch
    # will make.
    var note: Optional[String]

    def __init__(
        out self,
        *,
        name: String,
        failure: Optional[String],
        note: Optional[String],
    ):
        self.name = name
        self.failure = failure.copy()
        self.note = note.copy()

    @staticmethod
    def held(name: String) -> Self:
        """A check that held."""
        return Self(name=name, failure=None, note=None)

    @staticmethod
    def held_noting(name: String, note: String) -> Self:
        """A check that held, with a note to show."""
        return Self(name=name, failure=None, note=note)

    @staticmethod
    def failed(name: String, reason: String) -> Self:
        """A check that failed for `reason`."""
        return Self(name=name, failure=reason, note=None)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.failure == other.failure
            and self.note == other.note
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the result as Rust's `Debug` does."""
        writer.write("CheckResult { name: ", debug_quoted(self.name))
        writer.write(", failure: ")
        _write_opt_text(writer, self.failure)
        writer.write(", note: ")
        _write_opt_text(writer, self.note)
        writer.write(" }")


struct AcquireRequest(Movable, Writable):
    """One acquire: launch one machine of `offer`. It holds the boot payload,
    so it is not copied; its text form shows the payload as `BootPayload(***)`
    and never as text."""

    # The id of the acquire. A second request with the same id launches
    # nothing when the first one's machine exists.
    var acquire: AcquireId
    # The name of the pool the machine is for.
    var pool: String
    # The name to give the machine, chosen before the launch. A provider that
    # marks what it launches by name refuses one that does not carry its
    # marker.
    var name: HostName
    # What to launch.
    var offer: Offer
    # The longest the cloud itself may keep the machine, if the pool has a
    # bound, in milliseconds: the scheduler's `max_age` plus its ceiling on a
    # lease's wall time plus a margin. A provider whose cloud can enforce a
    # lifetime sets it at launch; one whose cloud has none ignores it. `None`
    # for a pool with no bound. Nothing in this package reads it.
    var lifetime_ms: Optional[UInt64]
    # More marks for the machine: key and value.
    var labels: List[Tuple[String, String]]
    # What the machine boots with, delivered as it is.
    var payload: BootPayload

    def __init__(
        out self,
        *,
        acquire: AcquireId,
        pool: String,
        name: HostName,
        offer: Offer,
        lifetime_ms: Optional[UInt64],
        var labels: List[Tuple[String, String]],
        var payload: BootPayload,
    ):
        self.acquire = acquire.copy()
        self.pool = pool
        self.name = name.copy()
        self.offer = offer.copy()
        self.lifetime_ms = lifetime_ms.copy()
        self.labels = labels^
        self.payload = payload^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the request as Rust's `Debug` does, the payload as
        `BootPayload(***)`."""
        writer.write("AcquireRequest { acquire: ", self.acquire)
        writer.write(", pool: ", debug_quoted(self.pool))
        writer.write(", name: ", self.name)
        writer.write(", offer: ", self.offer)
        if self.lifetime_ms:
            writer.write(", lifetime: Some(", self.lifetime_ms.value(), "ms)")
        else:
            writer.write(", lifetime: None")
        writer.write(", labels: [")
        for i in range(len(self.labels)):
            if i > 0:
                writer.write(", ")
            writer.write(
                "(",
                debug_quoted(self.labels[i][0]),
                ", ",
                debug_quoted(self.labels[i][1]),
                ")",
            )
        writer.write("], payload: ", self.payload, " }")


struct ProviderEvent(Copyable, Movable, Equatable, Writable):
    """A notice a provider sends of its own accord: `Reclaimed`, the provider
    reclaimed the machine (a preemption): it no longer runs and the work on it
    is lost. It still needs a `CapacityProvider.release`."""

    var _id: HostRef

    @staticmethod
    def Reclaimed(id: HostRef) -> Self:
        """The provider reclaimed the machine `id`."""
        return Self(_id=id)

    def __init__(out self, *, _id: HostRef):
        self._id = _id.copy()

    def reclaimed(self) -> HostRef:
        """The machine the notice is about."""
        return self._id.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._id == other._id

    def __ne__(self, other: Self) -> Bool:
        return self._id != other._id

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Reclaimed(<id>)`."""
        writer.write("Reclaimed(", self._id.as_str(), ")")


trait CatalogFuture(Movable, Deinitable):
    """The answer of `CapacityProvider.catalog`: a call that is polled until it
    is ready. Naming or holding it does no I/O; the provider's call is made as
    it is polled."""

    def poll(
        mut self, cancel: CancellationToken
    ) raises ProviderError -> Optional[List[Offer]]:
        """The offers once the call is ready; `None` when it is not ready yet.
        Raises `ProviderError` when the catalog cannot be had whole: a failure
        is an error, never an empty list."""
        ...


struct ReadyCatalog(CatalogFuture, Movable):
    """A catalog call that is already complete: its first poll answers, and a
    poll after that raises."""

    var _offers: List[Offer]
    var _error: Optional[ProviderError]
    var _taken: Bool

    def __init__(
        out self,
        *,
        _offers: List[Offer],
        _error: Optional[ProviderError],
    ):
        self._offers = _offers.copy()
        self._error = _error.copy()
        self._taken = False

    @staticmethod
    def offers(var offers: List[Offer]) -> Self:
        """A call that answered `offers`."""
        return Self(_offers=offers, _error=None)

    @staticmethod
    def failed(error: ProviderError) -> Self:
        """A call that failed with `error`."""
        return Self(_offers=List[Offer](), _error=error.copy())

    def poll(
        mut self, cancel: CancellationToken
    ) raises ProviderError -> Optional[List[Offer]]:
        """The first poll answers the offers or raises the call's error; a poll
        after that raises `the catalog was already taken`."""
        if self._taken:
            raise ProviderError("the catalog was already taken")
        self._taken = True
        if self._error:
            raise self._error.value().copy()
        return Optional[List[Offer]](self._offers.copy())


def block_on[
    F: CatalogFuture
](var future: F, cancel: CancellationToken) raises ProviderError -> List[Offer]:
    """Polls `future` until it is ready and returns its offers. A poll that is
    not ready on a cancelled token raises `ProviderError` that reads `the
    catalog call was cancelled: <reason>`."""
    while True:
        var polled = future.poll(cancel)
        if polled:
            return polled.value().copy()
        if cancel.is_cancelled():
            raise ProviderError(
                "the catalog call was cancelled: " + cancel.reason()
            )


trait EventStream(Movable, Deinitable):
    """The notices of one provider, in the order it sent them."""

    def next(mut self) -> Optional[ProviderEvent]:
        """The next notice sent so far; `None` when none is waiting."""
        ...


struct NoEvents(EventStream, Movable):
    """An event stream that never has a notice."""

    def __init__(out self):
        pass

    def next(mut self) -> Optional[ProviderEvent]:
        """Always `None`."""
        return None


trait CapacityProvider(Copyable, Movable, Deinitable):
    """A scheduler's view of a provider that supplies machines which run the
    agent.

    The calls other than `catalog` block, and each is bound by the time limit
    of the client under it. A scheduler reads catalogs through a cache that a
    refresh fills (`CatalogCache`), not by calling `catalog` for each question.
    `id`, `can_launch`, `capabilities`, `capacity` and `verify_instance` answer
    from the provider's own code and records and make no call. A copy of a
    provider is the same provider: it shares its state.

    What each call means is pinned by the cases of the
    `js_elastic_conformance` package, which every provider runs against its
    provider."""

    comptime Catalog: CatalogFuture
    comptime Events: EventStream

    def id(self) -> ProviderId:
        """The provider's stable name, such as its kind. The scheduler tells
        providers apart by it and never branches on it."""
        ...

    def can_launch(self) -> Bool:
        """Whether `acquire` can launch a machine at all. A provider of
        machines that register themselves has nothing to launch."""
        ...

    def capabilities(self) -> ProviderCaps:
        """What the provider could ever offer, so that a job none of its
        machines could serve is refused up front. Every offer of `catalog` is
        inside it."""
        ...

    def catalog(self) -> Self.Catalog:
        """What the provider could launch now, one offer per zone with
        capacity. A call that works is also a check that the credential does.
        The call is made as the future is polled; its error is a
        `ProviderError` when the catalog cannot be had whole."""
        ...

    def capacity(self) -> Capacity:
        """How many machines the provider holds for this scheduler and how
        many more it could add, from what it last listed, launched or released.
        It never calls the cloud and never waits for a call in flight."""
        ...

    def checks(self) -> List[CheckResult]:
        """The provider's own live checks, beyond the catalog call: what only
        its account can say, such as a missing key or a ruleset that holds
        rules. It must only read. A provider with none keeps the default, an
        empty list."""
        return List[CheckResult]()

    def host_prep(self, offer: Offer) -> List[BootStep]:
        """What a machine of `offer` lacks that its image does not bring, as
        boot steps. Data that depends on the offer alone."""
        ...

    def payload_limit(self) -> Int:
        """The most bytes of payload the provider carries. A payload over it is
        refused."""
        ...

    def acquire(self, request: AcquireRequest) -> Acquired:
        """Launches one machine for `request`, or finds the one an earlier
        request with the same acquire id launched. Delivers `request.payload`
        as it is."""
        ...

    def list(self) raises ProviderError -> List[Held]:
        """The machines this scheduler launched, in the provider's order,
        terminated ones included if the provider lists them. Raises
        `ProviderError` when the list cannot be had whole: an error is never an
        empty list."""
        ...

    def release(self, id: HostRef) -> Released:
        """Terminates one machine, if it is ours, and reads it back. A
        reference that is not an id of this provider is not one of its
        machines: the answer is `Released.Refused` with `Claim.Foreign`, a
        definite answer that is never `Released.Gone`, and nothing is sent to
        the provider."""
        ...

    def unresolved(self) -> List[AcquireId]:
        """The acquire ids with a call that got no answer and may have landed:
        while an id is here, `acquire` with it does not launch again but
        answers `Acquired.Deferred`. A provider that holds no such call keeps
        the default, an empty list."""
        return List[AcquireId]()

    def observe(self, id: HostRef) -> Observed:
        """Reads the machine `id` by id. `Observed.Absent` only when the
        provider said it does not exist; a failed, throttled or timed-out read,
        and a reference the provider cannot read, are `Observed.Unknown`; a
        machine in any state, terminated included, is `Observed.Present`."""
        ...

    def is_gone(self, id: HostRef) -> Bool:
        """Whether a read of the machine `id` by id says the provider no longer
        has it: `observe` answers `Observed.Absent`. A failed read and a
        machine in any state (terminated included) are `False`."""
        return self.observe(id).is_absent()

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        """The machine this provider launched that `hello`, an agent's first
        hello, comes from, or `None` when it launched none by that name (and,
        when the hello carries one, that instance id). A name that carries
        another scheduler's prefix is never one of its machines. Answers from
        the provider's own records and makes no call."""
        ...

    def events(self) -> Optional[Self.Events]:
        """The provider's notices, such as a reclaimed machine, for a provider
        that sends any; `None` (the default) for one that does not, whose
        reclaims a list shows instead."""
        return Optional[Self.Events]()
