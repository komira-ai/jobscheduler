# =============================================================================
# worker.mojo: a registered worker as the scheduler holds it: its capacity and
# bookings, what it offers, and the bookkeeping of its sessions.
#
# The port of crates/js-sched/src/scheduler/worker.rs, with the `Worker` parts
# of devices.rs (`free_device`), host_end.rs (`fits_before_end`) and
# provider_rank.rs (`provider_order`, `of_first_provider`).
#
# Differences from the Rust code:
# - `Worker` is a struct with public fields and no methods that read a
#   scheduler; every method of the Rust impl is a method here. Its fields that
#   are `pub(super)` or `pub(crate)` in Rust are public: Mojo has no crate
#   privacy, and the other modules of this package read them.
# - `devices` is a sorted `List[String]` kept with the `ordered` set helpers.
# - A max wall time is `UInt64` nanoseconds (Rust `Duration`).
# - `of_first_provider` takes the worker name of each item as a parallel list
#   `names` (Rust takes a closure `name`); `first_provider_indices` is the
#   same pick answered as indices.
# - `booked_with` answers a `Charge`, `charged_whole` the `LeaseCost` with the
#   whole capacity.
# =============================================================================

from js_caps import NodeCaps
from js_caps import Request as Needs
from js_sched.admission.ledger import WorkerLoad
from js_sched.admission.totals import Left
from js_sched.devices import free_device
from js_sched.fence import LEASE_GRACE_NS
from js_sched.input import DaemonInstance, Request
from js_sched.load import Charge, Load
from js_sched.ordered import OrderedMap
from js_sched.provider_rank import ProviderRank
from js_types.sched import (
    FarmTime,
    LeaseId,
    LeaseKind,
    NodePhase,
    Resources,
    WorkerId,
)
from js_types.sched.usage import LeaseCost


