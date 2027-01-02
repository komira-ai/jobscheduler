# =============================================================================
# running.mojo: a server that holds the job tables, from the lanes to the end
# of the drain (steps 3 to 8 of `jobs.mojo`'s header).
#
# The port of the second half of `start_held`, of `Running::hold` and
# `Running::shutdown` (crates/js-lease-server/src/server.rs), of `tick_loop`
# (crates/js-lease-server/src/ticker.rs) and of the TLS reload on SIGHUP
# (crates/js-lease-server/src/main.rs, `reload_on_hangup`).
#
# One thread (the caller's) watches the signals and polls the other HTTP
# listeners in turn: `--listen` when it is plain HTTP, `--metrics-listen` and
# `--ready-listen`. The job port is served on a thread of its own
# (`job_thread.mojo`); the agent listener over TLS has its accept thread and
# connection lane (J27), the tick runs on a session thread of the store lane,
# the poller on the Pass lane's thread, and the callbacks on their delivery
# threads.
#
# Differences from the Rust code: komira never clears its SIGHUP flag, so the
# certificate is read again on the first SIGHUP only; the job port's thread
# serves one request at a time, and the plain `--listen` one request at a
# time on the caller's thread, where Rust serves each connection on a task of
# its own; a tick that is still running when the next is due is not doubled
# up (the next waits for it), as Rust's interval ticker skips a missed tick.
# =============================================================================

from std.memory import ArcPointer
from std.pathlib import Path

from async_rt.runtime.fixed_lane import LaneCall
from async_rt.work_stealing.step_io import StepIo
from async_rt.work_stealing.task_cell import StealableTask, TaskStep
from clock import Clock
from http_server.dispatch import RequestDispatcher
from js_agent_service.listener import AgentListener
from http_client import TlsTrust
from js_callback import AddressRule, IpAddr
from js_config.address import SocketAddr
from js_config.config import ServerConfig
from js_config.numbers import LogLevel
from js_config.refusal import StartupError
from js_gateway import Gateway
from js_job_service.grpc import JobGrpc
from js_job_service.service import JobService
from js_job_service.submit import SubmitCtx
from js_jobs import JobStore, RandomIds
from js_jobs._log import LogSink
from js_placer.log import PlaceLog
from js_placer.placer import SchedPlacer
from js_registry import OsSessions, Registry
from js_registry.capacity import StaticCapacity
from js_server.callbacks import Deliverers, KernelDial, SenderSend, SystemLookup, start_callbacks
from js_server.poller import Poller
from js_server.port import JobPort
from .job_routes import GatewayRoutes
from .job_thread import JobThread
from js_server.server import Server
from js_server_metrics import Build, Process, Recorder
from js_server_passes.admission import JobAdmission, PoolAdmit
from js_server_passes.assembly import assemble
from js_server_passes.binding_file import load
from js_server_passes.binding_store import BindingStore
from js_server_passes.cordons import restore_cordons
from js_server_passes.metrics import PassMetrics
from js_server_passes.taints import restore_at_start
from js_server_update_hook.verb import Output
from js_state import Store
from js_store.job_open import Opened, state_path
from js_store.lane import DEFAULT_SESSIONS, StoreWait
from js_store.names import StoreNames
from js_types import ProviderId

from .agent_routes import PlainRoutes, ProgramRoutes, Ticking
from .agents import Agents, Desk, Parts, Place, PollWork, TickCall, tick
from .gate import Gate, Phase
from .log import log
from .plain_port import PlainPort, bind_config, ip_be_of
from .routes import JobMetricsRoutes, ReadyRoutes
from .serve import address_text
from .signals import SignalSource

comptime STEP_US = Int32(5_000)
"""How long one listener waits in one turn of the loop."""

comptime CALLBACK_LIMIT_NS: UInt64 = 10_000_000_000
"""How long one try of a callback may take."""

comptime AGENTS_SUFFIX = ".agents"
"""The file beside the state file that holds the bindings of a server with no
store."""

comptime _NS_PER_MS = UInt64(1_000_000)


struct NoTask(StealableTask):
    """The runtime's task type of the program: the program spawns none (its
    listeners run on lanes and threads of their own), so the runtime's workers
    only ever idle."""

    comptime Output = Int

    def __init__(out self):
        pass

    def step(mut self, mut io: StepIo) -> TaskStep[Int]:
        return TaskStep[Int].done(0)

    def __deinit__(deinit self):
        pass


