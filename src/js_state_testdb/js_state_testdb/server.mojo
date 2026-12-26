# =============================================================================
# server.mojo: a Postgres server of its own for one test program.
#
# A farm action has no database server, so a test that needs one starts its
# own: the pinned PostgreSQL build the BUCK file unpacks (`:postgres`), staged
# into the test's directory as `postgres/` (`test_data`). `TestServer.start`
# makes a cluster in a fresh temporary directory, with one role, `postgres`,
# whose password is a throwaway made here, and SCRAM-SHA-256 the only way in
# (komira's client authenticates with SCRAM alone). The server listens on
# 127.0.0.1 only, at a port the kernel chose free a moment before, and on no
# Unix socket (a farm action's temporary directory is too deep for a socket
# path). It runs without fsync (nothing outlives the test) and with
# `synchronous_commit` left at its default, `on`, which the store requires.
#
# Waits are on conditions and bounded by a count: the start waits until the
# eighth line of `postmaster.pid` says `ready` (what `pg_ctl -w` waits for),
# and the stop waits until the server has exited. No assertion depends on how
# long either took.
#
# The server is stopped (SIGINT, the fast shutdown; SIGKILL when it has not
# gone after the stop's bound, without a further wait) when the `TestServer` is
# destroyed.
#
# The cluster's directory is made with `mkdtemp`, under the temporary
# directory of the test run, which the test runner removes with the action;
# the server leaves it in place. A start where the server is not ready (it
# exited, or said nothing within the bound) stops it and picks another port,
# at most `_PORT_TRIES` times: that is the race between picking a free port
# and the server's bind, not a test run again, and it never turns a failing
# test into a pass.
# =============================================================================

from std.os.path import realpath
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.time import sleep

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from async_rt.runtime.tcp_stream import TcpListener
from db_postgres.wire.connection import PgConnection
from db_postgres.wire.pg_config import PgConfig, PgTlsMode
from supervisor import ChildSpec, DetachedChild, SIGINT, run_with_timeout, spawn_detached
from supervisor.proc_ffi import proc_kill

# Where the BUCK file stages the unpacked PostgreSQL, from the test's current
# directory.
comptime POSTGRES_DIR = "postgres"

# The role every test connects as, and its throwaway password (the cluster
# lives in a temporary directory for one test program, on loopback only).
comptime USER = "postgres"
comptime PASSWORD = "js-test-throwaway"

# How long `initdb` may run, in milliseconds, and how much of each of its
# streams is kept for a failure's message.
comptime _INITDB_LIMIT_MS = 300_000
comptime _OUTPUT_CAP = 16_384

# The start waits at most this many slices of `_SLICE_S` seconds for the
# server to say `ready`; the stop waits as many for it to exit.
comptime _SLICES = 3000
comptime _SLICE_S = 0.1

# How many times the start picks another port when the server could not
# take the one it was given (another program took it between the pick and
# the server's bind).
comptime _PORT_TRIES = 8


struct TestServer(Movable):
    """A running Postgres for one test program, stopped when destroyed.

    `port` is where it listens on 127.0.0.1; every database on it takes
    `USER` with `PASSWORD`."""

    # The port the server listens on (127.0.0.1).
    var port: UInt16
    # The cluster's directory (data/ and log/ below it).
    var dir: String
    var _child: DetachedChild
    var _stopped: Bool

    def __init__(
        out self, port: UInt16, var dir: String, child: DetachedChild
    ):
        self.port = port
        self.dir = dir^
        self._child = child
        self._stopped = False

    @staticmethod
    def start() raises -> TestServer:
        """`start_in(POSTGRES_DIR)`: the server of the PostgreSQL the BUCK
        file stages into the test's directory."""
        return TestServer.start_in(POSTGRES_DIR)

    @staticmethod
    def start_in(postgres_dir: String) raises -> TestServer:
        """Makes a cluster in a new temporary directory with the PostgreSQL
        at `postgres_dir` (relative to the current directory, or absolute),
        starts it, and returns once it takes connections. Raises with what
        failed: the server program missing, `initdb` failing (its output), or
        the server failing to start (its log)."""
        var root = postgres_dir
        if not postgres_dir.startswith("/"):
            root = realpath(".") + "/" + postgres_dir
        var bin = root + "/bin"
        if not Path(bin + "/postgres").exists():
            raise Error(
                "the test server needs PostgreSQL at "
                + postgres_dir
                + " (test_data stages it); "
                + bin
                + "/postgres is not there"
            )
        var dir = mkdtemp()
        var data = dir + "/data"
        var pwfile = dir + "/password"
        Path(pwfile).write_text(PASSWORD)
        _initdb(bin, data, pwfile)
        var log_dir = dir + "/log"
        var last = String()
        for _ in range(_PORT_TRIES):
            var port = _free_port()
            var child = _spawn_server(bin, data, log_dir, port)
            if _wait_ready(child, data):
                return TestServer(port, dir^, child)
            _stop(child)  # cov: unreachable the pinned PostgreSQL is ready on a port the kernel just freed
            last = Path(log_dir + "/postgres.log").read_text() if Path(log_dir + "/postgres.log").exists() else String("(no log written)")  # cov: unreachable the pinned PostgreSQL is ready on a port the kernel just freed
        raise Error("the test server was not ready on " + String(_PORT_TRIES) + " ports; its last log:\n" + last)  # cov: unreachable the pinned PostgreSQL is ready on a port the kernel just freed

    def config_url(self, database: String) -> String:
        """The `postgres://` URL of `database` on this server, as `USER` with
        `PASSWORD`, without TLS (the server has none)."""
        return (
            String("postgres://")
            + USER
            + ":"
            + PASSWORD
            + "@127.0.0.1:"
            + String(Int(self.port))
            + "/"
            + database
            + "?sslmode=disable"
        )

    def config(self, var database: String) -> PgConfig:
        """A komira client configuration of `database` on this server, as
        `USER` with `PASSWORD`, without TLS."""
        var config = PgConfig(
            String("127.0.0.1"), self.port, USER, PASSWORD, database^
        )
        config.tls = PgTlsMode.disable()
        return config^

    def create_database(self, name: String) raises:
        """Creates the empty database `name` (a lower-case identifier the
        caller makes unique on this server)."""
        self.execute(String("postgres"), String('CREATE DATABASE "') + name + '"')

    def execute(self, database: String, sql: String) raises:
        """Runs `sql` (one or more statements, simple protocol) in
        `database` on a session of its own, as `USER`."""
        var rt = BlockingRuntime[NoopSink].new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        var conn = PgConnection.connect[BlockingRuntime[NoopSink]](
            reactor, self.config(database)
        )
        try:
            _ = conn.execute[BlockingRuntime[NoopSink]](reactor, sql)
        except e:
            conn.close()
            raise e^
        conn.close()

    def column(self, database: String, sql: String) raises -> List[String]:
        """The first column of every row `sql` answers in `database`, as
        text (a NULL as the empty string), on a session of its own."""
        var rt = BlockingRuntime[NoopSink].new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        var conn = PgConnection.connect[BlockingRuntime[NoopSink]](
            reactor, self.config(database)
        )
        var out = List[String]()
        try:
            var rows = conn.query[BlockingRuntime[NoopSink]](reactor, sql)
            for i in range(rows.__len__()):
                out.append(rows.row(i).get_text(0))
        except e:
            conn.close()
            raise e^
        conn.close()
        return out^

    def stop(mut self):
        """Stops the server now (a second stop does nothing)."""
        if self._stopped:
            return
        self._stopped = True
        _stop(self._child)

    def __deinit__(deinit self):
        if not self._stopped:
            _stop(self._child)


