# =============================================================================
# test_jobs_two_servers.mojo: two servers' placers over one store, placing at
# once: a job is placed once and a host is never booked past its capacity,
# whichever server's pass gets there first. Every clock is manual; the servers
# run on threads that start together, and the test waits for them, not for
# time.
#
# The port of crates/js-lease-server/src/sched/jobs_two_servers_tests.rs: the
# two tests
# two_servers_place_each_job_once_and_never_book_a_host_past_its_cores and
# two_servers_racing_over_rows_place_each_job_once_and_never_book_a_host_past_its_cores.
#
# Differences from the Rust tests: the store the two servers share is the
# in-memory store of `testing_rig.Under`, not a Postgres database: each server
# opens its own `JobStore` over it, which keeps the cache of its own and sees
# the other's writes only through the store, as a second process does. The two
# threads are `fork_join` threads that meet at a `SpinBarrier`. In the second
# test a server is a `testing_engine.Rig` over its own registry and placer, a
# host says hello to its server through the registry and the host's row
# (`record_hello`), and the server's pass is `place_jobs`; the hosts have no GPU.
#
# Catches: two servers that place one job twice (each from its own picture of
# the queue), two servers that each give a host its last cores, and a server
# that never sees what the other wrote (its cached tables), which leaves cores
# unbooked while jobs wait; and, over the rows, two servers that place one job
# twice from their own pictures of the queue, and hosts offered from the rows
# that a server books past their cores because it does not see the other's
# bookings.
# =============================================================================

from std.memory import ArcPointer, Pointer
from std.testing import assert_equal, assert_true

from clock import ManualClock
from fork_join import ForkJoinBody, fork_join
from js_jobs import Capacity, JobId, JobState, RandomIds
from js_jobs_suite.say import SpinBarrier
from js_jobs_suite.shared import Shared
from js_placer.room import OpenHost
from js_placer.pass_sinks import NoStarts
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs as place_with
from js_registry.credential import Credential
from js_registry.testing import hello as said_hello
from js_sched.ordered import OrderedMap
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_types import HostId, ProviderId, TextMap
from js_wire import Phase

from js_server_passes.beat import record_hello
from js_server_passes.place import place_jobs
from js_server_passes.testing_engine import GIB, JOIN, Rig, config_of, pool, rig_over
from js_server_passes.testing_place import NoMetrics, clock, host, placer_on, queue
from js_server_passes.testing_rig import Tables, Under

comptime _JOBS = 24
comptime _ROUNDS = 6


def _store() raises -> Tuple[ArcPointer[Under], ManualClock]:
    """A store that holds the jobs of both servers, and its clock."""
    var store_clock = ManualClock()
    var wrapped = Under(Shared[FakeBackend.S](FakeBackend(Flaw.NONE).open(store_clock)))
    return (ArcPointer[Under](wrapped^), store_clock^)


def _tables_on(store: ArcPointer[Under]) raises -> Tables:
    """One server's job tables: a store handle of its own on the shared store, as
    a second process has."""
    return Tables.new(store.copy(), RandomIds())


def _open_with_capacity(names: List[String]) raises -> OrderedMap[HostId, OpenHost]:
    """The hosts `names`, each offering its 8 cores and 16 GiB as the capacity a
    placement is held to."""
    var open = OrderedMap[HostId, OpenHost]()
    for name in names:
        var offer = OpenHost()
        offer.capacity = Optional[Capacity](
            Capacity(
                cpu_millis=8000,
                memory_bytes=16 * GIB,
                disk_bytes=0,
                accelerators=0,
                open_files=Optional[UInt64](),
            )
        )
        open.insert(host(name), offer^)
    return open^


def _hosts() -> List[String]:
    var out = List[String]()
    out.append("host-a")
    out.append("host-b")
    return out^


def _serve(placer: SchedPlacer[ManualClock], mut jobs: Tables, rounds: Int) raises:
    """The passes one server makes: `rounds` passes of its placer over its
    tables."""
    var open = _open_with_capacity(_hosts())
    for _ in range(rounds):
        # A failed read or write of a pass is the next pass's to mend, as in the
        # server.
        try:
            _ = place_with(placer, jobs, open, NoStarts(), NoMetrics())
        except e:
            pass


struct _Placers[ao: Origin[mut=True], bo: Origin[mut=True]](ForkJoinBody):
    """Two threads that each serve one server's placer over its tables."""

    var first: Pointer[Tables, Self.ao]
    var second: Pointer[Tables, Self.bo]
    var placer_a: SchedPlacer[ManualClock]
    var placer_b: SchedPlacer[ManualClock]
    var barrier: SpinBarrier

    def __init__(
        out self,
        first: Pointer[Tables, Self.ao],
        second: Pointer[Tables, Self.bo],
        var placer_a: SchedPlacer[ManualClock],
        var placer_b: SchedPlacer[ManualClock],
        var barrier: SpinBarrier,
    ):
        self.first = first
        self.second = second
        self.placer_a = placer_a^
        self.placer_b = placer_b^
        self.barrier = barrier^

    def run(self, tid: Int) raises:
        self.barrier.wait()
        if tid == 0:
            ref jobs = self.first[]
            _serve(self.placer_a, jobs, _ROUNDS)
        else:
            ref jobs = self.second[]
            _serve(self.placer_b, jobs, _ROUNDS)


def _id(n: Int) -> String:
    var text = String(n)
    if text.byte_length() < 2:
        var joined = "0" + text
        text = joined^
    return "job-" + text


def _count_on(per_host: Dict[String, Int], name: String) -> Int:
    """How many placed jobs were found on `name`."""
    var found = per_host.get(name)
    if found:
        return found.value()
    return 0


