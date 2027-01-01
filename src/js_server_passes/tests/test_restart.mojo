# =============================================================================
# test_restart.mojo: the first passes of a server started again over the job
# tables of the one before it: what it places of a job that has waited 700 s,
# with the bookings of the hosts' running jobs in the store and the hosts not
# yet heard by the new server. Each server is the agent side assembled from the
# flags as the server assembles it, over one store and one manual clock; the
# restart is a second assembly over the same tables, with a new registry and a
# new placer. No listener is bound and nothing sleeps.
#
# What a restart keeps and loses here: the job and allocation rows and each
# host's `node/` row are in the store, so the new server's first pass takes
# every running job's booking from them before it places anything; the load
# readings are in the old server's memory only, so each host is charged by its
# bookings, each running job at least a core (the unmeasured floor), until it
# sends the new server a reading.
#
# The port of crates/js-lease-server/src/sched/restart_tests.rs: the six tests
# the_first_pass_after_a_restart_places_the_oldest_job_where_the_store_shows_room,
# a_host_of_sub_core_jobs_is_closed_to_a_restarted_server_until_its_first_reading,
# a_start_at_100_percent_books_all_a_host_reports,
# a_restart_at_100_percent_books_all_of_a_host_whose_row_a_server_at_90_wrote,
# a_host_adopted_from_a_row_written_at_90_is_booked_at_100 and
# a_start_logs_the_share_the_engine_books.
#
# Differences from the Rust tests: a server is the `testing_engine.Rig` built
# over the tables, the store and the clock of the test (`rig_over`); the store's
# clock and the server's are one manual clock; the calls are not async; the
# adoption of a host from its row is `cordons.refresh`, which reads no binding
# (the binding store is not ported); the start's log line is the one
# `rig_over` says to the server's `LogSink`; a Rust `Duration` is a number of
# nanoseconds.
#
# Catches: a start that places nothing before the hosts say hello again, and one
# that charges a host for more than the store books it (the job would wait for
# the readings); a restart that lowers the unmeasured floor, a hello that lifts
# it without a reading, and readings that never reach the new placer; the room
# read from the share the row was written at (90%, which leaves the job queued
# while the scheduler books 100%); the room of an adopted host read from its
# row's share; a start that does not say the share, and one that says another
# share than the engine is given.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from clock import ManualClock
from js_jobs import Booked, JobId, JobState, Needs, NewJob, RandomIds
from js_jobs_suite.shared import Shared
from js_placer.placer import SchedPlacer
from js_registry import HostState, SequentialSessions
from js_registry.credential import Credential
from js_sched.headroom import MemoryPercent
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_types import HostId, ProviderId, Resources, Timestamp
from js_wire import Heartbeat, Hello, NodeLoad, Phase, Welcome

from js_server_passes.beat import record_hello
from js_server_passes.cordons import CordonDesk, refresh
from js_server_passes.place import PlacerSeen, place_jobs
from js_server_passes.testing import spec
from js_server_passes.testing_engine import GIB, JOIN, Rig, config_of, hello_of, reading, rig_over
from js_server_passes.testing_rig import Tables, Under

comptime CORES: UInt64 = 88_000
comptime MEMORY: UInt64 = 251 * GIB
comptime _SECOND: UInt64 = 1_000_000_000
comptime WAITED: UInt64 = 700 * _SECOND

comptime _SHARE = "the placement engine books this share of the memory each host reports"


def _pool_at(machines: Int, percent: String) -> String:
    """The agent pool of up to `machines` hosts of `CORES` and `MEMORY`, with
    `percent`, a `memory_schedulable_percent` line or nothing."""
    return (
        '\nname = "burst"\nclass = "burst-host"\nmax_machines = '
        + String(machines)
        + "\n"
        + percent
        + "\n\n[shape]\ncpu_millis = "
        + String(CORES)
        + "\nmemory_bytes = "
        + String(MEMORY)
        + '\n\n[capabilities]\narch = "x86_64"\n'
    )