def _initdb(bin: String, data: String, pwfile: String) raises:
    """Runs `initdb` for a cluster at `data` whose role `USER` has the
    password in `pwfile`, SCRAM-SHA-256 for every connection."""
    var spec = ChildSpec(bin + "/initdb")
    var args: List[String] = [
        "-D",
        data,
        "-U",
        USER,
        "--pwfile=" + pwfile,
        "--auth=scram-sha-256",
        "--encoding=UTF8",
        "--no-locale",
        "--no-sync",
        "--no-instructions",
    ]
    for ref a in args:
        spec.with_arg(a)
    var env: List[String] = ["LC_ALL=C"]
    spec.set_env_over_inherited(env)
    var run = run_with_timeout(spec^, _INITDB_LIMIT_MS, _OUTPUT_CAP)
    if run.timed_out or run.exit.exit_code != 0:
        raise Error("initdb failed (exit " + String(run.exit.exit_code) + (", timed out" if run.timed_out else "") + "):\n" + run.stdout + run.stderr)  # cov: unreachable initdb of the pinned PostgreSQL succeeds on a fresh directory


def _free_port() raises -> UInt16:
    """A port of 127.0.0.1 the kernel says is free now: bound at port 0, read
    back, and released for the server to take."""
    var listener = TcpListener.bind_loopback(port=UInt16(0), backlog=Int32(1))
    var port = listener.local_port()
    _ = listener^
    return port


def _spawn_server(
    bin: String, data: String, log_dir: String, port: UInt16
) raises -> DetachedChild:
    """Starts the server of the cluster at `data` on 127.0.0.1:`port`, its
    log in `log_dir`."""
    var args: List[String] = [
        "-D",
        data,
        "-p",
        String(Int(port)),
        "-c",
        "listen_addresses=127.0.0.1",
        "-c",
        "unix_socket_directories=",
        "-c",
        "fsync=off",
        "-c",
        "full_page_writes=off",
        "-c",
        "dynamic_shared_memory_type=mmap",
        "-c",
        "max_connections=200",
        "-c",
        "logging_collector=on",
        "-c",
        "log_directory=" + log_dir,
        "-c",
        "log_filename=postgres.log",
    ]
    var env: List[String] = []
    var pid = spawn_detached(bin + "/postgres", args, env)
    if pid <= 0:
        raise Error("the test server could not be started: errno " + String(-pid))  # cov: unreachable spawning the pinned, staged postgres program succeeds
    return DetachedChild(pid)


def _wait_ready(child: DetachedChild, data: String) raises -> Bool:
    """Waits until the server at `data` is ready; False when it has exited or
    has said nothing within the bound."""
    var pidfile = Path(data + "/postmaster.pid")
    for _ in range(_SLICES):
        if not child.poll_exit().running:
            return False  # cov: unreachable the pinned PostgreSQL stays up once spawned
        if pidfile.exists():
            var lines = pidfile.read_text().split("\n")
            if len(lines) >= 8 and String(lines[7]).strip() == "ready":
                return True
        sleep(_SLICE_S)
    return False  # cov: unreachable the pinned PostgreSQL says ready well within the bound


def _stop(child: DetachedChild):
    """Asks the server to stop at once (SIGINT, the fast shutdown) and waits
    for it to exit; kills it when it has not gone within the bound."""
    _ = proc_kill(child.pid(), SIGINT)
    for _ in range(_SLICES):
        if not child.poll_exit().running:
            return
        sleep(_SLICE_S)
    _ = child.kill()  # cov: unreachable the pinned PostgreSQL leaves on SIGINT within the bound
