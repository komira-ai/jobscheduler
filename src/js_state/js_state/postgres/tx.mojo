# =============================================================================
# tx.mojo: one database transaction of the store: locks the keys a `Txn`
# names, judges its preconditions against what it locked, and keeps its writes
# until its tail, which takes their revisions from the commit head and writes
# the rows, feed rows and head together.
#
# The port of crates/js-state/src/postgres/tx.rs (`Row`, `Revs`, `Tx`,
# `keys_of`).
#
# The transaction runs read committed. Its body locks every key it reads or
# writes, in key order within one statement: a key with a row is locked
# (`FOR UPDATE` semantics, through `INSERT ... ON CONFLICT DO UPDATE ... WHERE
# false`, which locks the row it conflicts with and changes nothing), and a key
# with none is reserved by the same statement with an uncommitted placeholder
# row, which no other transaction sees and which makes any other writer of the
# key wait on the key's unique index until this one ends. A locked row is the
# latest committed one and stays so to the end, and a reserved key stays
# absent: the preconditions judged on them hold at the commit.
#
# The commit head is one row. Only the tail takes it: `LOCK TABLE head` (the
# mode every release takes, so writers of an older release queue the same
# way), then the head moves by the number of writes, then one statement writes
# the feed rows, the rows and the deletes (placeholders included), then the
# commit. The head is held for those statements and the commit's flush and for
# nothing else, so revisions commit in the order they were taken and the feed
# has no gap a poller could step over (C5), while the bodies of any number of
# transactions run at once.
#
# Inside the transaction a written row's version is a provisional one, below
# zero, that no precondition can name; the revisions a transaction reports are
# settled by its tail (`Revs`).
#
# Differences from the Rust code:
# - Rust's `BTreeMap` and `BTreeSet` are sorted lists searched by bytewise
#   comparison of the keys (`search`), which is the order of the key column.
# - `claim_rows` (the path of `PostgresStore::claim`) is not here: this port has
#   no `claim`.
# - The transaction owns its loan of a session (`Pooled`); its destructor rolls
#   back an open transaction and marks the session broken when the rollback
#   fails, as Rust's `Drop` does, and the loan then goes back to the pool.
# - `flaw` is `sequence`: only the sequence flaw changes what a transaction
#   does. The injected clock reading is in microseconds (`over`).
# =============================================================================

from db_postgres.wire.pg_types import PgRows, PgValue

from ..scan import compare_keys
from ..types import Commit, Conflict, Cond, Op, Outcome, Revision, Txn
from .fail import Fail
from .pool import Pooled
from .rows import (
    cell_bytes,
    cell_int2,
    cell_int8,
    cell_opt_bytes,
    cell_opt_int8,
    cell_text,
    value_byteas,
    value_int2s,
    value_int8,
    value_int8s,
    value_int8s_opt,
    value_over,
    value_text,
    value_texts,
)

comptime KIND_PUT: Int16 = 0
comptime KIND_DELETE: Int16 = 1
comptime KIND_EXPIRE: Int16 = 2

comptime _LOCK_HEAD = "LOCK TABLE head IN SHARE UPDATE EXCLUSIVE MODE"


def micros(ns: UInt64) -> Int64:
    """A duration of `ns` nanoseconds in whole microseconds, saturating."""
    var us = ns // 1000
    if us > UInt64(Int64.MAX):
        return Int64.MAX
    return Int64(us)


@fieldwise_init
struct Spot(ImplicitlyCopyable, Copyable, Movable):
    """Where a key is, or would go, in a sorted list of keys."""

    var at: Int
    var found: Bool


def search(keys: List[String], key: String) -> Spot:
    """The place of `key` in `keys`, which is sorted bytewise and holds each
    key once: its index when it is there, else the index it would go to."""
    var low = 0
    var high = len(keys)
    while low < high:
        var mid = (low + high) // 2
        var order = compare_keys(keys[mid], key)
        if order == 0:
            return Spot(mid, True)
        if order < 0:
            low = mid + 1
        else:
            high = mid
    return Spot(low, False)