def _pool(machines: Int) -> String:
    """The agent pool that sets `memory_schedulable_percent = 90`."""
    return _pool_at(machines, "memory_schedulable_percent = 90")


def _hello(host: String) raises -> Hello:
    """The hello of `host`: its shape is the pool's, and it reports
    `load-admission`, so the server packs it by measured load within the CPU
    slack once it reads it."""
    var said = hello_of(host, CORES, MEMORY)
    _ = said.capabilities.insert("per-job", "true")
    said.agent_process = Optional[String]("proc-" + host)
    return said^


struct _Over(Movable):
    """The store, the tables and the clock a server runs over, which a restart
    keeps."""

    var clock: ManualClock
    var store: ArcPointer[Under]
    var jobs: ArcPointer[Tables]

    def __init__(out self, start_ns: UInt64) raises:
        """Empty job tables on a store clock at `start_ns`."""
        var clock = ManualClock(start_ns)
        var wrapped = Under(Shared[FakeBackend.S](FakeBackend(Flaw.NONE).open(clock)))
        var store = ArcPointer[Under](wrapped^)
        self.jobs = ArcPointer[Tables](Tables.new(store.copy(), RandomIds()))
        self.store = store^
        self.clock = clock^


struct _Server(Movable):
    """One server's agent side over the job tables and the clock."""

    var rig: Rig

    def __init__(out self, pool: String, over: _Over) raises:
        """The server started now over the agent pool `pool`."""
        var config = config_of(pool, List[String]())
        self.rig = rig_over(
            config,
            Optional[List[ProviderId]](),
            over.clock.copy(),
            over.store.copy(),
            over.clock.copy(),
            over.jobs.copy(),
        )

    def hello(mut self, host: String) raises -> Welcome:
        """`host` says hello, which writes its `node/` row as the route does:
        the welcome."""
        var said = _hello(host)
        var welcome = self.rig.agents.server.registry.hello(said, Credential.of_token(JOIN))
        record_hello(self.rig.agents.server, HostId.new(host), said, welcome)
        return welcome^

    def beat(self, host: String, welcome: Welcome, load: NodeLoad) raises:
        """A heartbeat of `host` in the session of `welcome` carrying `load`,
        which the registry accepts and hands to the placer."""
        var beat = Heartbeat(host.copy(), welcome.epoch, welcome.session.copy(), Phase.Serving)
        beat.load = Optional[NodeLoad](load.copy())
        _ = self.rig.agents.server.registry.heartbeat(beat, Credential.of_token(JOIN))

    def tick(mut self) raises:
        """One tick's job half, in the server's order: the job pass, the
        registry's advance and the pass over the queued jobs."""
        _ = self.rig.agents.server.job_pass()
        self.rig.agents.server.registry.advance()
        _ = place_jobs(self.rig.agents)

    def memory_limits(mut self, host: String) raises -> Tuple[Optional[UInt64], Optional[UInt64]]:
        """The memory the next pass holds `host` to, the limit of both its flat
        booked-memory test and its memory-curve test (the room's memory
        capacity, read from the offer), and the memory the engine's scheduler
        books on it; none for either the server does not have."""
        var now = Timestamp.from_millis(self.rig.agents.server.clock.now_ns() // 1_000_000)
        var offered = self.rig.agents.offerer.offered(
            self.rig.agents.server.jobs[], PlacerSeen(self.rig.agents.placer), now, None
        )
        var id = HostId.new(host)
        var room = Optional[UInt64]()
        var open = offered.open.get(id)
        if open and open.value().capacity:
            room = Optional[UInt64](open.value().capacity.value().memory_bytes)
        var engine = Optional[UInt64]()
        var load = self.rig.agents.placer.telemetry().hosts.get(id)
        if load:
            engine = Optional[UInt64](load.value().memory_capacity_bytes)
        return (room, engine)


def _queue_sized(jobs: Tables, id: String, cpu_millis: UInt64, memory_bytes: UInt64) raises -> JobId:
    """Queues the job `id` asking for `cpu_millis` and `memory_bytes`."""
    var job = spec(None)
    job.needs = Needs.shape(Resources.new(cpu_millis, memory_bytes, 0, Optional[String]()))
    return jobs.insert_queued(
        NewJob(id=Optional[JobId](JobId.parse(id)), spec=job^, priority=0, client=None)
    ).record.id.copy()


def _queue(jobs: Tables, id: String, cpu_millis: UInt64) raises -> JobId:
    """Queues the job `id` asking for `cpu_millis` and a GiB."""
    return _queue_sized(jobs, id, cpu_millis, GIB)


def _state(jobs: Tables, id: JobId) raises -> JobState:
    return jobs.get_job(id).value().state


def _number(n: Int) -> String:
    """`n` as three digits."""
    var text = String(n)
    while text.byte_length() < 3:
        var joined = "0" + text
        text = joined^
    return text^


def _host_name(n: Int) -> String:
    return "host-" + _number(n)


struct _Stopped(Movable):
    """What the store holds when a server stops: the job tables on a clock, the
    oldest job (one core) queued `WAITED` ago, and the rows of `hosts` hosts
    that said hello to the server before (named `host-000` on), each running
    jobs placed by it."""

    var over: _Over
    var oldest: JobId
    var hosts: Int

    def __init__(out self, hosts: Int, per_host: Int, cpu_millis: UInt64) raises:
        """The store a server leaves."""
        var over = _Over(5_000 * _SECOND)
        var oldest = _queue(over.jobs[], "job-oldest", 1000)
        over.clock.advance_ns(WAITED)
        var before = _Server(_pool(hosts), over)
        var booked = Booked.shape(cpu_millis, GIB, 0, 0, 0)
        for h in range(hosts):
            var host = _host_name(h)
            _ = before.hello(host)
            for j in range(per_host):
                var id = _queue(over.jobs[], "run-" + _number(h) + "-" + _number(j), cpu_millis)
                _ = over.jobs[].place(id, HostId.new(host), booked.copy())
        self.over = over^
        self.hosts = hosts
        self.oldest = oldest^

    def restart(self, gap_ns: UInt64) raises -> _Server:
        """The server started over these tables `gap_ns` after the last one
        stopped."""
        self.over.clock.advance_ns(gap_ns)
        return _Server(_pool(self.hosts), self.over)

    def state(self) raises -> JobState:
        """The state of the oldest job."""
        return _state(self.over.jobs[], self.oldest)


def _same(got: Tuple[Optional[UInt64], Optional[UInt64]], room: UInt64, engine: UInt64) raises:
    assert_true(Bool(got[0]) and Bool(got[1]))
    assert_equal(got[0].value(), room)
    assert_equal(got[1].value(), engine)


def test_the_first_pass_after_a_restart_places_the_oldest_job_where_the_store_shows_room() raises:
    var stopped = _Stopped(200, 8, 10_000)
    var again = stopped.restart(_SECOND)
    assert_true(stopped.state() == JobState.Queued)

    again.tick()

    assert_true(stopped.state() == JobState.Placed)


def test_a_host_of_sub_core_jobs_is_closed_to_a_restarted_server_until_its_first_reading() raises:
    var stopped = _Stopped(1, 100, 500)
    var again = stopped.restart(_SECOND)
    again.tick()
    assert_true(stopped.state() == JobState.Queued)

    var welcome = again.hello("host-000")
    again.tick()
    assert_true(stopped.state() == JobState.Queued, "a hello is no reading")

    stopped.over.clock.advance_ns(5 * _SECOND)
    again.beat("host-000", welcome, reading(1, 40_000, 60 * GIB))
    again.tick()
    assert_true(stopped.state() == JobState.Placed)


def test_a_start_at_100_percent_books_all_a_host_reports() raises:
    var over = _Over(5_000 * _SECOND)
    var server = _Server(_pool_at(1, "memory_schedulable_percent = 100"), over)
    _ = server.hello("host-000")
    _same(server.memory_limits("host-000"), MEMORY, MEMORY)
    var all = _queue_sized(over.jobs[], "job-all", 1000, MEMORY)
    server.tick()
    assert_true(_state(over.jobs[], all) == JobState.Placed)


def test_a_restart_at_100_percent_books_all_of_a_host_whose_row_a_server_at_90_wrote() raises:
    var over = _Over(5_000 * _SECOND)
    var ninety = MemoryPercent.clamped(90).of_bytes(MEMORY)
    var before = _Server(_pool(1), over)
    _ = before.hello("host-000")
    _same(before.memory_limits("host-000"), ninety, ninety)
    _ = before^
    over.clock.advance_ns(_SECOND)
    var again = _Server(_pool_at(1, "memory_schedulable_percent = 100"), over)
    var all = _queue_sized(over.jobs[], "job-all", 1000, MEMORY)
    again.tick()
    _same(again.memory_limits("host-000"), MEMORY, MEMORY)
    assert_true(_state(over.jobs[], all) == JobState.Placed)


def test_a_host_adopted_from_a_row_written_at_90_is_booked_at_100() raises:
    var over = _Over(5_000 * _SECOND)
    var before = _Server(_pool(1), over)
    _ = before.hello("host-000")
    _ = before^
    over.clock.advance_ns(_SECOND)
    var again = _Server(_pool_at(1, "memory_schedulable_percent = 100"), over)
    var desk = CordonDesk[Under, RandomIds, SchedPlacer[ManualClock], SequentialSessions, ManualClock](
        Optional[ArcPointer[Tables]](over.jobs.copy()),
        again.rig.agents.server.registry.copy(),
        again.rig.agents.server.log,
    )
    refresh(desk, HostId.new("host-000"))
    var held = again.rig.agents.server.registry.hosts()
    assert_equal(len(held), 1)
    assert_true(held[0].state == HostState.Live)
    _same(again.memory_limits("host-000"), MEMORY, MEMORY)
    var all = _queue_sized(over.jobs[], "job-all", 1000, MEMORY)
    again.tick()
    assert_true(_state(over.jobs[], all) == JobState.Placed)


def _share_logged(pool: String) raises -> List[String]:
    """The lines the start of a server over the agent pool `pool` logs that say
    the share of each host's memory its placement engine books."""
    var over = _Over(5_000 * _SECOND)
    var server = _Server(pool, over)
    var found = List[String]()
    for line in server.rig.agents.server.log.lines():
        var at = line.find(_SHARE).or_else(-1)
        if at >= 0:
            found.append(String(line[byte=at:]))
    return found^


def _only(got: List[String], want: String) raises:
    assert_equal(len(got), 1)
    assert_equal(got[0], want)


def test_a_start_logs_the_share_the_engine_books() raises:
    _only(
        _share_logged(_pool_at(1, "memory_schedulable_percent = 100")),
        _SHARE + " memory_schedulable_percent=100",
    )
    _only(_share_logged(_pool(1)), _SHARE + " memory_schedulable_percent=90")
    _only(_share_logged(_pool_at(1, "")), _SHARE + " memory_schedulable_percent=100")


def main() raises:
    test_the_first_pass_after_a_restart_places_the_oldest_job_where_the_store_shows_room()
    test_a_host_of_sub_core_jobs_is_closed_to_a_restarted_server_until_its_first_reading()
    test_a_start_at_100_percent_books_all_a_host_reports()
    test_a_restart_at_100_percent_books_all_of_a_host_whose_row_a_server_at_90_wrote()
    test_a_host_adopted_from_a_row_written_at_90_is_booked_at_100()
    test_a_start_logs_the_share_the_engine_books()
    print("test_restart: PASS")