comptime Lanes[S: Store, C: Clock & Copyable] = Server[NoTask, S, TickCall[S, C], PollWork[S, C]]
"""The lanes of a server over the store `S` on the clock `C`."""

comptime Admit[S: Store, C: Clock & Copyable] = JobAdmission[
    S, RandomIds, StaticCapacity[SchedPlacer[C], OsSessions, C], C, SchedPlacer[C], OsSessions, C
]
"""The admission of a submitted job: the registered hosts (no pool of this
program launches machines)."""

comptime Service[S: Store, C: Clock & Copyable] = JobService[S, RandomIds, Admit[S, C], C]
"""The job service over the store `S`."""

comptime Port[S: Store, C: Clock & Copyable] = JobPort[Gateway[S, RandomIds, Admit[S, C], C], JobGrpc[S, RandomIds, Admit[S, C], C, C], C]
"""The job port over the store `S`."""
comptime JobRoutes[S: Store, C: Clock & Copyable] = GatewayRoutes[S, RandomIds, Admit[S, C], C]
"""The gateway behind the bearer check, as routes of the TLS listener."""
comptime JobTls[S: Store, C: Clock & Copyable] = AgentListener[JobRoutes[S, C], C]
"""The job port over TLS."""
comptime PortThread[S: Store, C: Clock & Copyable] = JobThread[Gateway[S, RandomIds, Admit[S, C], C], JobGrpc[S, RandomIds, Admit[S, C], C, C], C]
"""The job port over the store `S`, on its thread."""

comptime Send = SenderSend[SystemLookup, KernelDial]
"""The callbacks' sender."""


def read_pem(flag: String, path: String) raises StartupError -> String:
    """The text of the PEM file `path`, or a refusal naming `flag`."""
    try:
        return Path(path).read_text()
    except e:
        raise StartupError.new(flag, path + ": " + String(e))


def _flag(value: Bool) -> String:
    """`true` or `false`, as the Rust server's log fields write a flag."""
    if value:
        return String("true")
    return String("false")


def _pid() -> String:
    """This process's id, the first field of `/proc/self/stat`; `0` when it
    cannot be read."""
    try:
        var stat = Path("/proc/self/stat").read_text()
        return String(stat.split(" ")[0])
    except:
        return String("0")


def _refusal(flag: String, reason: String) -> StartupError:
    return StartupError.new(flag, reason)


def open_bindings[
    S: Store, C: Clock & Copyable
](
    config: ServerConfig, names: StoreNames, store: ArcPointer[S], in_store: Bool, clock: C
) raises StartupError -> BindingStore[S, C]:
    """The bindings the server keeps, holding what they held at start
    (`written.bindings`): the rows
    `hosts/binding/` of the store when the job tables are in it, else the file
    `<state file>.agents`. A value that cannot be read refuses the start,
    naming the store's setting or the state file."""
    if in_store:
        try:
            return BindingStore[S, C].in_store(store.copy(), clock.copy())
        except e:
            raise names.refuse(e.message)
    var path = state_path(config.state_file, String(AGENTS_SUFFIX))
    try:
        return BindingStore[S, C](path.copy(), load(path), clock.copy())
    except e:
        raise _refusal(String("--state-file"), e.message)


