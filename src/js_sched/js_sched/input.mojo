# =============================================================================
# input.mojo: what the scheduler is fed: `Request`, one execution request as
# the front submits it after the cache missed, `DaemonInstance`, `Input` and
# `Event`.
#
# The port of crates/js-sched/src/input.rs (`Request`, `DaemonInstance`,
# `Input`, `Event`) and of `serves` of crates/js-sched/src/servable.rs, which
# `Request.runnable_on` calls.
#
# Differences from the Rust code:
# - `Event` is a struct holding a tag and one `Optional` field for each thing
#   a variant carries, as `js_types.sched.Effect` is. The variant functions
#   (`Event.WorkerUp`, `Event.Capacity`, ...) are named as the Rust variants
#   and fill the fields of their variant; every other field is empty (or
#   false, or the empty id, or the empty list), so two events of one variant
#   are equal when their fields are. `is_<variant>` tells the variant. The
#   field of a variant is documented on its function.
# - `Event.Heartbeat` takes the node's load as an `Optional[NodeLoad]` and
#   `Event.HostEnd` its end as an `Optional[FarmTime]`, as Rust's `Option`s.
# - `serves` is public here (it is `pub(crate)` in Rust, in `servable`), and
#   lives in this module so that `Request.runnable_on` and the probe need no
#   import cycle.
# - `Request.new` has no Rust counterpart: it builds a request with the
#   defaults the Rust tests spell out (batch QoS, no needs, hermetic, cached,
#   no whole worker, no pin).
# =============================================================================

from js_caps import NodeCaps
from js_caps import Request as Needs
from js_types.sched import (
    ControlRecord,
    FarmTime,
    FencePolicy,
    LeaseId,
    LeaseKind,
    NodePhase,
    OperationId,
    Outcome,
    Qos,
    Resources,
    WaiterId,
    WorkKey,
    WorkerId,
)
from js_types.sched.usage import NodeLoad


def serves(caps: NodeCaps, kind: LeaseKind) -> Bool:
    """Whether a node that offers `caps` runs a driver serving `kind`."""
    var drivers = caps.drivers.to_list()
    for driver in drivers:
        if kind.served_by(driver):
            return True
    return False


