# =============================================================================
# jobs.mojo: the job tables in the scaler's words: what waits for a host, which
# hosts are in use, and the queued jobs set aside for the machines launched for
# them.
#
# The port of crates/js-lease-server/src/scaler/jobs.rs, with `job_network` of
# crates/js-lease-server/src/job_api/validate.rs.
#
# - Demand (`demand`). Each queued job that holds no live allocation is one waiting
#   request, in queue order. A job that books a share of a host asks for its
#   resources, disk, accelerators, platform, ISA level, execution mode, network
#   level and host ports, as admission read them when it was submitted. A job that
#   books the whole host asks for the pool's floor (`Effects.whole_host`, the least
#   every host of the pool brings) with its own accelerator keys, platform, ISA
#   level, execution mode, network level and ports, so one machine of the pool's
#   shape is launched for it.
# - Busy (`in_use`). A host is in use when a live (booked or releasing) allocation
#   is on it.
# - Reservation (`Reservations`). When a step launches a machine for a queued job
#   (`State.launched`), the job is set aside for that machine: from the next step
#   on its request names the machine (`Waiting.reserved`), so the step neither
#   launches for the job again nor counts the machine for another job, and once the
#   machine's host is registered it is not drained as idle while it waits for the
#   engine to place the job. The reservation is let go when the job leaves the
#   queue, when the machine leaves the phases of a machine on its way and of a
#   registered one, when the machine was condemned, and when its registered host
#   can no longer serve the job: it is not one the engine would place a job on now,
#   another allocation is on it, or its announced shape does not fit the job.
#   Reservations are kept in memory only.
# - Queue status (`pass_two`). What a step reached for a job's request, each refused
#   acquire made for it and each machine launched for it, is handed to the
#   placement pass (`Effects.pass_two`). The shell writes nothing to the job's row.
# =============================================================================

from crypto import hex_lower_array_32, sha256_string
from js_elastic import Demand
from js_jobs import AllocationRecord, Constraints, JobRecord, NetworkPolicy
from js_sched.failover import Refused
from js_scaler import HostFacts, OrderedMap, Phase, Records, State, Waiting, set_insert
from js_types import (
    AcceleratorNeed,
    HostId,
    IsaLevel,
    JobId,
    JobNetwork,
    RequestId,
    Resources,
    TextMap,
)
from js_types.shape import ISA_LEVEL_KEY

# How many hex digits of the job id's digest name a job whose id is no request id.
comptime _DIGEST_DIGITS = 40


def request_id(id: JobId) -> Optional[RequestId]:
    """The request id the scaler knows the job `id` by: the job id itself when it is
    a request id (lowercase letters, digits, `.`, `_` and `-`), and otherwise `job.`
    and the first 40 hex digits of its SHA-256, the same at every step. None only
    if neither is a request id, which no job id makes."""
    try:
        return Optional[RequestId](RequestId.new(id.as_str()))
    except:
        pass
    var hex = hex_lower_array_32(sha256_string(id.as_str()))
    try:
        return Optional[RequestId](RequestId.new("job." + String(hex[byte=0:_DIGEST_DIGITS])))
    except:
        return None


def in_use(live: List[AllocationRecord]) -> List[HostId]:
    """The hosts a live allocation of `live` is on, a whole-host one included, in
    order, each once."""
    var out = List[HostId]()
    for ref allocation in live:
        _ = set_insert(out, allocation.host.copy())
    return out^


def job_network(policy: NetworkPolicy) -> JobNetwork:
    """The network level admission asks a host's ceiling to cover."""
    if policy == NetworkPolicy.Nothing:
        return JobNetwork.None_
    if policy == NetworkPolicy.AllowList:
        return JobNetwork.AllowList
    return JobNetwork.Open


def _text_map(constraints: Constraints) -> TextMap:
    ref caps = constraints.capabilities
    var out = TextMap()
    for i in range(len(caps)):
        _ = out.insert(caps.key_at(i), caps.value_at(i))
    return out^


