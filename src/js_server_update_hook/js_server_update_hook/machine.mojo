# =============================================================================
# machine.mojo: the hook on this machine: the steps over the real unit manager
# (`systemctl`), release link, store and `/healthz`.
#
# Ports crates/js-lease-server/src/update_hook/machine.rs. What a step needs
# comes from three places: the declaration, read from `DECLARATION_PATH` (or
# the path a `Machine` is given); the flags before the step (`--store`,
# `--healthz-url`); and the machine itself (how the state directory's owner is
# looked at, how a program is run). A `Machine` holds the seams, so a test runs
# the same steps over a declaration, a state directory and a store of its own.
#
# The store file is the one the server's `--store` names, read the way the
# server reads it (one line, `postgres://...` or `sqlite:<path>`), except that
# its owner may be any user (the hook runs as root, the server as its own user):
# it must be a regular file that only its owner can read or write. Nothing of
# its content is ever printed: a store that cannot be reached is said to be, and
# no more (`StoreUnreachable`).
#
# Differences from the Rust code:
# - `SystemRunner` starts a program through `/usr/bin/env -i` (komira's
#   `ChildSpec` cannot ask for an empty environment), with no standard input,
#   and the program must exist and be executable for it to be started at all;
# - `HttpHealth` makes its call with js_alert's `http_status` (komira's HTTP
#   client, HTTP/1.1, the same five-second limits); it cannot tell an answer
#   that is not HTTP from a connection that failed, so a call that gets no
#   status says one fixed reason after the URL;
# - the Postgres connection is named `js-lease-server` (`APPLICATION_NAME`),
#   which is the name the server's own sessions must carry for the probe to
#   find them;
# - the SQLite holder is found as `js_state.sqlite.guard.recorded_holder` finds
#   it (a process is live when `/proc/<pid>` is there), and `Machine` is
#   generic over the runner and the looker, which must be copyable (the steps
#   are built over copies, so a test's runner keeps its record elsewhere).
# =============================================================================

from hostkeeper_hook import (
    CommandRunner,
    DirStat,
    FdStat,
    OsError,
    PortError,
    RunFailed,
    StatFn,
    Streams,
    SystemClock,
    SystemLink,
    SystemUnits,
    UnitState,
    reads_no_standard_error,
)
from std.os import stat
from std.os.path import exists, isfile

from js_alert.transport import Header, http_status
from js_config.secret import read_hook_store_file
from js_config.refusal import StartupError
from js_config.store import HookStore, hook_store_target
from js_state.postgres import PostgresConfig
from js_state.postgres.config import Supported
from js_state.postgres.schema import SchemaError, current
from js_state.postgres.serving import probe
from js_state.sqlite.`guard` import recorded_holder
from supervisor import ChildSpec, run_with_timeout

from .args import Invocation
from .declaration import DECLARATION_PATH, Declaration
from .done import Done
from .params import Params
from .ports import (
    HealthError,
    HookPorts,
    Schema,
    StoreUnreachable,
    WriterState,
)
from .reason import Reason, Report
from .step import Env
from .steps import run_step

comptime APPLICATION_NAME = "js-lease-server"
"""The application name the server's sessions carry, and the probe looks
for."""
comptime HEALTHZ_LIMIT_NS: UInt64 = 5_000_000_000
"""How long a look at `/healthz` may take: the connect, the request and the
answer."""
comptime STORE_FILE_MAX = 64 * 1024
"""The most bytes of the store file that are read: one line."""

# A year, in milliseconds, and more output than any program the hook runs prints:
# the Rust runner waits for the program however long it takes and keeps all it
# prints.
comptime _LIMIT_MS: Int = 365 * 24 * 3600 * 1000
comptime _CAP: Int = 1 << 30


