# =============================================================================
# testing.mojo: the rig the shell's tests run on: a fake world behind `Effects`
# that logs each call that changes something, a scaler over it on a clock that moves
# when the test says, and the small builders of what a test puts in the world.
#
# The port of crates/js-lease-server/tests/scaler/fakes.rs, and `CountingCloud`, the
# provider the catalog tests read. The fake world holds what a test sets (the job
# tables, the registry's hosts, the provider's machines, the answers of the calls)
# and keeps what the shell did (a log of each call that changes something, in order,
# the records last written, the hosts last written as unremoved, the outcomes handed
# to the placement pass). A test changes what the fake answers and reads its log.
#
# A test sets `World.probe` to have the fake read the scaler's state, failed saves and
# launches through a `Reader` from inside its `list` and `acquire`.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock
from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    BootStep,
    Capacity,
    CapacityProvider,
    Claim,
    Demand,
    EventStream,
    Extra,
    Held,
    Hello,
    HostRef,
    HostStatus,
    NoEvents,
    Observed,
    Offer,
    ProviderCaps,
    ProviderError,
    ProviderEvent,
    ReadyCatalog,
    Released,
    SchedulerId,
)
from js_jobs import (
    AllocationRecord,
    Booked,
    Constraints,
    DeclaredPort,
    JobRecord,
    JobSpec,
    JobStore,
    JobStoreError,
    NetworkPolicy,
    NewJob,
    Needs,
    RandomIds,
)
from js_jobs.codec.fixtures import full_spec
from js_registry import Busy, HostView, LoadSeconds, SequentialSessions, SessionSource
from js_scaler import (
    AcquirePlan,
    Health,
    LaunchMode,
    Millis,
    Phase,
    Record,
    Records,
    Settings,
    State,
    StoredOffer,
)
from js_scaler.fixtures import offer as fixture_offer
from js_state import Fake, Flaw, StoreError
from js_types import (
    AcceleratorNeed,
    Capabilities,
    ExecMode,
    HostId,
    HostMark,
    HostState,
    JobId,
    JobNetwork,
    LeaseId,
    MemoryHeadroom,
    Model,
    ProviderId,
    Resources,
    Shape,
    TextMap,
    Timestamp,
)
from js_types.sched.usage import NodeLoad
from js_wire import Phase as WirePhase, Taint
from js_types import CordonHolder, RequestId

from .catalogs import CacheProbe
from .effects import Call, Checked, Effects, JobTables, SaveError
from .in_flight import InFlight
from .journal import Journal
from .jobs import JobOutcome
from .memory import Reader
from .scaler import Scaler
from .unremoved import UnremovedFile

# The wall time, in milliseconds, every test clock starts at.
comptime START: UInt64 = 1_000_000_000_000

comptime GIB: UInt64 = 1 << 30

# -- times ----------------------------------------------------------------------


def secs(n: UInt64) -> UInt64:
    """`n` seconds, in nanoseconds."""
    return n * 1_000_000_000


def mins(n: UInt64) -> UInt64:
    """`n` minutes, in nanoseconds."""
    return n * 60 * 1_000_000_000

# -- the log ----------------------------------------------------------------------


def texts(*items: String) -> List[String]:
    """`items` as a list."""
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def joined(log: List[String]) -> String:
    """`log` as one text, for a failure message."""
    var out = String("[")
    for i in range(len(log)):
        if i > 0:
            out += ", "
        out += log[i]
    return out + "]"


def assert_log(got: List[String], want: List[String]) raises:
    """Fails unless `got` is exactly `want`."""
    var same = len(got) == len(want)
    if same:
        for i in range(len(got)):
            if got[i] != want[i]:
                same = False
                break
    if not same:
        raise Error("the log is " + joined(got) + ", not " + joined(want))


def has(log: List[String], prefix: String) -> Bool:
    """Whether an entry of `log` starts with `prefix`."""
    for ref entry in log:
        if entry.startswith(prefix):
            return True
    return False


def any_contains(log: List[String], part: String) -> Bool:
    """Whether an entry of `log` holds `part`."""
    for ref entry in log:
        if part in entry:
            return True
    return False


def count_prefix(log: List[String], prefix: String) -> Int:
    """How many entries of `log` start with `prefix`."""
    var n = 0
    for ref entry in log:
        if entry.startswith(prefix):
            n += 1
    return n


