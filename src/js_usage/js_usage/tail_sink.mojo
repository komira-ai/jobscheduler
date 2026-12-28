# =============================================================================
# tail_sink.mojo: the tail counters in a state store, under `TAIL_PREFIX`.
#
# The port of `StoreTailSink` of crates/js-usage/src/tail.rs (the values, the
# errors and the stored form of the rows are in `js_usage.tail`).
#
# A write adds a delta to the stored values: it reads the rows, and writes the new
# values in one transaction conditional on the version of every row it read
# (absent for a row not yet written) and of the edges row. A transaction that
# meets a changed row is read and tried again, up to `TAIL_WRITE_TRIES` times. So
# two writers, or two boots one after the other, each add their own counts:
# neither loses nor doubles the other's. The server never resets the rows; only
# a person deleting them does.
#
# A stored set made with other edges is refused (`TailSinkError.other_edges`):
# its buckets mean other ranges, so they are neither read nor added to, and the
# rows are left as they are. So is one whose edges row does not read
# (`unreadable`) and counter rows with no edges row (`no_edges`). A counter row of
# a newer version (a later build that stores a field another way) is skipped, read
# as zero and counted (`TailSinkCounters.rows_skipped`), and never overwritten.
#
# `add` only merges the delta into the counts waiting to be written, so it never
# waits on the store; `flush` writes them, and the server calls it where it
# writes the rest of usage, on the pool for blocking calls.
#
# Differences from the Rust code:
# - `StoreTailSink[S]` holds the store behind an `ArcPointer` and its state in a
#   `TailCell` behind another. A copy is another handle on the same sink.
# - The gate of Rust (a mutex, a condition variable and a count of waiters, so a
#   test can see a flush wait) is the cell's `flushing` spin lock, held for the
#   whole of a flush and released on every way out; `add` never takes it. The
#   cell's `waiting` counts the flushes that asked for the lock and do not hold
#   it yet: a flush adds one before it takes the lock and takes one away once it
#   holds it.
# - A flush that fails raises the error (Rust returns `Err`); the counts of a
#   store failure or a conflict are put back before it raises.
# - `new` takes the edges as a list of `TAIL_BUCKETS - 1` values.
# =============================================================================

from std.memory import ArcPointer

from js_state import Cond, Entry, Store, Txn, Versioned

from .tail import (
    COUNTERS,
    EDGES,
    TAIL_BUCKETS,
    TAIL_PREFIX,
    TAIL_WRITE_TRIES,
    TailCell,
    TailDelta,
    TailFlush,
    TailSink,
    TailSinkCounters,
    TailSinkError,
    TailTotals,
    decode_edges,
    decode_value,
    encode_edges,
    encode_value,
    index_of,
    key_of,
    merge_pending,
    name_of,
)


struct _Stored(Copyable, Movable):
    """The tail rows as one scan found them."""

    # The edges row, if there is one.
    var edges: Optional[Versioned]
    # Each counter's row, if it has one.
    var rows: List[Optional[Versioned]]

    def __init__(out self):
        self.edges = Optional[Versioned]()
        self.rows = List[Optional[Versioned]]()
        for _ in range(COUNTERS):
            self.rows.append(Optional[Versioned]())

    def any_row(self) -> Bool:
        """Whether any counter has a row."""
        for i in range(len(self.rows)):
            if self.rows[i]:
                return True
        return False


