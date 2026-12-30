# =============================================================================
# test_jobs.mojo: the job tables in the scaler's words.
#
# The port of crates/js-lease-server/src/scaler/jobs_tests.rs (ten tests) and of
# `job_network` of crates/js-lease-server/src/job_api/validate.rs: the request id
# of a job, what a share job and a whole-host job ask of a host, the hosts in
# use, when a reservation holds and when it is let go, and what a step hands the
# placement pass.
#
# The jobs are recorded in a `JobStore` over the in-memory state store, as the
# Rust tests record them in the server's tables, and placed with `place`.
#
# Catches: a job whose id has a capital dropped from the demand, a name that
# changes between steps (the job would lose its reservation), a demand that
# drops a constraint (a machine launched that the job cannot run on), a
# whole-host job read as a job of no size, a whole-host allocation not counted in
# use, a reservation given to the wrong job or let go too soon (a second machine
# launched), one held for a machine that will never take the job, and an outcome
# charged to the wrong job.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_elastic import Demand, Offer, RefusalCode
from js_jobs import (
    AllocationRecord,
    Booked,
    Constraints,
    DeclaredPort,
    JobRecord,
    JobSpec,
    JobStore,
    NetworkPolicy,
    NewJob,
    Needs,
    RandomIds,
)
from js_jobs.codec.fixtures import full_spec
from js_sched.failover import PassUntil, Refused
from js_scaler import HostFacts, OrderedMap, Phase, Records, State
from js_scaler.fixtures import host as host_of, record as record_of
from js_scaler_shell.jobs import (
    JobOutcome,
    Outcome,
    Queued,
    Reservations,
    demand,
    in_use,
    job_network,
    pass_two,
    request_id,
)
from js_state import Fake, Flaw
from js_types import (
    AcceleratorNeed,
    ExecMode,
    HostId,
    IsaLevel,
    JobId,
    JobNetwork,
    ProviderId,
    RequestId,
    Resources,
    TextMap,
    X86Level,
)

comptime GIB: UInt64 = 1 << 30


def _tables() raises -> JobStore[Fake, RandomIds]:
    var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    return JobStore[Fake, RandomIds].new(store, RandomIds())


def _spec() raises -> JobSpec:
    """A job that runs one command for ten minutes, with no constraint, no
    network and no port, needing a share of 1.5 cores and 1 GiB."""
    var made = full_spec()
    made.callback = None
    made.vm = None
    made.constraints = Constraints.default()
    made.network = NetworkPolicy.Nothing
    made.ports = List[DeclaredPort]()
    made.needs = Needs.shape(Resources.new(1500, GIB, 0, Optional[String]()))
    return made^


def _queued(jobs: JobStore[Fake, RandomIds], id: String, spec: JobSpec) raises -> JobRecord:
    """The job `id`, queued with `spec`, as the tables return it."""
    var new = NewJob(
        id=Optional[JobId](JobId.parse(id)),
        spec=spec.copy(),
        priority=0,
        client=None,
    )
    return jobs.insert_queued(new).record.copy()


def _placed(
    jobs: JobStore[Fake, RandomIds], id: String, host: String, booked: Booked
) raises -> AllocationRecord:
    _ = _queued(jobs, id, _spec())
    return jobs.place(JobId.parse(id), HostId.new(host), booked)[1].copy()


def _share() -> Booked:
    return Booked.shape(1000, GIB, 0, 0, 0)


