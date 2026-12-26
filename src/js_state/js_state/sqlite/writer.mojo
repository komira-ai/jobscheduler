# =============================================================================
# writer.mojo: group commit and the applier of the SQLite back end.
#
# The port of crates/js-state/src/sqlite/writer.rs.
#
# One connection writes. A call queues a request, then takes the writer lock;
# the holder of the writer lock commits the requests queued (in queue order: the
# first, then whole requests while the group holds fewer than `max_group`
# transactions, so the last may pass the cap) as one group: one
# `BEGIN IMMEDIATE` transaction, one COMMIT (one sync, WAL mode with
# `synchronous = FULL`), and only then does it file each request's reply. A call
# that finds its own reply already filed (an earlier holder committed its request
# in a group) takes it and lets the lock go. Compare-and-set, transactions and
# counters run under the writer lock, so they are linearizable by construction.
#
# Two locks, both komira `SpinMutex`: the queue lock guards the queue, the
# filed replies, the tickets and the counters; the writer lock guards the writer
# connection and the head. A call takes the queue lock only for list edits, and
# every path out of a lock releases it, raises included.
#
# Differences from the Rust code: there is no writer thread and so no commit
# window (komira has no long-lived thread at the pinned commit): the caller that
# holds the writer lock is the writer, and the requests that queued while the
# previous group committed are the next group. The statement cache is gone
# (komira's driver prepares per call). An empty value is written with the SQL
# literal `X''` (the driver may bind an empty list as NULL), in a second text of
# the statement. Commit latency is read on komira's monotonic clock.
# =============================================================================

from clock import Clock, now_ns
from db import DbValue, LOGICAL_BYTES, LOGICAL_INT8
from std.memory import ArcPointer

from sync import SpinMutex

from ..clock import StoreTime
from ..types import (
    Commit,
    Conflict,
    Cond,
    Op,
    Outcome,
    Revision,
    StoreError,
    Txn,
    Version,
)
from ._sql import Connection, blob, integer, text, to_sql, uint
from .schema import KIND_DELETE, KIND_EXPIRE, KIND_PUT

# The statements of the applier.
comptime _GET_SQL = "SELECT version, expires_at FROM kv WHERE key = ?1"
comptime _PUT_SQL = (
    "INSERT OR REPLACE INTO kv (key, value, version, expires_at) VALUES (?1,"
    " ?2, ?3, ?4)"
)
comptime _PUT_EMPTY_SQL = (
    "INSERT OR REPLACE INTO kv (key, value, version, expires_at) VALUES (?1,"
    " X'', ?2, ?3)"
)
comptime _DELETE_SQL = "DELETE FROM kv WHERE key = ?1"
comptime _FEED_SQL = (
    "INSERT INTO feed (revision, key, kind, value) VALUES (?1, ?2, ?3, ?4)"
)
comptime _FEED_EMPTY_SQL = (
    "INSERT INTO feed (revision, key, kind, value) VALUES (?1, ?2, ?3, X'')"
)
comptime _COUNTER_SQL = (
    "INSERT INTO counter (name, value) VALUES (?1, 1) ON CONFLICT (name) DO"
    " UPDATE SET value = value + 1 RETURNING value"
)
comptime _EXPIRE_SQL = (
    "DELETE FROM kv WHERE expires_at IS NOT NULL AND expires_at <= ?1"
    " RETURNING key"
)
comptime _SET_HEAD_SQL = "UPDATE meta SET value = ?1 WHERE name = 'head'"
comptime _TRIM_SQL = "DELETE FROM feed WHERE revision <= ?1"


@fieldwise_init
struct Reply(Copyable, Movable):
    """What the writer answers a request."""

    # One result per transaction of a batch.
    var commits: List[Outcome]
    # How many keys a reap request removed.
    var reaped: Int
    # How many feed rows a trim request deleted.
    var trimmed: UInt64


