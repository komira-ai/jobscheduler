# =============================================================================
# store.mojo: the state store on Postgres, section 4.3 of
# docs/design/architecture-v2.md, clause by clause.
#
# The port of `PostgresStore`, `Flaw`, `Fail`'s use and the `Store` impl of
# crates/js-state/src/postgres/mod.rs (the reads are `store_read.mojo`, the
# transaction `tx.mojo`, the pool `pool.mojo`, how a call runs `run.mojo`).
#
# - C1, C2. A batch is one transaction, run read committed. Its body locks
#   every key the batch names, in key order in one statement: a key's row is
#   locked, and a key with no row is reserved by an uncommitted placeholder
#   row that blocks every other writer of the key until this transaction ends.
#   Each transaction in the batch judges its preconditions against what is
#   locked, then writes, so what it judged holds at the commit. A deadlock
#   between two bodies runs the batch again.
# - C3. A counter is a row incremented in the writing transaction.
# - C4. Expiry is `expires_us` against the database's `clock_timestamp()`, read
#   when a transaction opens and again after each statement that waited for a
#   key's lock, and by every read; a reaper (`reap_expired`) writes the
#   `Expire` rows. A test injects a clock (`with_clock`) and the same
#   statements take its reading instead.
# - C5. Revisions come from one head row, which a transaction takes only at its
#   tail: it locks the head, moves it past its writes, writes the rows and feed
#   rows at those revisions, and commits, so revisions commit in the order
#   they were taken. `changes` reads the committed head, then the rows up to
#   it, and returns the head as its cursor. A bare sequence would not do (a
#   later number can commit first and a poller steps over the earlier one);
#   `Flaw.SEQUENCE_REVISIONS` is that mistake, kept so the suite can show it
#   fails. Polling is the baseline: a write's notices go out with `pg_notify`
#   after its commit, best effort, to `Listener`s, and only end a poller's
#   wait early.
# - C6. `synchronous_commit` must be on: a connection where it is not is
#   refused, so an acknowledged write has been flushed.
# - C7. A batch is one transaction and one commit, however many transactions it
#   holds.
#
# There is no writer lock and no writer generation: any number of processes
# open the same schema and write at once, and each commit is correct on its
# own (the head orders the commits, every row a transaction changes carries a
# version it must still find).
#
# A call waits at most `Timeouts.checkout` for a connection of the pool, and
# fails with `StoreError.unavailable` past it; a statement the server ends at
# its `statement_timeout` or `lock_timeout` is `unavailable` too. A call whose
# connection is gone is run once more on a new connection, and fails as
# `disconnected` when that one is gone too. A transaction is run again only
# when its connection was gone before it began.
#
# The feed table grows until `trim_feed` trims it; a trim deletes only at or
# below the committed head, so it never removes a row that can still commit
# behind it. A read below the feed's floor is refused with
# `StoreError.stale_cursor`; the floor is derived, not stored (one below the
# oldest feed row, or the head when the feed is empty). `Flaw.SEQUENCE_REVISIONS`
# revisions are not contiguous, so it neither trims nor checks.
#
# Differences from the Rust code:
# - The store is a handle on a pool behind an `ArcPointer`, and every method
#   takes `self` immutably: threads share one store by reference. It is
#   generic over komira's `Clock` (`with_clock` takes a copy of the clock to
#   judge expiry by; without one the database's clock judges), where Rust
#   holds an `Arc<dyn Clock>`.
# - The connections are komira's `PgConnection`: no network limits (connect
#   timeout, keepalives, `TCP_USER_TIMEOUT`), no URL `options`, TCP only. A
#   Unix socket directory, a list of hosts and the parameters komira cannot
#   honour are refused when the URL is read (`config.mojo`).
# - `claim` (the claim path of Rust) and `with_reconnect_hook`, `try_open`
#   (`OpenError`), `threads_started`, `ExtensionPool`, `checkout_waits`,
#   `serving.rs`, `reach.rs` and `boot.rs` are not ported; `reconnects()` is
#   new. `open` fails with `StoreError.failed` for every refusal; a caller
#   that waits for a server that is not up yet tells the failures apart by
#   their text.
# - `statements()` counts a session's messages when the session goes back to
#   the pool.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock

from ..clock import StoreTime
from ..scan import ResumeToken, ScanPage, ScanRange, page_of, span_of
from ..store import (
    Claim,
    ClaimDecider,
    Store,
    TxnBuilder,
    provided_txn,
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
from .claim import claim_decide_in
from .config import PostgresConfig
from .fail import Fail
from .pending import Pending, begin_pending
from .pool import Pool
from .run import Env, applied, commit_tx, read, run_batch, start
from .store_read import (
    ChangesCall,
    GetCall,
    HeadCall,
    ManyCall,
    NowCall,
    ScanCall,
    SendCall,
    changes_of,
    from_time,
    range_call,
    to_time,
)

# The most times a batch is run again after a serialization failure.
comptime MAX_ATTEMPTS: Int = 200


struct Flaw(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A deliberate defect, to show the suite can fail on a Postgres store."""

    # Which defect, one of the members below.
    var kind: UInt8

    def __init__(out self, kind: UInt8):
        """The flaw numbered `kind` (use the members, not numbers)."""
        self.kind = kind

    # A correct store.
    comptime NONE = Flaw(0)
    # C5: revisions come from a sequence, outside the transaction, and the feed
    # cursor is the last row seen, so a later revision that commits first makes
    # the poller step over the earlier one.
    comptime SEQUENCE_REVISIONS = Flaw(1)
    # The claim waits for a row another transaction holds instead of skipping
    # it. (This port has no `claim`: the flaw changes nothing.)
    comptime CLAIM_BLOCKS = Flaw(2)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind


def _exhausted() -> StoreError:
    """What a call that was rolled back `MAX_ATTEMPTS` times fails with."""
    return StoreError.failed(String("the transaction failed to serialize ") + String(MAX_ATTEMPTS) + " times")  # cov: unreachable only the raise of 200 rollbacks in a row calls it, which no test can arrange


struct PostgresStore[C: Clock & Copyable](Store, Movable):
    """The state store on Postgres. The handle owns its pool; every method
    takes `self` immutably, so threads share one store by reference."""

    var _pool: ArcPointer[Pool]
    var _config: PostgresConfig
    # The clock expiry is judged by, or absent for the database's clock.
    var _clock: Optional[Self.C]
    var _flaw: Flaw

    def __init__(
        out self,
        var pool: ArcPointer[Pool],
        var config: PostgresConfig,
        var clock: Optional[Self.C],
        flaw: Flaw,
    ):
        self._pool = pool^
        self._config = config^
        self._clock = clock^
        self._flaw = flaw

    @staticmethod
    def open(config: PostgresConfig) raises StoreError -> PostgresStore[Self.C]:
        """Connects, checks that the server makes commits durable and that the
        schema is one this build supports (`schema.mojo`). It creates nothing:
        the installer owns the schema. Expiry is judged by the database's
        clock.

        Raises `StoreError` when the server cannot be reached, does not flush
        commits (`synchronous_commit` is not on), or holds no schema or one
        outside the supported range (one line saying which and what to
        run)."""
        try:
            var pool = Pool.open(config)
            return PostgresStore[Self.C](
                ArcPointer[Pool](pool^),
                config.copy(),
                Optional[Self.C](),
                Flaw.NONE,
            )
        except failure:
            raise failure.into_failed()

    def with_clock(var self, var clock: Self.C) -> Self:
        """Judges expiry by `clock` instead of the database's. For tests."""
        self._clock = Optional[Self.C](clock^)
        return self^

    def with_flaw(var self, flaw: Flaw) -> Self:
        """Plants a deliberate defect. For tests."""
        self._flaw = flaw
        return self^

    def retries(self) -> UInt64:
        """How many times a batch, a claim or a decided claim has been run
        again because the server rolled it back for a serialization failure or
        a deadlock. A writer that waits its turn for a key or for the commit
        head costs none."""
        ref pool = self._pool[]
        return pool.retries()

    def reconnects(self) -> UInt64:
        """How many calls were run again on a new connection after the one they
        ran on was gone."""
        ref pool = self._pool[]
        return pool.reconnects()

    def statements(self) -> UInt64:
        """How many messages carrying statements this store's connections have
        sent to the server, each a round trip: a read is one, and a
        transaction one for each of its statements, its `BEGIN` and its
        `COMMIT` included (several statements sent as one text count once). A
        new connection's own setup counts too; a statement's prepare does
        not."""
        ref pool = self._pool[]
        return pool.sent()

    def config(self) -> PostgresConfig:
        """The configuration this store was opened with."""
        return self._config.copy()

    def reopen(var self) raises StoreError -> PostgresStore[Self.C]:
        """Opens the same database again with the same clock and flaw, dropping
        this store's connections: a crash of the frontend, for a test. Raises
        as `open`."""
        var fresh = PostgresStore[Self.C].open(self._config)
        fresh._flaw = self._flaw
        fresh._clock = self._clock.copy()
        return fresh^

    def begin(self, var txn: Txn) raises StoreError -> Pending:
        """Runs `txn` to the point of commit and holds it there: when it
        writes, it holds the commit head. Test support."""
        var batch = List[Txn]()
        batch.append(txn^)
        for _ in range(MAX_ATTEMPTS):
            try:
                return begin_pending(self._env(), batch)
            except failure:
                self._again(failure)
        raise _exhausted()  # cov: unreachable 200 rollbacks for a serialization failure or deadlock in a row cannot be arranged by a test

    def _over(self) -> Optional[Int64]:
        """The injected clock's reading in microseconds, or absent."""
        if self._clock:
            return Optional[Int64](
                from_time(StoreTime.of(self._clock.value()))
            )
        return Optional[Int64]()

    def _env(self) -> Env:
        """What one attempt of a call runs against."""
        return Env(
            self._pool.copy(),
            self._flaw == Flaw.SEQUENCE_REVISIONS,
            self._over(),
        )

    def _again(self, failure: Fail) raises StoreError:
        """Returns when `failure` is a transaction the server rolled back for
        a reason that running it again cures (counting it), and raises it as
        the call's failure otherwise."""
        if failure.retryable():
            ref pool = self._pool[]
            pool.note_retry()
            return
        raise failure.into_store()

    def head(self) raises StoreError -> Optional[Revision]:
        """The committed head; absent under `Flaw.SEQUENCE_REVISIONS`, which
        keeps none."""
        if self._flaw == Flaw.SEQUENCE_REVISIONS:
            return Optional[Revision]()
        var call = HeadCall()
        read(self._pool, call)
        var number = UInt64(0)
        if call.head > 0:
            number = UInt64(call.head)
        return Optional[Revision](Revision(number))

    def claim_decide[
        D: ClaimDecider
    ](self, claim: List[String], mut decide: D) raises StoreError -> Claim:
        """Locks the rows of `claim` and the commit head, lets `decide` answer
        from reads in the same transaction, and commits its transaction; run
        again when the server rolls it back for a deadlock."""
        for _ in range(MAX_ATTEMPTS):
            try:
                return claim_decide_in(self._env(), claim, decide)
            except failure:
                self._again(failure)
        raise _exhausted()  # cov: unreachable 200 rollbacks for a serialization failure or deadlock in a row cannot be arranged by a test

    def apply_batch(
        self, var batch: List[Txn]
    ) raises StoreError -> List[Outcome]:
        """Applies each transaction of `batch` in order, in one database
        transaction and one commit."""
        if len(batch) == 0:
            return List[Outcome]()
        for _ in range(MAX_ATTEMPTS):
            try:
                var env = self._env()
                var tx = start(env)
                var results = run_batch(tx, batch)
                commit_tx(env.pool, tx, applied(results))
                return results^
            except failure:
                self._again(failure)
        raise _exhausted()

    def txn(self, var txn: Txn) raises StoreError -> Outcome:
        """Applies one transaction: a batch of one."""
        return provided_txn(self, txn^)

    def txn_stamped[
        B: TxnBuilder
    ](self, mut build: B) raises StoreError -> Optional[Outcome]:
        """`build` makes the transaction from the clock reading its `BEGIN`
        takes, which every transaction makes, so no clock is read apart from
        it; the transaction then runs as `txn` runs one. Absent when `build`
        returns none."""
        for _ in range(MAX_ATTEMPTS):
            try:
                var env = self._env()
                var tx = start(env)
                var built = build.build(to_time(tx.now()))
                if not built:
                    return Optional[Outcome]()
                var result = tx.apply_alone(built.take())
                var count = 0
                if result.is_ok():
                    count = 1
                commit_tx(env.pool, tx, count)
                return Optional[Outcome](result^)
            except failure:
                self._again(failure)
        raise _exhausted()  # cov: unreachable 200 rollbacks for a serialization failure or deadlock in a row cannot be arranged by a test

    def get(self, key: String) raises StoreError -> Optional[Versioned]:
        """The live row of `key`."""
        var call = GetCall(key, self._over())
        read(self._pool, call)
        return call.found.copy()

    def get_many(self, keys: List[String]) raises StoreError -> List[Entry]:
        """The live rows of `keys`, each key once, in key order: one statement
        for all of them, so the rows are one snapshot of committed state."""
        if len(keys) == 0:
            return List[Entry]()
        var call = ManyCall(keys, self._over())
        read(self._pool, call)
        return call.found.copy()

    def scan_prefix(self, prefix: String) raises StoreError -> List[Entry]:
        """Every live row whose key starts with `prefix`, in key order."""
        var call = ScanCall(prefix, self._over())
        read(self._pool, call)
        return call.found.copy()

    def scan_range(self, scan: ScanRange) raises StoreError -> ScanPage:
        """C8 in one statement, so the page is one snapshot of committed
        transactions. The statement for the span's shape asks for one row past
        the limit to learn whether a resume token is due."""
        var span = span_of(scan)
        if not span:
            return ScanPage(List[Entry](), Optional[ResumeToken]())
        var call = range_call(span.value(), scan, self._over())
        read(self._pool, call)
        return page_of(call.found.copy(), scan.limit)

    def changes(
        self, after: Revision, limit: Int
    ) raises StoreError -> Changes:
        """The feed rows after `after`, at most `limit`, and the cursor to read
        from next. Raises `StoreError.stale_cursor` when `after` is below the
        feed's floor."""
        var sequence = self._flaw == Flaw.SEQUENCE_REVISIONS
        var after_i = Int64.MAX
        if after.n <= UInt64(Int64.MAX):
            after_i = Int64(after.n)
        var take = Int64(0)
        if limit > 0:
            take = Int64(limit)
        var call = ChangesCall(after_i, take, sequence)
        read(self._pool, call)
        if after_i < call.floor:
            raise StoreError.stale_cursor(after, Revision(UInt64(call.floor)))
        return changes_of(call, after, limit)

    def trim_feed(self, before: Revision) raises StoreError -> UInt64:
        """Deletes the feed rows through `before`, held to the committed head;
        how many."""
        var through = Int64.MAX
        if before.n <= UInt64(Int64.MAX):
            through = Int64(before.n)
        for _ in range(MAX_ATTEMPTS):
            try:
                var env = self._env()
                var tx = start(env)
                var removed = tx.trim(through)
                commit_tx(env.pool, tx, 0)
                return removed
            except failure:
                self._again(failure)
        raise _exhausted()  # cov: unreachable 200 rollbacks for a serialization failure or deadlock in a row cannot be arranged by a test

    def reap_expired(self) raises StoreError -> Int:
        """Removes the keys the clock has expired, with an `Expire` feed row
        each; how many."""
        for _ in range(MAX_ATTEMPTS):
            try:
                var env = self._env()
                var tx = start(env)
                var reaped = tx.reap()
                _ = tx.flush()
                commit_tx(env.pool, tx, 0)
                return reaped
            except failure:
                self._again(failure)
        raise _exhausted()  # cov: unreachable 200 rollbacks for a serialization failure or deadlock in a row cannot be arranged by a test

    def commit_stats(self) -> CommitStats:
        """Transactions committed and syncs made."""
        ref pool = self._pool[]
        return CommitStats(pool.txns(), pool.syncs())

    def now(self) raises StoreError -> StoreTime:
        """The store's clock now: the injected clock's, or the database's, read
        as every other call reads it (a database that cannot be reached is the
        call's error, never a reading of the origin)."""
        if self._clock:
            return StoreTime.of(self._clock.value())
        var call = NowCall()
        read(self._pool, call)
        return to_time(call.us)

    def notify(self, notices: List[Notice]):
        """Sends `notices` on a session of the pool, in one statement; a
        failure drops them (the rows decide, and a listener polls for them)."""
        var call = SendCall(notices)
        try:
            read(self._pool, call)
        except:
            pass