@fieldwise_init
struct Request(Copyable, Movable, Equatable):
    """One execution request, as the front submits it after the cache missed."""

    # The dedup key: what makes two requests the same work.
    var key: WorkKey
    # How urgent the caller says it is.
    var qos: Qos
    # What the lease takes. Placement offers it only to a worker that reports a
    # driver serving the kind. An `action` books `resources`; a `whole_machine`
    # lease waits for an empty worker at least `resources` large and books all
    # of it.
    var kind: LeaseKind
    # The CPU, memory, GPUs and scratch disk to book for it (for a
    # `whole_machine` lease, the least worker it may run on).
    var resources: Resources
    # What a worker must offer to run it, from the action's platform
    # properties. The default asks for nothing: any worker may run it.
    var needs: Needs
    # Whether the action is hermetic (no network). Hermetic work runs on
    # through a lost connection; networked work self-fences.
    var hermetic: Bool
    # The client asked for the result not to be cached.
    var do_not_cache: Bool
    # An `action` asks for a whole worker, whichever worker it lands on: it runs
    # alone on a worker that holds no other lease, books all of that worker's
    # CPUs, memory, GPUs and VM slots, and nothing else is placed beside it.
    # `resources` then names only what the worker must offer beyond its CPUs and
    # memory (GPUs, VM slots); its CPU and memory are not compared with the
    # worker's, so the request fits workers of any size. Ignored for the other
    # lease kinds. False places a request as before.
    var whole_worker: Bool
    # A probe: the one worker the request may run on. It is placed there and
    # nowhere else, past the worker's cordon: a worker that an operator
    # cordoned (a plain cordon, not a drain) and that is serving takes a probe
    # named for it and no other new work. Every other rule still holds: the
    # worker's room, the load predicate and the memory_schedulable_percent cut
    # of its capacity. A probe the rule refuses is refused at once, with a
    # probe reason; one the worker has no room for yet waits. A probe is never
    # joined to a twin, nor a twin to it. Empty places the request as before.
    var pin: Optional[WorkerId]

    @staticmethod
    def new(var key: WorkKey, kind: LeaseKind, var resources: Resources) -> Self:
        """A request with the defaults: batch QoS, no needs, hermetic, cached,
        no whole worker and no pin."""
        return Self(
            key=key^,
            qos=Qos.Batch(),
            kind=kind,
            resources=resources^,
            needs=Needs(),
            hermetic=True,
            do_not_cache=False,
            whole_worker=False,
            pin=Optional[WorkerId](),
        )

    def fence(self) -> FencePolicy:
        """The fence policy of the lease that runs it: `RunOn` if hermetic,
        else `SelfFence`."""
        if self.hermetic:
            return FencePolicy.RunOn
        return FencePolicy.SelfFence

    def owns_worker(self) -> Bool:
        """Whether this request owns the worker it lands on: an action with
        `whole_worker`."""
        return self.whole_worker and self.kind == LeaseKind.Action

    def demand(self) -> Resources:
        """What a worker's whole capacity must hold for the request to run on
        it once its bookings end: `resources`, except that a request that owns
        its worker leaves out CPUs and memory (it books whatever the worker
        has)."""
        if self.owns_worker():
            return Resources(
                cpu_millis=UInt64(0),
                memory_bytes=UInt64(0),
                gpus=self.resources.gpus,
                vms=self.resources.vms,
                disk_bytes=self.resources.disk_bytes,
                leases=self.resources.leases.copy(),
            )
        return self.resources.copy()

    def joinable(self) -> Bool:
        """Whether another caller may join a running twin of this request.
        `do_not_cache` and networked actions are never joined: their runs are
        not interchangeable. Nor is a probe (`pin`): its run proves one worker,
        and a twin's would not."""
        return self.hermetic and not self.do_not_cache and not self.pin

    def runnable_on(self, caps: NodeCaps, capacity: Resources) -> Bool:
        """Whether a worker that reports `caps` and has `capacity` could run
        this request once its bookings end, which is what makes the request
        servable: the worker reports a driver that serves the lease kind, its
        capabilities satisfy the platform, and its whole capacity holds the
        request's `demand`."""
        return (
            serves(caps, self.kind)
            and self.needs.matches(caps)
            and capacity.fits(self.demand())
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.key == other.key
            and self.qos == other.qos
            and self.kind == other.kind
            and self.resources == other.resources
            and self.needs == other.needs
            and self.hermetic == other.hermetic
            and self.do_not_cache == other.do_not_cache
            and self.whole_worker == other.whole_worker
            and self.pin == other.pin
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct DaemonInstance(Copyable, Movable, Equatable, Writable):
    """Which daemon process registered a worker: the `instance_id` of its
    `Hello`. A daemon draws one at random when it starts and sends it on every
    stream it opens, so two registrations name the same instance only if one
    process made both. A restarted daemon, a second daemon started with the
    same certificate and a cloned machine each name another.

    The empty id (a daemon that predates the field) is the same as no other,
    itself included: every registration without one is taken as another
    process's."""

    var _v: String

    def __init__(out self):
        """The empty id: a daemon that predates the field."""
        self._v = String()

    @staticmethod
    def new(id: String) -> Self:
        """The instance named `id`."""
        return Self(_v=id)

    def as_str(self) -> String:
        """The id, as the daemon sent it; empty for a daemon that predates the
        field."""
        return self._v.copy()

    def same_as(self, other: Self) -> Bool:
        """Whether this and `other` are known to be one daemon process: the id
        is not empty and the two are equal."""
        return self._v.byte_length() > 0 and self._v == other._v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the id."""
        writer.write(self._v)


comptime _WORKER_UP: UInt8 = 0
comptime _CAPACITY: UInt8 = 1
comptime _HOST_END: UInt8 = 2
comptime _HEARTBEAT: UInt8 = 3
comptime _PHASE: UInt8 = 4
comptime _SUBMIT: UInt8 = 5
comptime _COMMITTED: UInt8 = 6
comptime _STARTED: UInt8 = 7
comptime _REPORT: UInt8 = 8
comptime _TICK: UInt8 = 9
comptime _CORDON: UInt8 = 10
comptime _DRAIN: UInt8 = 11
comptime _UNCORDON: UInt8 = 12


struct Event(Copyable, Movable, Equatable, Writable):
    """What happened. Build one with the function named as its variant
    (`Event.WorkerUp`, `Event.Heartbeat`, `Event.Tick`, ...); each documents
    the fields it fills. A field a variant does not carry is empty."""

    var _tag: UInt8
    # The worker of every variant that names one.
    var worker: Optional[WorkerId]
    # The daemon process of `WorkerUp`; the empty id in the other variants.
    var instance: DaemonInstance
    # `WorkerUp`'s proof that the process the worker's previous session came
    # from has stopped; false in the other variants.
    var predecessor_stopped: Bool
    # What placement may book on the worker (`WorkerUp`, `Capacity`).
    var capacity: Optional[Resources]
    # What the worker offers (`WorkerUp`, `Capacity`).
    var caps: Optional[NodeCaps]
    # When the worker's host ends (`HostEnd`); empty clears the end.
    var ends_at: Optional[FarmTime]
    # The leases a heartbeat lists (`Heartbeat`).
    var running: List[LeaseId]
    # The node's load as the agent measured it (`Heartbeat`).
    var load: Optional[NodeLoad]
    # What the worker says it is doing (`Phase`).
    var phase: Optional[NodePhase]
    # The caller (`Submit`).
    var waiter: Optional[WaiterId]
    # What to run (`Submit`).
    var request: Optional[Request]
    # The committed record (`Committed`).
    var record: Optional[ControlRecord]
    # The operation (`Started`, `Report`).
    var operation: Optional[OperationId]
    # The lease the worker holds (`Started`, `Report`).
    var lease: Optional[LeaseId]
    # How the operation ended (`Report`).
    var outcome: Optional[Outcome]
    # When a drain pauses if leases still run (`Drain`).
    var deadline: Optional[FarmTime]

    def __init__(out self, tag: UInt8):
        self._tag = tag
        self.worker = Optional[WorkerId]()
        self.instance = DaemonInstance()
        self.predecessor_stopped = False
        self.capacity = Optional[Resources]()
        self.caps = Optional[NodeCaps]()
        self.ends_at = Optional[FarmTime]()
        self.running = List[LeaseId]()
        self.load = Optional[NodeLoad]()
        self.phase = Optional[NodePhase]()
        self.waiter = Optional[WaiterId]()
        self.request = Optional[Request]()
        self.record = Optional[ControlRecord]()
        self.operation = Optional[OperationId]()
        self.lease = Optional[LeaseId]()
        self.outcome = Optional[Outcome]()
        self.deadline = Optional[FarmTime]()

    @staticmethod
    def WorkerUp(
        var worker: WorkerId,
        var instance: DaemonInstance,
        predecessor_stopped: Bool,
        var capacity: Resources,
        var caps: NodeCaps,
    ) -> Self:
        """A worker registered (or registered again) with `capacity` for
        actions: its CPUs and RAM minus protected floors. Counts as hearing
        from it. It names the daemon process that made it (`instance`), and
        `predecessor_stopped` is the caller's proof that the process the
        worker's previous session came from has stopped, every run of it
        killed; ignored unless the process changes. Fills `worker`,
        `instance`, `predecessor_stopped`, `capacity` and `caps`."""
        var event = Self(_WORKER_UP)
        event.worker = Optional[WorkerId](worker^)
        event.instance = instance^
        event.predecessor_stopped = predecessor_stopped
        event.capacity = Optional[Resources](capacity^)
        event.caps = Optional[NodeCaps](caps^)
        return event^

    @staticmethod
    def Capacity(
        var worker: WorkerId, var capacity: Resources, var caps: NodeCaps
    ) -> Self:
        """A registered worker's capacity or capabilities changed without a
        new registration. Counts as hearing from it; opens no session.
        Ignored for a worker that never registered. Fills `worker`,
        `capacity` and `caps`."""
        var event = Self(_CAPACITY)
        event.worker = Optional[WorkerId](worker^)
        event.capacity = Optional[Resources](capacity^)
        event.caps = Optional[NodeCaps](caps^)
        return event^

    @staticmethod
    def HostEnd(var worker: WorkerId, ends_at: Optional[FarmTime]) -> Self:
        """A worker's host is taken back at `ends_at`; empty clears the end.
        Ignored for a worker that never registered. Fills `worker` and
        `ends_at`."""
        var event = Self(_HOST_END)
        event.worker = Optional[WorkerId](worker^)
        event.ends_at = ends_at.copy()
        return event^

    @staticmethod
    def Heartbeat(
        var worker: WorkerId,
        var running: List[LeaseId],
        var load: Optional[NodeLoad],
    ) -> Self:
        """A worker's heartbeat arrived on its newest stream, with the leases
        it holds (`running`) and the node's load when it sent one. Fills
        `worker`, `running` and `load`."""
        var event = Self(_HEARTBEAT)
        event.worker = Optional[WorkerId](worker^)
        event.running = running^
        event.load = load^
        return event^

    @staticmethod
    def Phase(var worker: WorkerId, var phase: NodePhase) -> Self:
        """The worker's phase, from each `Hello` it sends. Counts as hearing
        from it. Ignored for a worker that never registered. Fills `worker`
        and `phase`."""
        var event = Self(_PHASE)
        event.worker = Optional[WorkerId](worker^)
        event.phase = Optional[NodePhase](phase^)
        return event^

    @staticmethod
    def Submit(waiter: WaiterId, var request: Request) -> Self:
        """A caller asks for `request` to run. Fills `waiter` and
        `request`."""
        var event = Self(_SUBMIT)
        event.waiter = Optional[WaiterId](waiter)
        event.request = Optional[Request](request^)
        return event^

    @staticmethod
    def Committed(var record: ControlRecord) -> Self:
        """A record the scheduler asked to commit is now committed. Fills
        `record`."""
        var event = Self(_COMMITTED)
        event.record = Optional[ControlRecord](record^)
        return event^

    @staticmethod
    def Started(operation: OperationId, lease: LeaseId) -> Self:
        """The worker holding `lease` started the operation. Fills
        `operation` and `lease`."""
        var event = Self(_STARTED)
        event.operation = Optional[OperationId](operation)
        event.lease = Optional[LeaseId](lease)
        return event^

    @staticmethod
    def Report(
        operation: OperationId, lease: LeaseId, var outcome: Outcome
    ) -> Self:
        """The worker holding `lease` reports how the operation ended. Fills
        `operation`, `lease` and `outcome`."""
        var event = Self(_REPORT)
        event.operation = Optional[OperationId](operation)
        event.lease = Optional[LeaseId](lease)
        event.outcome = Optional[Outcome](outcome^)
        return event^

    @staticmethod
    def Tick() -> Self:
        """Time passed: expire leases on silent workers and run one placement
        round. Carries nothing."""
        return Self(_TICK)

    @staticmethod
    def Cordon(var worker: WorkerId) -> Self:
        """An operator cordons `worker`: placement offers it no new lease.
        Fills `worker`."""
        var event = Self(_CORDON)
        event.worker = Optional[WorkerId](worker^)
        return event^

    @staticmethod
    def Drain(var worker: WorkerId, deadline: FarmTime) -> Self:
        """An operator drains `worker`: cordons it and waits for its leases
        to end, until `deadline`. Fills `worker` and `deadline`."""
        var event = Self(_DRAIN)
        event.worker = Optional[WorkerId](worker^)
        event.deadline = Optional[FarmTime](deadline)
        return event^

    @staticmethod
    def Uncordon(var worker: WorkerId) -> Self:
        """An operator returns `worker` to placement. Fills `worker`."""
        var event = Self(_UNCORDON)
        event.worker = Optional[WorkerId](worker^)
        return event^

    def is_worker_up(self) -> Bool:
        """Whether this is `WorkerUp`."""
        return self._tag == _WORKER_UP

    def is_capacity(self) -> Bool:
        """Whether this is `Capacity`."""
        return self._tag == _CAPACITY

    def is_host_end(self) -> Bool:
        """Whether this is `HostEnd`."""
        return self._tag == _HOST_END

    def is_heartbeat(self) -> Bool:
        """Whether this is `Heartbeat`."""
        return self._tag == _HEARTBEAT

    def is_phase(self) -> Bool:
        """Whether this is `Phase`."""
        return self._tag == _PHASE

    def is_submit(self) -> Bool:
        """Whether this is `Submit`."""
        return self._tag == _SUBMIT

    def is_committed(self) -> Bool:
        """Whether this is `Committed`."""
        return self._tag == _COMMITTED

    def is_started(self) -> Bool:
        """Whether this is `Started`."""
        return self._tag == _STARTED

    def is_report(self) -> Bool:
        """Whether this is `Report`."""
        return self._tag == _REPORT

    def is_tick(self) -> Bool:
        """Whether this is `Tick`."""
        return self._tag == _TICK

    def is_cordon(self) -> Bool:
        """Whether this is `Cordon`."""
        return self._tag == _CORDON

    def is_drain(self) -> Bool:
        """Whether this is `Drain`."""
        return self._tag == _DRAIN

    def is_uncordon(self) -> Bool:
        """Whether this is `Uncordon`."""
        return self._tag == _UNCORDON

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self.worker == other.worker
            and self.instance == other.instance
            and self.predecessor_stopped == other.predecessor_stopped
            and self.capacity == other.capacity
            and self.caps == other.caps
            and self.ends_at == other.ends_at
            and self.running == other.running
            and self.load == other.load
            and self.phase == other.phase
            and self.waiter == other.waiter
            and self.request == other.request
            and self.record == other.record
            and self.operation == other.operation
            and self.lease == other.lease
            and self.outcome == other.outcome
            and self.deadline == other.deadline
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name, as Rust's `Debug` names it."""
        if self._tag == _WORKER_UP:
            writer.write("WorkerUp")
        elif self._tag == _CAPACITY:
            writer.write("Capacity")
        elif self._tag == _HOST_END:
            writer.write("HostEnd")
        elif self._tag == _HEARTBEAT:
            writer.write("Heartbeat")
        elif self._tag == _PHASE:
            writer.write("Phase")
        elif self._tag == _SUBMIT:
            writer.write("Submit")
        elif self._tag == _COMMITTED:
            writer.write("Committed")
        elif self._tag == _STARTED:
            writer.write("Started")
        elif self._tag == _REPORT:
            writer.write("Report")
        elif self._tag == _TICK:
            writer.write("Tick")
        elif self._tag == _CORDON:
            writer.write("Cordon")
        elif self._tag == _DRAIN:
            writer.write("Drain")
        else:
            writer.write("Uncordon")


@fieldwise_init
struct Input(Copyable, Movable, Equatable):
    """One input: what happened, and the farm time at which it did."""

    # The farm time. The scheduler never reads a clock; an input older than
    # one already seen does not move its time back.
    var now: FarmTime
    # What happened.
    var event: Event

    @staticmethod
    def new(now: FarmTime, var event: Event) -> Self:
        """`event` at `now`."""
        return Self(now=now, event=event^)

    def __eq__(self, other: Self) -> Bool:
        return self.now == other.now and self.event == other.event

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