struct Worker(Copyable, Movable):
    """A registered worker as the scheduler holds it."""

    # What the scheduler may book on it: its reported capacity after the cut
    # to `memory_percent`.
    var capacity: Resources
    # The memory the worker reported, before the cut to the share admission
    # books (`MemoryPercent`). Only the plausibility of a reading is judged
    # against it: a working set is measured on the whole machine.
    var raw_memory_bytes: UInt64
    # What it offers.
    var caps: NodeCaps
    # What its leases booked.
    var booked: Resources
    # How many leases it holds.
    var leases: Int
    # A whole-machine lease holds it: nothing else is placed on it.
    var whole: Bool
    # The iOS devices its leases booked, by id, as a sorted set. A booking
    # lasts until its lease ends, whatever the worker's reports say meanwhile
    # (`devices`).
    var devices: List[String]
    # The readings it sent and the cost of each lease on it (`admission`).
    var load_state: WorkerLoad
    # When it was last heard from.
    var last_heard: FarmTime
    # Counts the worker's registrations: the session a `Start` emitted now goes
    # to.
    var session: UInt64
    # The daemon process of the current session.
    var instance: DaemonInstance
    # Counts the registrations that changed the daemon process: the process a
    # `Start` emitted now goes to.
    var process: UInt64
    # Until when leases whose `Start` went to an earlier process are kept: by
    # then that process has fenced (`HANDOVER_GRACE` after it was last heard).
    var handover_ends: FarmTime
    # The earlier process the newest change of process was proven to replace:
    # its successor's drivers killed its runs before registering, so its leases
    # the worker leaves out go at once (`Event.WorkerUp`'s
    # `predecessor_stopped`).
    var stopped_process: Optional[UInt64]
    # What its newest `Hello` says it is doing.
    var phase: NodePhase
    # Until when the lease of a `Preparing` or `Restoring` phase is kept while
    # the worker is silent (`SESSION_SWITCH_GRACE` after that phase was first
    # reported).
    var switch_ends: FarmTime
    # When the worker's host is taken back, if it is (`Event.HostEnd`).
    var ends_at: Optional[FarmTime]
    # The machine provider its host is of, as the caller told it
    # (`set_provider_rank`); empty: told none.
    var rank: Optional[ProviderRank]

    def __init__(
        out self,
        var capacity: Resources,
        raw_memory_bytes: UInt64,
        var caps: NodeCaps,
        now: FarmTime,
        var instance: DaemonInstance,
    ):
        """A worker that registered at `now`: nothing booked, no lease, serving,
        no host end and no provider rank (the literal of the Rust
        `Event::WorkerUp` arm)."""
        self.capacity = capacity^
        self.raw_memory_bytes = raw_memory_bytes
        self.caps = caps^
        self.booked = Resources.default()
        self.leases = 0
        self.whole = False
        self.devices = List[String]()
        self.load_state = WorkerLoad()
        self.last_heard = now
        self.session = 0
        self.instance = instance^
        self.process = 0
        self.handover_ends = FarmTime.default()
        self.stopped_process = Optional[UInt64]()
        self.phase = NodePhase.Serving()
        self.switch_ends = FarmTime.default()
        self.ends_at = Optional[FarmTime]()
        self.rank = Optional[ProviderRank]()

    def free(self) -> Resources:
        """What is left of its capacity after what is booked."""
        return self.capacity.saturating_sub(self.booked)

    def load(self) -> Load:
        """How loaded it is by what is booked: what placement ranks the
        workers that have room by when the load is not read."""
        return Load.new(self.booked, self.capacity, self.leases)

    def load_charged(self, left: Left) -> Load:
        """How loaded it is by what the predicate charges it before a new lease
        (measured and predicted): what placement ranks by when the load is
        read."""
        return Load.new(
            Resources.new(left.cpu, left.mem), self.capacity, self.leases
        )

    def alive(self, now: FarmTime) -> Bool:
        """Whether it was heard from within the lease grace before `now`."""
        return now < self.last_heard.saturating_add(LEASE_GRACE_NS)

    def switching(self, lease: LeaseId, now: FarmTime) -> Bool:
        """Whether `lease`, which it holds, is kept at `now` although it is
        silent: it is switching the GUI session for that lease, within the
        switch grace."""
        var switching = self.phase.switching()
        return Bool(switching) and switching.value() == lease and now < self.switch_ends

    def under_lease_cap(self) -> Bool:
        """Whether it holds fewer leases than its lease cap; a node that
        reports no cap always does."""
        if not self.capacity.leases:
            return True
        return UInt64(self.leases) < self.capacity.leases.value()

    def exclusive(self, request: Request) -> Bool:
        """Whether `request`, an action or a VM, is at the whole host's memory
        (the last step of the memory ladder, which the cap is): it runs with no
        other lease on the node, and none is placed beside it, as a
        whole-machine lease does. A request for no memory is not.

        A request that owns its worker (`Request.owns_worker`) is exclusive on
        every worker, whatever its memory."""
        return request.owns_worker() or (
            request.resources.memory_bytes > 0
            and request.resources.memory_bytes >= self.capacity.memory_bytes
        )

    def booking(self, request: Request) -> Resources:
        """What the lease of `request` books on it: all its capacity for a
        whole-machine lease or a request that owns the worker, else the
        request's resources."""
        if request.kind == LeaseKind.WholeMachine:
            return self.capacity.copy()
        if request.owns_worker():
            return self.capacity.copy()
        return request.resources.copy()

    def booked_with(self, request: Request) -> Charge:
        """What it would have booked with the lease of `request` added, as the
        pack limit of the score reads it (`HostFacts.booked_with_lease`)."""
        var booked = self.booked.saturating_add(self.booking(request))
        return Charge(cpu_millis=booked.cpu_millis, memory_bytes=booked.memory_bytes)

    def charged_whole(self, request: Request, cost: LeaseCost) -> LeaseCost:
        """`cost`, the charge of the lease of `request` on the load ledger, made
        the whole worker's CPUs and memory when the request owns it."""
        if request.owns_worker():
            var out = cost
            out.cpu_millis = self.capacity.cpu_millis
            out.memory_bytes = self.capacity.memory_bytes
            out.limit_bytes = self.capacity.memory_bytes
            return out
        return cost

    def free_device(self, needs: Needs) -> Optional[String]:
        """The device a lease asking for `needs` would book on this worker now:
        the first by id that satisfies it and is not booked, while the worker
        holds fewer than `DEVICE_LEASES_PER_WORKER` device leases. Empty if
        there is none, and for a request that asks for no device."""
        return free_device(self.caps, self.devices, needs)

    def fits_before_end(self, now: FarmTime, wall_ns: Optional[UInt64]) -> Bool:
        """Whether work with max wall time `wall_ns` placed at `now` ends by the
        time the host ends, exactly at it included. A worker with no end takes
        any work. Work with no max wall time does not end by any time, so a
        worker with an end takes it too: its wall time is then the time left
        (`cap_wall`)."""
        if self.ends_at and wall_ns:
            return now.saturating_add(wall_ns.value()) <= self.ends_at.value()
        return True

    def provider_order(self) -> UInt32:
        """Where this worker's provider comes in the order placement tries
        providers in: its rank's position, and a worker with no rank after
        every ranked one (`UInt32.MAX`, a position no platform lists)."""
        if self.rank:
            return self.rank.value().position()
        return UInt32.MAX

    def has_room(self, request: Request, by_load: Bool) -> Bool:
        """Whether `request` can be placed on it now, platform and kind aside:
        an action if no whole-machine lease holds it, its free CPUs, GPUs and
        VM slots hold the request, it holds fewer leases (of any kind) than its
        lease cap (if it reports one), and its memory capacity is at least the
        request's memory; a VM if no whole-machine lease holds it, it holds
        fewer leases than its cap, and its free CPUs, memory, GPUs and VM slots
        hold the request; a whole-machine lease if it holds no lease and its
        capacity holds the request. An action that owns its worker
        (`Request.owns_worker`) also needs it to hold no lease, and its CPUs
        and memory are not compared with the worker's. A request for an iOS
        device also needs a free device that satisfies it
        (`Worker.free_device`).

        With `by_load`, an action's CPU is not checked against what is booked:
        the load predicate decides it (`admission`), and only its GPUs and VM
        slots are."""
        var room: Bool
        if request.kind == LeaseKind.WholeMachine:
            room = self.leases == 0 and self.capacity.fits(request.resources)
        elif request.kind == LeaseKind.Action:
            # An action's memory is the cgroup limit it first runs under, not a
            # booking: what other leases hold of the node's memory never keeps
            # it out. The node bounds how many run at once by CPUs (its lease
            # count), and its memory pressure backstop pauses starts. The
            # limit must still be one the node can give. The one limit that is
            # not a share is the whole host (`Worker.exclusive`): that action
            # runs alone.
            var needs = request.resources.without_memory()
            # Under the load predicate the booked CPUs are not summed, but the
            # request must still be one the worker's CPUs could ever hold.
            if by_load or request.owns_worker():
                needs.cpu_millis = 0
            var owns = request.owns_worker()
            room = (
                not self.whole
                and self.free().fits(needs)
                and (owns or request.resources.cpu_millis <= self.capacity.cpu_millis)
                and (
                    owns
                    or request.resources.memory_bytes <= self.capacity.memory_bytes
                )
                and self.under_lease_cap()
                and (not self.exclusive(request) or self.leases == 0)
            )
        else:
            # A VM's memory is a booking: the guest holds it whole for as long
            # as it runs, so what other leases hold of the node's memory keeps
            # it out: a VM is placed only if its full request, memory included,
            # fits the node's free capacity. Actions are not checked against
            # memory, so a VM can wait behind a stream of them; nothing
            # reserves a node for a queued VM.
            room = (
                not self.whole
                and self.free().fits(request.resources)
                and self.under_lease_cap()
                and (not self.exclusive(request) or self.leases == 0)
            )
        return room and (
            not request.needs.wants_device()
            or Bool(self.free_device(request.needs))
        )


def first_provider_indices(
    workers: OrderedMap[WorkerId, Worker], names: List[WorkerId]
) -> List[Int]:
    """The indices into `names` of the workers whose provider is the first in
    order among them (`Worker.provider_order`; a name that is not a registered
    worker has the last position), in the order given. Empty for no name."""
    var best = UInt32.MAX
    var any = False
    var orders = List[UInt32]()
    for name in names:
        var at = workers.index_of(name)
        var order = UInt32.MAX
        if at >= 0:
            order = workers.value_ref(at).provider_order()
        orders.append(order)
        if not any or order < best:
            best = order
            any = True
    var out = List[Int]()
    for i in range(len(names)):
        if any and orders[i] == best:
            out.append(i)
    return out^


def of_first_provider[
    T: Copyable & Movable
](
    workers: OrderedMap[WorkerId, Worker],
    items: List[T],
    names: List[WorkerId],
) -> List[T]:
    """Of `items`, those whose worker (the entry of `names` at the same index)
    has the first provider in order among them (`Worker.provider_order`), in
    the order given. Empty for no item."""
    var out = List[T]()
    for at in first_provider_indices(workers, names):
        out.append(items[at].copy())
    return out^