def _check_placed(jobs: Tables, mut per_host: Dict[String, Int]) raises -> Int:
    """Every job is queued with no allocation or placed with one allocation on
    its host: how many are placed, with the count per host."""
    var placed = 0
    for n in range(_JOBS):
        var id = JobId.parse(_id(n))
        var job = jobs.get_job(id).value().copy()
        var allocation = jobs.get_allocation(id)
        if job.state == JobState.Queued:
            assert_true(not allocation, _id(n) + " is queued with an allocation")
        elif job.state == JobState.Placed:
            assert_true(Bool(allocation), "a placed job has its allocation")
            assert_true(Bool(job.host) and job.host.value() == allocation.value().host, _id(n))
            var name = String(allocation.value().host.as_str())
            per_host[name] = _count_on(per_host, name) + 1
            placed += 1
        else:
            raise Error(_id(n) + " is in a state it should not be in")
    return placed


def test_two_servers_place_each_job_once_and_never_book_a_host_past_its_cores() raises:
    var made = _store()
    var store = made[0].copy()
    var first = _tables_on(store)
    var second = _tables_on(store)
    for n in range(_JOBS):
        _ = queue(first, _id(n), 1, 0)
    var time = clock()
    var placer_a = placer_on(time, _hosts())
    var placer_b = placer_on(time, _hosts())
    var body = _Placers(Pointer(to=first), Pointer(to=second), placer_a.copy(), placer_b.copy(), SpinBarrier(2))
    fork_join(body, 2)
    # Each server reads again what the other wrote, so the passes that follow
    # fill what is left: nothing waits for a write of the server's own.
    _serve(placer_a, first, 2)
    _serve(placer_b, second, 2)

    var per_host = Dict[String, Int]()
    var placed = _check_placed(first, per_host)
    assert_equal(placed, 16, "every core of the two hosts is booked, and no more")
    for name in _hosts():
        var booking = first.booked_on(host(name))
        assert_true(booking.cpu_millis <= 8000, name + " books past its cores")
        assert_equal(
            Int(booking.allocations),
            _count_on(per_host, name),
            name + ": a placed job's allocation is not on its host, or a host books a job twice",
        )


def _server(store: ArcPointer[Under], store_clock: ManualClock) raises -> Rig:
    """A server over its own registry, placer and job tables on the shared
    store."""
    var flags = List[String]()
    flags.append("--placement")
    flags.append("js-sched")
    var config = config_of(pool(4, 8000, ""), flags)
    var jobs = ArcPointer[Tables](_tables_on(store))
    return rig_over(config, Optional[List[ProviderId]](), ManualClock(1_000_000 * 1_000_000), store.copy(), store_clock.copy(), jobs^)


def _say_hello(mut r: Rig, host: String) raises:
    """`host` says hello to the server, which writes its row: it reports
    `per-job`, `arch` and `host-jobs`."""
    var said = said_hello(host)
    said.pool = String("burst")
    said.agent_version = String("0.1.0")
    said.agent_process = Optional[String]("proc-" + host)
    said.shape.cpu_millis = 8000
    said.shape.memory_bytes = 17179869184
    said.shape.gpus = 0
    var caps = TextMap()
    _ = caps.insert("per-job", "true")
    _ = caps.insert("arch", "x86_64")
    _ = caps.insert("host-jobs", "true")
    said.capabilities = caps^
    said.labels = TextMap()
    said.phase = Phase.Serving
    var welcome = r.agents.server.registry.hello(said, Credential.of_token(JOIN))
    record_hello(r.agents.server, HostId.new(host), said, welcome)


def _rounds(mut r: Rig, n: Int) raises:
    for _ in range(n):
        _ = place_jobs(r.agents)


struct _Servers[ao: Origin[mut=True], bo: Origin[mut=True]](ForkJoinBody):
    """Two threads that each run the passes of one server."""

    var a: Pointer[Rig, Self.ao]
    var b: Pointer[Rig, Self.bo]
    var barrier: SpinBarrier

    def __init__(
        out self, a: Pointer[Rig, Self.ao], b: Pointer[Rig, Self.bo], var barrier: SpinBarrier
    ):
        self.a = a
        self.b = b
        self.barrier = barrier^

    def run(self, tid: Int) raises:
        self.barrier.wait()
        if tid == 0:
            ref server = self.a[]
            _rounds(server, _ROUNDS)
        else:
            ref server = self.b[]
            _rounds(server, _ROUNDS)


def test_two_servers_racing_over_rows_place_each_job_once_and_never_book_a_host_past_its_cores() raises:
    var made = _store()
    var store = made[0].copy()
    var a = _server(store, made[1])
    var b = _server(store, made[1])
    _say_hello(a, "host-a")
    _say_hello(b, "host-b")
    for n in range(_JOBS):
        _ = queue(a.jobs[], _id(n), 1, 0)
    var body = _Servers(Pointer(to=a), Pointer(to=b), SpinBarrier(2))
    fork_join(body, 2)
    _rounds(a, 2)
    _rounds(b, 2)

    var per_host = Dict[String, Int]()
    var placed = _check_placed(a.jobs[], per_host)
    assert_equal(placed, 16, "every core of the two hosts is booked, and no more")
    for name in _hosts():
        var booking = a.jobs[].booked_on(host(name))
        assert_true(booking.cpu_millis <= 8800, name + " books past its capacity")
        assert_equal(Int(booking.allocations), _count_on(per_host, name), name)


def main() raises:
    test_two_servers_place_each_job_once_and_never_book_a_host_past_its_cores()
    test_two_servers_racing_over_rows_place_each_job_once_and_never_book_a_host_past_its_cores()
    print("test_jobs_two_servers: PASS")
