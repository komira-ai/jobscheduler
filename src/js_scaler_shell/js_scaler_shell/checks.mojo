# =============================================================================
# checks.mojo: the live checks of an elastic pool: what only the network can say.
#
# The port of crates/js-lease-server/src/checks.rs. A pass asks the provider for
# its catalog (a refused key fails there) and checks what came back, and asks the
# network mode whether it can issue what a launch needs. The catalog asked for
# here is the provider's live answer: the cache that admission reads (`catalogs`)
# is filled by the tick, not by a pass. Each call is bound by the time limit of
# the client that makes it.
#
# A pool begins `Checking` and stays so until one pass has been recorded. It is
# `Available` when every check of the last pass held, and `Unavailable`
# otherwise, with the reasons shown. A healthy pool is checked every 60 s; an
# unavailable one after 10 s, then after twice as long each time it fails again,
# up to 5 min.
#
# What differs from the Rust crate: the two halves of a pass run one after the
# other on the caller, which is the server's check loop (`Checker.step` is its
# tick); a half that raises is a failed check. The state is shared with the
# scaler through `SharedHealth`.
#
# No reason holds a secret: they are the provider's and the network mode's own
# messages, which are written to be shown (a message never quotes the body of an
# answer), and offer ids and numbers.
# =============================================================================

from std.memory import ArcPointer

from async_api.token import CancellationToken
from clock import Clock
from sync import SpinMutex

from js_elastic import CapacityProvider, CheckResult, Offer, block_on
from js_network import NetworkError, NetworkMode
from js_scaler import Health as ScalerHealth
from js_types import Timestamp, normalise_arch

from .journal import Journal
from .kinds import Floor

comptime _NS_PER_MS: UInt64 = 1_000_000

# How long a pool that passed waits for its next pass.
comptime HEALTHY_EVERY_NS: UInt64 = 60_000_000_000

# How long a pool waits after its first failed pass; each further failure doubles
# it.
comptime RETRY_FIRST_NS: UInt64 = 10_000_000_000

# The longest a pool that keeps failing waits.
comptime RETRY_MAX_NS: UInt64 = 300_000_000_000