struct SystemRunner(CommandRunner, Copyable, Movable):
    """Runs a program with an empty environment and its standard input closed,
    and returns what it printed when it exits with status 0. The error names
    the program and how it failed, never what it printed."""

    def __init__(out self):
        pass

    def run(mut self, program: String, args: List[String]) raises RunFailed -> String:
        """Runs `program` with `args` and an empty environment."""
        return self.run_in(program, args, List[String]())

    def run_in(
        mut self, program: String, args: List[String], env: List[String]
    ) raises RunFailed -> String:
        """Runs `program` with `args` and exactly the environment `env`
        (`KEY=VALUE` entries)."""
        if not exists(program):
            raise RunFailed(program + ": No such file or directory (os error 2)")
        if "=" in program:
            raise RunFailed(program + ": the path has an '='")
        var executable = False
        if isfile(program):
            try:
                executable = (stat(program).st_mode & 0o111) != 0
            except:
                executable = False
        if not executable:
            raise RunFailed(program + ": Permission denied (os error 13)")
        var spec = ChildSpec("/usr/bin/env")
        spec.with_arg("-i")
        for entry in env:
            spec.with_arg(entry)
        spec.with_arg(program)
        for arg in args:
            spec.with_arg(arg)
        var signal = -1
        var code = 0
        var printed = String()
        try:
            var done = run_with_timeout(spec^, _LIMIT_MS, _CAP)
            signal = Int(done.exit.signal)
            code = Int(done.exit.exit_code)
            printed = String(from_utf8_lossy=done.stdout.as_bytes())
        except failed:
            raise RunFailed(program + ": " + String(failed))
        if signal >= 0:
            raise RunFailed(program + ": signal: " + String(signal))
        if code != 0:
            raise RunFailed(program + ": exit status: " + String(code))
        return printed^

    def run_streams(
        mut self,
        program: String,
        args: List[String],
        env: List[String],
        keep: Int,
        limit_ms: Int,
    ) raises RunFailed -> Streams:
        """The hook reads no program's standard error."""
        raise reads_no_standard_error(program)


struct StoreProbe(Copyable, Movable):
    """The store `--store` names, read only. A SQLite store is read through the
    token in its lock file, a Postgres store through the sessions connected
    under the server's application name; neither takes a lock."""

    var sqlite: Optional[String]
    """The SQLite file, when the store is one."""
    var postgres: Optional[PostgresConfig]
    """The Postgres configuration, when the store is one."""

    def __init__(
        out self, var sqlite: Optional[String], var postgres: Optional[PostgresConfig]
    ):
        self.sqlite = sqlite^
        self.postgres = postgres^

    def writer(self) raises StoreUnreachable -> WriterState:
        """Whether the store's writer lock is held, and by whom, found without
        taking it."""
        var holder = Optional[String]()
        if self.sqlite:
            try:
                holder = recorded_holder(self.sqlite.value())
            except e:
                raise StoreUnreachable()
        else:
            try:
                holder = probe(self.postgres.value())
            except e:
                raise StoreUnreachable()
        if holder:
            return WriterState.held(holder.take())
        return WriterState.free()

    def schema(self) raises StoreUnreachable -> Schema:
        """The store's schema version, held to the range this release runs on:
        a SQLite store has none a reader can find without its lock."""
        if self.sqlite:
            return Schema.unchecked()
        try:
            return judge(current(self.postgres.value()), Supported.this_build())
        except e:
            if e.kind == SchemaError.NOT_INITIALISED:
                return Schema.missing()
            raise StoreUnreachable()


def judge(found: UInt32, supported: Supported) -> Schema:
    """What `found` is to a release that runs on `supported`."""
    if found < supported.min:
        return Schema.too_old(found, supported.min)
    return Schema.runs(found)


struct HttpHealth(Copyable, Movable):
    """`GET /healthz` over plain HTTP/1.1 to a loopback address."""

    var addr: String
    """The address, `host:port`."""
    var limit_ns: UInt64
    """How long the whole look may take."""

    def __init__(out self, var addr: String, limit_ns: UInt64):
        self.addr = addr^
        self.limit_ns = limit_ns

    def get(self) raises HealthError -> Int:
        """The status `GET /healthz` answers with.

        Raises `HealthError` (`GET http://<addr>/healthz: <why>`) when no
        status came."""
        var url = "http://" + self.addr + "/healthz"
        try:
            return http_status(url, False, self.limit_ns, List[Header](), None)
        except e:
            raise HealthError("GET " + url + ": " + String(e))