def count_of(log: List[String], entry: String) -> Int:
    """How many entries of `log` are `entry`."""
    var n = 0
    for ref each in log:
        if each == entry:
            n += 1
    return n


def position_of(log: List[String], entry: String) -> Int:
    """The place of the first entry of `log` that is `entry`, or -1."""
    for i in range(len(log)):
        if log[i] == entry:
            return i
    return -1


def head_of(log: List[String], n: Int) -> List[String]:
    """The first `n` entries of `log`."""
    var out = List[String]()
    for i in range(min(n, len(log))):
        out.append(log[i].copy())
    return out^


def tail_of(log: List[String], n: Int) -> List[String]:
    """The last `n` entries of `log`."""
    var out = List[String]()
    for i in range(max(0, len(log) - n), len(log)):
        out.append(log[i].copy())
    return out^


def only_saves(log: List[String]) -> Bool:
    """Whether every entry of `log` is a `save`, none else: the tick wrote the
    records and did nothing to a machine or a host. Unlike an empty log it fails on
    any drain or release."""
    for ref entry in log:
        if entry != "save":
            return False
    return True


def times(journal: Journal, part: String) -> Int:
    """How many lines the journal holds that hold `part`."""
    var n = 0
    for ref line in journal.lines():
        if part in line:
            n += 1
    return n


def times_on(journal: Journal, host: String, part: String) -> Int:
    """How many lines the journal holds that hold `part` and the name `host`."""
    var n = 0
    for ref line in journal.lines():
        if part in line and host in line:
            n += 1
    return n

# -- what a test puts in the world --------------------------------------------------


def live() -> Settings:
    """Live settings with room: four machines, 1000 cents an hour, 100000 a day."""
    var made = Settings.new("gpu", 4, 1000, 100_000)
    made.launch = LaunchMode.Live
    return made^


def offer() raises -> Offer:
    """An offer of a linux x86_64 machine with one a10 gpu, at 60 cents an hour."""
    return fixture_offer("a10", 60)


def a10_share() raises -> Resources:
    """One core, 1 GiB and one a10."""
    return Resources.new(1000, GIB, 1, Optional[String]("nvidia-a10"))


