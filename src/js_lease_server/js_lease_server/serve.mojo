# =============================================================================
# serve.mojo: the listeners of the program and the loop that serves them.
#
# The port of the start and the stop of crates/js-lease-server/src/server.rs and
# program.rs, for the listeners this program has:
#
#   * `--ready-listen`: bound first, and `ready on <addr>` written to standard
#     output at once, as the Rust server does before it opens its store;
#   * `--listen`: plain HTTP, `GET /healthz`;
#   * `--metrics-listen`: `GET /metrics`;
#   * once every listener is bound the gate is ready and `listening on <addr>`
#     (the `--listen` address with the kernel's port for `:0`) is written to
#     standard output.
#
# Each listener logs `INFO serving <what> addr=<addr>` before those lines.
#
# The stop (SIGTERM or SIGINT): the gate says `draining`, the listeners keep
# serving for `--drain-hold`, then each one drains (the readiness route last) and
# the program returns 0.
#
# Differences from the Rust code: one thread steps every listener, a poll of a few
# milliseconds each (komira's server is a poll loop, not a task per connection);
# there is no tick loop, no store and no job port (see refuse.mojo).
# =============================================================================

from clock import Clock, MonotonicClock

from js_config.address import SocketAddr
from js_config.config import Limits, ServerConfig
from js_config.numbers import LogLevel
from http_server.dispatch import RequestDispatcher
from js_config.refusal import StartupError
from js_registry import HostView
from js_server_metrics import Build, Process, Recorder
from js_server_update_hook.verb import Output

from .gate import Gate, Phase
from .log import log
from .plain_port import PlainPort
from .routes import ListenRoutes, MetricsRoutes, ReadyRoutes
from .signals import SignalSource

comptime STEP_US = Int32(5_000)
"""How long one listener waits in one turn of the loop."""

comptime _NS_PER_MS = UInt64(1_000_000)


def address_text(addr: SocketAddr, port: UInt16) -> String:
    """`ip:port` of `addr` with `port` (the kernel's, for a port 0)."""
    return addr.ip_text() + ":" + String(Int(port))


struct Listeners[C: Clock & Copyable](Movable):
    """The listeners of a running server and the gate its readiness route reads."""

    var gate: Gate
    """The phase `/readyz` answers."""
    var listen: PlainPort[ListenRoutes, Self.C]
    """`--listen`."""
    var ready: Optional[PlainPort[ReadyRoutes, Self.C]]
    """`--ready-listen`, when given."""
    var metrics: Optional[PlainPort[MetricsRoutes, Self.C]]
    """`--metrics-listen`, when given."""
    var listen_address: String
    """The address `--listen` is bound to, with its port."""

    def __init__(out self, var gate: Gate, var listen: PlainPort[ListenRoutes, Self.C], listen_address: String):
        self.gate = gate^
        self.listen = listen^
        self.ready = None
        self.metrics = None
        self.listen_address = listen_address.copy()

    def step(mut self) raises:
        """One turn: one poll of each listener."""
        _ = self.listen.step(STEP_US)
        if self.metrics:
            _ = self.metrics.value().step(STEP_US)
        if self.ready:
            _ = self.ready.value().step(STEP_US)

    def drain(mut self, clock: Self.C) raises:
        """Moves the gate to draining and drains every listener, the readiness
        route last."""
        self.gate.set(Phase.Draining)
        _ = self.listen.drain(clock, STEP_US)
        if self.metrics:
            _ = self.metrics.value().drain(clock, STEP_US)
        if self.ready:
            _ = self.ready.value().drain(clock, STEP_US)


def _bound[
    D: RequestDispatcher, C: Clock & Copyable
](flag: String, addr: SocketAddr, limits: Limits, var dispatcher: D, clock: C) raises StartupError -> PlainPort[D, C]:
    """The listener of `flag` on `addr`, or the refusal naming the flag."""
    try:
        return PlainPort[D, C](addr, limits, dispatcher^, clock.copy())
    except e:
        raise StartupError.new(flag, String(e))


def start[
    C: Clock & Copyable, O: Output, E: Output
](
    config: ServerConfig,
    version: String,
    clock: C,
    mut out: O,
    mut err: E,
) raises StartupError -> Listeners[C]:
    """Binds the listeners `config` names, writes their lines, moves the gate
    to ready and writes `listening on <addr>`. A listener that cannot be bound
    is refused naming its flag."""
    var floor = config.log_level
    var gate = Gate(Phase.Starting)
    var ready = Optional[PlainPort[ReadyRoutes, C]]()
    if config.ready_listen:
        var addr = config.ready_listen.value().copy()
        var port = _bound[ReadyRoutes, C]("--ready-listen", addr, config.limits, ReadyRoutes(gate), clock)
        var text = address_text(addr, _port_of(port))
        log(err, floor, LogLevel.Info, "serving the readiness route addr=" + text)
        out.put("ready on " + text + "\n")
        ready = Optional[PlainPort[ReadyRoutes, C]](port^)
    var listen = _bound[ListenRoutes, C](config.listen_flag, config.listen, config.limits, ListenRoutes(), clock)
    var listen_text = address_text(config.listen, _port_of(listen))
    log(err, floor, LogLevel.Info, "serving the health route addr=" + listen_text)
    var listeners = Listeners[C](gate^, listen^, listen_text)
    if config.metrics_listen:
        var addr = config.metrics_listen.value().copy()
        var routes = MetricsRoutes(addr, Recorder(), Process.start(String("/proc")), Build(version.copy(), String("unknown")))
        var port = _bound[MetricsRoutes, C]("--metrics-listen", addr, config.limits, routes^, clock)
        log(err, floor, LogLevel.Info, "serving the metrics addr=" + address_text(addr, _port_of(port)))
        listeners.metrics = Optional[PlainPort[MetricsRoutes, C]](port^)
    listeners.ready = ready^
    listeners.gate.set(Phase.Ready)
    out.put("listening on " + listen_text + "\n")
    return listeners^


def _port_of[D: RequestDispatcher, C: Clock](port: PlainPort[D, C]) -> UInt16:
    try:
        return port.local_port()
    except:
        return UInt16(0)


def serve[
    C: Clock & Copyable, G: SignalSource, O: Output, E: Output
](
    config: ServerConfig,
    version: String,
    clock: C,
    mut signals: G,
    mut out: O,
    mut err: E,
) -> Int:
    """Serves until a stop is signalled: returns 0 after the drain, 2 when a
    listener cannot be bound (the refusal is written to `err`), 1 when the
    loop fails."""
    var floor = config.log_level
    var listeners: Listeners[C]
    try:
        listeners = start(config, version, clock.copy(), out, err)
    except refused:
        err.put("js-lease-server: " + String(refused) + "\n")
        return 2
    var hung_up = False
    try:
        while not signals.stop_requested():
            listeners.step()
            if signals.hangup_seen() and not hung_up:
                hung_up = True
                log(err, floor, LogLevel.Warn, "--tls-cert: the server was started without TLS, so there is nothing to reload")
        var hold = config.limits.drain_hold_ms * _NS_PER_MS
        var begun = clock.now_ns()
        listeners.gate.set(Phase.Draining)
        while clock.now_ns() - begun < hold:
            listeners.step()
        listeners.drain(clock)
    except failure:
        err.put("js-lease-server: " + String(failure) + "\n")
        return 1
    return 0
