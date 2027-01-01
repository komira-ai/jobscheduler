# =============================================================================
# testing_rig.mojo: a server with the job tables over a store that can fail a
# commit, hosts registered with or without the `per-job` capability, and the
# job service over the same tables, for the tests of the heartbeat's per-job
# half and of the job pass.
#
# The port of `Rig` and its constructors (`clocked_rig`, `clocked_rig_keeping`,
# `two_clock_rig`) of crates/js-lease-server/src/agent_api_job_rig.rs. Nothing
# waits on time: the registry's and the store's clocks are manual. In a
# `PassRig.clocked` they are one clock a test moves (`PassRig.advance`); in
# `PassRig.two_clocks` the server's clock (the registry's) is another, which
# `server_clock` moves.
#
# Differences from the Rust code:
# - The server is a `PassServer` (job_pass.mojo) with the registry of the pool
#   `burst` of `testing_rows` (four hosts of eight cores and 16 GiB on
#   `x86_64`, no GPU, placed by what the hosts report); the server's hellos and
#   heartbeats go to `beat.mojo` and not through an HTTP route. There is no
#   placement: the placer's engine is not ported, so `tick` is the job pass
#   and the registry's advance, and a heartbeat pokes no placement turn.
# - The pool is not a whole-node pool in a `PassRig.restarted` server (Rust's
#   `whole_over`); a restarted server has its own registry over the tables and
#   the store of the first.
# - A `Duration` is a `UInt64` of nanoseconds; the job service reads of a test
#   are `PassRig.service`.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock
from js_job_service.service import JobService
from js_job_service.submit import SubmitCtx
from js_job_service.testing import Fixed
from js_jobs import (
    AllocationRecord,
    AllocationStep,
    Booked,
    JobId,
    JobRecord,
    JobSpec,
    JobState,
    JobStore,
    NewJob,
    RandomIds,
    Retention,
)
from js_config.numbers import DEFAULT_HISTORY_RETENTION_DAYS
from js_jobs._log import LogSink
from js_jobs._ordered import OrderedMap
from js_jobs_suite.interfere import Interfere
from js_jobs_suite.shared import Shared
from js_registry import Registry, SequentialSessions
from js_registry.credential import Credential
from js_registry.testing import TestPlacer, hello as said_hello
from js_state_conformance import FakeBackend
from js_state import Flaw
from js_store.feed_trim import FeedTrim
from js_types import HostId, TextMap
from js_wire import HeartbeatReply, Hello, Welcome

from .beat import Refused, heartbeat as serve_heartbeat, record_hello, serve_hello
from .history_trim import HistoryTrim
from .job_pass import PassServer
from .limits import JobLimits
from .testing import START_MS, booked_share, placed, spec
from .testing_agent import FakeAgent
from .testing_per_job import spec_once
from .testing_rows import pool_config

comptime Under = Interfere[Shared[FakeBackend.S]]
"""The store under a rig's job tables, which fails the commit it is told to."""

comptime Tables = JobStore[Under, RandomIds]
"""The job tables of a rig."""

comptime Server = PassServer[Under, RandomIds, TestPlacer, SequentialSessions, ManualClock]
"""The server of a rig."""

comptime Service = JobService[Under, RandomIds, Fixed, ManualClock]
"""The job service over a rig's tables."""

comptime POOL = "burst"
"""The pool the hosts of a rig join."""


def who_of(host: String) -> Credential:
    """The credential the registry knows the host `host` by: the one its
    certificate gives."""
    return Credential.of_host_certificate(HostId(_checked=host))


def agent_process(host: String) -> String:
    """The agent process every hello of `host` through a rig names: a host of a
    rig has one agent process, so a hello of a host whose row is live takes the
    host over at once, as the same agent saying hello again does."""
    return "proc-" + host


def hello_of(host: String) -> Hello:
    """The hello of `host` an agent of the pool says: it reports the `per-job`
    capability, on `x86_64`, serving."""
    var said = said_hello(host)
    said.pool = String(POOL)
    var caps = TextMap()
    _ = caps.insert("per-job", "true")
    _ = caps.insert("arch", "x86_64")
    said.capabilities = caps^
    said.agent_process = Optional[String](agent_process(host))
    return said^


struct Session(Copyable, Movable):
    """The epoch and secret a host was given by its last hello."""

    var epoch: UInt64
    """The epoch."""
    var secret: String
    """The session secret."""

    def __init__(out self, epoch: UInt64, var secret: String):
        """A session."""
        self.epoch = epoch
        self.secret = secret^


