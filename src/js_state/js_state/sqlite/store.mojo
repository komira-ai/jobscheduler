# =============================================================================
# store.mojo: the SQLite state store, for `all-in-one` and for a single
# frontend.
#
# The port of the `SqliteStore` of crates/js-state/src/sqlite/mod.rs.
#
# - One writer. Calls queue, and the call that holds the writer lock commits
#   the requests queued as one group: one `BEGIN IMMEDIATE` transaction, one
#   sync (WAL mode, `synchronous = FULL`), and only then every request in it is
#   answered (`writer.mojo`).
# - Reads use a connection of their own: in WAL mode they never wait for the
#   writer and see only committed groups, so the change feed needs no horizon
#   beyond the head.
# - One process. The store holds an exclusive `flock` on `<file>.lock` for as
#   long as it is open. A second store on the same file fails to open with
#   `SqliteError.locked`.
# - Epoch. Every open bumps the epoch recorded in the file; `restore` does too.
# - Clock. Expiry times are stored as nanoseconds on the store's clock, so the
#   clock must mean the same thing after a restart: use `SystemClock` in
#   production.
#
# Differences from the Rust code: there is no writer thread, no commit window
# (`Options.window` is gone) and no network filesystem check (see
# `writer.mojo` and the package's decisions); `max_group` bounds a group in
# transactions as Rust's does, a group never splitting a request. The store is a
# handle on state behind an `ArcPointer`: the connections and the lock file go
# when the last handle is destroyed (the lock file last). `head` answers None
# (the provided method of the Rust trait) and `notify` does nothing. The texts
# of `Options` and `CommitMetrics` give durations as nanosecond counts under
# `_ns` names (`latency_limit_ns: 100000000`), where Rust's Debug prints a
# `Duration` (`latency_limit: 100ms`).
# =============================================================================

from std.builtin.swap import swap
from std.memory import ArcPointer

from clock import Clock
from sync import SpinMutex

from .._debug import debug_quoted
from ..clock import StoreTime
from ..scan import ScanPage, ScanRange
from ..store import (
    ClaimDecider,
    Claim,
    Store,
    TxnBuilder,
    provided_claim_decide,
    provided_get_many,
    provided_txn,
    provided_txn_stamped,
)
from ..types import (
    Changes,
    CommitStats,
    Entry,
    Notice,
    Outcome,
    Revision,
    StoreError,
    Txn,
    Versioned,
)
from ..writer_lock import WriterLock
from . import schema
from ._sql import Connection
from .error import SqliteError
from .`guard` import (
    LockFile,
    canonical_lock,
    refuse_hard_link,
    take_lock,
)
from .read import (
    changes as read_changes,
    get as read_get,
    scan_prefix as read_scan_prefix,
    scan_range as read_scan_range,
)
from .writer import Reply, Shared, Writer as StateWriter, snapshot, submit