struct MachinePorts[R: CommandRunner & Copyable](HookPorts, Movable):
    """Every port of the hook on this machine."""

    var units: SystemUnits[Self.R]
    """`systemctl`, through the runner."""
    var link: SystemLink
    """The release link on the file system."""
    var store: StoreProbe
    """The store."""
    var health: HttpHealth
    """`/healthz`."""
    var clock: SystemClock
    """Time."""

    def __init__(
        out self, var runner: Self.R, var store: StoreProbe, var health: HttpHealth
    ):
        self.units = SystemUnits(runner^)
        self.link = SystemLink()
        self.store = store^
        self.health = health^
        self.clock = SystemClock()

    def show(mut self, unit: String) raises PortError -> UnitState:
        """The unit's state."""
        return self.units.show(unit)

    def stop_no_block(mut self, unit: String) raises PortError:
        """Begins a stop."""
        self.units.stop_no_block(unit)

    def start(mut self, unit: String) raises PortError:
        """Starts the unit."""
        self.units.start(unit)

    def is_active(mut self, unit: String) raises PortError -> Bool:
        """Whether the unit is active."""
        return self.units.is_active(unit)

    def target(mut self, link: String) raises PortError -> Optional[String]:
        """Where the link points."""
        return self.link.target(link)

    def relink(mut self, link: String, target: String) raises PortError:
        """Points the link at `target`."""
        self.link.relink(link, target)

    def real(mut self, path: String) raises PortError -> Optional[String]:
        """The real path of `path`."""
        return self.link.real(path)

    def writer(mut self) raises StoreUnreachable -> WriterState:
        """The store's writer lock."""
        return self.store.writer()

    def schema(mut self) raises StoreUnreachable -> Schema:
        """The store's schema."""
        return self.store.schema()

    def status(mut self) raises HealthError -> Int:
        """The status `/healthz` answers with."""
        return self.health.get()

    def now_ms(mut self) -> UInt64:
        """The wall clock."""
        return self.clock.now_ms()

    def pause_ms(mut self, ms: UInt64):
        """Sleeps."""
        self.clock.pause_ms(ms)

    def killed(mut self) -> Bool:
        """The machine has no kill points."""
        return False


def store_target(path: String) raises -> StoreProbe:
    """The store the file at `path` names. The refusal names the path, never
    the content.

    Raises a refusal text (`--store: <path>: <why>`, or `--store: <path> must
    hold one line: ...`) when the file cannot be read, is not owner-only, does
    not hold one store line, or holds a Postgres URL that does not parse."""
    var bytes = List[UInt8]()
    try:
        bytes = read_hook_store_file(path)
    except e:
        raise Error("--store: " + path + ": " + String(e))
    var named: HookStore
    try:
        named = hook_store_target(bytes, path)
    except e:
        raise Error(String(e))
    if named.is_sqlite:
        return StoreProbe(Optional[String](named.value.copy()), None)
    try:
        var config = PostgresConfig.parse(named.value).with_application_name(
            String(APPLICATION_NAME)
        )
        return StoreProbe(None, Optional[PostgresConfig](config^))
    except e:
        raise Error("--store: " + path + ": " + String(e))


def _refused(reason: Reason, detail: String) -> Done:
    """A failure before the step: nothing was done."""
    return Done.failure(reason, detail.copy())


struct Machine[R: CommandRunner & Copyable, S: StatFn & Copyable](Movable):
    """What the hook takes from the machine besides the command line and the
    params."""

    var declaration: String
    """Where the declaration is (`DECLARATION_PATH` on a host)."""
    var stat: Self.S
    """How the state directory and the directories above it are looked at."""
    var runner: Self.R
    """How `systemctl` is run."""

    def __init__(out self, var declaration: String, var stat: Self.S, var runner: Self.R):
        self.declaration = declaration^
        self.stat = stat^
        self.runner = runner^

    def run_step(self, invocation: Invocation, params: Params) -> Done:
        """Runs the step `invocation` names on this machine, with the params
        already read."""
        var declaration: Declaration
        try:
            declaration = Declaration.read(self.declaration)
        except e:
            return _refused(Reason.STATE_INVALID, String(e))
        var flags = invocation.flags.copy()
        if not flags.store:
            return _refused(Reason.BAD_PARAMS, "--store is required")
        var store: StoreProbe
        try:
            store = store_target(flags.store.value())
        except e:
            return _refused(Reason.BAD_PARAMS, String(e))
        if not flags.healthz:
            return _refused(Reason.BAD_PARAMS, "--healthz-url is required")
        var ports = MachinePorts(
            self.runner.copy(),
            store^,
            HttpHealth(flags.healthz.value(), HEALTHZ_LIMIT_NS),
        )
        var env = Env(ports^, declaration^, self.stat.copy())
        return run_step(invocation.step, env, params)


struct HostStat(Copyable, Movable, StatFn):
    """How a directory of the state directory's path is looked at on this
    machine: what the open directory really is (`fd_stat`)."""

    def __init__(out self):
        pass

    def stat(mut self, path: String, fd: Int32) raises OsError -> DirStat:
        """The owner, group and mode of the open directory `fd`."""
        var looker = FdStat()
        return looker.stat(path, fd)