struct StoreTailSink[S: Store](TailSink, Copyable):
    """The tail counters in a state store, under `TAIL_PREFIX`."""

    var _store: ArcPointer[Self.S]
    var _edges: List[Int64]
    var _cell: ArcPointer[TailCell]

    def __init__(out self, var store: ArcPointer[Self.S], edges: List[Int64]):
        """The counters kept in `store`, bucketed by `edges` (`TAIL_BUCKETS - 1`
        of them; the edges the rows of an earlier release were bucketed by are
        `[-300_000, -60_000, -10_000, 0, 10_000, 60_000, 300_000]`)."""
        self._store = store^
        self._edges = edges.copy()
        self._cell = ArcPointer[TailCell](TailCell())

    def cell(self) -> ArcPointer[TailCell]:
        """The state of the sink, a handle on the same cell."""
        return self._cell.copy()

    def pending(self) -> TailDelta:
        """The counts added and not yet written."""
        ref state = self._cell[]
        state.mutex.lock()
        var out = state.pending.copy()
        state.mutex.unlock()
        return out^

    def add(self, delta: TailDelta):
        """Merges `delta` into the counts waiting to be written."""
        merge_pending(self._cell, delta)

    def counters(self) -> TailSinkCounters:
        """What the sink has counted."""
        ref state = self._cell[]
        state.mutex.lock()
        var out = state.counters
        state.mutex.unlock()
        return out

    def load(self) raises TailSinkError -> TailTotals:
        """The counters stored so far. Raises a store error when the store
        fails, `other_edges` when the rows were bucketed by other edges,
        `unreadable` when the edges row does not read and `no_edges` when counter
        rows have no edges row."""
        var stored = self._scan()
        self._check_set(stored)
        var values = List[Int128](length=COUNTERS, fill=Int128(0))
        for i in range(COUNTERS):
            if not stored.rows[i]:
                continue
            try:
                values[i] = decode_value(i, stored.rows[i].value().value)
            except:
                self._skipped()
        return TailTotals.from_values(values)

    def flush(self) raises TailSinkError -> TailFlush:
        """Writes the counts waiting to be written, after any flush already
        under way has ended. On a store failure or a conflict they keep waiting
        for the next flush, with whatever was added meanwhile, and the failure is
        counted (`TailSinkCounters.writes_failed`); on a refusal (other edges, an
        edges row that does not read, counter rows with no edges row) they are
        dropped and counted, since they can never be written beside those rows.
        With nothing waiting the store is not asked (`TailFlush.Idle`). Raises
        the `TailSinkError` when the write did not land."""
        ref state = self._cell[]
        _ = state.waiting.fetch_add(Int64(1))
        state.flushing.lock()
        _ = state.waiting.fetch_sub(Int64(1))
        try:
            var out = self._flush_held()
            state.flushing.unlock()
            return out
        except e:
            state.flushing.unlock()
            raise e^

    def _flush_held(self) raises TailSinkError -> TailFlush:
        """A flush, with the `flushing` lock held."""
        ref state = self._cell[]
        state.mutex.lock()
        var delta = state.pending.copy()
        state.pending = TailDelta()
        state.mutex.unlock()
        if delta.is_empty():
            return TailFlush.Idle
        var failure = Optional[TailSinkError]()
        try:
            self._write(delta)
        except e:
            failure = Optional[TailSinkError](e^)
        if not failure:
            return TailFlush.Written
        state.mutex.lock()
        state.counters.writes_failed += 1
        var kind = failure.value().kind
        if kind == TailSinkError.STORE or kind == TailSinkError.CONFLICT:
            state.pending.merge(delta)
        state.mutex.unlock()
        raise failure.take()

    def _scan(self) raises TailSinkError -> _Stored:
        """The tail rows in the store, one scan."""
        var stored = _Stored()
        var rows = List[Entry]()
        try:
            rows = self._store[].scan_prefix(TAIL_PREFIX)
        except e:
            raise TailSinkError.store(e)
        for r in range(len(rows)):
            var key = rows[r].key.copy()
            var name = String(
                key[byte=TAIL_PREFIX.byte_length() : key.byte_length()]
            )
            if name == EDGES:
                stored.edges = Optional[Versioned](rows[r].row.copy())
                continue
            var found = index_of(name)
            # A row of a field this build does not know is a later build's.
            if found:
                stored.rows[found.value()] = Optional[Versioned](rows[r].row.copy())
        return stored^

    def _check_set(self, stored: _Stored) raises TailSinkError:
        """Refuses a stored set this build cannot add to: one whose edges are not
        this build's, or do not read, or counter rows with no edges row beside
        them."""
        if stored.edges:
            self._check_edges(stored.edges.value())
        elif stored.any_row():
            raise TailSinkError.no_edges()

    def _check_edges(self, edges: Versioned) raises TailSinkError:
        """Refuses a stored set whose edges are not this build's."""
        var found = List[Int64]()
        try:
            found = decode_edges(edges.value)
        except reason:
            raise TailSinkError.unreadable(key_of(EDGES), reason)
        if found != self._edges:
            raise TailSinkError.other_edges(found, self._edges)

    def _skipped(self):
        """Counts a counter row passed over."""
        ref state = self._cell[]
        state.mutex.lock()
        state.counters.rows_skipped += 1
        state.mutex.unlock()

    def _write(self, delta: TailDelta) raises TailSinkError:
        """Adds `delta` to the stored rows: one transaction conditional on every
        row read, read and tried again while another writer got in first."""
        var more = delta.values()
        for _ in range(TAIL_WRITE_TRIES):
            var stored = self._scan()
            self._check_set(stored)
            var edges_key = key_of(EDGES)
            var txn = Txn()
            if stored.edges:
                txn = txn^.check(
                    edges_key.copy(), Cond.version(stored.edges.value().version)
                )
            else:
                txn = txn^.put(
                    edges_key.copy(), encode_edges(self._edges), Cond.absent()
                )
            for i in range(COUNTERS):
                if more[i] == 0:
                    continue
                var old = Int128(0)
                var cond = Cond.absent()
                if stored.rows[i]:
                    var row = stored.rows[i].value().copy()
                    try:
                        old = decode_value(i, row.value)
                        cond = Cond.version(row.version)
                    except:
                        # Never overwrite a row this build does not read.
                        self._skipped()
                        continue
                txn = txn^.put(
                    key_of(name_of(i)), encode_value(i, old + more[i]), cond
                )
            var committed = False
            try:
                var outcome = self._store[].txn(txn^)
                committed = outcome.is_ok()
            except e:
                raise TailSinkError.store(e)
            if committed:
                return
        raise TailSinkError.conflict(TAIL_WRITE_TRIES)