@fieldwise_init
struct Request(Copyable, Movable):
    """One call on the store, waiting in the queue for its group."""

    # The caller's place in line; its reply is filed under it.
    var ticket: UInt64
    # The transactions to apply, in order (empty for a reap).
    var txns: List[Txn]
    # Whether this is a reap request.
    var reap: Bool
    # The revision a trim request removes the feed through, at most (None for
    # any other request).
    var trim: Optional[UInt64]
    # When the caller queued it, on the monotonic clock: commit latency counts
    # from here.
    var queued_ns: UInt64


@fieldwise_init
struct Filed(Copyable, Movable):
    """The answer to one request, filed until its caller takes it."""

    var ticket: UInt64
    var reply: Reply
    var error: Optional[StoreError]


@fieldwise_init
struct Figures(ImplicitlyCopyable, Copyable, Movable):
    """The commit latency figures the writer keeps."""

    var groups: UInt64
    var largest_group: UInt64
    var total_latency_ns: UInt64
    var max_latency_ns: UInt64
    var over_limit: UInt64


@fieldwise_init
struct Snapshot(Copyable, Movable):
    """The counters of the store, read together under the queue lock."""

    var txns: UInt64
    var syncs: UInt64
    var figures: Figures


struct Shared(Movable):
    """What the callers share: the queue lock and the state it guards."""

    # Guards every other field of this struct.
    var lock: SpinMutex
    var next_ticket: UInt64
    var queue: List[Request]
    var filed: List[Filed]
    # Transactions committed.
    var txns: UInt64
    # SQLite commits made: one per group that wrote anything.
    var syncs: UInt64
    var figures: Figures

    def __init__(out self):
        """An empty queue and zero counters."""
        self.lock = SpinMutex()
        self.next_ticket = 0
        self.queue = List[Request]()
        self.filed = List[Filed]()
        self.txns = 0
        self.syncs = 0
        self.figures = Figures(0, 0, 0, 0, 0)



def snapshot(shared: ArcPointer[Shared]) -> Snapshot:
    """The counters, read together under the queue lock."""
    shared[].lock.lock()
    var out = Snapshot(shared[].txns, shared[].syncs, shared[].figures)
    shared[].lock.unlock()
    return out^


struct Writer(Movable):
    """The only connection that writes, the lock that makes its holder the
    writer, and the highest revision handed out and committed."""

    # Held by the call that applies a group.
    var lock: SpinMutex
    var conn: Optional[Connection]
    var head: UInt64

    def __init__(out self, var conn: Connection, head: UInt64):
        """A writer over `conn` whose file records `head`."""
        self.lock = SpinMutex()
        self.conn = Optional[Connection](conn^)
        self.head = head

    def close(mut self):
        """Drops the connection."""
        self.conn = Optional[Connection]()


def to_nanos(time: StoreTime) -> Int64:
    """A store time as the nanoseconds the file keeps, saturating."""
    return to_sql(time.ns)


def from_nanos(nanos: Int64) -> StoreTime:
    """The store time of stored nanoseconds (a negative one reads as 0)."""
    return StoreTime(uint(nanos))