def request_demand() raises -> Demand:
    """What `job` asks of a host: one core, 1 GiB and one a10. It is also the
    pool's floor a whole-host job asks for in the fake world."""
    var need = AcceleratorNeed.default()
    need.model = Optional[Model](Model.parse("nvidia-a10"))
    need.count = 1
    return Demand(
        resources=a10_share(),
        disk_bytes=Optional[UInt64](),
        os=Optional[String](),
        arch=Optional[String](),
        isa_level=None,
        os_version=None,
        exec=Optional[ExecMode](),
        accelerator=Optional[AcceleratorNeed](need^),
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _tables() raises -> JobStore[Fake, RandomIds]:
    """Job tables over a store of their own, from which a test takes the rows it
    puts in the fake world."""
    var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    return JobStore[Fake, RandomIds].new(store, RandomIds())


def spec_of(var needs: Needs) raises -> JobSpec:
    """A job that asks for `needs`."""
    var made = full_spec()
    made.callback = None
    made.vm = None
    made.constraints = Constraints.default()
    made.network = NetworkPolicy.Nothing
    made.ports = List[DeclaredPort]()
    made.needs = needs^
    return made^


def job_with(id: String, var spec: JobSpec) raises -> JobRecord:
    """The job `id`, queued with `spec`, as the job tables return it."""
    var new = NewJob(
        id=Optional[JobId](JobId.parse(id)),
        spec=spec^,
        priority=0,
        client=None,
    )
    return _tables().insert_queued(new).record.copy()


def job(id: String) raises -> JobRecord:
    """The queued job `id`, asking for one core, 1 GiB and one a10."""
    return job_with(id, spec_of(Needs.shape(a10_share())))


def allocation_of(id: String, host: String, booked: Booked) raises -> AllocationRecord:
    """The live allocation of the job `id` on `host`, booking `booked`."""
    var jobs = _tables()
    var new = NewJob(
        id=Optional[JobId](JobId.parse(id)),
        spec=spec_of(Needs.shape(a10_share())),
        priority=0,
        client=None,
    )
    _ = jobs.insert_queued(new)
    return jobs.place(JobId.parse(id), HostId.new(host), booked)[1].copy()


def allocation(id: String, host: String) raises -> AllocationRecord:
    """The live allocation of the job `id` on `host`, booking one core, 1 GiB and
    one a10."""
    return allocation_of(id, host, Booked.shape(1000, GIB, 0, 1, 0))


def view(name: String) raises -> HostView:
    """A registered host: live, unmarked, holding nothing. The pool books its floor
    for it, and it announced the size of `offer`."""
    var announced = Resources.new(8000, 64 * GIB, 1, Optional[String]("nvidia-a10"))
    return HostView(
        id=HostId.new(name),
        state=HostState.Live,
        phase=WirePhase.Serving,
        lease=Optional[LeaseId](),
        leases=List[LeaseId](),
        shape=Shape.new(a10_share(), Capabilities()),
        memory=MemoryHeadroom.full(GIB),
        claim=Optional[Shape](Shape.new(announced^, Capabilities())),
        by_hello=False,
        labels=TextMap(),
        agent_version=Optional[String](),
        epoch=1,
        heard_since_hello=True,
        releasing=False,
        taint=Optional[Taint](),
        mark=Optional[HostMark](),
        reserved_for=Optional[RequestId](),
        drain_deadline=Optional[Timestamp](),
        cordon_until=Optional[Timestamp](),
        cordon_holder=Optional[CordonHolder](),
        load=Optional[NodeLoad](),
        load_seconds=LoadSeconds(),
        actions_oom_events=Optional[UInt64](),
        host_swap_used_bytes=Optional[UInt64](),
        swap_bytes=Optional[UInt64](),
        agent_rss_bytes=Optional[UInt64](),
        agent_start_secs=Optional[UInt64](),
    )


def record(name: String, phase: Phase) raises -> Record:
    """A record of a machine of the pool `gpu` in `phase`, launched at the start of
    the test clock, named `name`, with the provider's id `i-9`."""
    return Record(
        pool=String("gpu"),
        acquire=Optional[AcquireId](AcquireId.new("gpu-" + name)),
        name=name.copy(),
        offer=StoredOffer.from_offer(offer()),
        price_cents_per_hour=60,
        phase=phase,
        since=Millis.new(START),
        launched_at=Millis.new(START),
        token_expires=Optional[Millis](),
        cloud_id=Optional[String]("i-9"),
        retry_at=Optional[Millis](),
        attempt=0,
        gone_at=Optional[Millis](),
        registered=False,
        condemned=False,
        clean_lists=0,
        last_clean=Optional[Millis](),
        # A machine the step has seen live already: a step that sees it live again
        # has nothing new to write down.
        seen_live=True,
        ends_at=Optional[Millis](),
        provider=Optional[String](),
    )


def records_of(*each: Record) -> Records:
    """Records of `each`."""
    var made = Records()
    for ref one in each:
        made.instances.append(one.copy())
    return made^

# -- the fake world -----------------------------------------------------------------


struct Probe(Copyable, Movable):
    """What the scaler showed through its `Reader` from inside a provider call."""

    # The call the probe was made in: `list` or `acquire`.
    var call: String
    var state: State
    var save_errors: UInt64
    var in_flight: List[InFlight]

    def __init__(
        out self,
        var call: String,
        var state: State,
        save_errors: UInt64,
        var in_flight: List[InFlight],
    ):
        self.call = call^
        self.state = state^
        self.save_errors = save_errors
        self.in_flight = in_flight^


struct World(Movable):
    """What the fake holds and answers."""

    # Every call that changes something, as text, in order.
    var log: List[String]
    # The queued jobs, in queue order.
    var queued: List[JobRecord]
    # The live job allocations.
    var live: List[AllocationRecord]
    # The job tables cannot be read.
    var jobs_fail: Bool
    # What a whole-host job asks a machine to bring: the pool's floor.
    var whole_host: Demand
    var hosts: List[HostView]
    var health: Health
    var offers: List[Offer]
    # The acquire ids the provider holds an unresolved call for.
    var unresolved: List[AcquireId]
    # The provider ids a read by id finds gone.
    var gone: List[String]
    # The provider ids a read by id was made for, in order.
    var gone_asked: List[String]
    var list_fails: Bool
    var machines: List[Held]
    var saved: Optional[Records]
    # The hosts last written as the ones the registry would not remove.
    var saved_unremoved: Optional[List[String]]
    # Every set of unremoved hosts a write was asked for, in order, whether it
    # succeeded or not.
    var unremoved_writes: List[List[String]]
    # Whether a write of the unremoved hosts succeeds.
    var save_unremoved_ok: Bool
    # When set, a write of the unremoved hosts also writes the file at this path,
    # through a real `UnremovedFile`.
    var unremoved_path: Optional[String]
    var save_ok: Bool
    var remove_ok: Bool
    # The registry does not mark a host draining or releasing, whatever it is asked.
    var marks_refused: Bool
    # The registry's hosts as they are after the next save: a host that says hello
    # and is booked between the shell's read of the registry and its calls.
    var after_save: Optional[List[HostView]]
    # The live job allocations as they are after the next save: a job placed
    # between the shell's read of the tables and its calls.
    var after_save_live: Optional[List[AllocationRecord]]
    # When set, every release is answered with this and the machine is left as it is.
    var release_answer: Optional[Released]
    # The lifetime each acquire carried, in the order the acquires were made.
    var lifetimes: List[Optional[UInt64]]
    # The answers the next acquires are given, in order; once they are used up an
    # acquire is accepted and the machine is held.
    var acquire_answers: List[Acquired]
    # The count of completed catalog fetches the provider reports.
    var catalog_fetches: UInt64
    # The notices the open stream hands out, in order.
    var notices: List[ProviderEvent]
    # How many notice streams the provider still hands out, one per ask; once none
    # is left it answers that it sends no notices.
    var notice_streams: Int
    # How many times the provider was asked for its notices.
    var notices_asked: Int
    # What the shell handed the placement pass, every tick's in turn.
    var pass_two: List[JobOutcome]
    # Whether the fake reads the scaler from inside `list` and `acquire`, and what
    # it read.
    var probe: Bool
    var probes: List[Probe]
    var reader: Optional[Reader]

    def __init__(out self) raises:
        self.log = List[String]()
        self.queued = List[JobRecord]()
        self.live = List[AllocationRecord]()
        self.jobs_fail = False
        self.whole_host = request_demand()
        self.hosts = List[HostView]()
        self.health = Health.Available
        self.offers = List[Offer]()
        self.offers.append(offer())
        self.unresolved = List[AcquireId]()
        self.gone = List[String]()
        self.gone_asked = List[String]()
        self.list_fails = False
        self.machines = List[Held]()
        self.saved = Optional[Records]()
        self.saved_unremoved = Optional[List[String]]()
        self.unremoved_writes = List[List[String]]()
        self.save_unremoved_ok = True
        self.unremoved_path = Optional[String]()
        self.save_ok = True
        self.remove_ok = True
        self.marks_refused = False
        self.after_save = Optional[List[HostView]]()
        self.after_save_live = Optional[List[AllocationRecord]]()
        self.release_answer = Optional[Released]()
        self.lifetimes = List[Optional[UInt64]]()
        self.acquire_answers = List[Acquired]()
        self.catalog_fetches = 0
        self.notices = List[ProviderEvent]()
        self.notice_streams = 0
        self.notices_asked = 0
        self.pass_two = List[JobOutcome]()
        self.probe = False
        self.probes = List[Probe]()
        self.reader = Optional[Reader]()

    def _host_of(self, id: HostRef) -> Optional[Int]:
        """The place of the host of the machine `id`, when the machine has a name
        and the registry holds a host by it."""
        for ref held in self.machines:
            if held.id == id and held.name:
                for i in range(len(self.hosts)):
                    if self.hosts[i].id.as_str() == held.name.value():
                        return Optional[Int](i)
        return Optional[Int]()

    def _mark(mut self, host: String, from_none: Bool, from_draining: Bool, to: Optional[HostMark]):
        for i in range(len(self.hosts)):
            if self.hosts[i].id.as_str() != host:
                continue
            if self.hosts[i].lease:
                continue
            var current = self.hosts[i].mark
            var allowed = False
            if not current:
                allowed = from_none
            elif current.value() == HostMark.Draining:
                allowed = from_draining
            if allowed:
                self.hosts[i].mark = to.copy()

    def _retire(mut self, host: String):
        """A retire marks a host draining whether or not it holds a lease, unless
        it is releasing."""
        for i in range(len(self.hosts)):
            if self.hosts[i].id.as_str() != host:
                continue
            var releasing = self.hosts[i].mark and self.hosts[i].mark.value() == HostMark.Releasing
            if not releasing:
                self.hosts[i].mark = Optional[HostMark](HostMark.Draining)

    def _probe(mut self, call: String):
        if not self.probe or not self.reader:
            return
        var seen = self.reader.value().copy()
        self.probes.append(
            Probe(call.copy(), seen.state(), seen.save_errors(), seen.in_flight())
        )


struct FakeStream(EventStream, Movable):
    """The open notice stream: it hands out what the world's `notices` holds."""

    var _world: ArcPointer[World]

    def __init__(out self, world: ArcPointer[World]):
        self._world = world

    def next(mut self) -> Optional[ProviderEvent]:
        """The next notice the world holds, or none."""
        ref world = self._world[]
        if len(world.notices) == 0:
            return Optional[ProviderEvent]()
        return Optional[ProviderEvent](world.notices.pop(0))


struct FakeEffects(Effects):
    """The fake's effects, over a world the test also holds. A copy is the same
    effects."""

    comptime Events = FakeStream

    var _world: ArcPointer[World]

    def __init__(out self, world: ArcPointer[World]):
        self._world = world

    def __init__(out self, *, copy: Self):
        self._world = copy._world

    def hosts(self) -> List[HostView]:
        return self._world[].hosts.copy()

    def jobs(self) raises JobStoreError -> JobTables:
        ref world = self._world[]
        if world.jobs_fail:
            raise JobStoreError.store(StoreError.failed("the job tables are gone"))
        return JobTables(world.queued.copy(), world.live.copy())

    def whole_host(self) -> Demand:
        return self._world[].whole_host.copy()

    def holds_work(self, host: String) -> Bool:
        for ref each in self._world[].live:
            if each.host.as_str() == host:
                return True
        return False

    def remove(self, host: String) raises Busy:
        ref world = self._world[]
        world.log.append("remove:" + host)
        if not world.remove_ok:
            raise Busy.Runs
        var kept = List[HostView]()
        for ref each in world.hosts:
            if each.id.as_str() != host:
                kept.append(each.copy())
        world.hosts = kept^

    def checks(self) -> Checked:
        ref world = self._world[]
        return Checked(world.health, world.offers.copy())

    def unresolved(self) -> List[AcquireId]:
        return self._world[].unresolved.copy()

    def catalog_fetches(self) -> UInt64:
        return self._world[].catalog_fetches

    def is_gone(self, id: HostRef) -> Bool:
        ref world = self._world[]
        world.gone_asked.append(id.as_str())
        for ref each in world.gone:
            if each == id.as_str():
                return True
        return False

    def list(self) raises ProviderError -> List[Held]:
        ref world = self._world[]
        world._probe("list")
        if world.list_fails:
            raise ProviderError("the list failed")
        return world.machines.copy()

    def save(self, records: Records) raises SaveError:
        ref world = self._world[]
        world.log.append("save")
        if not world.save_ok:
            raise SaveError("the disk is full")
        world.saved = Optional[Records](records.copy())
        if world.after_save:
            world.hosts = world.after_save.take()
        if world.after_save_live:
            world.live = world.after_save_live.take()

    def save_unremoved(self, hosts: List[String]) raises SaveError:
        ref world = self._world[]
        world.log.append("save-unremoved")
        world.unremoved_writes.append(hosts.copy())
        if not world.save_unremoved_ok:
            raise SaveError("the disk is full")
        world.saved_unremoved = Optional[List[String]](hosts.copy())
        if world.unremoved_path:
            try:
                UnremovedFile(world.unremoved_path.value()).save(hosts)
            except why:
                raise SaveError(String(why))

    def acquire(self, plan: AcquirePlan) -> Acquired:
        ref world = self._world[]
        world.log.append("acquire:" + plan.name)
        world.lifetimes.append(plan.lifetime.copy())
        world._probe("acquire")
        if len(world.acquire_answers) > 0:
            return world.acquire_answers.pop(0)
        var held = Held(
            id=HostRef("i-" + String(len(world.machines) + 1)),
            acquire=plan.acquire.as_str(),
            name=Optional[String](plan.name.copy()),
            offer=plan.offer.id.copy(),
            zone=plan.offer.zone.copy(),
            status=HostStatus.Booting(),
            ends_unix_seconds=Optional[UInt64](),
        )
        world.machines.append(held.copy())
        return Acquired.Accepted(held^, List[Extra]())

    def release(self, id: HostRef) -> Released:
        ref world = self._world[]
        var name = String()
        var at = -1
        for i in range(len(world.machines)):
            if world.machines[i].id == id:
                at = i
                if world.machines[i].name:
                    name = world.machines[i].name.value().copy()
                break
        world.log.append("release:" + name)
        # The registry must already have marked the host, and it must hold no lease
        # and no job allocation.
        var found = world._host_of(id)
        if found:
            ref host = world.hosts[found.value()]
            var allocated = False
            for ref each in world.live:
                if each.host == host.id:
                    allocated = True
            var marked = host.mark and host.mark.value() == HostMark.Releasing
            if not marked or host.lease or allocated:
                world.log.append("UNSAFE: released a host that could take work")
        if world.release_answer:
            return world.release_answer.value().copy()
        if at < 0:
            return Released.Gone()
        if world.machines[at].status == HostStatus.Terminating():
            _ = world.machines.pop(at)
            return Released.Gone()
        world.machines[at].status = HostStatus.Terminating()
        return Released.Terminating(HostStatus.Terminating())

    def forget(self, host: String):
        self._world[].log.append("forget:" + host)

    def call(self, call: Call, host: String):
        ref world = self._world[]
        world.log.append(String(call) + ":" + host)
        if world.marks_refused and (call == Call.Drain or call == Call.ReleaseHost):
            return
        if call == Call.Drain:
            world._mark(host, True, False, Optional[HostMark](HostMark.Draining))
        elif call == Call.Retire:
            world._retire(host)
        elif call == Call.Undrain:
            world._mark(host, False, True, Optional[HostMark]())
        elif call == Call.ReleaseHost:
            world._mark(host, False, True, Optional[HostMark](HostMark.Releasing))
        elif call == Call.MarkEnding:
            world._mark(host, True, True, Optional[HostMark](HostMark.Releasing))
        else:
            var until = Timestamp.from_millis(START + 5 * 60 * 1000)
            for i in range(len(world.hosts)):
                if world.hosts[i].id.as_str() == host:
                    world.hosts[i].cordon_until = Optional[Timestamp](until)

    def pass_two(self, outcomes: List[JobOutcome]):
        for ref each in outcomes:
            self._world[].pass_two.append(each.copy())

    def events(self) -> Optional[FakeStream]:
        ref world = self._world[]
        world.notices_asked += 1
        if world.notice_streams <= 0:
            return Optional[FakeStream]()
        world.notice_streams -= 1
        return Optional[FakeStream](FakeStream(self._world))

# -- the rig ----------------------------------------------------------------------


struct Rig[S: SessionSource](Movable):
    """A scaler over a fake world, on a clock that moves when the test says."""

    var world: ArcPointer[World]
    var clock: ManualClock
    var journal: Journal
    var scaler: Scaler[FakeEffects, Self.S, ManualClock]

    def __init__(
        out self,
        var world: ArcPointer[World],
        var clock: ManualClock,
        var journal: Journal,
        var scaler: Scaler[FakeEffects, Self.S, ManualClock],
    ):
        self.world = world^
        self.clock = clock^
        self.journal = journal^
        self.scaler = scaler^

    def log(self) -> List[String]:
        """The log so far."""
        return self.world[].log.copy()

    def advance(self, by_ns: UInt64):
        """Moves the clock on by `by_ns`."""
        self.clock.advance_ns(by_ns)

    def tick(self):
        """One tick of the scaler."""
        self.scaler.tick()


comptime StdRig = Rig[SequentialSessions]
comptime TestScaler = Scaler[FakeEffects, SequentialSessions, ManualClock]


def rig_with[
    S: SessionSource
](records: Records, settings: Settings, var entropy: S) raises -> Rig[S]:
    """A scaler for `settings` that starts from `records`, over a world with one a10
    offer at 60 cents an hour and no machines, hosts or requests, drawing from
    `entropy`."""
    var world = ArcPointer[World](World())
    var clock = ManualClock(START * 1_000_000)
    var journal = Journal.recording()
    var scaler = Scaler[FakeEffects, S, ManualClock](
        FakeEffects(world),
        clock.copy(),
        entropy^,
        SchedulerId.new("sched"),
        ExecMode.Container,
        settings,
        records,
        journal,
    )
    world[].reader = Optional[Reader](scaler.reader())
    return Rig[S](world^, clock^, journal^, scaler^)


def rig(records: Records, settings: Settings) raises -> StdRig:
    """`rig_with` the deterministic source of randomness."""
    return rig_with(records, settings, SequentialSessions())


def restart_capped(
    r: StdRig, records: Records, cap_ns: Optional[UInt64]
) raises -> TestScaler:
    """A scaler over the rig's world and clock, started now over `records`: what a
    restarted server builds, and then tells that it listens, with `cap_ns` as the
    most one tick adds to the uptime."""
    var scaler = TestScaler(
        FakeEffects(r.world),
        r.clock.copy(),
        SequentialSessions(),
        SchedulerId.new("sched"),
        ExecMode.Container,
        live(),
        records,
        r.journal,
    )
    scaler.listening(cap_ns)
    return scaler^


def restart(r: StdRig, records: Records) raises -> TestScaler:
    """`restart_capped` with no cap."""
    return restart_capped(r, records, Optional[UInt64]())


def run_for(r: StdRig, scaler: TestScaler, span_ns: UInt64):
    """Ticks `scaler` every five seconds for `span_ns`."""
    for _ in range(span_ns // secs(5)):
        r.advance(secs(5))
        scaler.tick()


def acquired(r: StdRig) -> List[String]:
    """The names of the machines the shell asked the provider to launch, in
    order."""
    var out = List[String]()
    for ref entry in r.log():
        if entry.startswith("acquire:"):
            out.append(String(entry[byte = "acquire:".byte_length() :]))
    return out^

# -- the provider of the catalog tests ------------------------------------------------


struct _Counting(Movable):
    """What the handles on one `CountingCloud` share."""

    var id: ProviderId
    var offers: List[Offer]
    var failure: Optional[String]
    var calls: Int
    var probe: Optional[CacheProbe]
    var free: List[Bool]

    def __init__(out self, var id: ProviderId):
        self.id = id^
        self.offers = List[Offer]()
        self.failure = Optional[String]()
        self.calls = 0
        self.probe = Optional[CacheProbe]()
        self.free = List[Bool]()


struct CountingCloud(CapacityProvider, Copyable, Movable):
    """A provider whose catalog the test sets, that counts the catalog calls and
    that, once given a `CacheProbe`, notes whether the cache of its own id was free
    during each call. A copy is the same provider."""

    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    var _s: ArcPointer[_Counting]

    def __init__(out self, *, copy: Self):
        self._s = copy._s

    def __init__(out self, var id: ProviderId):
        self._s = ArcPointer[_Counting](_Counting(id^))

    @staticmethod
    def new(id: String) -> Self:
        """A provider named `id`, with an empty catalog."""
        try:
            return Self(ProviderId.new(id))
        except:
            return Self(ProviderId(_checked="unnamed"))

    def set(self, var offers: List[Offer]):
        """The catalog the next calls answer."""
        self._s[].offers = offers^
        self._s[].failure = Optional[String]()

    def fail(self, text: String):
        """Makes the next catalog calls fail with `text`."""
        self._s[].failure = Optional[String](text.copy())

    def watch(self, probe: CacheProbe):
        """Notes, during each catalog call, whether the cache of this provider's id
        is free."""
        self._s[].probe = Optional[CacheProbe](probe.copy())

    def calls(self) -> Int:
        """How many catalog calls were made."""
        return self._s[].calls

    def free_during_calls(self) -> List[Bool]:
        """For each catalog call made since `watch`, whether the cache was free."""
        return self._s[].free.copy()

    def id(self) -> ProviderId:
        return self._s[].id.copy()

    def can_launch(self) -> Bool:
        return True

    def capabilities(self) -> ProviderCaps:
        return ProviderCaps()

    def catalog(self) -> ReadyCatalog:
        ref shared = self._s[]
        shared.calls += 1
        if shared.probe:
            shared.free.append(shared.probe.value().is_free(shared.id))
        if shared.failure:
            return ReadyCatalog.failed(ProviderError(shared.failure.value()))
        return ReadyCatalog.offers(shared.offers.copy())

    def capacity(self) -> Capacity:
        return Capacity(supplied=0, can_add=Optional[UInt32]())

    def host_prep(self, offer: Offer) -> List[BootStep]:
        return List[BootStep]()

    def payload_limit(self) -> Int:
        return 1 << 20

    def acquire(self, request: AcquireRequest) -> Acquired:
        return Acquired.Unknown()

    def list(self) raises ProviderError -> List[Held]:
        return List[Held]()

    def release(self, id: HostRef) -> Released:
        return Released.Refused(Claim.Foreign)

    def observe(self, id: HostRef) -> Observed:
        return Observed.Absent()

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        return Optional[HostRef]()