@fieldwise_init
struct Running[S: Store, C: Clock & Copyable](Movable):
    """A server that holds the job tables, from the end of its start to the
    end of its drain: its lanes, the parts its passes share, its listeners
    and its delivery threads."""

    var gate: Gate
    """The phase `/readyz` answers."""
    var lanes: Lanes[Self.S, Self.C]
    """The J26 lanes."""
    var parts: ArcPointer[Parts[Self.S, Self.C]]
    """What the tick, the poller and the agent routes share."""
    var poller: Poller
    """The placement poller."""
    var polling: Optional[LaneCall[PollWork[Self.S, Self.C]]]
    """The poller, running on the Pass lane until it is told to stop."""
    var ticking: Ticking
    """Whether the tick loop runs (`/healthz`)."""
    var tick_wait: Optional[StoreWait[Self.S, TickCall[Self.S, Self.C]]]
    """The tick running on the store lane, when one runs."""
    var next_tick_ns: UInt64
    """When the next tick is due, on the server's clock."""
    var tick_ns: UInt64
    """The tick's period."""
    var plain: Optional[PlainPort[PlainRoutes[ProgramRoutes[Self.S, Self.C]], Self.C]]
    """`--listen` over plain HTTP, when the server has no certificate."""
    var tls: Optional[AgentListener[ProgramRoutes[Self.S, Self.C], Self.C]]
    """`--listen` over TLS, when the server has a certificate."""
    var job: Optional[PortThread[Self.S, Self.C]]
    """The job port without TLS, served on its thread."""
    var job_tls: Optional[JobTls[Self.S, Self.C]]
    """The job port over TLS (`job_routes.mojo`)."""
    var metrics: Optional[PlainPort[JobMetricsRoutes[Self.S, Self.C], Self.C]]
    """`--metrics-listen`, when given."""
    var ready: Optional[PlainPort[ReadyRoutes, Self.C]]
    """`--ready-listen`, when given."""
    var delivering: Optional[Deliverers[Self.S, RandomIds, Send, Self.C]]
    """The callbacks' delivery threads."""

    def step(mut self) raises:
        """One turn: one poll of each HTTP listener but the job port, which
        its thread serves."""
        if self.plain:
            _ = self.plain.value().step(STEP_US)
        if self.metrics:
            _ = self.metrics.value().step(STEP_US)
        if self.ready:
            _ = self.ready.value().step(STEP_US)

    def tick_if_due(mut self, clock: Self.C) raises:
        """Collects a tick that has finished, and queues the next on the
        store lane once it is due. A tick still running when the next is due
        puts the next off until it ends."""
        if self.tick_wait:
            if not self.tick_wait.value().answered():
                return
            var done = self.tick_wait.take()
            _ = done.wait()
        var now = clock.now_ns()
        if now < self.next_tick_ns:
            return
        self.next_tick_ns = now + self.tick_ns
        self.tick_wait = Optional[StoreWait[Self.S, TickCall[Self.S, Self.C]]](
            self.lanes.store.submit(TickCall[Self.S, Self.C](self.parts))
        )

    def end_ticks(mut self) raises:
        """Waits for the tick that runs, and stops the tick loop: `/healthz`
        answers 503 from now on."""
        if self.tick_wait:
            var done = self.tick_wait.take()
            _ = done.wait()
        self.ticking.stopped()

    def reload[E: Output](mut self, config: ServerConfig, mut err: E):
        """Reads the certificate and key again and serves them from the next
        handshake; a file that cannot be read, or a pair the TLS setup
        refuses, leaves the previous pair in use."""
        var floor = config.log_level
        if not self.tls:
            log(err, floor, LogLevel.Warn, "--tls-cert: the server was started without TLS, so there is nothing to reload")
            return
        var files = config.tls.value().copy()
        try:
            var cert = read_pem(String("--tls-cert"), files.cert)
            var key = read_pem(String("--tls-key"), files.key)
            self.tls.value().reload(cert, key)
            log(err, floor, LogLevel.Info, "tls reloaded: the renewed certificate is served from the next handshake")
        except e:
            log(
                err,
                floor,
                LogLevel.Error,
                "tls reload refused: the previous certificate and key stay in use err=" + String(e),
            )

    def drain[E: Output](mut self, config: ServerConfig, clock: Self.C, mut err: E) raises:
        """The drain (step 8 of `jobs.mojo`'s header)."""
        var floor = config.log_level
        self.gate.set(Phase.Draining)
        log(err, floor, LogLevel.Info, "draining: the readiness route answers 503 until the process exits")
        self.parts[].place.begin_drain()
        var hold = config.limits.drain_hold_ms * _NS_PER_MS
        var begun = clock.now_ns()
        while clock.now_ns() - begun < hold:
            self.step()
            self.tick_if_due(clock)
        # A job port whose thread failed is still drained by it; its error
        # is raised once the rest of the drain is done.
        var failure = Optional[String]()
        if self.job:
            try:
                self.job.value().stop()
            except e:
                failure = String(e)
        if self.job_tls:
            self.job_tls.value().stop()
        if self.plain:
            _ = self.plain.value().drain(clock, STEP_US)
        if self.tls:
            self.tls.value().stop()
        self.end_ticks()
        self.poller.stop()
        if self.polling:
            var call = self.polling.take()
            _ = call.wait(clock)
        if self.delivering:
            _ = self.delivering.take().stop()
        tick(self.parts)
        if self.metrics:
            _ = self.metrics.value().drain(clock, STEP_US)
        if self.ready:
            _ = self.ready.value().drain(clock, STEP_US)
        _ = self.lanes.drain(clock)
        if failure:
            raise Error(failure.value())