def _less(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b` bytewise."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = len(x) if len(x) < len(y) else len(y)
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def _merge_sorted(var keys: List[String]) -> List[String]:
    """The keys in bytewise order."""
    var n = len(keys)
    if n <= 1:
        return keys^
    var mid = n // 2
    var left = List[String]()
    var right = List[String]()
    for i in range(mid):
        left.append(keys[i].copy())
    for i in range(mid, n):
        right.append(keys[i].copy())
    var a = _merge_sorted(left^)
    var b = _merge_sorted(right^)
    var out = List[String](capacity=n)
    var i = 0
    var j = 0
    while i < len(a) and j < len(b):
        if _less(b[j], a[i]):
            out.append(b[j].copy())
            j += 1
        else:
            out.append(a[i].copy())
            i += 1
    while i < len(a):
        out.append(a[i].copy())
        i += 1
    while j < len(b):
        out.append(b[j].copy())
        j += 1
    return out^


struct _Applier(Movable):
    """The revisions one group hands out and the clock reading it works at."""

    var now: StoreTime
    var head: UInt64
    var wrote: Bool

    def __init__(out self, now: StoreTime, head: UInt64):
        self.now = now
        self.head = head
        self.wrote = False

    def trim(mut self, mut conn: Connection, before: UInt64) raises -> UInt64:
        """Deletes the feed rows at or below `before`, held to the head this
        group has reached (every revision up to it is in this transaction or
        committed, so none can still commit behind the bound); how many. A trim
        takes no revision and writes no row."""
        var bound = before if before < self.head else self.head
        var params = List[DbValue]()
        params.append(integer(to_sql(bound)))
        return conn.exec(_TRIM_SQL, params)

    def revision(mut self) -> UInt64:
        """Takes the next revision."""
        self.head += 1
        self.wrote = True
        return self.head

    def append(
        mut self,
        mut conn: Connection,
        revision: UInt64,
        key: String,
        kind: Int64,
        value: List[UInt8],
        has_value: Bool,
    ) raises:
        """Appends a feed row; `has_value` is False for a row with no value
        (stored as NULL)."""
        var params = List[DbValue]()
        params.append(integer(to_sql(revision)))
        params.append(text(key))
        params.append(integer(kind))
        if not has_value:
            params.append(DbValue.null(LOGICAL_BYTES))
            _ = conn.exec(_FEED_SQL, params)
        elif len(value) == 0:
            _ = conn.exec(_FEED_EMPTY_SQL, params)
        else:
            params.append(blob(value))
            _ = conn.exec(_FEED_SQL, params)

    def reap(mut self, mut conn: Connection) raises -> Int:
        """Removes the keys the clock has expired, with an `Expire` row each;
        how many."""
        var params = List[DbValue]()
        params.append(integer(to_nanos(self.now)))
        var rows = conn.rows(_EXPIRE_SQL, params)
        var keys = List[String]()
        for i in range(rows.__len__()):
            keys.append(rows.row(i).get_text(0))
        keys = _merge_sorted(keys^)
        var none = List[UInt8]()
        for key in keys:
            var revision = self.revision()
            self.append(conn, revision, key, KIND_EXPIRE, none, False)
        return len(keys)

    def live_version(
        mut self, mut conn: Connection, key: String
    ) raises -> Optional[Version]:
        """The version of `key` if it is live."""
        var params = List[DbValue]()
        params.append(text(key))
        var rows = conn.rows(_GET_SQL, params)
        if rows.__len__() == 0:
            return Optional[Version]()
        ref row = rows.row(0)
        if not row.is_null(1) and not (row.get_int8(1) > to_nanos(self.now)):
            return Optional[Version]()
        return Optional[Version](Version(uint(row.get_int8(0))))

    def holds(
        mut self, mut conn: Connection, key: String, cond: Cond
    ) raises -> Bool:
        """Whether `key` meets `cond`."""
        var live = self.live_version(conn, key)
        if cond.is_any():
            return True
        if cond.is_absent():
            return not live
        return Bool(live) and live.value() == cond.version_value()

    def put(
        mut self, mut conn: Connection, revision: UInt64, op: Op
    ) raises:
        """Writes a put: the `kv` row, then its feed row."""
        var params = List[DbValue]()
        params.append(text(op.key))
        var empty = len(op.value) == 0
        if not empty:
            params.append(blob(op.value))
        params.append(integer(to_sql(revision)))
        if op.ttl_ns:
            var at = self.now.saturating_add(op.ttl_ns.value())
            params.append(integer(to_nanos(at)))
        else:
            params.append(DbValue.null(LOGICAL_INT8))
        _ = conn.exec(_PUT_EMPTY_SQL if empty else _PUT_SQL, params)
        self.append(conn, revision, op.key, KIND_PUT, op.value, True)

    def apply(mut self, mut conn: Connection, txn: Txn) raises -> Outcome:
        """Applies one transaction: every precondition against the store as it
        was, then the operations in order."""
        for index in range(len(txn.ops)):
            ref op = txn.ops[index]
            if op.has_cond() and not self.holds(conn, op.key, op.cond):
                return Outcome.err(Conflict(index, op.key.copy()))
        var wrote = Optional[UInt64]()
        var counters = List[UInt64]()
        for index in range(len(txn.ops)):
            ref op = txn.ops[index]
            if op.is_put():
                var revision = self.revision()
                self.put(conn, revision, op)
                wrote = Optional[UInt64](revision)
            elif op.is_delete():
                var params = List[DbValue]()
                params.append(text(op.key))
                if conn.exec(_DELETE_SQL, params) > 0:
                    var revision = self.revision()
                    var none = List[UInt8]()
                    self.append(conn, revision, op.key, KIND_DELETE, none, False)
                    wrote = Optional[UInt64](revision)
            elif op.is_next():
                var params = List[DbValue]()
                params.append(text(op.key))
                var row = conn.one(_COUNTER_SQL, params)
                self.wrote = True
                counters.append(uint(row.get_int8(0)))
        var at = wrote.value() if wrote else self.head
        return Outcome.ok(Commit(Revision(at), counters^))

    def finish(mut self, mut conn: Connection) raises -> Bool:
        """Records the head, if the group wrote anything; whether it did."""
        if not self.wrote:
            return False
        var params = List[DbValue]()
        params.append(integer(to_sql(self.head)))
        _ = conn.exec(_SET_HEAD_SQL, params)
        return True


struct _Applied(Movable):
    """What a group did: the replies, the head after it, and whether a COMMIT
    was made."""

    var replies: List[Reply]
    var head: UInt64
    var synced: Bool

    def __init__(out self, var replies: List[Reply], head: UInt64, synced: Bool):
        self.replies = replies^
        self.head = head
        self.synced = synced


def _rollback(mut conn: Connection):
    """Ends the open transaction without keeping it; a failure is ignored (the
    error that led here is the one reported)."""
    try:
        _ = conn.exec0("ROLLBACK")
    except:
        pass


def _apply_in_transaction(
    mut conn: Connection, now: StoreTime, head: UInt64, group: List[Request]
) raises -> _Applied:
    """Applies the group inside the open transaction and commits it, if
    anything was written. The head moves only once the commit has succeeded."""
    var applier = _Applier(now, head)
    var replies = List[Reply]()
    var trimmed_any = False
    for r in range(len(group)):
        ref request = group[r]
        var reaped = applier.reap(conn)
        var commits = List[Outcome]()
        for t in range(len(request.txns)):
            commits.append(applier.apply(conn, request.txns[t]))
        var trimmed = UInt64(0)
        if request.trim:
            trimmed = applier.trim(conn, request.trim.value())
        trimmed_any = trimmed_any or trimmed > 0
        replies.append(
            Reply(commits^, reaped if request.reap else 0, trimmed)
        )
    var moved = applier.finish(conn)
    # A trim writes no revision, so a group that only trimmed has no new head
    # but still has deletes to make durable.
    if moved or trimmed_any:
        _ = conn.exec0("COMMIT")
        return _Applied(replies^, applier.head, True)
    _rollback(conn)
    return _Applied(replies^, head, False)


def _apply_group(
    mut conn: Connection, now: StoreTime, head: UInt64, group: List[Request]
) raises -> _Applied:
    """Applies the group in one transaction. A group that fails is rolled
    back."""
    _ = conn.exec0("BEGIN IMMEDIATE")
    try:
        return _apply_in_transaction(conn, now, head, group)
    except e:
        _rollback(conn)
        raise e^


def _take_filed(mut filed: List[Filed], ticket: UInt64) -> Optional[Filed]:
    """Removes and returns the reply filed under `ticket`, if any."""
    for i in range(len(filed)):
        if filed[i].ticket == ticket:
            return Optional[Filed](filed.pop(i))
    return Optional[Filed]()


def _take_group(mut queue: List[Request], max_group: Int) -> List[Request]:
    """Removes and returns the requests the next group holds, as Rust's writer
    takes them: the first request, then whole requests from the front for as
    long as the group holds fewer than `max_group` transactions (a request with
    none counts as one; a `max_group` of 0 reads as 1). A request is never
    split, so the last one taken may carry the group past `max_group`."""
    var limit = max_group if max_group > 0 else 1
    var taken = 0
    var size = 0
    while taken < len(queue) and (taken == 0 or size < limit):
        var n = len(queue[taken].txns)
        size += n if n > 0 else 1
        taken += 1
    var group = List[Request]()
    var rest = List[Request]()
    for i in range(len(queue)):
        if i < taken:
            group.append(queue[i].copy())
        else:
            rest.append(queue[i].copy())
    queue = rest^
    return group^


def _commit_group[
    C: Clock & Copyable
](
    shared: ArcPointer[Shared],
    writer: ArcPointer[Writer],
    clock: C,
    latency_limit_ns: UInt64,
    group: List[Request],
):
    """Applies `group` under the writer lock the caller holds, and files every
    request's reply under the queue lock. It never raises: a group that fails
    gives every request in it the failure.

    The queue and the writer are reached through their `ArcPointer`s on every
    access, never as `mut` arguments: the compiler takes a `mut` argument to be
    reached by nothing else for the whole call, and could then keep a field
    read before a lock was taken, while other threads change it."""
    var started = group[0].queued_ns
    var size = UInt64(0)
    for i in range(len(group)):
        var n = len(group[i].txns)
        size += UInt64(n if n > 0 else 1)
    var failure = Optional[StoreError]()
    var applied = _Applied(List[Reply](), writer[].head, False)
    var head = writer[].head
    var now = StoreTime.of(clock)
    try:
        ref conn = writer[].conn.value()
        applied = _apply_group(conn, now, head, group)
    except e:
        failure = Optional[StoreError](StoreError.failed(String(e)))
    var done = now_ns()
    var latency = done - started if done > started else UInt64(0)
    shared[].lock.lock()
    if failure:
        for i in range(len(group)):
            shared[].filed.append(
                Filed(
                    group[i].ticket,
                    Reply(List[Outcome](), 0, 0),
                    failure.copy(),
                )
            )
    else:
        writer[].head = applied.head
        var committed = UInt64(0)
        for i in range(len(applied.replies)):
            for k in range(len(applied.replies[i].commits)):
                if applied.replies[i].commits[k].is_ok():
                    committed += 1
        shared[].txns += committed
        if applied.synced:
            shared[].syncs += 1
        shared[].figures.groups += 1
        if size > shared[].figures.largest_group:
            shared[].figures.largest_group = size
        shared[].figures.total_latency_ns += latency
        if latency > shared[].figures.max_latency_ns:
            shared[].figures.max_latency_ns = latency
        if latency > latency_limit_ns:
            shared[].figures.over_limit += 1
        for i in range(len(group)):
            shared[].filed.append(
                Filed(
                    group[i].ticket,
                    applied.replies[i].copy(),
                    Optional[StoreError](),
                )
            )
    shared[].lock.unlock()


def submit[
    C: Clock & Copyable
](
    shared: ArcPointer[Shared],
    writer: ArcPointer[Writer],
    clock: C,
    max_group: Int,
    latency_limit_ns: UInt64,
    var txns: List[Txn],
    reap: Bool,
    trim: Optional[UInt64],
) raises StoreError -> Reply:
    """Queues a request, becomes the writer when the writer lock is free, and
    returns the reply to this request once its group is on disk.

    A caller never loses its reply: the request stays queued until a group
    takes it, and the reply stays filed under its ticket until this call takes
    it, which happens once. The queue lock and the writer lock are released on
    every path."""
    var queued_ns = now_ns()
    shared[].lock.lock()
    var ticket = shared[].next_ticket
    shared[].next_ticket += 1
    shared[].queue.append(Request(ticket, txns^, reap, trim, queued_ns))
    shared[].lock.unlock()

    writer[].lock.lock()
    var mine = Optional[Filed]()
    var stopped = False
    while True:
        shared[].lock.lock()
        mine = _take_filed(shared[].filed, ticket)
        var group = List[Request]()
        if not mine:
            group = _take_group(shared[].queue, max_group)
        shared[].lock.unlock()
        if mine:
            break
        if len(group) == 0:
            stopped = True
            break
        _commit_group(shared, writer, clock, latency_limit_ns, group)
    writer[].lock.unlock()

    if stopped:
        raise StoreError.failed("the state store's writer has stopped")
    ref filed = mine.value()
    if filed.error:
        raise filed.error.value().copy()
    return filed.reply.copy()
