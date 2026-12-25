# =============================================================================
# fake_data.mojo: the tables the in-memory back end keeps and the range walk
# over them (module only).
#
# The port of the private types of `fake.rs` (crates/js-state/src/fake.rs):
# `Row`, `Data` and `Seen`, and of its scan pieces: `Fake::flawed`'s
# `included`, the `BTreeMap::range` walk over a `KeySpan`, and the cursor
# snapshot of the scan flaws. `Fake` (fake.mojo) holds two `FakeData` values,
# the live copy and the durable copy, does every read and write of them under
# its lock, and decides which flaw to ask the scan functions for; nothing here
# reads a flaw.
#
# Differences from the Rust code:
# - The Rust maps (`BTreeMap`) are sorted `List`s searched by bisection: the
#   keys of the rows and of the counters, and the feed in revision order. Keys
#   compare bytewise on their UTF-8, as Rust's `str::cmp` does.
# - The scan range is the pair of positions of a bisection in the sorted key
#   list, not a `BTreeMap::range` iterator.
# - A `Check`/`Put`/`Delete` precondition that fails is an `Optional[Conflict]`
#   (None for "met"), where Rust has `Result<(), Conflict>`; a transaction's
#   write answers an `Outcome`.
# - `FakeSeen` (what a claim's decision reads) holds a copy of the rows, where
#   Rust borrows the live data: Mojo has no borrow that can sit in a struct
#   without an origin parameter, and a decision only reads.
# =============================================================================

from .clock import StoreTime
from .types import (
    Change,
    Commit,
    Cond,
    Conflict,
    Entry,
    Event,
    Outcome,
    Revision,
    StoreError,
    Txn,
    Version,
    Versioned,
)
from .scan import Bound, KeySpan
from .store import TxnRead


