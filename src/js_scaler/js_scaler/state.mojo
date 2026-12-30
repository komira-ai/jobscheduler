# =============================================================================
# state.mojo: what a step returns: the actions the caller runs, and the state
# to give the next step.
#
# The port of crates/js-scaler/src/state.rs.
#
# Differences from Rust: `Action` is a struct of one tag with a constructor for
# each variant (`Action.Save(records)`) and readers for what a variant carries;
# a `BTreeSet<String>` is a sorted `List[String]` kept by the `set_*` functions
# of `ordered`; `lifetime` is `UInt64` nanoseconds; `State()` is Rust's
# `State::default()`; the fields Rust makes `pub(crate)` are public (a Mojo
# package has no such visibility) and named as in Rust.
# =============================================================================

from js_elastic import AcquireId, Dimension, HostRef, Instant, Offer
from js_sched.failover import AcquireMemory, Refused
from js_types import ProviderId, RequestId
from js_types.accel_vocab import same_optional

from .millis import Millis
from .ordered import OrderedMap, map_eq
from .record import Record
from .records import OfferCooldown, Records
from .settings import Blocked


@fieldwise_init
struct AcquirePlan(Copyable, Movable, Equatable):
    """One acquire to make: everything but the boot payload, which the caller
    renders from its network mode."""

    # The acquire's id. Asking again with it launches nothing new.
    var acquire: AcquireId
    # Which call this is for the acquire id: 0 for the first, one more for each
    # retry of a launch the provider told to wait. The answer carries it back.
    var attempt: UInt32
    # The pool the machine is for.
    var pool: String
    # The machine provider to ask: the one pass 2 picked for the launch, and for
    # a retry the one the record names.
    var provider: ProviderId
    # The name to give the machine, chosen before the launch.
    var name: String
    # What to launch: the offer the machine's record holds, at the stored price.
    var offer: Offer
    # The lifetime the cloud is to enforce on the machine (`Settings.lifetime`),
    # in nanoseconds, if the pool has one. It is computed from the pool's
    # settings at each call; nothing about it is stored.
    var lifetime: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.acquire == other.acquire
            and self.attempt == other.attempt
            and self.pool == other.pool
            and self.provider == other.provider
            and self.name == other.name
            and self.offer == other.offer
            and same_optional(self.lifetime, other.lifetime)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Action(Copyable, Movable, Equatable):
    """One thing the caller does. A step lists them in the order to run them:
    the `Action.Save` first, so the records are durable before any call they
    describe. Build one with the constructor of its variant."""

    # Write these records, whole, before running any later action of the step.
    comptime SAVE: UInt8 = 0
    # Call `acquire`; its answer comes back in the next step's input.
    comptime ACQUIRE: UInt8 = 1
    # `Registry::drain` the host.
    comptime DRAIN: UInt8 = 2
    # `Registry::retire` the host: drain it whether or not it is busy, because it
    # has reached `max_age`.
    comptime RETIRE: UInt8 = 3
    # `Registry::undrain` the host.
    comptime UNDRAIN: UInt8 = 4
    # `Registry::release_host` the host: it marks it only while it is still
    # quiet.
    comptime RELEASE_HOST: UInt8 = 5
    # Call `release` on the machine; its answer is read back in the next step's
    # input. Sent every step until the answer is `Gone`.
    comptime RELEASE: UInt8 = 6
    # Forget the host's network device or key.
    comptime FORGET_NETWORK: UInt8 = 7
    # `Registry::remove` the host.
    comptime REMOVE_HOST: UInt8 = 8

    # Which variant it is.
    var _tag: UInt8
    # `Save`: the records.
    var _records: Optional[Records]
    # `Acquire`: the plan.
    var _plan: Optional[AcquirePlan]
    # The host's name, for every variant but `Save` and `Acquire`.
    var _host: String
    # `Release`: the provider's id for the machine.
    var _id: Optional[HostRef]

    def __init__(
        out self,
        *,
        _tag: UInt8,
        _records: Optional[Records],
        _plan: Optional[AcquirePlan],
        _host: String,
        _id: Optional[HostRef],
    ):
        self._tag = _tag
        self._records = _records.copy()
        self._plan = _plan.copy()
        self._host = _host.copy()
        self._id = _id.copy()

    @staticmethod
    def _of_host(tag: UInt8, host: String) -> Self:
        return Self(
            _tag=tag,
            _records=Optional[Records](),
            _plan=Optional[AcquirePlan](),
            _host=host,
            _id=Optional[HostRef](),
        )

    @staticmethod
    def Save(var records: Records) -> Self:
        """Write these records, whole, before running any later action of the
        step. Sent when the step changed them; it carries everything the scaler
        keeps, so a caller cannot write part of it."""
        return Self(
            _tag=Self.SAVE,
            _records=Optional[Records](records^),
            _plan=Optional[AcquirePlan](),
            _host=String(""),
            _id=Optional[HostRef](),
        )

    @staticmethod
    def Acquire(var plan: AcquirePlan) -> Self:
        """Call `acquire`; its answer comes back in the next step's input."""
        return Self(
            _tag=Self.ACQUIRE,
            _records=Optional[Records](),
            _plan=Optional[AcquirePlan](plan^),
            _host=String(""),
            _id=Optional[HostRef](),
        )

    @staticmethod
    def Drain(host: String) -> Self:
        """`Registry::drain` the host."""
        return Self._of_host(Self.DRAIN, host)

    @staticmethod
    def Retire(host: String) -> Self:
        """`Registry::retire` the host: drain it whether or not it is busy,
        because it has reached `max_age`. The mark stops new leases and cuts
        none; the release that follows is asked only when the host is quiet.
        Sent again whenever the registry does not show the mark, so a crash
        between the step and the call loses nothing."""
        return Self._of_host(Self.RETIRE, host)

    @staticmethod
    def Undrain(host: String) -> Self:
        """`Registry::undrain` the host."""
        return Self._of_host(Self.UNDRAIN, host)

    @staticmethod
    def ReleaseHost(host: String) -> Self:
        """`Registry::release_host` the host: it marks it only while it is still
        quiet."""
        return Self._of_host(Self.RELEASE_HOST, host)

    @staticmethod
    def Release(host: String, var id: HostRef) -> Self:
        """Call `release` on the machine `host`, which the provider knows as
        `id`; its answer is read back in the next step's input. Sent every step
        until the answer is `Gone`."""
        return Self(
            _tag=Self.RELEASE,
            _records=Optional[Records](),
            _plan=Optional[AcquirePlan](),
            _host=host.copy(),
            _id=Optional[HostRef](id^),
        )

    @staticmethod
    def ForgetNetwork(host: String) -> Self:
        """Forget the host's network device or key."""
        return Self._of_host(Self.FORGET_NETWORK, host)

    @staticmethod
    def RemoveHost(host: String) -> Self:
        """`Registry::remove` the host."""
        return Self._of_host(Self.REMOVE_HOST, host)

    def kind(self) -> String:
        """The variant's name, as Rust's `Debug` begins its text (`Save`,
        `Acquire`, `Drain`, ...)."""
        var names = List[String]()
        names.append("Save")
        names.append("Acquire")
        names.append("Drain")
        names.append("Retire")
        names.append("Undrain")
        names.append("ReleaseHost")
        names.append("Release")
        names.append("ForgetNetwork")
        names.append("RemoveHost")
        return names[Int(self._tag)].copy()

    def is_kind(self, tag: UInt8) -> Bool:
        """Whether this is the variant with the tag `Action.SAVE`, ..."""
        return self._tag == tag

    def records(self) -> Optional[Records]:
        """The records of a `Save`."""
        return self._records.copy()

    def plan(self) -> Optional[AcquirePlan]:
        """The plan of an `Acquire`."""
        return self._plan.copy()

    def host(self) -> String:
        """The host of every variant but `Save` and `Acquire`."""
        return self._host.copy()

    def release_id(self) -> Optional[HostRef]:
        """The provider's id of a `Release`."""
        return self._id.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and same_optional(self._records, other._records)
            and same_optional(self._plan, other._plan)
            and self._host == other._host
            and same_optional(self._id, other._id)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct PlanLine(Copyable, Movable, Equatable):
    """A launch a pool in `Plan` mode would make."""

    # The pool.
    var pool: String
    # The request the machine would serve.
    var request: RequestId
    # The offer it would launch.
    var offer: String
    # Its zone.
    var zone: Optional[String]
    # Its price per hour.
    var price_cents_per_hour: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.pool == other.pool
            and self.request == other.request
            and self.offer == other.offer
            and same_optional(self.zone, other.zone)
            and self.price_cents_per_hour == other.price_cents_per_hour
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct State(Copyable, Movable, Equatable):
    """What the scaler keeps between steps: its `Records`, which are the only
    part that is written to disk, and what its last step found, for a status
    page."""

    # The machines and cooldowns.
    var records: Records
    # Why each blocked pool launches nothing now.
    var blocked: OrderedMap[String, Blocked]
    # What `Plan` pools would launch.
    var plan: List[PlanLine]
    # Requests that no offer of any pool fits, with the `Dimension` the closest
    # offer fails.
    var no_offer: OrderedMap[RequestId, Dimension]
    # How many times an input asked for a transition the state machine does not
    # have. Each was refused and changed nothing.
    var refused: UInt64
    # Since when each registered host has been quiet. Not written to disk: after
    # a restart the idle time counts again from the first step.
    var quiet: OrderedMap[String, Millis]
    # Since when each registered host the registry does not hear from (lost, or
    # waiting to say hello again) has been silent, as the scaler first saw it.
    # Kept in `Records.silent_since` too, so a restart does not start it again.
    var silent: OrderedMap[String, Millis]
    # The machines this step launched, by name, each with the waiting request it
    # was launched for. Not written to disk: the caller reads it after the step,
    # to set the request aside for its machine in the steps that follow.
    var launched: OrderedMap[String, RequestId]
    # The machines released this step because their host was silent for
    # `unknown_hold` and booked nothing. The shell logs each.
    var silent_released: List[String]
    # The machines whose hello this step found not to match their offer, each as
    # the offer cool-down it recorded. The shell logs each.
    var mismatched: List[OfferCooldown]
    # The machines whose first hello this step registered with no offer to
    # compare it with. The shell logs each.
    var unverified: List[String]
    # The acquires refused for `capacity` or `quota` whose answers this step took
    # in, with what pass 2 recorded for each. The shell logs each.
    var refusals: List[Refused]
    # What pass 2 remembers of refused acquires: each waiting request's attempt
    # and the instance types passed over for quota. Bounded by the requests that
    # wait and the acquires that are out. Not written to disk. A reader outside
    # the step reads it with `State.failover`.
    var acquire: AcquireMemory
    # Since when each registered machine has been missing from complete registry
    # views, unbroken. Kept in `Records.missing_since` too.
    var missing: OrderedMap[String, Millis]
    # Since when each booting machine past `boot_timeout` has been unheard from
    # on complete registry views, unbroken. Not written to disk, on purpose.
    var unheard: OrderedMap[String, Millis]
    # Whether this state was read from records and has not yet taken a step: its
    # first step moves the silent and missing times past the time the scaler was
    # down.
    var restored: Bool
    # The restored registered machines the registry has not yet heard from since
    # this process started, each with the instant of the first step, which is
    # the restart. Not written to disk, on purpose.
    var awaiting: OrderedMap[String, Millis]
    # Since when each registered or draining machine's host has been heard from
    # at every step, unbroken. Not written to disk, on purpose.
    var heard: OrderedMap[String, Millis]
    # The machines whose host has been heard from for `boot_fail_reset_after`
    # and so already ended the count of failures once, a sorted set. Not written
    # to disk.
    var credited: List[String]

    def __init__(out self):
        """The state with nothing in it (Rust's `State::default()`)."""
        self.records = Records()
        self.blocked = OrderedMap[String, Blocked]()
        self.plan = List[PlanLine]()
        self.no_offer = OrderedMap[RequestId, Dimension]()
        self.refused = 0
        self.quiet = OrderedMap[String, Millis]()
        self.silent = OrderedMap[String, Millis]()
        self.launched = OrderedMap[String, RequestId]()
        self.silent_released = List[String]()
        self.mismatched = List[OfferCooldown]()
        self.unverified = List[String]()
        self.refusals = List[Refused]()
        self.acquire = AcquireMemory()
        self.missing = OrderedMap[String, Millis]()
        self.unheard = OrderedMap[String, Millis]()
        self.restored = False
        self.awaiting = OrderedMap[String, Millis]()
        self.heard = OrderedMap[String, Millis]()
        self.credited = List[String]()

    @staticmethod
    def new(var records: Records) -> Self:
        """The state of a scaler that starts from `records`."""
        var state = Self()
        state.silent = records.silent_since.copy()
        state.missing = records.missing_since.copy()
        state.records = records^
        state.restored = True
        return state^

    def failover(self) -> AcquireMemory:
        """What pass 2 remembers of refused acquires, for a reader outside the
        step (an operator's listing of the providers): the offers declined for
        capacity in each waiting request's attempt, and the instance types
        passed over after a `quota` answer. The step alone changes it; this is
        a copy."""
        return self.acquire.copy()

    def __eq__(self, other: Self) -> Bool:
        """Whether two states hold the same: every member alike. The memory of
        pass 2 (`acquire`) has no equality of its own; it is compared by what
        its readers show: the attempts it holds, the offers declined in them and
        the instance types passed over."""
        var epoch = Instant.from_millis(0)
        return (
            self.records == other.records
            and map_eq(self.blocked, other.blocked)
            and self.plan == other.plan
            and map_eq(self.no_offer, other.no_offer)
            and self.refused == other.refused
            and map_eq(self.quiet, other.quiet)
            and map_eq(self.silent, other.silent)
            and map_eq(self.launched, other.launched)
            and self.silent_released == other.silent_released
            and self.mismatched == other.mismatched
            and self.unverified == other.unverified
            and self.refusals == other.refusals
            and self.acquire.attempts_len() == other.acquire.attempts_len()
            and self.acquire.passed_over_len() == other.acquire.passed_over_len()
            and self.acquire.declined() == other.acquire.declined()
            and self.acquire.passed_over(epoch) == other.acquire.passed_over(epoch)
            and map_eq(self.missing, other.missing)
            and map_eq(self.unheard, other.unheard)
            and self.restored == other.restored
            and map_eq(self.awaiting, other.awaiting)
            and map_eq(self.heard, other.heard)
            and self.credited == other.credited
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