@fieldwise_init
struct Options(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How the store groups writes."""

    # The most transactions a group holds (a request with none counts as
    # one); a request is never split.
    var max_group: Int
    # A group whose commit latency passes this is counted in
    # `CommitMetrics.over_limit`.
    var latency_limit_ns: UInt64

    @staticmethod
    def default() -> Options:
        """4096 transactions a group, and a 100 millisecond latency limit."""
        return Options(4096, UInt64(100_000_000))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.max_group == other.max_group
            and self.latency_limit_ns == other.latency_limit_ns
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the fields, as Rust's `Debug` would."""
        writer.write(
            "Options { max_group: ",
            self.max_group,
            ", latency_limit_ns: ",
            self.latency_limit_ns,
            " }",
        )


@fieldwise_init
struct CommitMetrics(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Writable
):
    """Commit latency figures, for the operator's metrics. Latency runs from a
    call queuing its write to the group it is in being on disk."""

    # Groups committed.
    var groups: UInt64
    # The most transactions any group held.
    var largest_group: UInt64
    # The sum of the groups' latencies.
    var total_latency_ns: UInt64
    # The longest any group took.
    var max_latency_ns: UInt64
    # How many groups passed `Options.latency_limit_ns`.
    var over_limit: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.groups == other.groups
            and self.largest_group == other.largest_group
            and self.total_latency_ns == other.total_latency_ns
            and self.max_latency_ns == other.max_latency_ns
            and self.over_limit == other.over_limit
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the fields, as Rust's `Debug` would."""
        writer.write(
            "CommitMetrics { groups: ",
            self.groups,
            ", largest_group: ",
            self.largest_group,
            ", total_latency_ns: ",
            self.total_latency_ns,
            ", max_latency_ns: ",
            self.max_latency_ns,
            ", over_limit: ",
            self.over_limit,
            " }",
        )


struct _State[C: Clock & Copyable](Movable):
    """What every handle of a store reaches: the queue and writer, the reader
    behind its lock, and the file lock."""

    var path: String
    var clock: Self.C
    var epoch: UInt64
    var max_group: Int
    var latency_limit_ns: UInt64
    var shared: ArcPointer[Shared]
    var writer: ArcPointer[StateWriter]
    var reader_lock: SpinMutex
    var reader: Optional[Connection]
    # Held until the state is destroyed; released after the connections.
    var lock: Optional[LockFile]

    def __init__(
        out self,
        path: String,
        clock: Self.C,
        epoch: UInt64,
        options: Options,
        var writer: StateWriter,
        var reader: Connection,
        var lock: LockFile,
    ):
        self.path = path
        self.clock = clock.copy()
        self.epoch = epoch
        self.max_group = options.max_group
        self.latency_limit_ns = options.latency_limit_ns
        self.shared = ArcPointer[Shared](Shared())
        self.writer = ArcPointer[StateWriter](writer^)
        self.reader_lock = SpinMutex()
        self.reader = Optional[Connection](reader^)
        self.lock = Optional[LockFile](lock^)

    def __deinit__(deinit self):
        # The writer and the reader go before the lock, so no other process
        # can open the file while this one still has it.
        self.writer[].close()
        self.reader = Optional[Connection]()
        self.lock = Optional[LockFile]()


def _lock_for(
    path: String, var writer: Optional[WriterLock]
) raises SqliteError -> LockFile:
    """The file lock of `path`: the one `writer` holds when it is given (it
    must be this file's lock), else a new one."""
    refuse_hard_link(path)
    if not writer:
        return take_lock(path)
    var own = canonical_lock(path)
    var held = writer.take().into_store_lock()
    if held.lock_file() == own:
        return held^.into_file()
    raise SqliteError.not_this_files_lock(path, own)


def _connect(path: String) raises SqliteError -> Connection:
    """Opens a connection on the state file."""
    try:
        return Connection(path)
    except e:
        raise SqliteError.sqlite(String(e))


def _start[
    C: Clock & Copyable
](
    path: String, clock: C, options: Options, var writer: Optional[WriterLock]
) raises SqliteError -> SqliteStore[C]:
    """Opens the store, taking the file's lock, or adopting `writer`'s."""
    var lock = _lock_for(path, writer^)
    var conn = _connect(path)
    schema.init(conn)
    schema.configure(conn)
    var epoch = schema.bump_epoch(conn, 0)
    var head = schema.head(conn)
    var reader = _connect(path)
    schema.configure(reader)
    schema.run(reader, "PRAGMA query_only = 1")
    var state = _State[C](
        path, clock, epoch, options, StateWriter(conn^, head), reader^, lock^
    )
    return SqliteStore[C](state^)


struct SqliteStore[C: Clock & Copyable](Store, Movable, Writable):
    """The SQLite state store. The handle owns its state; every method takes
    `self` immutably, so threads share one store by reference."""

    var _state: ArcPointer[_State[Self.C]]

    def __init__(out self, var state: _State[Self.C]):
        self._state = ArcPointer[_State[Self.C]](state^)

    @staticmethod
    def open(
        path: String, clock: Self.C, options: Options
    ) raises SqliteError -> SqliteStore[Self.C]:
        """Opens the state file `path`, creating it when it does not exist.
        Bumps the epoch.

        Raises `SqliteError`: another process holds the file, it is not a state
        store this binary reads, or a call failed."""
        try:
            return _start(path, clock, options, Optional[WriterLock]())
        except e:
            raise e.at(path)

    @staticmethod
    def open_locked(
        path: String, var lock: WriterLock, clock: Self.C, options: Options
    ) raises SqliteError -> SqliteStore[Self.C]:
        """`open` under a writer lock already taken on this file
        (`WriterLock.acquire` on this file's path). The store adopts the held
        `flock` instead of taking a second one, and keeps it until it is
        destroyed: the file is locked from before the open to the end of the
        store, with no gap a second process could take it in. The lock is
        matched to the file by the file's one name, whichever spelling of it
        the lock and the open were given. Bumps the epoch.

        Raises `SqliteError.not_this_files_lock` when `lock` was taken on
        another state file; otherwise as `open`. The lock is released on any
        error."""
        try:
            return _start(path, clock, options, Optional[WriterLock](lock^))
        except e:
            raise e.at(path)

    def path(self) -> String:
        """The state file."""
        return self._state[].path.copy()

    def clock(self) -> Self.C:
        """The clock the store was opened with."""
        return self._state[].clock.copy()

    def epoch(self) -> UInt64:
        """The store's incarnation: one past the epoch of the previous open (or
        restore) of the file. A daemon that sees a new epoch kills the leases
        of the old one."""
        return self._state[].epoch

    def commit_metrics(self) -> CommitMetrics:
        """The commit latency figures so far."""
        ref state = self._state[]
        var figures = snapshot(state.shared).figures
        return CommitMetrics(
            figures.groups,
            figures.largest_group,
            figures.total_latency_ns,
            figures.max_latency_ns,
            figures.over_limit,
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `SqliteStore { path: "<path>", epoch: <n>, .. }`."""
        ref state = self._state[]
        writer.write(
            "SqliteStore { path: ",
            debug_quoted(state.path),
            ", epoch: ",
            state.epoch,
            ", .. }",
        )

    def _call(
        self, var txns: List[Txn], reap: Bool, trim: Optional[UInt64]
    ) raises StoreError -> Reply:
        """Queues a request for the writer and waits for its group to be on
        disk."""
        ref state = self._state[]
        return submit(
            state.shared,
            state.writer,
            state.clock,
            state.max_group,
            state.latency_limit_ns,
            txns^,
            reap,
            trim,
        )

    def apply_batch(
        self, var batch: List[Txn]
    ) raises StoreError -> List[Outcome]:
        """Applies each transaction of `batch` in order, in one group commit
        with the other calls queued at the time; one outcome each."""
        var reply = self._call(batch^, False, Optional[UInt64]())
        var commits = List[Outcome]()
        swap(commits, reply.commits)
        return commits^

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        """The live row of `key`."""
        ref state = self._state[]
        var now = StoreTime.of(state.clock)
        state.reader_lock.lock()
        try:
            var out = read_get(state.reader.value(), key, now)
            state.reader_lock.unlock()
            return out^
        except e:
            state.reader_lock.unlock()
            raise e.copy()

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        """The live rows of `keys`, each key once, in key order."""
        return provided_get_many(self, keys)

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        """Every live row whose key starts with `prefix`, in key order."""
        ref state = self._state[]
        var now = StoreTime.of(state.clock)
        state.reader_lock.lock()
        try:
            var out = read_scan_prefix(state.reader.value(), prefix, now)
            state.reader_lock.unlock()
            return out^
        except e:
            state.reader_lock.unlock()
            raise e.copy()

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        """One page of `scan`, read from one snapshot."""
        ref state = self._state[]
        var now = StoreTime.of(state.clock)
        state.reader_lock.lock()
        try:
            var out = read_scan_range(state.reader.value(), scan, now)
            state.reader_lock.unlock()
            return out^
        except e:
            state.reader_lock.unlock()
            raise e.copy()

    def changes(
        self, after: Revision, limit: Int
    ) raises StoreError -> Changes:
        """The feed rows after `after`, at most `limit`, and the cursor to read
        from next."""
        ref state = self._state[]
        state.reader_lock.lock()
        try:
            var out = read_changes(state.reader.value(), after, limit)
            state.reader_lock.unlock()
            return out^
        except e:
            state.reader_lock.unlock()
            raise e.copy()

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        """Deletes the feed rows through `before`, held to the head; how many."""
        return self._call(
            List[Txn](), False, Optional[UInt64](before.n)
        ).trimmed

    def reap_expired(self) raises StoreError -> Int:
        """Removes the keys the clock has expired, with an `Expire` feed row
        each; how many."""
        return self._call(List[Txn](), True, Optional[UInt64]()).reaped

    def commit_stats(self) -> CommitStats:
        """Transactions committed and syncs made."""
        ref state = self._state[]
        var snap = snapshot(state.shared)
        return CommitStats(snap.txns, snap.syncs)

    def now(self) raises StoreError -> StoreTime:
        """The store clock's reading."""
        return StoreTime.of(self._state[].clock)

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        """Applies one transaction."""
        return provided_txn(self, txn^)

    def txn_stamped[
        B: TxnBuilder
    ](self, mut build: B) raises StoreError -> Optional[Outcome]:
        """Reads the time, lets `build` make a transaction from it, and applies
        that, or None when `build` declines."""
        return provided_txn_stamped(self, build)

    def head(self) raises StoreError -> Optional[Revision]:
        """SQLite tells no head: None."""
        return Optional[Revision]()

    def claim_decide[
        D: ClaimDecider
    ](self, claim: List[String], mut decide: D) raises StoreError -> Claim:
        """Reads the rows of `claim`, lets `decide` answer, and commits its
        transaction only if none of them changed."""
        return provided_claim_decide(self, claim, decide)

    def notify(self, notices: List[Notice]):
        """Does nothing: a single SQLite store has no listeners."""
        pass