def _bound_plain[
    D: RequestDispatcher, C: Clock & Copyable
](flag: String, addr: SocketAddr, config: ServerConfig, var dispatcher: D, clock: C) raises StartupError -> PlainPort[D, C]:
    """The plain listener of `flag` on `addr`, or the refusal naming the flag."""
    try:
        return PlainPort[D, C](addr, config.limits, dispatcher^, clock.copy())
    except e:
        raise StartupError.new(flag, String(e))


def _plain_port[D: RequestDispatcher, C: Clock](port: PlainPort[D, C]) -> UInt16:
    try:
        return port.local_port()
    except:
        return UInt16(0)


def start_running[
    S: Store, C: Clock & Copyable, O: Output, E: Output
](
    config: ServerConfig,
    version: String,
    clock: C,
    var opened: Opened[S, RandomIds],
    in_store: Bool,
    names: StoreNames,
    var gate: Gate,
    var ready: Optional[PlainPort[ReadyRoutes, C]],
    mut out: O,
    mut err: E,
) raises StartupError -> Running[S, C]:
    """Steps 3 to 6 of `jobs.mojo`'s header, over the job tables `opened`
    (kept in the state store when `in_store`). Raises the refusal of the
    start, naming its flag."""
    var floor = config.log_level
    var sink = LogSink()
    var setup = config.agents.copy()
    var recorder = Recorder()
    # 3. The lanes, over the store the job tables are in.
    var lanes: Lanes[S, C]
    try:
        lanes = Lanes[S, C].over_shared(config.limits, opened.store.copy(), DEFAULT_SESSIONS, Optional[Int]())
    except e:
        raise StartupError.new(String("--listen"), String(e))
    log(err, floor, LogLevel.Info, lanes.start_line(version))
    # 4. The agent side.
    var assembled = Optional[Place[S, C]]()
    try:
        assembled = Optional[Place[S, C]](
            assemble[S, RandomIds, OsSessions, C](
                setup,
                opened.jobs.copy(),
                clock.copy(),
                OsSessions(),
                Optional[List[ProviderId]](),
                PassMetrics.serving(recorder),
                sink,
                PlaceLog(),
            )
        )
    except e:
        raise StartupError.new(String("--agent-pool-config"), String(e))
    var place = assembled.take()
    var registry = place.server.registry.copy()
    var keeper = open_bindings[S, C](config, names, opened.store.copy(), in_store, clock)
    var held = keeper.written.bindings.copy()
    try:
        restore_at_start(keeper, registry, opened.jobs[], held^, sink)
    except e:
        if in_store:
            raise names.refuse(String(e))
        raise StartupError.new(String("--state-file"), String(e))
    restore_cordons(opened.jobs[], registry, setup.jobs.value().flag)
    var desk = Desk[S, C](Optional[ArcPointer[JobStore[S, RandomIds]]](opened.jobs.copy()), registry.copy(), sink)
    var parts = ArcPointer[Parts[S, C]](Parts[S, C](place^, keeper^, desk^, sink))
    var poller = Poller()
    var ticking = Ticking()
    var routes = ProgramRoutes[S, C](parts, setup.hello_limit, clock.copy(), poller, ticking)
    # 5. The listeners.
    var plain = Optional[PlainPort[PlainRoutes[ProgramRoutes[S, C]], C]]()
    var tls = Optional[AgentListener[ProgramRoutes[S, C], C]]()
    var listen_port = UInt16(0)
    if config.tls:
        var files = config.tls.value().copy()
        var cert = read_pem(String("--tls-cert"), files.cert)
        var key = read_pem(String("--tls-key"), files.key)
        try:
            var ip_be = ip_be_of(config.listen)
            var listener = AgentListener[ProgramRoutes[S, C], C].start(
                routes,
                lanes.requests,
                config.limits,
                clock.copy(),
                ip_be,
                config.listen.port(),
                cert,
                key,
                config.agent_client_ca.value(),
            )
            listen_port = listener.port()
            tls = Optional[AgentListener[ProgramRoutes[S, C], C]](listener^)
        except e:
            raise StartupError.new(config.listen_flag, String(e))
    else:
        var port = _bound_plain(config.listen_flag, config.listen, config, PlainRoutes[ProgramRoutes[S, C]](routes), clock)
        listen_port = _plain_port(port)
        plain = Optional[PlainPort[PlainRoutes[ProgramRoutes[S, C]], C]](port^)
    var listen_text = address_text(config.listen, listen_port)
    var service = _service[S, C](config, opened.jobs, registry, clock, sink)
    var job_addr = config.job_listen.value().copy()
    var job_flag = setup.jobs.value().flag.copy()
    # The job port: over TLS the listener of `job_routes.mojo`, else the
    # komira server with the gateway and gRPC (the reason is that module's
    # header).
    var job = Optional[Port[S, C]]()
    var job_tls = Optional[JobTls[S, C]]()
    var job_port = UInt16(0)
    if config.tls:
        var files = config.tls.value().copy()
        var cert = read_pem(String("--tls-cert"), files.cert)
        var key = read_pem(String("--tls-key"), files.key)
        try:
            var listener = JobTls[S, C].start(
                JobRoutes[S, C](service, config.clients),
                lanes.requests,
                config.limits,
                clock.copy(),
                ip_be_of(job_addr),
                job_addr.port(),
                cert,
                key,
                None,
            )
            job_port = listener.port()
            job_tls = Optional[JobTls[S, C]](listener^)
        except e:
            raise StartupError.new(job_flag, String(e))
    else:
        try:
            var bound = bind_config(job_addr, config.limits)
            var port = Port[S, C](
                config.limits,
                bound,
                config.clients.copy(),
                Gateway[S, RandomIds, Admit[S, C], C](service),
                JobGrpc[S, RandomIds, Admit[S, C], C, C](service, config.clients.copy(), clock.copy()),
                clock.copy(),
                lanes.requests,
            )
            job_port = port.local_port()
            job = Optional[Port[S, C]](port^)
        except e:
            raise StartupError.new(job_flag, String(e))
    var served_tls = Bool(job_tls)
    var job_text = address_text(job_addr, job_port)
    var metrics = Optional[PlainPort[JobMetricsRoutes[S, C], C]]()
    if config.metrics_listen:
        var addr = config.metrics_listen.value().copy()
        var routes_m = JobMetricsRoutes[S, C](
            addr, parts, recorder, Process.start(String("/proc")), Build(version.copy(), String("unknown"))
        )
        var port = _bound_plain("--metrics-listen", addr, config, routes_m^, clock)
        log(err, floor, LogLevel.Info, "serving the metrics addr=" + address_text(addr, _plain_port(port)))
        metrics = Optional[PlainPort[JobMetricsRoutes[S, C], C]](port^)
    # The callbacks' delivery threads, once every address the server
    # listens on is known to the rule.
    var listening = List[IpAddr]()
    for one in [config.listen.ip_text(), job_addr.ip_text()]:
        var parsed = IpAddr.parse(one)
        if parsed:
            listening.append(parsed.value().copy())
    var rule = AddressRule.default()
    var resolver = SystemLookup()
    var delivering = Optional[Deliverers[S, RandomIds, Send, C]]()
    try:
        delivering = start_callbacks[SystemLookup, S, RandomIds, Send, C](
            rule,
            listening,
            Optional[List[String]](),
            resolver,
            Optional[ArcPointer[JobStore[S, RandomIds]]](opened.jobs.copy()),
            Send(CALLBACK_LIMIT_NS, rule.copy(), SystemLookup(), TlsTrust.bundled(), KernelDial()),
            listen_text + "/" + _pid(),
            clock.copy(),
        )
    except e:
        raise StartupError.new(job_flag, String(e))
    var hosts = len(registry.hosts())
    log(
        err,
        floor,
        LogLevel.Info,
        "listening addr=" + listen_text + " hosts=" + String(hosts) + " tls=" + _flag(Bool(tls)),
    )
    log(err, floor, LogLevel.Info, "listening for the job service addr=" + job_text + " tls=" + _flag(served_tls))
    if served_tls:
        log(
            err,
            floor,
            LogLevel.Warn,
            "the job port over TLS serves the gateway (HTTP/1.1) only: gRPC is served on a job port without TLS",
        )
    # 6. The poller on the Pass lane, then ready.
    var polling = Optional[LaneCall[PollWork[S, C]]]()
    var sent = lanes.placement.submit(
        PollWork[S, C](poller, Optional[Agents[S, C]](Agents[S, C](parts)), clock.copy()), UInt64.MAX
    )
    if not sent.accepted():
        raise StartupError.new(config.listen_flag, String("the placement poller could not be started on the Pass lane"))
    try:
        polling = Optional[LaneCall[PollWork[S, C]]](sent.take_call())
    except e:
        raise StartupError.new(config.listen_flag, String(e))
    var serving = Optional[PortThread[S, C]]()
    if job:
        try:
            serving = Optional[PortThread[S, C]](PortThread[S, C](job.take(), clock, STEP_US))
        except e:
            raise StartupError.new(job_flag, String(e))
    gate.set(Phase.Ready)
    out.put("listening on " + listen_text + "\n")
    return Running[S, C](
        gate=gate^,
        lanes=lanes^,
        parts=parts.copy(),
        poller=poller.copy(),
        polling=polling^,
        ticking=ticking.copy(),
        tick_wait=Optional[StoreWait[S, TickCall[S, C]]](),
        next_tick_ns=clock.now_ns() + config.tick_ms * _NS_PER_MS,
        tick_ns=config.tick_ms * _NS_PER_MS,
        plain=plain^,
        tls=tls^,
        job=serving^,
        job_tls=job_tls^,
        metrics=metrics^,
        ready=ready^,
        delivering=delivering^,
    )


