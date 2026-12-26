# =============================================================================
# input.mojo: `Request`, one execution request as the front submits it after
# the cache missed.
#
# The port of the struct `Request` and its impl in crates/js-sched/src/input.rs.
# `Request.runnable_on` waits for the `servable` step. `Request.new` has no
# Rust counterpart: it builds a request with the defaults the Rust tests spell
# out (batch QoS, no needs, hermetic, cached, no whole worker, no pin).
# =============================================================================

from js_caps import Request as Needs
from js_types.sched import FencePolicy, LeaseKind, Qos, Resources, WorkKey, WorkerId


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