def _floor() raises -> Demand:
    """The floor of a pool of a10 machines: eight cores, 32 GiB, one a10, run in
    containers."""
    var resources = Resources.new(8000, 32 * GIB, 1, Optional[String]("nvidia-a10"))
    return Demand(
        resources=resources.copy(),
        disk_bytes=Optional[UInt64](),
        os=Optional[String]("linux"),
        arch=Optional[String](),
        isa_level=None,
        os_version=None,
        exec=Optional[ExecMode](ExecMode.Container),
        accelerator=AcceleratorNeed.booked(resources),
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _text_map(spec: JobSpec) -> TextMap:
    var out = TextMap()
    ref caps = spec.constraints.capabilities
    for i in range(len(caps)):
        _ = out.insert(caps.key_at(i), caps.value_at(i))
    return out^


def test_a_job_is_its_own_request_unless_its_id_is_not_one() raises:
    """(ported) A job id that is a request id is its own request id; one with a
    capital letter is named by `job.` and 40 hex digits of its digest, the same
    for the same id and different for another."""
    var plain = request_id(JobId.parse("job-1.a_b"))
    assert_true(Bool(plain))
    assert_equal(plain.value().as_str(), "job-1.a_b")
    var named = request_id(JobId.parse("Job-1"))
    assert_true(Bool(named))
    var text = named.value().as_str()
    assert_equal(text.byte_length(), "job.".byte_length() + 40)
    assert_true(text.startswith("job."))
    for byte in String(text[byte=4:]).as_bytes():
        var digit = (byte >= 48 and byte <= 57) or (byte >= 97 and byte <= 102)
        assert_true(digit)
    assert_equal(request_id(JobId.parse("Job-1")).value().as_str(), text)
    var other = request_id(JobId.parse("Job-2"))
    assert_true(other.value().as_str() != text)


def test_a_share_job_asks_for_what_admission_asked() raises:
    """(ported) A share job asks for its resources, its disk, its accelerator
    (booked GPUs narrowed by its `accelerator.*` keys), its platform, ISA level,
    execution mode, network level and host ports (sorted, each once), and
    nothing of the pool's floor; a job that names no disk asks for none, and the
    floor's platform and mode stand when it names none."""
    var jobs = _tables()
    var resources = Resources.new(2000, 4 * GIB, 1, Optional[String]("nvidia-a10")).with_disk_bytes(20 * GIB)
    var asked = _spec()
    asked.needs = Needs.shape(resources.copy())
    asked.network = NetworkPolicy.Open
    asked.ports = List[DeclaredPort]()
    asked.ports.append(DeclaredPort(host=9000, container=80))
    asked.ports.append(DeclaredPort(host=8000, container=81))
    asked.ports.append(DeclaredPort(host=9000, container=82))
    asked.constraints.os = Optional[String]("linux")
    asked.constraints.arch = Optional[String]("arm64")
    asked.constraints.exec = Optional[ExecMode](ExecMode.SandboxExec)
    _ = asked.constraints.capabilities.insert("isa_level", "x86-64-v3")
    _ = asked.constraints.capabilities.insert("accelerator.memory-gib", "24")
    var job = _queued(jobs, "share", asked)
    var wanted = demand(job, _floor())
    var accelerator = AcceleratorNeed.requested(_text_map(asked), resources)
    assert_true(Bool(accelerator))
    assert_true(Bool(accelerator.value().memory_per_device))
    var ports = List[UInt16]()
    ports.append(8000)
    ports.append(9000)
    var expected = Demand(
        resources=resources.copy(),
        disk_bytes=Optional[UInt64](20 * GIB),
        os=Optional[String]("linux"),
        arch=Optional[String]("arm64"),
        isa_level=Optional[IsaLevel](IsaLevel.X86_64(X86Level.V3)),
        os_version=None,
        exec=Optional[ExecMode](ExecMode.SandboxExec),
        accelerator=accelerator.copy(),
        network=JobNetwork.Open,
        host_ports=ports^,
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )
    assert_true(wanted == expected)

    var bare = _queued(jobs, "bare", _spec())
    var plain = demand(bare, _floor())
    assert_false(Bool(plain.disk_bytes))
    assert_false(Bool(plain.accelerator))
    assert_false(Bool(plain.isa_level))
    assert_true(plain.resources == Resources.new(1500, GIB, 0, Optional[String]()))
    assert_equal(plain.os.value(), "linux")
    assert_true(plain.exec.value() == ExecMode.Container)


def test_a_share_job_whose_keys_do_not_read_asks_for_what_it_books() raises:
    """(ported) A stored share job whose `accelerator.*` keys do not read asks
    for the GPUs it books, and an `isa_level` that does not read asks for
    none."""
    var jobs = _tables()
    var resources = Resources.new(1000, GIB, 2, Optional[String]("nvidia-a10"))
    var asked = _spec()
    asked.needs = Needs.shape(resources.copy())
    _ = asked.constraints.capabilities.insert("accelerator.count", "lots")
    _ = asked.constraints.capabilities.insert("isa_level", "x86-64-v9")
    var wanted = demand(_queued(jobs, "odd", asked), _floor())
    var booked = AcceleratorNeed.booked(resources)
    assert_true(Bool(wanted.accelerator))
    assert_true(wanted.accelerator.value() == booked.value())
    assert_false(Bool(wanted.isa_level))


def test_a_whole_host_job_asks_for_the_pools_floor() raises:
    """(ported) A whole-host job asks for the pool's floor, its resources and
    accelerator, with its own platform, execution mode, network level and ports
    over the floor's; one that names nothing asks for the floor as it is."""
    var jobs = _tables()
    var asked = _spec()
    asked.needs = Needs.whole_host()
    asked.network = NetworkPolicy.AllowList
    asked.ports = List[DeclaredPort]()
    asked.ports.append(DeclaredPort(host=7000, container=7000))
    asked.constraints.arch = Optional[String]("x86_64")
    asked.constraints.exec = Optional[ExecMode](ExecMode.SandboxExec)
    var job = _queued(jobs, "whole", asked)
    var expected = _floor()
    expected.arch = Optional[String]("x86_64")
    expected.exec = Optional[ExecMode](ExecMode.SandboxExec)
    expected.network = JobNetwork.AllowList
    expected.host_ports = List[UInt16]()
    expected.host_ports.append(7000)
    assert_true(demand(job, _floor()) == expected)
    var plain = _spec()
    plain.needs = Needs.whole_host()
    assert_true(demand(_queued(jobs, "plain", plain), _floor()) == _floor())


def _whole_with(jobs: JobStore[Fake, RandomIds], id: String, key: String, value: String) raises -> Optional[AcceleratorNeed]:
    var asked = _spec()
    asked.needs = Needs.whole_host()
    _ = asked.constraints.capabilities.insert(key, value)
    return demand(_queued(jobs, id, asked), _floor()).accelerator.copy()


def test_a_whole_host_jobs_accelerator_keys_narrow_the_floor() raises:
    """(ported) The `accelerator.*` keys of a whole-host job narrow the floor's
    devices (a memory per device); keys of another model than the floor's ask
    for that model alone, as admission read them, and not for the floor's; keys
    that do not read ask for the floor's."""
    var jobs = _tables()
    var floor_resources = _floor().resources.copy()
    var narrowed = _whole_with(jobs, "memory", "accelerator.memory-gib", "24")
    var caps = TextMap()
    _ = caps.insert("accelerator.memory-gib", "24")
    var expected = AcceleratorNeed.requested(caps, floor_resources)
    assert_true(narrowed.value() == expected.value())
    assert_true(Bool(narrowed.value().memory_per_device))

    var other = _whole_with(jobs, "other", "accelerator.model", "nvidia-h100")
    var model = TextMap()
    _ = model.insert("accelerator.model", "nvidia-h100")
    var refused = False
    try:
        _ = AcceleratorNeed.requested(model, floor_resources)
    except:
        refused = True
    assert_true(refused)
    var alone = AcceleratorNeed.requested(model, Resources.default())
    assert_true(other.value() == alone.value())
    assert_true(other.value() != _floor().accelerator.value())

    var unread = _whole_with(jobs, "unread", "accelerator.count", "lots")
    assert_true(unread.value() == _floor().accelerator.value())


def test_the_hosts_in_use_are_those_with_a_live_allocation() raises:
    """(ported) The hosts in use are those a live allocation is on, a whole-host
    one included, each once, in order, and none for no allocation."""
    var jobs = _tables()
    assert_equal(len(in_use(List[AllocationRecord]())), 0)
    var live = List[AllocationRecord]()
    live.append(_placed(jobs, "a", "js-h1", _share()))
    live.append(_placed(jobs, "b", "js-h1", _share()))
    live.append(_placed(jobs, "c", "js-h2", Booked.whole_host()))
    var used = in_use(live)
    assert_equal(len(used), 2)
    assert_equal(used[0].as_str(), "js-h1")
    assert_equal(used[1].as_str(), "js-h2")


def test_job_network_maps_each_policy() raises:
    """(ported, job_network of job_api/validate.rs) Each network policy of a job
    is the network level admission asks a host's ceiling to cover."""
    assert_true(job_network(NetworkPolicy.Nothing) == JobNetwork.None_)
    assert_true(job_network(NetworkPolicy.AllowList) == JobNetwork.AllowList)
    assert_true(job_network(NetworkPolicy.Open) == JobNetwork.Open)


def _waiting_job(id: String) raises -> Queued:
    """The queued job `id`, asking for one core and one a10."""
    var job = JobId.parse(id)
    var made = _floor()
    made.resources = Resources.new(1000, GIB, 1, Optional[String]("nvidia-a10"))
    return Queued(job=job.copy(), request=request_id(job).value().copy(), demand=made^)


def _reserved(job: String, name: String) raises -> Reservations:
    """Reservations with the job `job` set aside for the machine `name`, as a
    step that launched that machine for it leaves them."""
    var held = Reservations()
    var queued = _waiting_job(job)
    var jobs = OrderedMap[RequestId, JobId]()
    jobs.insert(queued.request.copy(), queued.job.copy())
    var launched = OrderedMap[String, RequestId]()
    launched.insert(name.copy(), queued.request.copy())
    held.note(launched, jobs)
    return held^


def _named(held: Reservations, queued: List[Queued]) -> List[Optional[String]]:
    """The machine each job's request names, in order."""
    var out = List[Optional[String]]()
    for each in held.waiting(queued):
        if each.reserved:
            out.append(Optional[String](each.reserved.value().as_str()))
        else:
            out.append(Optional[String]())
    return out^


def _one(job: Queued) -> List[Queued]:
    var out = List[Queued]()
    out.append(job.copy())
    return out^


def _record(name: String, phase: Phase) raises -> Records:
    var made = record_of(phase, 60, 0)
    made.name = name.copy()
    made.seen_live = True
    var records = Records()
    records.instances.append(made^)
    return records^


def _hosts(*each: HostFacts) -> List[HostFacts]:
    var out = List[HostFacts]()
    for one in each:
        out.append(one.copy())
    return out^


def _open(*names: String) raises -> List[HostId]:
    var out = List[HostId]()
    for name in names:
        out.append(HostId.new(name))
    return out^


def test_a_launch_sets_its_job_aside_for_the_machine() raises:
    """(ported) A launch the step names for a job sets that job aside for the
    machine, so its request names it while another job's names nothing; a launch
    for a request no job of the step has sets nothing aside; the request keeps
    its id and demand."""
    var held = _reserved("j1", "js-m1")
    var both = List[Queued]()
    both.append(_waiting_job("j1"))
    both.append(_waiting_job("j2"))
    var names = _named(held, both)
    assert_equal(len(names), 2)
    assert_equal(names[0].value(), "js-m1")
    assert_false(Bool(names[1]))
    var waiting = held.waiting(_one(_waiting_job("j1")))
    assert_equal(waiting[0].id.as_str(), "j1")
    assert_true(waiting[0].demand == _waiting_job("j1").demand)

    var none = Reservations()
    var stranger = OrderedMap[String, RequestId]()
    stranger.insert("js-m2", RequestId.new("gone"))
    none.note(stranger, OrderedMap[RequestId, JobId]())
    assert_false(Bool(_named(none, _one(_waiting_job("j1")))[0]))
    assert_false(Bool(_named(none, _one(_waiting_job("gone")))[0]))


def test_a_reservation_holds_while_its_machine_is_coming_or_ready() raises:
    """(ported) A reservation holds while its machine is on its way, in each of
    the phases of a machine on its way, and while it is registered with an idle
    host the registry would let take a job and whose shape fits the job; one
    whose machine is a name no host id takes still names nothing."""
    var coming = List[Phase]()
    coming.append(Phase.Planned)
    coming.append(Phase.Launching)
    coming.append(Phase.Unresolved)
    coming.append(Phase.Booting)
    for phase in coming:
        var held = _reserved("j1", "js-m1")
        held.settle(_one(_waiting_job("j1")), _record("js-m1", phase), List[HostFacts](), List[HostId]())
        assert_equal(_named(held, _one(_waiting_job("j1")))[0].value(), "js-m1")
    var held = _reserved("j1", "js-m1")
    held.settle(
        _one(_waiting_job("j1")),
        _record("js-m1", Phase.Registered),
        _hosts(host_of("js-m1", "gpu")),
        _open("js-m1"),
    )
    assert_equal(_named(held, _one(_waiting_job("j1")))[0].value(), "js-m1")

    var odd = _reserved("j1", "Not A Host")
    assert_false(Bool(_named(odd, _one(_waiting_job("j1")))[0]))


def _gone_if(
    queued: List[Queued], records: Records, hosts: List[HostFacts], open: List[HostId]
) raises -> Bool:
    """Whether the reservation of j1 for js-m1 is let go by `settle`."""
    var held = _reserved("j1", "js-m1")
    held.settle(queued, records, hosts, open)
    return not Bool(_named(held, _one(_waiting_job("j1")))[0])


def test_a_reservation_is_let_go_when_its_machine_cannot_take_the_job() raises:
    """(ported) Each case that lets a reservation go: the job left the queue; the
    machine has no record, or a record in a phase that is neither on its way nor
    registered (refused, failed, draining, releasing, gone, orphan); the machine
    was condemned; and its registered host is not in the registry, is not one the
    registry would let take a job, is busy, has announced no shape, has one the
    job does not fit, or is another host."""
    var job = _one(_waiting_job("j1"))
    var ready = _hosts(host_of("js-m1", "gpu"))
    var all_open = _open("js-m1")
    assert_true(_gone_if(List[Queued](), _record("js-m1", Phase.Booting), ready, all_open))
    assert_true(_gone_if(_one(_waiting_job("j2")), _record("js-m1", Phase.Booting), ready, all_open))
    assert_true(_gone_if(job, Records(), ready, all_open))
    var others = List[Phase]()
    others.append(Phase.Refused)
    others.append(Phase.Failed)
    others.append(Phase.Draining)
    others.append(Phase.Releasing)
    others.append(Phase.Gone)
    others.append(Phase.Orphan)
    for phase in others:
        assert_true(_gone_if(job, _record("js-m1", phase), ready, all_open))
    var condemned = _record("js-m1", Phase.Registered)
    condemned.instances[0].condemned = True
    assert_true(_gone_if(job, condemned, ready, all_open))
    var registered = _record("js-m1", Phase.Registered)
    assert_true(_gone_if(job, registered, List[HostFacts](), all_open))
    assert_true(_gone_if(job, registered, ready, List[HostId]()))
    assert_false(_gone_if(job, registered, ready, all_open))

    var busy = host_of("js-m1", "gpu")
    busy.busy = True
    assert_true(_gone_if(job, registered, _hosts(busy), all_open))
    var shapeless = host_of("js-m1", "gpu")
    shapeless.shape = Optional[Offer]()
    assert_true(_gone_if(job, registered, _hosts(shapeless), all_open))
    var small = host_of("js-m1", "gpu")
    var smaller = small.shape.value().copy()
    smaller.cpu_millis = 500
    small.shape = Optional[Offer](smaller^)
    assert_true(_gone_if(job, registered, _hosts(small), all_open))
    var other = host_of("js-other", "gpu")
    assert_true(_gone_if(job, registered, _hosts(other), all_open))


def _refused(request: Optional[RequestId]) raises -> Refused:
    return Refused(
        ProviderId.new("cloud"),
        String("big"),
        Optional[String](),
        RefusalCode.Capacity,
        Optional[PassUntil](),
        request.copy(),
    )


def test_pass_two_charges_each_refusal_and_launch_to_its_job() raises:
    """(ported) What a step hands the placement pass: each refusal for a request
    that names a job, then each launch for one, charged to that job; a refusal
    recorded with no request, and a refusal or launch for a request that names no
    waiting job, are left out."""
    var next = State()
    next.refusals.append(_refused(Optional[RequestId]()))
    next.refusals.append(_refused(Optional[RequestId](RequestId.new("lease-1"))))
    next.refusals.append(_refused(Optional[RequestId](RequestId.new("r-job"))))
    next.launched.insert("m-lease", RequestId.new("lease-1"))
    next.launched.insert("m-job", RequestId.new("r-job"))
    var job = JobId.parse("job-1")
    var jobs = OrderedMap[RequestId, JobId]()
    jobs.insert(RequestId.new("r-job"), job.copy())
    var handed = pass_two(next, jobs)
    assert_equal(len(handed), 2)
    assert_true(handed[0].job == job)
    assert_true(
        handed[0].outcome
        == Outcome.Refused(_refused(Optional[RequestId](RequestId.new("r-job"))))
    )
    assert_true(handed[1].job == job)
    assert_true(handed[1].outcome == Outcome.Launched(String("m-job")))
    assert_false(handed[0].outcome == handed[1].outcome)


def main() raises:
    test_a_job_is_its_own_request_unless_its_id_is_not_one()
    print("test_a_job_is_its_own_request_unless_its_id_is_not_one: PASS")
    test_a_share_job_asks_for_what_admission_asked()
    print("test_a_share_job_asks_for_what_admission_asked: PASS")
    test_a_share_job_whose_keys_do_not_read_asks_for_what_it_books()
    print("test_a_share_job_whose_keys_do_not_read_asks_for_what_it_books: PASS")
    test_a_whole_host_job_asks_for_the_pools_floor()
    print("test_a_whole_host_job_asks_for_the_pools_floor: PASS")
    test_a_whole_host_jobs_accelerator_keys_narrow_the_floor()
    print("test_a_whole_host_jobs_accelerator_keys_narrow_the_floor: PASS")
    test_the_hosts_in_use_are_those_with_a_live_allocation()
    print("test_the_hosts_in_use_are_those_with_a_live_allocation: PASS")
    test_job_network_maps_each_policy()
    print("test_job_network_maps_each_policy: PASS")
    test_a_launch_sets_its_job_aside_for_the_machine()
    print("test_a_launch_sets_its_job_aside_for_the_machine: PASS")
    test_a_reservation_holds_while_its_machine_is_coming_or_ready()
    print("test_a_reservation_holds_while_its_machine_is_coming_or_ready: PASS")
    test_a_reservation_is_let_go_when_its_machine_cannot_take_the_job()
    print("test_a_reservation_is_let_go_when_its_machine_cannot_take_the_job: PASS")
    test_pass_two_charges_each_refusal_and_launch_to_its_job()
    print("test_pass_two_charges_each_refusal_and_launch_to_its_job: PASS")
