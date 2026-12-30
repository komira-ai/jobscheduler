# =============================================================================
# js_store/server_store.mojo -- the store the server's state is kept in, open
# =============================================================================
#
# The port of the open of crates/js-lease-server/src/store.rs (`--store`,
# `server.store`):
#
#   * SQLite: one process writes the file. The writer lock beside it is taken
#     first thing, once, and never waited for: another process holding it
#     refuses the start with the one line `--store: another process holds the
#     store's writer lock`. The file is made owner-only (mode 0600; an
#     existing file is made so too), and the store is opened under the lock
#     (`SqliteStore.open_locked`), which it holds from before its open to its
#     end.
#   * Postgres: any number of servers open the same database and serve at
#     once. The server takes no lock; a store that cannot be opened refuses
#     the start with `the store could not be opened: <why>`, which never
#     repeats the connection URL.
#
# Not ported (each belongs to a step that has its reader or its caller):
#   * `ServerStore::import` and store/import.rs, the first start's import of the
#     files a server without the setting keeps beside the state file (`.agents`,
#     `.scaler`, `.scaler.unremoved`): it writes the agent registry's and the
#     scaler's rows, whose readers come with J27 and J30;
#   * `open_waiting`, the open that tries the lock again at each tick of a
#     retry ticker under `--ready-listen`: the readiness listener and the
#     ticker are not ported;
#   * `tally` and `listener` (the notices of the other servers' writes): the
#     store counts of Postgres and the Listen lane's reader come with the
#     steps that serve them. `shared` keeps the database a listener would
#     read;
#   * the login check Rust makes with `reach(config)` before the open: js_state
#     has no such call, so a refused login is told by the open's own error.
#
# Differences from the Rust code:
#   * Mojo has no trait objects: `ServerStore[S]` holds an `ArcPointer[S]` of
#     the store's own type, and `open_sqlite` and `open_postgres` are the two
#     arms of Rust's `open`;
#   * the clock is a parameter (`SystemClock` for the machine's);
#   * what the store logs goes to a `LogSink` it is given, not to a global
#     subscriber;
#   * the file is made through komira's `RawWriteFd` (created exclusive, else
#     opened for append) and `fchmod`ed to 0600, so for the moment between the
#     two calls a new file has komira's mode 0644 less the umask, with no
#     content in it; Rust makes it 0600 at creation. The text of a failure to
#     make the file is komira's, not the operating system's `io::Error`.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_config.refusal import StartupError
from js_jobs._log import LogLevel, LogSink
from js_state import Store, WriterLock
from js_state.postgres import PostgresConfig, PostgresStore
from js_state.sqlite import Options, SqliteStore
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd

from js_store.names import StoreNames

comptime OWNER_ONLY_MODE = 0o600
"""The mode of the server's files: the owner reads and writes."""


struct ServerStore[S: Store](Movable):
    """The store the server keeps its state in, open."""

    var _store: ArcPointer[Self.S]
    var _names: StoreNames
    var _locked: Bool
    var shared: Optional[PostgresConfig]
    """The database of a store other servers share (Postgres), which this
    server listens to for their notices; none for SQLite, or when the server
    does not listen."""

    def __init__(
        out self,
        var store: ArcPointer[Self.S],
        names: StoreNames,
        locked: Bool,
        var shared: Optional[PostgresConfig],
    ):
        self._store = store^
        self._names = names
        self._locked = locked
        self.shared = shared^

    def is_locked(self) -> Bool:
        """Whether the store holds a file lock for as long as it is open
        (SQLite)."""
        return self._locked

    def refuse(self, reason: String) -> StartupError:
        """A refusal of the start for `reason`, naming the store's flag or
        key: what the store holds cannot be read as written."""
        return self._names.refuse(reason)

    def store(self) -> ArcPointer[Self.S]:
        """The store, shared."""
        return self._store.copy()


def owner_only(path: String) raises:
    """Makes the file at `path` (creating it empty when it is missing)
    owner-only, mode 0600. A file already there keeps its content. Raises why
    it could not be made or its mode set."""
    var fd = _created_or_opened(path)
    try:
        fchmod(fd.raw(), OWNER_ONLY_MODE)
    except e:
        raise Error(String(e))
    fd.close()


def _created_or_opened(path: String) raises -> RawWriteFd:
    """The file `path` open for writing: made when it is missing, never
    truncated when it is there."""
    try:
        return RawWriteFd.open_create_exclusive(path)
    except:
        return RawWriteFd.open_existing_append(path)


def _opened(names: StoreNames, why: String) -> StartupError:
    """The refusal of the start for a store that could not be opened: `why`
    says why."""
    return names.refuse(String("the store could not be opened: ") + why)


def _locked(file: String, names: StoreNames) raises StartupError -> WriterLock:
    """The writer lock of the SQLite file `file`, tried once: a refusal
    names the setting."""
    try:
        return WriterLock.acquire(file)
    except refused:
        raise names.refuse(String(refused))


def open_sqlite[
    K: Clock & Copyable
](
    file: String, names: StoreNames, clock: K, log: LogSink
) raises StartupError -> ServerStore[SqliteStore[K]]:
    """Opens the SQLite store at `file`: its writer lock is taken first
    (another process holding it refuses the start, naming the setting), and
    the file is made owner-only and opened under the lock. Logs `INFO the
    store is open and its file lock is held`. Raises a refusal naming the
    setting: the lock is held, it could not be tried, or the store could not
    be opened. None repeats a connection URL."""
    var lock = _locked(file, names)
    try:
        owner_only(file)
    except e:
        raise _opened(names, file + ": " + String(e))
    try:
        var store = SqliteStore[K].open_locked(
            file, lock^, clock, Options.default()
        )
        log.say(LogLevel.Info, "the store is open and its file lock is held")
        return ServerStore[SqliteStore[K]](
            ArcPointer[SqliteStore[K]](store^),
            names,
            True,
            Optional[PostgresConfig](),
        )
    except e:
        raise _opened(names, String(e))


def open_postgres[
    K: Clock & Copyable
](
    config: PostgresConfig,
    names: StoreNames,
    clock: Optional[K],
    notices: Bool,
    log: LogSink,
) raises StartupError -> ServerStore[PostgresStore[K]]:
    """Opens the Postgres store `config` names, on `clock` for expiry when
    given (the database's clock otherwise). `notices` keeps `config` as the
    database to listen to for the other servers' notices. Logs `INFO the store
    is open`. Raises a refusal naming the setting that says the store could not
    be opened and why; it never repeats the connection URL."""
    var shared = Optional[PostgresConfig]()
    if notices:
        shared = Optional[PostgresConfig](config.copy())
    try:
        if clock:
            var store = PostgresStore[K].open(config).with_clock(
                clock.value().copy()
            )
            log.say(LogLevel.Info, "the store is open")
            return ServerStore[PostgresStore[K]](
                ArcPointer[PostgresStore[K]](store^), names, False, shared^
            )
        var store = PostgresStore[K].open(config)
        log.say(LogLevel.Info, "the store is open")
        return ServerStore[PostgresStore[K]](
            ArcPointer[PostgresStore[K]](store^), names, False, shared^
        )
    except e:
        raise _opened(names, String(e))