def _requested(caps: TextMap, resources: Resources) -> Optional[Optional[AcceleratorNeed]]:
    """The accelerator need the `accelerator.*` keys state over the booked GPUs of
    `resources`; none (outer) when the keys do not read."""
    try:
        return Optional[Optional[AcceleratorNeed]](AcceleratorNeed.requested(caps, resources))
    except:
        return None


def demand(job: JobRecord, whole_host: Demand) -> Demand:
    """What the queued `job` asks of a host, with `whole_host` what a job that books
    the whole host asks besides its constraints (the module docs). The accelerator
    of a share job is its `accelerator.*` capabilities over its booked GPUs, as
    admission read it; a stored job whose keys no longer read asks for its booked
    GPUs. The accelerator of a whole-host job is its `accelerator.*` capabilities
    over the floor's devices; where they do not go with the floor's (another model),
    they alone, as admission read them, so no machine of the floor is launched for a
    job that asks for other devices; and where they do not read, the floor's."""
    ref spec = job.spec
    ref constraints = spec.constraints
    var caps = _text_map(constraints)
    var base = whole_host.copy()
    if spec.needs.is_shape():
        var resources = spec.needs.resources()
        var disk = resources.disk_bytes()
        base.disk_bytes = Optional[UInt64](disk) if disk > 0 else Optional[UInt64]()
        var asked = _requested(caps, resources)
        base.accelerator = asked.take() if asked else AcceleratorNeed.booked(resources)
        base.resources = resources^
    else:
        var asked = _requested(caps, whole_host.resources)
        if not asked:
            asked = _requested(caps, Resources.default())
        base.accelerator = asked.take() if asked else whole_host.accelerator.copy()
    var ports = List[UInt16]()
    for ref port in spec.ports:
        _ = set_insert(ports, port.host)
    var isa_level = base.isa_level.copy()
    var level_text = constraints.capabilities.get(String(ISA_LEVEL_KEY))
    if level_text:
        try:
            isa_level = Optional[IsaLevel](IsaLevel.parse(level_text.value()))
        except:
            pass
    if constraints.os:
        base.os = constraints.os.copy()
    if constraints.arch:
        base.arch = constraints.arch.copy()
    base.isa_level = isa_level^
    if constraints.exec:
        base.exec = constraints.exec.copy()
    base.network = job_network(spec.network)
    base.host_ports = ports^
    return base^


@fieldwise_init
struct Queued(Copyable, Movable):
    """A queued job as the step reads it: its id, its request id and what it asks of
    a host."""

    # The job.
    var job: JobId
    # What the step calls it.
    var request: RequestId
    # What it asks of a host.
    var demand: Demand


# The phases of a machine on its way: it is held for the job it was launched for
# until its host says hello.
def _coming(phase: Phase) -> Bool:
    return (
        phase == Phase.Planned
        or phase == Phase.Launching
        or phase == Phase.Unresolved
        or phase == Phase.Booting
    )


def _serves(host: HostFacts, open: List[HostId], demand: Demand) -> Bool:
    """Whether the registered host `host` can take the job whose demand is
    `demand`: the registry would place a job on it, nothing is booked on it and its
    announced shape fits."""
    if not host.shape or host.busy:
        return False
    for ref each in open:
        if each == host.id:
            try:
                host.shape.value().fit(demand)
                return True
            except:
                return False
    return False