def less(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b`: the order of their UTF-8 bytes."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var common = min(len(x), len(y))
    for i in range(common):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


def starts_with(text: String, prefix: String) -> Bool:
    """Whether `text` begins with `prefix`, byte for byte."""
    var x = text.as_bytes()
    var p = prefix.as_bytes()
    if len(p) > len(x):
        return False
    for i in range(len(p)):
        if x[i] != p[i]:
            return False
    return True


def ends_with_char_max(text: String) -> Bool:
    """Whether `text` ends with U+10FFFF, the last code point (its UTF-8 is
    F4 8F BF BF)."""
    var x = text.as_bytes()
    var n = len(x)
    if n < 4:
        return False
    return (
        x[n - 4] == 0xF4
        and x[n - 3] == 0x8F
        and x[n - 2] == 0xBF
        and x[n - 1] == 0xBF
    )


def lower_bound(keys: List[String], key: String) -> Int:
    """The index of the first key of the sorted `keys` that is not less than
    `key` (the length when every key is less)."""
    var lo = 0
    var hi = len(keys)
    while lo < hi:
        var mid = (lo + hi) // 2
        if less(keys[mid], key):
            lo = mid + 1
        else:
            hi = mid
    return lo


def entry_lower_bound(entries: List[Entry], key: String) -> Int:
    """`lower_bound` over the keys of a list of entries sorted by key."""
    var lo = 0
    var hi = len(entries)
    while lo < hi:
        var mid = (lo + hi) // 2
        if less(entries[mid].key, key):
            lo = mid + 1
        else:
            hi = mid
    return lo


@fieldwise_init
struct FakeRow(Copyable, Movable):
    """One stored key: its value, its version and when it expires."""

    var value: List[UInt8]
    var version: Version
    var expires_at: Optional[StoreTime]

    def alive(self, now: StoreTime) -> Bool:
        """Whether the row is still readable at `now`: it has no expiry or
        its expiry is after `now` (a row is expired at the reading that equals
        its expiry)."""
        if not self.expires_at:
            return True
        return self.expires_at.value() > now

    def versioned(self) -> Versioned:
        """The row as a read answers it."""
        return Versioned(
            self.value.copy(), self.version, self.expires_at.copy()
        )


struct FakeData(Copyable, Movable):
    """Everything one copy of the store holds: rows, counters, the change
    feed, the highest revision handed out and the feed's floor."""

    # The keys of the rows, ascending; `rows[i]` is the row of `row_keys[i]`.
    var row_keys: List[String]
    var rows: List[FakeRow]
    # The counters, ascending by name.
    var counter_names: List[String]
    var counter_values: List[UInt64]
    # The feed, ascending by revision.
    var feed: List[Change]
    # The highest revision handed out.
    var head: UInt64
    # The highest revision a trim has removed the feed through. It is kept
    # apart from the feed because the revisions have gaps (a delete of an
    # absent key takes one and writes no row), so the oldest row does not say
    # where the floor is.
    var trimmed: UInt64

    def __init__(out self):
        """An empty store."""
        self.row_keys = List[String]()
        self.rows = List[FakeRow]()
        self.counter_names = List[String]()
        self.counter_values = List[UInt64]()
        self.feed = List[Change]()
        self.head = 0
        self.trimmed = 0

    def rows_only(self) -> FakeData:
        """A copy that holds the rows and nothing else."""
        var out = FakeData()
        out.row_keys = self.row_keys.copy()
        out.rows = self.rows.copy()
        return out^

    def alloc(mut self, n: UInt64) -> UInt64:
        """Reserves `n` consecutive revisions and returns the first."""
        var base = self.head + 1
        self.head += n
        return base

    def row_index(self, key: String) -> Int:
        """The index of the row of `key` (live or not), or -1."""
        var at = lower_bound(self.row_keys, key)
        if at < len(self.row_keys) and self.row_keys[at] == key:
            return at
        return -1

    def live_index(self, key: String, now: StoreTime) -> Int:
        """The index of the live row of `key` at `now`, or -1."""
        var at = self.row_index(key)
        if at >= 0 and self.rows[at].alive(now):
            return at
        return -1

    def live_row(self, key: String, now: StoreTime) -> Optional[Versioned]:
        """What a read of `key` answers at `now`."""
        var at = self.live_index(key, now)
        if at < 0:
            return None
        return Optional[Versioned](self.rows[at].versioned())

    def put_row(mut self, key: String, var row: FakeRow):
        """Stores `row` under `key`, replacing a row there."""
        var at = lower_bound(self.row_keys, key)
        if at < len(self.row_keys) and self.row_keys[at] == key:
            self.rows[at] = row^
        else:
            self.row_keys.insert(at, key.copy())
            self.rows.insert(at, row^)

    def remove_row(mut self, key: String) -> Bool:
        """Removes the row of `key` (live or not); whether there was one."""
        var at = self.row_index(key)
        if at < 0:
            return False
        _ = self.row_keys.pop(at)
        _ = self.rows.pop(at)
        return True

    def prefix_rows(
        self, prefix: String, open_ended: Bool, now: StoreTime
    ) -> List[Entry]:
        """The live rows from `prefix` on whose key starts with it, in key
        order; with `open_ended` every live row at or past `prefix`."""
        var out = List[Entry]()
        var at = lower_bound(self.row_keys, prefix)
        while at < len(self.row_keys):
            if not open_ended and not starts_with(self.row_keys[at], prefix):
                break
            if self.rows[at].alive(now):
                out.append(
                    Entry(self.row_keys[at].copy(), self.rows[at].versioned())
                )
            at += 1
        return out^

    def check(
        self, key: String, cond: Cond, index: Int, now: StoreTime
    ) -> Optional[Conflict]:
        """None when `key` meets `cond` at `now`, else the conflict of the
        operation at `index`."""
        var at = self.live_index(key, now)
        var met: Bool
        if cond.is_any():
            met = True
        elif cond.is_absent():
            met = at < 0
        else:
            met = at >= 0 and self.rows[at].version == cond.version_value()
        if met:
            return None
        return Optional[Conflict](Conflict(index, key.copy()))

    def check_all(self, txn: Txn, now: StoreTime) -> Optional[Conflict]:
        """The first precondition of `txn` that does not hold, if any."""
        for index in range(len(txn.ops)):
            ref op = txn.ops[index]
            if op.has_cond():
                var verdict = self.check(op.key, op.cond, index, now)
                if verdict:
                    return verdict^
        return None

    def commit_checked(mut self, txn: Txn, now: StoreTime) -> Outcome:
        """Judges every precondition of `txn`, then writes it with the next
        revisions."""
        var verdict = self.check_all(txn, now)
        if verdict:
            return Outcome.err(verdict.value().copy())
        var base = self.alloc(txn.change_count())
        return self.write(txn, now, base, False)

    def next_counter(mut self, name: String) -> UInt64:
        """Increments the counter `name` (made at 0 when new); its new value."""
        var at = lower_bound(self.counter_names, name)
        if at < len(self.counter_names) and self.counter_names[at] == name:
            self.counter_values[at] += 1
            return self.counter_values[at]
        self.counter_names.insert(at, name.copy())
        self.counter_values.insert(at, UInt64(1))
        return 1

    def bump_counters(mut self, txn: Txn):
        """Increments the counter of each `Next` in `txn` (the counter flaw)."""
        for index in range(len(txn.ops)):
            ref op = txn.ops[index]
            if op.is_next():
                _ = self.next_counter(op.key)

    def trim(mut self, bound: UInt64) -> UInt64:
        """Deletes the feed rows at or below `bound` and raises the floor to
        it; how many rows went."""
        var cut = 0
        while cut < len(self.feed) and self.feed[cut].revision.n <= bound:
            cut += 1
        var keep = List[Change]()
        for i in range(cut, len(self.feed)):
            keep.append(self.feed[i].copy())
        self.feed = keep^
        if bound > self.trimmed:
            self.trimmed = bound
        return UInt64(cut)

    def feed_remove(mut self, revision: UInt64):
        """Removes the feed row of `revision`, if there is one."""
        for i in range(len(self.feed)):
            if self.feed[i].revision.n == revision:
                _ = self.feed.pop(i)
                return

    def emit(mut self, revision: UInt64, key: String, var event: Event):
        """Records a feed row at `revision`, in revision order (every
        revision is handed out once, so none has a row already)."""
        var change = Change(Revision(revision), key.copy(), event^)
        var at = 0
        while at < len(self.feed) and self.feed[at].revision.n < revision:
            at += 1
        self.feed.insert(at, change^)

    def reap(mut self, now: StoreTime) -> Int:
        """Removes the keys the clock has expired, one `Expire` row each; how
        many."""
        var due = List[String]()
        for i in range(len(self.rows)):
            if not self.rows[i].alive(now):
                due.append(self.row_keys[i].copy())
        for i in range(len(due)):
            var revision = self.alloc(1)
            _ = self.remove_row(due[i])
            self.emit(revision, due[i], Event.expire())
        return len(due)

    def write(
        mut self, txn: Txn, now: StoreTime, base: UInt64, check_each: Bool
    ) -> Outcome:
        """Applies `txn` with the revisions from `base` on. With `check_each`
        a precondition is judged as its operation applies, not before the
        first one (the partial-transaction flaw), and the operations before a
        failed one stay written."""
        var next_revision = base
        var wrote = Optional[Revision]()
        var counters = List[UInt64]()
        for index in range(len(txn.ops)):
            ref op = txn.ops[index]
            if check_each and op.has_cond():
                var verdict = self.check(op.key, op.cond, index, now)
                if verdict:
                    return Outcome.err(verdict.value().copy())
            if op.is_put():
                var revision = next_revision
                next_revision += 1
                var expires_at = Optional[StoreTime]()
                if op.ttl_ns:
                    expires_at = Optional[StoreTime](
                        now.saturating_add(op.ttl_ns.value())
                    )
                self.put_row(
                    op.key,
                    FakeRow(op.value.copy(), Version(revision), expires_at^),
                )
                self.emit(revision, op.key, Event.put(op.value.copy()))
                wrote = Optional[Revision](Revision(revision))
            elif op.is_delete():
                var revision = next_revision
                next_revision += 1
                if self.remove_row(op.key):
                    self.emit(revision, op.key, Event.delete())
                    wrote = Optional[Revision](Revision(revision))
            elif op.is_next():
                counters.append(self.next_counter(op.key))
        var committed = Revision(self.head)
        if wrote:
            committed = wrote.value()
        return Outcome.ok(Commit(committed, counters^))


struct FakeSeen(TxnRead):
    """What a decision of `Fake.claim_decide` reads: the live rows as they
    stood when the decision began, under the lock the fake holds."""

    var data: FakeData
    var now: StoreTime

    def __init__(out self, var data: FakeData, now: StoreTime):
        """A view of `data` (rows only are read) at `now`."""
        self.data = data^
        self.now = now

    def get(mut self, key: String) raises StoreError -> Optional[Versioned]:
        """The live row of `key`."""
        return self.data.live_row(key, self.now)

    def scan_prefix(mut self, prefix: String) raises StoreError -> List[Entry]:
        """The live rows under `prefix`, in key order."""
        return self.data.prefix_rows(prefix, False, self.now)


def included(bound: Bound) -> Bound:
    """`bound` with an excluded key read as included (an unbounded or
    included bound is unchanged)."""
    if bound.is_excluded():
        return Bound.included(bound.key())
    return bound.copy()


def reversed_entries(rows: List[Entry]) -> List[Entry]:
    """The rows in the opposite order."""
    var out = List[Entry]()
    var i = len(rows)
    while i > 0:
        i -= 1
        out.append(rows[i].copy())
    return out^


def span_positions(data: FakeData, span: KeySpan) -> Tuple[Int, Int]:
    """The positions `[lo, hi)` of `data`'s sorted rows that lie in `span`,
    a span `span_of` made (never an empty one, so `lo <= hi`)."""
    var n = len(data.row_keys)
    var lo = lower_bound(data.row_keys, span.lower_key)
    if not span.lower_included and lo < n and data.row_keys[lo] == span.lower_key:
        lo += 1
    var hi = n
    if span.upper.is_included():
        hi = lower_bound(data.row_keys, span.upper.key())
        if hi < n and data.row_keys[hi] == span.upper.key():
            hi += 1
    elif span.upper.is_excluded():
        hi = lower_bound(data.row_keys, span.upper.key())
    return (lo, hi)


def walk(
    data: FakeData,
    lo: Int,
    hi: Int,
    reverse: Bool,
    take: Int,
    take_before_filter: Bool,
    now: StoreTime,
) -> List[Entry]:
    """The rows at positions `[lo, hi)`, ascending or (with `reverse`)
    descending, of which at most `take` are read. The live ones are kept.
    Normally the expired are skipped before the count (`take` live rows);
    with `take_before_filter` the count runs over every row first, so an
    expired row in the window takes a row's place."""
    var out = List[Entry]()
    var taken = 0
    var i = hi - 1 if reverse else lo
    while True:
        if reverse and i < lo:
            break
        if not reverse and i >= hi:
            break
        if taken >= take:
            break
        var live = data.rows[i].alive(now)
        if take_before_filter:
            taken += 1
            if live:
                out.append(
                    Entry(data.row_keys[i].copy(), data.rows[i].versioned())
                )
        elif live:
            taken += 1
            out.append(
                Entry(data.row_keys[i].copy(), data.rows[i].versioned())
            )
        i += -1 if reverse else 1
    return out^
