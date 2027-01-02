# =============================================================================
# jobs.mojo: the start of a server that holds the job tables, and its loop
# until the drain.
#
# The port of `start_held` and `Running::hold`/`shutdown` of
# crates/js-lease-server/src/server.rs, `tick_loop` of
# crates/js-lease-server/src/ticker.rs and `poll_loop` of
# crates/js-lease-server/src/poller.rs, for a server started with
# `--job-listen` (or `server.job_listen`):
#
#   1. The readiness listener first (`ready on <addr>`), the gate `starting`.
#   2. The store (`--store`: Postgres, or SQLite with `--allow-sqlite-store`),
#      then the job tables in it (`open_kept`); with no store the job tables
#      are the SQLite file `<state file>.jobs` beside the state file
#      (`open_beside`).
#   3. The lanes of J26 over the store (`Server`): the runtime's workers, the
#      store lane of one thread per session, the Listen and Pass lanes. The
#      start line names their sizes.
#   4. The agent side (`js_server_passes.assembly.assemble`): the registry of
#      the configured pools, the placer and the pass over the queued jobs; the
#      bindings the server keeps (`hosts/binding/` of the store, or the
#      `.agents` file beside the state file), put back with the taints and
#      cordons they carry (`restore_at_start`, `restore_cordons`).
#   5. The listeners: `--listen` (the agent routes over TLS when the server
#      has a certificate, else plain HTTP, where the agent routes answer 401
#      `host-certificate-required`), the job port (the gateway behind the
#      bearer check, and gRPC over HTTP/2 with prior knowledge) and
#      `--metrics-listen`. Then the callbacks' delivery threads.
#   6. The poller on the Pass lane, the gate `ready`, `listening on <addr>`.
#   7. The loop: each HTTP listener polled in turn, a tick on the store lane
#      every `--tick`, a TLS reload on SIGHUP, until a stop is signalled.
#   8. The drain: the gate `draining` and the pass stopped; the listeners
#      keep serving for `--drain-hold`; then the job port and `--listen` are
#      drained (running requests finish, up to `--drain-timeout`), the
#      agent listener stopped, the tick loop stopped (`/healthz` 503), the
#      poller and the callbacks stopped, a last tick run, and the readiness
#      listener drained last.
#
# Differences from the Rust code: see the package README ("What is not
# ported"); every one of them is refused by name before the start
# (`refuse.mojo`) or said there.
# =============================================================================

from clock import Clock
from js_config.config import ServerConfig
from js_config.numbers import LogLevel
from js_config.refusal import StartupError
from js_jobs import RandomIds
from js_jobs._log import LogSink
from js_jobs.result import Retention
from js_server_update_hook.verb import Output
from js_state.postgres.store import PostgresStore
from js_state.sqlite.store import SqliteStore
from js_store.job_open import JobStoreSetup, open_beside, open_kept
from js_store.names import StoreNames
from js_store.server_store import open_postgres, open_sqlite

from .gate import Gate, Phase
from .log import log
from .plain_port import PlainPort
from .routes import ReadyRoutes
from .running import run_server
from .serve import address_text
from .signals import SignalSource

comptime _NS_PER_MS = UInt64(1_000_000)


def job_setup(config: ServerConfig) raises StartupError -> JobStoreSetup:
    """The job store's setup of `config`: its flag and windows. Raises a
    refusal naming the flag for a window `Retention` refuses."""
    var given = config.agents.jobs.value().copy()
    try:
        return JobStoreSetup(
            given.flag.copy(),
            Retention.new(given.retention_ms * _NS_PER_MS),
            given.feed_retention,
            Retention.new(given.allocation_retention_ms * _NS_PER_MS),
        )
    except e:
        raise StartupError.new(given.flag, String(e))


def store_names(config: ServerConfig) -> StoreNames:
    """The names the store's refusals use: the flags, or the file's keys."""
    return StoreNames(config.listen_flag.startswith("--"))


def ready_port[
    C: Clock & Copyable, O: Output, E: Output
](config: ServerConfig, gate: Gate, clock: C, mut out: O, mut err: E) raises StartupError -> Optional[PlainPort[ReadyRoutes, C]]:
    """The readiness listener, bound before anything else is done, with its
    lines (`serving the readiness route`, `ready on <addr>`); none without
    `--ready-listen`."""
    if not config.ready_listen:
        return None
    var addr = config.ready_listen.value().copy()
    var port: PlainPort[ReadyRoutes, C]
    try:
        port = PlainPort[ReadyRoutes, C](addr, config.limits, ReadyRoutes(gate), clock.copy())
    except e:
        raise StartupError.new(String("--ready-listen"), String(e))
    var bound = UInt16(0)
    try:
        bound = port.local_port()
    except:
        pass
    var text = address_text(addr, bound)
    log(err, config.log_level, LogLevel.Info, "serving the readiness route addr=" + text)
    out.put("ready on " + text + "\n")
    return Optional[PlainPort[ReadyRoutes, C]](port^)


def serve_with_jobs[
    C: Clock & Copyable, G: SignalSource, O: Output, E: Output
](
    config: ServerConfig,
    version: String,
    clock: C,
    mut signals: G,
    mut out: O,
    mut err: E,
) -> Int:
    """The readiness listener, then the store and the job tables `config`
    names, then the server over them until a stop is signalled (see the
    module header). Returns 0 after the drain, 2 for a refusal of the start
    (written to `err`), 1 when serving fails."""
    var sink = LogSink()
    var names = store_names(config)
    var gate = Gate(Phase.Starting)
    try:
        var ready = ready_port(config, gate, clock, out, err)
        var setup = job_setup(config)
        if config.store:
            var setting = config.store.value().copy()
            if setting.postgres:
                var shared = open_postgres[C](setting.postgres.value(), names, Optional[C](clock.copy()), False, sink)
                var tables = open_kept(shared.store(), RandomIds(), setup, sink)
                return run_server[PostgresStore[C]](
                    config, version, clock, tables^, True, names, gate^, ready^, signals, out, err
                )
            var locked = open_sqlite[C](setting.sqlite_path, names, clock.copy(), sink)
            var kept = open_kept(locked.store(), RandomIds(), setup, sink)
            return run_server[SqliteStore[C]](config, version, clock, kept^, True, names, gate^, ready^, signals, out, err)
        var beside = open_beside[C, RandomIds](config.state_file, clock.copy(), RandomIds(), setup, sink)
        return run_server[SqliteStore[C]](config, version, clock, beside^, False, names, gate^, ready^, signals, out, err)
    except refused:
        err.put("js-lease-server: " + String(refused) + "\n")
        return 2