struct Reservations(Copyable, Movable):
    """The queued jobs set aside for the machines launched for them, by job, each
    with the machine's name (the module docs)."""

    var _held: OrderedMap[JobId, String]

    def __init__(out self):
        """No job set aside."""
        self._held = OrderedMap[JobId, String]()

    def settle(
        mut self,
        queued: List[Queued],
        records: Records,
        hosts: List[HostFacts],
        open: List[HostId],
    ):
        """Lets go of every reservation that no longer holds (the module docs),
        reading the queued jobs `queued`, the scaler's `records` and the registry's
        `hosts` as the step will see them, with `open` the hosts the registry would
        let take a job now (heard from, serving, untainted, unmarked, not clearing
        its last lease and not cordoned: those the engine places on)."""
        var kept = OrderedMap[JobId, String]()
        for i in range(len(self._held)):
            var job = self._held.key_at(i)
            var name = self._held.value_at(i)
            var waiting = Optional[Demand]()
            for ref each in queued:
                if each.job == job:
                    waiting = Optional[Demand](each.demand.copy())
                    break
            if not waiting:
                continue
            var found = False
            var phase = Phase.Planned
            var condemned = False
            for ref record in records.instances:
                if record.name == name:
                    found = True
                    phase = record.phase
                    condemned = record.condemned
                    break
            if not found:
                continue
            var ready = False
            for ref host in hosts:
                if host.id.as_str() == name:
                    ready = _serves(host, open, waiting.value())
                    break
            if _coming(phase) or (phase == Phase.Registered and not condemned and ready):
                kept.insert(job^, name^)
        self._held = kept^

    def note(
        mut self,
        launched: OrderedMap[String, RequestId],
        jobs: OrderedMap[RequestId, JobId],
    ):
        """Sets aside for its machine each job a step launched one for: `launched`
        names each new machine with its request, and `jobs` names the job of each
        request of the step."""
        for i in range(len(launched)):
            var job = jobs.get(launched.value_at(i))
            if job:
                self._held.insert(job.take(), launched.key_at(i))

    def waiting(self, queued: List[Queued]) -> List[Waiting]:
        """The waiting requests of `queued`, in order, each naming the machine its
        job is set aside for, if it is."""
        var out = List[Waiting]()
        for ref each in queued:
            var reserved = Optional[HostId]()
            var name = self._held.get(each.job)
            if name:
                try:
                    reserved = Optional[HostId](HostId.new(name.value()))
                except:
                    pass
            out.append(Waiting(each.request.copy(), each.demand.copy(), reserved^))
        return out^


struct Outcome(Copyable, Movable, Equatable):
    """What a step reached for a job: an acquire made for its request that was
    refused, or a machine launched for it. The placement pass's other outcomes are
    its own."""

    comptime _REFUSED: UInt8 = 0
    comptime _LAUNCHED: UInt8 = 1

    var _tag: UInt8
    var _refused: Optional[Refused]
    var _machine: String

    def __init__(out self, *, tag: UInt8, var refused: Optional[Refused], var machine: String):
        self._tag = tag
        self._refused = refused^
        self._machine = machine^

    @staticmethod
    def Refused(var refused: Refused) -> Self:
        """An acquire made for the job's request was refused, as the step's
        acquire memory recorded it."""
        return Self(tag=Self._REFUSED, refused=Optional[Refused](refused^), machine=String())

    @staticmethod
    def Launched(var machine: String) -> Self:
        """The step launched `machine` for the job's request."""
        return Self(tag=Self._LAUNCHED, refused=Optional[Refused](), machine=machine^)

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == Self._LAUNCHED:
            return self._machine == other._machine
        return self._refused.value() == other._refused.value()


@fieldwise_init
struct JobOutcome(Copyable, Movable):
    """What the step reached for one job."""

    var job: JobId
    var outcome: Outcome


def pass_two(next: State, jobs: OrderedMap[RequestId, JobId]) -> List[JobOutcome]:
    """What the step that left `next` reached for the jobs of `jobs` (each waiting
    request's job, by request id), in the order it came: each refused acquire made
    for a job's request, then each machine launched for one. A refusal recorded with
    no request, and a request that names no waiting job, are left out."""
    var out = List[JobOutcome]()
    for ref refused in next.refusals:
        if not refused.request:
            continue
        var job = jobs.get(refused.request.value())
        if job:
            out.append(JobOutcome(job.take(), Outcome.Refused(refused.copy())))
    for i in range(len(next.launched)):
        var job = jobs.get(next.launched.value_at(i))
        if job:
            out.append(JobOutcome(job.take(), Outcome.Launched(next.launched.key_at(i))))
    return out^