struct PassRig(Movable):
    """The server under test and the store under it."""

    var server: Server
    """The server."""
    var clock: ManualClock
    """The clock `advance` moves: the store's. In a rig made by `clocked` it is
    also the registry's and the server's."""
    var server_clock: ManualClock
    """The server's clock (the registry's)."""
    var jobs: ArcPointer[Tables]
    """The job tables the server holds."""
    var store: ArcPointer[Under]
    """The store under the job tables, which fails the commit it is told to."""
    var placer: TestPlacer
    """The placer of the server's registry: it holds work on each host a job was
    placed on through the rig, as the engine's book does, so the registry does
    not forget a silent host that holds a job."""
    var sessions: OrderedMap[String, Session]
    """The epoch and session each host was given."""
    var next_seq: Optional[UInt64]
    """The sequence of the rig's last heartbeat: each one the rig sends carries
    the next; none for a rig that plays an agent that sends none."""

    def __init__(
        out self,
        var server: Server,
        var clock: ManualClock,
        var server_clock: ManualClock,
        var jobs: ArcPointer[Tables],
        var store: ArcPointer[Under],
        var placer: TestPlacer,
    ):
        """A rig of its parts."""
        self.placer = placer^
        self.server = server^
        self.clock = clock^
        self.server_clock = server_clock^
        self.jobs = jobs^
        self.store = store^
        self.sessions = OrderedMap[String, Session]()
        self.next_seq = Optional[UInt64](UInt64(0))

    @staticmethod
    def clocked(limits: JobLimits) raises -> Self:
        """A server holding the job tables and its jobs to `limits`, whose
        registry, server and store read one manual clock, at `START_MS` until a
        test moves it (`advance`)."""
        return Self.clocked_keeping(limits, None)

    @staticmethod
    def clocked_keeping(limits: JobLimits, retention: Optional[Retention]) raises -> Self:
        """`clocked`, keeping each ended job for `retention` when given."""
        var clock = ManualClock(START_MS * 1_000_000)
        return Self._over(clock.copy(), clock^, limits, retention)

    @staticmethod
    def two_clocks(limits: JobLimits) raises -> Self:
        """A server holding the job tables and its jobs to `limits`, whose
        store reads a clock of its own: `advance` moves the store's clock and
        `server_clock` is the server's (its registry's too). Both start at
        `START_MS`, and a test sets them apart to show which one a decision
        reads."""
        var store = ManualClock(START_MS * 1_000_000)
        var server = ManualClock(START_MS * 1_000_000)
        return Self._over(store^, server^, limits, None)

    @staticmethod
    def _over(
        var store_clock: ManualClock,
        var server_clock: ManualClock,
        limits: JobLimits,
        retention: Optional[Retention],
    ) raises -> Self:
        """A rig over a fresh store on `store_clock`."""
        var wrapped = Under(Shared[FakeBackend.S](FakeBackend(Flaw.NONE).open(store_clock)))
        var store = ArcPointer[Under](wrapped^)
        var jobs = Tables.new(store.copy(), RandomIds())
        if retention:
            jobs = jobs^.with_retention(retention.value())
        var shared = ArcPointer[Tables](jobs^)
        return Self._serving(shared^, store^, store_clock^, server_clock^, limits)

    @staticmethod
    def restarted(before: PassRig, limits: JobLimits) raises -> Self:
        """A server started again over the job tables, the store and the
        clocks of `before`, with a new registry: its hosts have not said
        hello."""
        return Self._serving(
            before.jobs.copy(),
            before.store.copy(),
            before.clock.copy(),
            before.server_clock.copy(),
            limits,
        )

    @staticmethod
    def _serving(
        var jobs: ArcPointer[Tables],
        var store: ArcPointer[Under],
        var store_clock: ManualClock,
        var server_clock: ManualClock,
        limits: JobLimits,
    ) raises -> Self:
        """A server over `jobs`."""
        var placer = TestPlacer()
        var registry = Registry[TestPlacer, SequentialSessions, ManualClock](
            pool_config(), server_clock.copy(), SequentialSessions(), placer.copy()
        )
        var server = Server(
            jobs.copy(), registry^, server_clock.copy(), limits, LogSink.capturing()
        )
        # Prunes the usage history at the default window on each pass, as a
        # server started without `--history-retention-days` does.
        server.history = Optional[HistoryTrim[Under]](
            HistoryTrim[Under](store.copy(), DEFAULT_HISTORY_RETENTION_DAYS, server.log)
        )
        return Self(server^, store_clock^, server_clock^, jobs^, store^, placer^)

    def unsequenced(mut self):
        """Plays an agent that sends no beat sequence (an agent from before the
        field)."""
        self.next_seq = None

    def with_feed(mut self, keep: UInt64):
        """The server trims the job store's change feed to its newest `keep`
        changes on each tick."""
        self.server.feed = Optional[FeedTrim[Under]](FeedTrim[Under](self.store.copy(), keep))

    def service(self) raises -> Service:
        """The job service over the rig's tables, on the server's clock."""
        return Service(
            self.jobs.copy(),
            self.server_clock.copy(),
            Optional[SubmitCtx[Fixed]](),
        )

    def register(mut self, host: String, per_job: Bool) raises:
        """Registers `host`, whose agent reports the `per-job` capability when
        `per_job`."""
        var caps = TextMap()
        if per_job:
            _ = caps.insert("per-job", "true")
        _ = caps.insert("arch", "x86_64")
        self.register_with(host, caps^)

    def register_bound(mut self, host: String) raises:
        """Registers `host`, whose agent reports the `per-job` and
        `silence-bound` capabilities."""
        var caps = TextMap()
        _ = caps.insert("per-job", "true")
        _ = caps.insert("silence-bound", "true")
        _ = caps.insert("arch", "x86_64")
        self.register_with(host, caps^)

    def register_with(mut self, host: String, var capabilities: TextMap) raises:
        """Registers `host`, whose agent reports `capabilities`, past the
        route: the registry takes its hello, and its row is written."""
        var said = said_hello(host)
        said.pool = String(POOL)
        said.capabilities = capabilities^
        said.agent_process = Optional[String](agent_process(host))
        var welcome = self.server.registry.hello(said, who_of(host))
        var id = HostId.new(host)
        record_hello(self.server, id, said, welcome)
        _ = self.sessions.insert(host.copy(), Session(welcome.epoch, welcome.session.copy()))

    def join(mut self, host: String) raises Refused:
        """Says hello for `host` through the route, as an agent that reports the
        `per-job` capability: judged against the pool's cap over the rows, and
        written as its row.

        Raises `Refused` as the route does."""
        var welcome = self.hello(hello_of(host))
        _ = self.sessions.insert(host.copy(), Session(welcome.epoch, welcome.session.copy()))

    def hello(self, said: Hello) raises Refused -> Welcome:
        """The route's answer to a hello, from the certificate of its host."""
        return serve_hello(self.server, said, who_of(said.host_id))

    def beat(mut self, agent: FakeAgent) raises Refused -> HeartbeatReply:
        """The heartbeat of `agent`'s host, answered by the route."""
        var session = self.sessions.get(agent.host).value().copy()
        var seq = Optional[UInt64]()
        if self.next_seq:
            var next = self.next_seq.value() + 1
            self.next_seq = Optional[UInt64](next)
            seq = Optional[UInt64](next)
        var sent = agent.heartbeat(session.epoch, session.secret, seq)
        return serve_heartbeat(self.server, sent, who_of(agent.host))

    def place(self, id: String, host: String) raises -> JobId:
        """Records the job `id` and places it on `host` with the share of a
        host the tests book."""
        self.placer.hold(HostId(_checked=host))
        return placed(self.jobs[], id, host, spec(None), booked_share())[0].id.copy()

    def place_once(self, id: String, host: String) raises -> JobId:
        """`place` for a job of `spec_once`, which a loss or a start failure of
        the host's cause ends instead of requeueing."""
        self.placer.hold(HostId(_checked=host))
        return placed(self.jobs[], id, host, spec_once(), booked_share())[0].id.copy()

    def queue(self, id: String, var job: JobSpec) raises -> JobId:
        """Records the queued job `id` with `job`."""
        var parsed = JobId.parse(id)
        _ = self.jobs[].insert_queued(
            NewJob(
                id=Optional[JobId](parsed.copy()),
                spec=job^,
                priority=0,
                client=None,
            )
        )
        return parsed^

    def job(self, id: JobId) raises -> JobRecord:
        """The job `id` as the store holds it."""
        return self.jobs[].get_job(id).value().copy()

    def allocation(self, id: JobId) raises -> AllocationRecord:
        """The allocation of the job `id` as the store holds it."""
        return self.jobs[].get_allocation(id).value().copy()

    def states(self, id: JobId) raises -> Tuple[JobState, AllocationStep]:
        """The state of the job `id` and the step of its allocation."""
        return (self.job(id).state, self.allocation(id).step)

    def commits(self) -> UInt64:
        """How many transactions the store has committed."""
        return self.store[].commit_stats().txns

    def advance(self, by_ns: UInt64):
        """Moves the rig's clock by `by_ns`."""
        self.clock.advance_ns(by_ns)

    def advance_server(self, by_ns: UInt64):
        """Moves the server's clock by `by_ns`: in a rig of two clocks, the
        registry's and the server's alone."""
        self.server_clock.advance_ns(by_ns)

    def set_duty_period(mut self, period_ns: UInt64):
        """Sets how long a claim of a duty keeps the other servers off it."""
        self.server.duty_period_ns = period_ns

    def tick(self):
        """The job half of one tick of the server, in its order: the job pass
        and the registry's advance (the pass over the queued jobs waits for the
        placer's engine)."""
        _ = self.server.job_pass()
        self.server.registry.advance()