struct State(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Where a pool is: whether it may launch. Written `checking`, `available`
    or `unavailable`."""

    var _v: UInt8

    # No pass has been recorded yet. Nothing launches.
    comptime Checking = State(_v=0)
    # Every check of the last pass held.
    comptime Available = State(_v=1)
    # A check of the last pass failed. Nothing launches.
    comptime Unavailable = State(_v=2)

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the state in lower case."""
        if self._v == 0:
            writer.write("checking")
        elif self._v == 1:
            writer.write("available")
        else:
            writer.write("unavailable")


struct Verdict(Copyable, Movable, Equatable):
    """What one check found."""

    # Why it failed; none when it held.
    var reason: Optional[String]
    # When it was made, by the injected clock.
    var at: Timestamp

    def __init__(out self, var reason: Optional[String], at: Timestamp):
        self.reason = reason^
        self.at = at

    def __eq__(self, other: Self) -> Bool:
        return self.reason == other.reason and self.at == other.at

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct Checked(Copyable, Movable):
    """What one of the provider's own checks found, with what it said when it
    held."""

    # The check's name, such as `ssh_key`.
    var name: String
    # Its verdict.
    var verdict: Verdict
    # What it said about a pass, if anything.
    var note: Optional[String]

    def __init__(out self, var name: String, var verdict: Verdict, var note: Optional[String]):
        self.name = name^
        self.verdict = verdict^
        self.note = note^


struct Provided(Copyable, Movable):
    """What the provider half of a pass found."""

    # The whole text of the failure of the catalog call; none when it held.
    var credentials: Optional[String]
    # What is wrong with the catalog.
    var notes: List[String]
    # The offers of the catalog.
    var offers: List[Offer]
    # The provider's own checks.
    var checks: List[CheckResult]

    def __init__(
        out self,
        *,
        var credentials: Optional[String],
        var notes: List[String],
        var offers: List[Offer],
        var checks: List[CheckResult],
    ):
        self.credentials = credentials^
        self.notes = notes^
        self.offers = offers^
        self.checks = checks^


struct Pass(Copyable, Movable):
    """What one pass found."""

    # The provider half.
    var provider: Provided
    # Why the network half failed; none when it held.
    var network: Optional[String]

    def __init__(out self, *, var provider: Provided, var network: Optional[String]):
        self.provider = provider^
        self.network = network^


struct Health(Copyable, Movable):
    """What the checks have found so far, as the status routes read it."""

    # How many passes were recorded.
    var passes: UInt64
    # The provider's answer to its catalog call: the credentials.
    var credentials: Optional[Verdict]
    # The network mode's check.
    var network: Optional[Verdict]
    # The provider's own checks of the last pass (the ssh key, the firewall, the
    # `types` rows), in the order it gave them; none while the catalog could not
    # be had.
    var provider: List[Checked]
    # What is wrong with the catalog, and nothing else that has no verdict of its
    # own.
    var notes: List[String]
    # The offers of the last catalog that was had.
    var offers: List[Offer]

    def __init__(out self):
        """The health of a pool nothing has been recorded for."""
        self.passes = 0
        self.credentials = Optional[Verdict]()
        self.network = Optional[Verdict]()
        self.provider = List[Checked]()
        self.notes = List[String]()
        self.offers = List[Offer]()

    def state(self) -> State:
        """How the pool stands."""
        if self.passes == 0:
            return State.Checking
        if len(self.reasons()) == 0:
            return State.Available
        return State.Unavailable

    def for_scaler(self) -> ScalerHealth:
        """How the scaler reads the pool: the same-named `js_scaler.Health` for
        each `State`. It launches only while the checks pass."""
        var state = self.state()
        if state == State.Checking:
            return ScalerHealth.Checking
        if state == State.Available:
            return ScalerHealth.Available
        return ScalerHealth.Unavailable

    def reasons(self) -> List[String]:
        """Every reason a check of the last pass failed, in the order the checks
        run, each once."""
        var all = List[String]()
        if self.credentials and self.credentials.value().reason:
            all.append(self.credentials.value().reason.value())
        for ref note in self.notes:
            all.append(note.copy())
        for ref each in self.provider:
            if each.verdict.reason:
                all.append(each.verdict.reason.value())
        if self.network and self.network.value().reason:
            all.append(self.network.value().reason.value())
        return all^

    def record(mut self, var found: Pass, at: Timestamp):
        """Takes in a pass made at `at`."""
        self.passes += 1
        self.credentials = Optional[Verdict](Verdict(found.provider.credentials.copy(), at))
        self.network = Optional[Verdict](Verdict(found.network.copy(), at))
        self.notes = found.provider.notes.copy()
        self.provider = List[Checked]()
        for ref result in found.provider.checks:
            self.provider.append(
                Checked(result.name.copy(), Verdict(result.failure.copy(), at), result.note.copy())
            )
        # A catalog that could not be had keeps the last one that could, so a
        # status page still has offers to plan with while the credentials are
        # being fixed.
        if len(found.provider.offers) > 0:
            self.offers = found.provider.offers.copy()


struct _Cell(Movable):
    """The health and the lock it is read and written under."""

    var mutex: SpinMutex
    var health: Health

    def __init__(out self):
        self.mutex = SpinMutex()
        self.health = Health()


struct SharedHealth(Copyable, Movable):
    """The health the checks fill and the scaler and the status routes read. A
    copy shares the value."""

    var _cell: ArcPointer[_Cell]

    def __init__(out self):
        self._cell = ArcPointer[_Cell](_Cell())

    def snapshot(self) -> Health:
        """The health as it is now."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var seen = cell.health.copy()
        cell.mutex.unlock()
        return seen^

    def _record(self, var found: Pass, at: Timestamp) -> Tuple[State, State, List[String]]:
        """Takes in a pass; the state before it and after it, and the reasons."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var before = cell.health.state()
        cell.health.record(found^, at)
        var after = cell.health.state()
        var reasons = cell.health.reasons()
        cell.mutex.unlock()
        return (before^, after^, reasons^)


struct AgentPins(Copyable, Movable):
    """The architectures a pool that launches has an agent pinned for, in the one
    spelling (the keys of the loaded pins). An offer of another is never
    launched, so the pool says so while it is unavailable."""

    var archs: List[String]

    def __init__(out self, var archs: List[String]):
        self.archs = archs^

    def missing(self, offers: List[Offer]) -> Optional[Int]:
        """The index of the first of `offers` of an architecture with no pin."""
        for i in range(len(offers)):
            var arch = normalise_arch(offers[i].arch)
            var pinned = False
            for ref each in self.archs:
                if each == arch:
                    pinned = True
            if not pinned:
                return Optional[Int](i)
        return Optional[Int]()


def catalog_notes(
    offers: List[Offer], floor: Floor, pins: Optional[AgentPins]
) -> List[String]:
    """What is wrong with a catalog: no offer at all, an offer with no price, an
    offer with fewer GPUs than the pool's sizes give at least, an offer with GPUs
    of another class, an offer of an architecture with no agent pin. Each kind is
    said once, for the first offer that has it."""
    var notes = List[String]()
    if len(offers) == 0:
        notes.append("catalog: no offers")
    for ref offer in offers:
        if not offer.price_cents_per_hour:
            notes.append("catalog: " + offer.id + " has no price")
            break
    for ref offer in offers:
        var gpus: UInt32 = 0
        if offer.accelerator:
            gpus = offer.accelerator.value().count
        if UInt64(gpus) < floor.gpus:
            notes.append(
                "catalog: "
                + offer.id
                + " has "
                + String(gpus)
                + " gpus, below the pool floor of "
                + String(floor.gpus)
            )
            break
    if floor.gpus > 0:
        for ref offer in offers:
            if not offer.accelerator:
                continue
            var other = True
            if floor.gpu_class:
                other = offer.accelerator.value().model != floor.gpu_class.value().canonical().model
            if other:
                notes.append("catalog: " + offer.id + " has gpus of another class than the pool's")
                break
    if pins:
        var missing = pins.value().missing(offers)
        if missing:
            ref offer = offers[missing.value()]
            var arch = normalise_arch(offer.arch)
            notes.append(
                "catalog: "
                + offer.id
                + " is for the architecture "
                + arch
                + ", which has no agent pin (agent."
                + arch
                + ")"
            )
    return notes^


def provider_checks[
    P: CapacityProvider
](
    provider: P, floor: Floor, pins: Optional[AgentPins], cancel: CancellationToken
) -> Provided:
    """The provider half: the catalog call is the credential check, the catalog
    it returns is checked against the pool's floor, and the provider's own checks
    run when the catalog could be had (a refused key would fail each of them the
    same way).

    The catalog is the provider's live answer, not the server's cached one
    (`catalogs`): the point of the check is whether the credential works now."""
    try:
        var offers = block_on(provider.catalog(), cancel)
        var notes = catalog_notes(offers, floor, pins)
        return Provided(
            credentials=Optional[String](),
            notes=notes^,
            offers=offers^,
            checks=provider.checks(),
        )
    except error:
        return Provided(
            credentials=Optional[String]("credentials: failed (" + String(error) + ")"),
            notes=List[String](),
            offers=List[Offer](),
            checks=List[CheckResult](),
        )


struct Schedule(Copyable, Movable):
    """When the next pass is due."""

    # When it is due.
    var due: Timestamp
    # How many passes in a row failed.
    var failures: UInt32

    def __init__(out self, due: Timestamp, failures: UInt32):
        self.due = due
        self.failures = failures

    @staticmethod
    def first(now: Timestamp) -> Self:
        """A pass is due at `now`."""
        return Self(now, 0)

    def is_due(self, now: Timestamp) -> Bool:
        """Whether a pass is due at `now`."""
        return now >= self.due

    def after(mut self, now: Timestamp, held: Bool):
        """Schedules the pass after one made at `now` that held or did not."""
        if held:
            self.failures = 0
        elif self.failures < UInt32.MAX:
            self.failures += 1
        self.due = now.plus(Self.delay(self.failures))

    @staticmethod
    def delay(failures: UInt32) -> UInt64:
        """The wait, in nanoseconds, after `failures` failed passes in a row
        (none: the healthy period)."""
        if failures == 0:
            return HEALTHY_EVERY_NS
        var doublings = failures - 1
        if doublings > 5:
            doublings = 5
        var retry = RETRY_FIRST_NS * (UInt64(1) << UInt64(doublings))
        return RETRY_MAX_NS if retry > RETRY_MAX_NS else retry


struct Checker[P: CapacityProvider, N: NetworkMode & Copyable & Deinitable, C: Clock & Copyable](Copyable, Movable):
    """What the check loop of one pool holds. The server calls `step` at each
    tick of its loop."""

    var _pool: String
    var _provider: Self.P
    # The network mode; none when it could not be built, and `_mode_error` says
    # why.
    var _mode: Optional[Self.N]
    var _mode_error: Optional[NetworkError]
    var _floor: Floor
    # The agents pinned, when the pool launches.
    var _pins: Optional[AgentPins]
    var _clock: Self.C
    var _health: SharedHealth
    var _journal: Journal

    def __init__(
        out self,
        *,
        var pool: String,
        var provider: Self.P,
        var mode: Optional[Self.N],
        var mode_error: Optional[NetworkError],
        var floor: Floor,
        var pins: Optional[AgentPins],
        var clock: Self.C,
        var health: SharedHealth,
        var journal: Journal,
    ):
        self._pool = pool^
        self._provider = provider^
        self._mode = mode^
        self._mode_error = mode_error^
        self._floor = floor^
        self._pins = pins^
        self._clock = clock^
        self._health = health^
        self._journal = journal^

    def _now(self) -> Timestamp:
        return Timestamp.from_millis(self._clock.now_ns() // _NS_PER_MS)

    def step(self, mut schedule: Schedule):
        """One tick of the check loop: a pass when `schedule` finds one due by
        the injected clock, and `schedule` moved on after it by whether every
        check held."""
        var now = self._now()
        if schedule.is_due(now):
            var held = self.once()
            schedule.after(now, held)

    def _network_check(self) -> Optional[String]:
        """The network half: whether the mode can issue what a launch needs. A
        mode that could not be built answers with why."""
        if self._mode:
            try:
                self._mode.value().check()
                return Optional[String]()
            except error:
                return Optional[String](String(error))
        if self._mode_error:
            return Optional[String](String(self._mode_error.value()))
        return Optional[String]()

    def once(self) -> Bool:
        """One pass. Whether every check held."""
        var found = Pass(
            provider=provider_checks(
                self._provider.copy(), self._floor, self._pins, CancellationToken.never()
            ),
            network=self._network_check(),
        )
        var seen = self._health._record(found^, self._now())
        var before = seen[0].copy()
        var after = seen[1].copy()
        ref reasons = seen[2]
        if before != after:
            if after == State.Available:
                self._journal.info("the pool passed its checks (pool " + self._pool + ")")
            else:
                var joined = String("")
                for i in range(len(reasons)):
                    if i > 0:
                        joined += "; "
                    joined += reasons[i]
                self._journal.warn(
                    "the pool fails its checks (pool " + self._pool + "): " + joined
                )
        return len(reasons) == 0