struct Row(Copyable, Movable):
    """A stored row, as loaded."""

    var value: List[UInt8]
    var version: Int64
    var expires_us: Optional[Int64]

    def __init__(
        out self,
        var value: List[UInt8],
        version: Int64,
        expires_us: Optional[Int64],
    ):
        self.value = value^
        self.version = version
        self.expires_us = expires_us

    @staticmethod
    def read(rows: PgRows, i: Int, first: Int) raises Fail -> Row:
        """The row in the three columns from `first` (value, version,
        expires_us) of row `i` of `rows`."""
        return Row(
            cell_bytes(rows, i, first),
            cell_int8(rows, i, first + 1),
            cell_opt_int8(rows, i, first + 2),
        )

    def live(self, now: Int64) -> Bool:
        """Whether the row is live at `now` (microseconds)."""
        if not self.expires_us:
            return True
        return self.expires_us.value() > now


struct Keyed(Copyable, Movable):
    """A key with the row it holds."""

    var key: String
    var row: Row

    def __init__(out self, var key: String, var row: Row):
        self.key = key^
        self.row = row^


struct Write(Copyable, Movable):
    """One write the tail makes: a feed row, in the order the transaction made
    them."""

    var key: String
    var kind: Int16
    var value: Optional[List[UInt8]]

    def __init__(
        out self, var key: String, kind: Int16, var value: Optional[List[UInt8]]
    ):
        self.key = key^
        self.kind = kind
        self.value = value^


struct Revs(Copyable, Movable):
    """The revisions a tail took. A transaction reports provisional revisions:
    the number of writes made before its result was decided; `settle` turns
    one into the revision of that write, or, for none, into the head the
    transaction committed on."""

    # The head below this transaction's writes (0 under the sequence flaw,
    # which has none).
    var base: Int64
    # The revision of each write, in order.
    var taken: List[Int64]

    def __init__(out self, base: Int64, var taken: List[Int64]):
        self.base = base
        self.taken = taken^

    def settle(self, commit: Commit) -> Commit:
        """`commit` with its provisional revision replaced by the real one."""
        var rev = self.base
        var at = commit.revision.n
        if at >= 1 and at <= UInt64(len(self.taken)):
            rev = self.taken[Int(at) - 1]
        var number = UInt64(0)
        if rev > 0:
            number = UInt64(rev)
        return Commit(Revision(number), commit.counters.copy())

    def settle_outcome(self, outcome: Outcome) -> Outcome:
        """`outcome`, with the revision of a commit settled."""
        if outcome.is_ok():
            return Outcome.ok(self.settle(outcome.commit()))
        return outcome.copy()


def keys_of_txn(txn: Txn) -> List[String]:
    """The keys the operations of `txn` name, in the order they name them."""
    var keys = List[String]()
    for i in range(len(txn.ops)):
        if txn.ops[i].has_cond():
            keys.append(txn.ops[i].key.copy())
    return keys^


def keys_of(batch: List[Txn]) -> List[String]:
    """The keys the operations of `batch` name, in the order they name
    them."""
    var keys = List[String]()
    for t in range(len(batch)):
        keys.extend(keys_of_txn(batch[t]))
    return keys^


struct _Loaded(Movable):
    """What the statements that lock a transaction's keys answered."""

    # The keys the reservation inserted a placeholder for, sorted.
    var reserved: List[String]
    # The rows the load statement answered, with the store's time it read.
    var keys: List[String]
    var rows: List[Row]
    var now: Int64

    def __init__(out self):
        self.reserved = List[String]()
        self.keys = List[String]()
        self.rows = List[Row]()
        self.now = 0