def _service[
    S: Store, C: Clock & Copyable
](
    config: ServerConfig,
    jobs: ArcPointer[JobStore[S, RandomIds]],
    registry: Registry[SchedPlacer[C], OsSessions, C],
    clock: C,
    sink: LogSink,
) -> ArcPointer[Service[S, C]]:
    """The job service over `jobs`: submits admitted by the registered hosts
    (`JobAdmission`, with no launching provider), jobs up to the wall ceiling
    `--max-job-wall`, the classes of the configured clients."""
    var admit = Admit[S, C](
        PoolAdmit[StaticCapacity[SchedPlacer[C], OsSessions, C], C](), registry.copy(), jobs.copy(), sink
    )
    var ctx = SubmitCtx[Admit[S, C]](config.max_job_wall_ms * _NS_PER_MS, admit^).classing(config.clients.copy())
    var service = Service[S, C](jobs.copy(), clock.copy(), Optional[SubmitCtx[Admit[S, C]]](ctx^))
    return ArcPointer[Service[S, C]](service^)


def run_server[
    S: Store, C: Clock & Copyable, G: SignalSource, O: Output, E: Output
](
    config: ServerConfig,
    version: String,
    clock: C,
    var opened: Opened[S, RandomIds],
    in_store: Bool,
    names: StoreNames,
    var gate: Gate,
    var ready: Optional[PlainPort[ReadyRoutes, C]],
    mut signals: G,
    mut out: O,
    mut err: E,
) -> Int:
    """Starts the server over `opened` and serves it until a stop is
    signalled, then drains it. Returns 0 after the drain, 2 for a refusal of
    the start, 1 when serving fails."""
    var running: Running[S, C]
    try:
        running = start_running[S, C](config, version, clock, opened^, in_store, names, gate^, ready^, out, err)
    except refused:
        err.put("js-lease-server: " + String(refused) + "\n")
        return 2
    var hung_up = False
    try:
        while not signals.stop_requested():
            running.step()
            running.tick_if_due(clock)
            if signals.hangup_seen() and not hung_up:
                hung_up = True
                running.reload(config, err)
    except failure:
        # Serving failed: the drain still stops the threads the server
        # started, and the exit says it failed.
        err.put("js-lease-server: " + String(failure) + "\n")
        try:
            running.drain(config, clock, err)
        except also:
            err.put("js-lease-server: " + String(also) + "\n")
        return 1
    try:
        running.drain(config, clock, err)
    except failure:
        err.put("js-lease-server: " + String(failure) + "\n")
        return 1
    return 0