struct Tx(Movable):
    """One database transaction of the store, on a session on loan."""

    var _loan: Pooled
    # The injected clock reading, or absent for the database's clock.
    var _over: Optional[Int64]
    # The store's time: read when the transaction opens, and again after every
    # statement that may have waited for a lock, never going back.
    var _now: Int64
    var _sequence: Bool
    # Every key this transaction has locked or written, as it stands now,
    # sorted; `_rows[i]` is the row of `_keys[i]`, absent for a key with none.
    # A key's row is locked, or reserved, so it stays what was loaded.
    var _keys: List[String]
    var _rows: List[Optional[Row]]
    # The keys this transaction reserved with a placeholder row, sorted.
    var _reserved: List[String]
    # The writes to make at the tail, in order.
    var _writes: List[Write]
    # Something besides the writes must be made durable: a counter moved, or
    # feed rows were trimmed.
    var _kept: Bool
    var _open: Bool

    def __init__(
        out self, var loan: Pooled, over: Optional[Int64], sequence: Bool
    ):
        self._loan = loan^
        self._over = over
        self._now = 0
        self._sequence = sequence
        self._keys = List[String]()
        self._rows = List[Optional[Row]]()
        self._reserved = List[String]()
        self._writes = List[Write]()
        self._kept = False
        self._open = True

    @staticmethod
    def begin(
        var loan: Pooled, over: Optional[Int64], sequence: Bool
    ) raises Fail -> Tx:
        """Opens a transaction on `loan`. `over` is an injected clock reading
        in microseconds, or absent for the database's own clock. The session
        is judged here, as no transaction exists to roll back on drop: one
        that met a closed connection must not go back to the pool."""
        try:
            _ = loan.session.value().conn.execute(
                "BEGIN ISOLATION LEVEL READ COMMITTED"
            )
        except failure:
            loan.session.value().note_failure(failure)
            raise failure.copy()
        var tx = Tx(loan^, over, sequence)
        var read = tx._read_now()
        tx._now = read
        return tx^

    def __deinit__(deinit self):
        if self._open:
            try:
                _ = self._loan.session.value().conn.execute("ROLLBACK")
            except:
                self._loan.session.value().broken = True

    def _read_now(mut self) raises Fail -> Int64:
        """The store's time, read on the session."""
        ref s = self._loan.session.value()
        var params = List[PgValue]()
        params.append(value_over(self._over))
        var rows = s.conn.query_prepared(s.st.now, params)
        return cell_int8(rows, 0, 0)

    def now(self) -> Int64:
        """The store's time as the transaction read it last."""
        return self._now

    def apply_alone(mut self, txn: Txn) raises Fail -> Outcome:
        """`txn` alone, its body and its tail: its keys locked, its
        preconditions judged and its writes made, with the revisions
        settled."""
        var result = self.apply(txn)
        var revs = self.flush()
        return revs.settle_outcome(result)

    def hold_head(mut self) raises Fail:
        """Takes the commit head now, before anything is read, and reads the
        clock again after the wait: until this transaction ends no other
        transaction's writes commit, so what it reads without a lock
        (`peek`, `read_prefix`) is what its commit finds."""
        ref s = self._loan.session.value()
        _ = s.conn.execute(_LOCK_HEAD)
        var params = List[PgValue]()
        params.append(value_over(self._over))
        var rows = s.conn.query_prepared(s.st.now, params)
        var read = cell_int8(rows, 0, 0)
        if read > self._now:
            self._now = read

    def dirty(self) -> Bool:
        """Whether the commit makes anything durable."""
        return self._kept or len(self._writes) > 0

    def flush(mut self) raises Fail -> Revs:
        """The tail: takes the revisions of the writes, under the commit head,
        and makes the writes, the deletes and the placeholders' removal in one
        statement. A transaction that wrote nothing takes no lock and reads
        the committed head; one that keeps nothing (`dirty` is false) writes
        nothing, as its commit rolls back."""
        var count = Int64(len(self._writes))
        var revs = Revs(0, List[Int64]())
        ref s = self._loan.session.value()
        if self._sequence:
            var params = List[PgValue]()
            params.append(value_int8(count))
            var rows = s.conn.query_prepared(s.st.seq, params)
            for i in range(rows.__len__()):
                revs.taken.append(cell_int8(rows, i, 0))
        elif count == 0:
            var rows = s.conn.query_prepared(s.st.head_read, List[PgValue]())
            revs.base = cell_int8(rows, 0, 0)
        else:
            _ = s.conn.execute(_LOCK_HEAD)
            var params = List[PgValue]()
            params.append(value_int8(count))
            var rows = s.conn.query_prepared(s.st.head_move, params)
            var top = cell_int8(rows, 0, 0)
            revs.base = top - count
            var rev = revs.base + 1
            while rev <= top:
                revs.taken.append(rev)
                rev += 1
        if self.dirty():
            self._write(revs)
        return revs^

    def _write(mut self, revs: Revs) raises Fail:
        """The tail's one write statement: the feed rows at their revisions,
        each key's row as the transaction leaves it (at the revision of its
        last write), and the deletes of the keys it leaves absent that hold a
        row or a placeholder."""
        var last_keys = List[String]()
        var last_revs = List[Int64]()
        var feed_revs = List[Int64]()
        var feed_keys = List[String]()
        var feed_kinds = List[Int16]()
        var feed_values = List[Optional[List[UInt8]]]()
        var n = len(self._writes)
        if len(revs.taken) < n:
            n = len(revs.taken)  # cov: unreachable the tail takes one revision for each write, so it never has fewer revisions than writes
        for i in range(n):
            ref w = self._writes[i]
            var rev = revs.taken[i]
            var at = search(last_keys, w.key)
            if at.found:
                last_revs[at.at] = rev
            else:
                last_keys.insert(at.at, w.key.copy())
                last_revs.insert(at.at, rev)
            feed_revs.append(rev)
            feed_keys.append(w.key.copy())
            feed_kinds.append(w.kind)
            feed_values.append(w.value.copy())
        var touched = last_keys.copy()
        for i in range(len(self._reserved)):
            var at = search(touched, self._reserved[i])
            if not at.found:
                touched.insert(at.at, self._reserved[i].copy())
        var put_keys = List[String]()
        var put_values = List[Optional[List[UInt8]]]()
        var put_versions = List[Int64]()
        var put_expiries = List[Optional[Int64]]()
        var gone = List[String]()
        for i in range(len(touched)):
            var cached = search(self._keys, touched[i])
            var wrote = search(last_keys, touched[i])
            # A key left with a row was written (a reserved key never written
            # holds only its placeholder, and is absent).
            if cached.found and Bool(self._rows[cached.at]) and wrote.found:
                ref row = self._rows[cached.at].value()
                put_keys.append(touched[i].copy())
                put_values.append(Optional[List[UInt8]](row.value.copy()))
                put_versions.append(last_revs[wrote.at])
                put_expiries.append(row.expires_us.copy())
            else:
                gone.append(touched[i].copy())
        var params = List[PgValue]()
        params.append(value_int8s(feed_revs))
        params.append(value_texts(feed_keys))
        params.append(value_int2s(feed_kinds))
        params.append(value_byteas(feed_values))
        params.append(value_texts(put_keys))
        params.append(value_byteas(put_values))
        params.append(value_int8s(put_versions))
        params.append(value_int8s_opt(put_expiries))
        params.append(value_texts(gone))
        ref s = self._loan.session.value()
        _ = s.conn.execute_prepared(s.st.write, params)

    def commit(mut self) raises Fail:
        """Makes the transaction durable, or, when it keeps nothing, rolls it
        back: its placeholders go with it."""
        self._open = False
        var end = String("ROLLBACK")
        if self.dirty():
            end = String("COMMIT")
        ref s = self._loan.session.value()
        try:
            _ = s.conn.execute(end)
        except failure:
            # A refusal from the server leaves the session usable. A lost
            # connection, including the server's FATAL as it ends the backend,
            # leaves it unknown whether the commit happened, and the session is
            # not reused.
            s.note_failure(failure)
            raise failure.copy()

    def _set(mut self, key: String, var row: Optional[Row]):
        """Records what the transaction knows of `key`: its row, or none."""
        var at = search(self._keys, key)
        if at.found:
            self._rows[at.at] = row^
        else:
            self._keys.insert(at.at, key.copy())
            self._rows.insert(at.at, row^)

    def remember(mut self, key: String, var row: Row):
        """Adds `row`, which the transaction has locked, to what it knows (a
        claim locked it)."""
        self._set(key, Optional[Row](row^))

    def _fetch(mut self, wanted: List[String]) raises Fail -> _Loaded:
        """Reserves the keys of `wanted` (sorted, none known yet) and, unless
        the reservation took them all, loads their rows and reads the clock
        again, after any wait for those locks."""
        var out = _Loaded()
        ref s = self._loan.session.value()
        var params = List[PgValue]()
        params.append(value_texts(wanted))
        var found = s.conn.query_prepared(s.st.reserve, params)
        for i in range(found.__len__()):
            var key = cell_text(found, i, 0)
            var at = search(out.reserved, key)
            if not at.found:
                out.reserved.insert(at.at, key^)
        # Every key now has a row this transaction sees: its locked row or its
        # own placeholder. A key it reserved holds no row, so when it reserved
        # them all (a transaction that creates keys, as a submit's does) there
        # is nothing to load and nothing for the clock to judge.
        if len(out.reserved) == len(wanted):
            return out^
        var again = List[PgValue]()
        again.append(value_texts(wanted))
        again.append(value_over(self._over))
        var rows = s.conn.query_prepared(s.st.load, again)
        for i in range(rows.__len__()):
            out.keys.append(cell_text(rows, i, 0))
            out.rows.append(Row.read(rows, i, 1))
            var read = cell_int8(rows, i, 4)
            if read > out.now:
                out.now = read
        return out^

    def load(mut self, keys: List[String]) raises Fail:
        """Locks or reserves the keys of `keys` that are not known yet, in key
        order in one statement, loads their rows, and expires those the clock
        has passed."""
        var wanted = List[String]()
        for i in range(len(keys)):
            if search(self._keys, keys[i]).found:
                continue
            var at = search(wanted, keys[i])
            if not at.found:
                wanted.insert(at.at, keys[i].copy())
        if len(wanted) > 0:
            var loaded = self._fetch(wanted)
            for i in range(len(wanted)):
                self._set(wanted[i], Optional[Row]())
            for i in range(len(loaded.keys)):
                if loaded.now > self._now:
                    self._now = loaded.now
                if search(loaded.reserved, loaded.keys[i]).found:
                    continue
                self._set(loaded.keys[i], Optional[Row](loaded.rows[i].copy()))
            for i in range(len(loaded.reserved)):
                var at = search(self._reserved, loaded.reserved[i])
                if not at.found:
                    self._reserved.insert(at.at, loaded.reserved[i].copy())
        for i in range(len(keys)):
            var at = search(self._keys, keys[i])
            if at.found and Bool(self._rows[at.at]):
                if not self._rows[at.at].value().live(self._now):
                    self._expire(keys[i])

    def _record(
        mut self, key: String, kind: Int16, var value: Optional[List[UInt8]]
    ) -> Int64:
        """Records a write and returns its provisional revision (how many
        writes there are)."""
        self._writes.append(Write(key.copy(), kind, value^))
        return Int64(len(self._writes))

    def _expire(mut self, key: String):
        """Records the expiry of `key`: it holds no row now."""
        _ = self._record(key, KIND_EXPIRE, Optional[List[UInt8]]())
        self._set(key, Optional[Row]())

    def reap(mut self) raises Fail -> Int:
        """Removes every key the clock has expired, one `Expire` row each, in
        key order."""
        var keys = List[String]()
        var now = self._now
        ref s = self._loan.session.value()
        var params = List[PgValue]()
        params.append(value_int8(now))
        var rows = s.conn.query_prepared(s.st.due, params)
        for i in range(rows.__len__()):
            keys.append(cell_text(rows, i, 0))
        for i in range(len(keys)):
            self._expire(keys[i])
        return len(keys)

    def trim(mut self, before: Int64) raises Fail -> UInt64:
        """Deletes the feed rows at or below `before` or the committed head,
        whichever is lower; how many. Every revision at or below the committed
        head has committed, and none above it is touched. (Under the sequence
        flaw nothing moves the head, so a trim deletes nothing.)"""
        ref s = self._loan.session.value()
        var params = List[PgValue]()
        params.append(value_int8(before))
        var removed = s.conn.execute_prepared(s.st.trim, params)
        if removed > 0:
            self._kept = True
        return UInt64(removed)

    def lock_keys(mut self, keys: List[String]) raises Fail -> Int:
        """Locks the live rows of `keys`, skipping rows another transaction
        holds, and keeps them as the transaction's own. How many it got."""
        var got = List[Keyed]()
        ref s = self._loan.session.value()
        var params = List[PgValue]()
        params.append(value_texts(keys))
        params.append(value_int8(self._now))
        var rows = s.conn.query_prepared(s.st.claim_keys, params)
        for i in range(rows.__len__()):
            got.append(Keyed(cell_text(rows, i, 0), Row.read(rows, i, 1)))
        for i in range(len(got)):
            self._set(got[i].key, Optional[Row](got[i].row.copy()))
        return len(got)

    def peek(mut self, key: String) raises Fail -> Optional[Row]:
        """The live row at `key` as committed, read without a lock. A decided
        claim reads this way while it holds the head (`hold_head`), so no one
        else can change it before the transaction ends; the rows it has locked
        by then are its claimed rows, unchanged."""
        ref s = self._loan.session.value()
        var params = List[PgValue]()
        params.append(value_text(key))
        params.append(value_int8(self._now))
        var rows = s.conn.query_prepared(s.st.get, params)
        if rows.__len__() == 0:
            return Optional[Row]()
        return Optional[Row](Row.read(rows, 0, 0))

    def read_prefix(mut self, prefix: String) raises Fail -> List[Keyed]:
        """The live rows under `prefix` as committed, in key order, read
        without a lock, as `peek` reads one."""
        ref s = self._loan.session.value()
        var rest = List[PgValue]()
        rest.append(value_int8(self._now))
        var rows = s.st.scan.query(s.conn, prefix, rest)
        var out = List[Keyed]()
        for i in range(rows.__len__()):
            out.append(Keyed(cell_text(rows, i, 0), Row.read(rows, i, 1)))
        return out^

    def _version_of(self, key: String) -> Optional[Int64]:
        """The version of the row this transaction holds at `key`, absent when
        it knows none."""
        var at = search(self._keys, key)
        if at.found and Bool(self._rows[at.at]):
            return Optional[Int64](self._rows[at.at].value().version)
        return Optional[Int64]()

    def apply(mut self, txn: Txn) raises Fail -> Outcome:
        """Applies one transaction on top of what this database transaction
        has done so far. Every precondition is judged before the first write,
        so a conflict writes nothing. The commit's revision is provisional
        until the tail settles it (`Revs.settle`)."""
        self.load(keys_of_txn(txn))
        for index in range(len(txn.ops)):
            ref op = txn.ops[index]
            if not op.has_cond():
                continue
            var held = self._version_of(op.key)
            var met = True
            if op.cond.is_absent():
                met = not held
            elif op.cond.is_version():
                met = False
                if held:
                    var wanted = op.cond.version_value().n
                    met = (
                        wanted <= UInt64(Int64.MAX)
                        and Int64(wanted) == held.value()
                    )
            if not met:
                return Outcome.err(Conflict(index, op.key.copy()))

        var counters = List[UInt64]()
        for index in range(len(txn.ops)):
            ref op = txn.ops[index]
            if op.kind == Op.PUT:
                var expires = Optional[Int64]()
                if op.ttl_ns:
                    var span = micros(op.ttl_ns.value())
                    if self._now > Int64.MAX - span:
                        expires = Optional[Int64](Int64.MAX)  # cov: unreachable the store time and the ttl are each at most 2^64/1000 microseconds, so their sum cannot pass Int64.MAX
                    else:
                        expires = Optional[Int64](self._now + span)
                var at = self._record(
                    op.key, KIND_PUT, Optional[List[UInt8]](op.value.copy())
                )
                self._set(
                    op.key,
                    Optional[Row](Row(op.value.copy(), -at, expires^)),
                )
            elif op.kind == Op.DELETE:
                if Bool(self._version_of(op.key)):
                    _ = self._record(
                        op.key, KIND_DELETE, Optional[List[UInt8]]()
                    )
                    self._set(op.key, Optional[Row]())
            elif op.kind == Op.NEXT:
                ref s = self._loan.session.value()
                var params = List[PgValue]()
                params.append(value_text(op.key))
                var rows = s.conn.query_prepared(s.st.counter, params)
                var value = cell_int8(rows, 0, 0)
                if value > 0:
                    counters.append(UInt64(value))
                else:
                    counters.append(UInt64(0))
                self._kept = True
        return Outcome.ok(
            Commit(Revision(UInt64(len(self._writes))), counters^)
        )
