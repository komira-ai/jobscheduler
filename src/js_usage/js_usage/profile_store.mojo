# =============================================================================
# profile_store.mojo: the durable per-key profiles: one state-store row per
# action key, holding its ring of runs, with a least-recently-used bound on the
# bytes of all rows.
#
# The port of crates/js-usage/src/profile_store.rs. A row is written when a run
# ends, not per minute. The index of what is stored (each key's size and
# last-used day) lives in memory and is rebuilt by one scan when the store opens;
# a read of a key's use is a `ProfileStore.touch` in memory, and its day reaches
# the store at most once a day per key, in `ProfileStore.persist_touches`.
#
# Several servers may share the store, each with a `ProfileStore` of its own, so
# another writer can change any row between this one's scan and its write. A
# key's own row is written at the version it was read at, and read again once
# when that version is gone. An evicted row is deleted at the version this store
# last saw it at (the scan's, or the read's that refreshed it), never
# unconditionally: when another server rewrote a victim since, the delete fails,
# the victim is read again and kept as just used, and the eviction is planned
# again against the budget. A row another server deleted is dropped from the
# index when it is next read.
#
# Differences from the Rust code:
# - `ProfileStore[S: Store]` holds the store behind an `ArcPointer` and the curves
#   as a `ProfileCurves` (a copy of it is the same set of curves). It is not
#   thread-safe by itself: its methods take `mut self`, as Rust's take `&mut`.
# - `ProfileError` is a tagged struct: a kind byte and the payload fields of every
#   variant, each a placeholder when the kind does not use it; build one with the
#   static method named after the variant in snake_case (`ProfileError.conflict`).
#   `ProfileError.store` is Rust's `From<StoreError>`, `profile_error.source` is
#   the `source` of `Corrupt`.
# - The recency order is an `OrderedSet` of `(used_day, used_tick, key)` structs.
# =============================================================================

from std.memory import ArcPointer

from js_state import Cond, Entry, Outcome, Store, StoreError, Txn, Version, Versioned

from ._ordered import OrderedMap, OrderedSet
from .codec import Row, RowError, decode, encode
from .curve_fit import Fit, fit
from .curves import ProfileCurves, STALE_DAYS
from .key import ProfileKey
from .ring import Admitted, Ring, Run, RunSeries

# How many times one `ProfileStore.run_ended` plans its evictions again after a
# victim another writer changed: past it the write fails with
# `ProfileError.conflict`.
comptime MAX_EVICTION_REPLANS: Int = 8

# The state-store prefix of the profile rows; a row's key is the prefix and the
# `ProfileKey`.
comptime KEY_PREFIX: String = "usage/key/"


def store_key(key: ProfileKey) -> String:
    """The state-store key of the row of `key`."""
    return KEY_PREFIX + key.as_str()


struct ProfileError(Copyable, Movable, Equatable, Writable):
    """Why the profile store could not do what it was asked."""

    # The state store failed.
    comptime STORE: UInt8 = 0
    # A row is not a profile row.
    comptime CORRUPT: UInt8 = 1
    # Another writer changed the row between this one's read and write, twice.
    comptime CONFLICT: UInt8 = 2
    # The key's row alone is larger than the whole budget.
    comptime TOO_LARGE: UInt8 = 3

    # Which variant this is.
    var kind: UInt8
    # The store's failure (`STORE`).
    var store_error: StoreError
    # The key (`CORRUPT`, `CONFLICT`, `TOO_LARGE`).
    var key: String
    # What is wrong with the row (`CORRUPT`).
    var source: RowError
    # The size of the key's row (`TOO_LARGE`).
    var bytes: UInt64
    # The budget (`TOO_LARGE`).
    var budget: UInt64

    def __init__(out self, *, kind: UInt8):
        """The error of `kind` with every payload field a placeholder."""
        self.kind = kind
        self.store_error = StoreError.failed("")
        self.key = String()
        self.source = RowError.truncated()
        self.bytes = 0
        self.budget = 0

    @staticmethod
    def store(error: StoreError) -> Self:
        """The state store failed with `error` (Rust's `From<StoreError>`)."""
        var out = Self(kind=Self.STORE)
        out.store_error = error.copy()
        return out^

    @staticmethod
    def corrupt(key: String, source: RowError) -> Self:
        """The row of `key` is not a profile row, for `source`."""
        var out = Self(kind=Self.CORRUPT)
        out.key = key.copy()
        out.source = source
        return out^

    @staticmethod
    def conflict(key: String) -> Self:
        """The row of `key` was changed by another writer."""
        var out = Self(kind=Self.CONFLICT)
        out.key = key.copy()
        return out^

    @staticmethod
    def too_large(key: String, bytes: UInt64, budget: UInt64) -> Self:
        """The row of `key`, of `bytes` bytes, cannot fit `budget`."""
        var out = Self(kind=Self.TOO_LARGE)
        out.key = key.copy()
        out.bytes = bytes
        out.budget = budget
        return out^

    def is_store(self) -> Bool:
        """Whether the state store failed."""
        return self.kind == Self.STORE

    def is_corrupt(self) -> Bool:
        """Whether a row is not a profile row."""
        return self.kind == Self.CORRUPT

    def is_conflict(self) -> Bool:
        """Whether another writer changed a row."""
        return self.kind == Self.CONFLICT

    def is_too_large(self) -> Bool:
        """Whether a row alone is larger than the budget."""
        return self.kind == Self.TOO_LARGE

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.store_error == other.store_error
            and self.key == other.key
            and self.source == other.source
            and self.bytes == other.bytes
            and self.budget == other.budget
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Display` text of the variant."""
        if self.kind == Self.STORE:
            writer.write("state store: ", self.store_error)
        elif self.kind == Self.CORRUPT:
            writer.write(
                "profile row ", self.key, " is corrupt: ", self.source
            )
        elif self.kind == Self.CONFLICT:
            writer.write(
                "profile row ", self.key, " was changed by another writer"
            )
        else:
            writer.write(
                "profile row ",
                self.key,
                " of ",
                self.bytes,
                " bytes cannot fit a budget of ",
                self.budget,
                " bytes",
            )


@fieldwise_init
struct KeyProfile(Copyable, Movable, Equatable):
    """What the store knows of one key."""

    # How many runs the key's ring holds.
    var runs: UInt16
    # The key's fit; empty below three runs.
    var fit: Optional[Fit]
    # The day the key was last used (a run ended, or `ProfileStore.touch`).
    var last_used_day: UInt64
    # The size of the stored row, in bytes.
    var bytes: UInt32

    def is_stale(self, now_day: UInt64) -> Bool:
        """Whether the key has been idle for more than `STALE_DAYS` days on
        `now_day`: it gets no curve."""
        var cutoff = UInt64(0)
        if now_day > STALE_DAYS:
            cutoff = now_day - STALE_DAYS
        return self.last_used_day < cutoff

    def __eq__(self, other: Self) -> Bool:
        if (
            self.runs != other.runs
            or self.last_used_day != other.last_used_day
            or self.bytes != other.bytes
        ):
            return False
        if Bool(self.fit) != Bool(other.fit):
            return False
        return not self.fit or self.fit.value() == other.fit.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct _Entry(ImplicitlyCopyable, Copyable, Movable):
    """What the index holds of one key."""

    # The size of its row.
    var bytes: UInt64
    # The day it was last used.
    var used_day: UInt64
    # Orders keys used on the same day; in memory only, ascending with each use.
    var used_tick: UInt64
    # The last-used day the stored row holds.
    var persisted_day: UInt64
    # The version of the row as this store last saw it (its scan, its read, or
    # its own write), which an eviction deletes it at.
    var version: Version


@fieldwise_init
struct _Lru(Copyable, Movable, Comparable, Equatable):
    """A key in the recency order: by day, then tick, then key."""

    var day: UInt64
    var tick: UInt64
    var key: ProfileKey

    def __eq__(self, other: Self) -> Bool:
        return (
            self.day == other.day
            and self.tick == other.tick
            and self.key == other.key
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self.day != other.day:
            return self.day < other.day
        if self.tick != other.tick:
            return self.tick < other.tick
        return self.key < other.key

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)


@fieldwise_init
struct _Victim(Copyable, Movable):
    """A key to delete, at the version this store last saw its row at."""

    var key: ProfileKey
    var version: Version


@fieldwise_init
struct _Plan(Copyable, Movable):
    """The keys to delete so that a row fits, and whether it then does."""

    var victims: List[_Victim]
    var fits: Bool


def _larger(a: UInt64, b: UInt64) -> UInt64:
    """The larger of two days."""
    if a > b:
        return a
    return b


struct ProfileStore[S: Store](Movable, Sized):
    """The profile rows in a state store, bounded to a budget of bytes."""

    var _store: ArcPointer[Self.S]
    var _curves: ProfileCurves
    var _budget_bytes: UInt64
    var _index: OrderedMap[ProfileKey, _Entry]
    # Keys by `(used_day, used_tick, key)`: the first is the next to evict.
    var _lru: OrderedSet[_Lru]
    var _total: UInt64
    var _tick: UInt64
    var _corrupt: Int

    def __init__(
        out self,
        var store: ArcPointer[Self.S],
        curves: ProfileCurves,
        budget_bytes: UInt64,
    ):
        """An empty index over `store`; `open` fills it."""
        self._store = store^
        self._curves = curves.copy()
        self._budget_bytes = budget_bytes
        self._index = OrderedMap[ProfileKey, _Entry]()
        self._lru = OrderedSet[_Lru]()
        self._total = 0
        self._tick = 0
        self._corrupt = 0

    @staticmethod
    def open(
        var store: ArcPointer[Self.S],
        curves: ProfileCurves,
        budget_bytes: UInt64,
        now_day: UInt64,
    ) raises ProfileError -> Self:
        """Opens the rows in `store`, with one scan: builds the index and fills
        `curves`. A row that is not a profile row (or whose name is not a
        `ProfileKey`) is left alone and counted in `corrupt_rows`; the next run
        of that key replaces it. Raises a store error when the scan fails."""
        curves.set_today(now_day)
        var opened = Self(store^, curves, budget_bytes)
        var rows = List[Entry]()
        try:
            rows = opened._store[].scan_prefix(KEY_PREFIX)
        except e:
            raise ProfileError.store(e)
        for i in range(len(rows)):
            var full = rows[i].key.copy()
            var name = String(
                full[byte=KEY_PREFIX.byte_length() : full.byte_length()]
            )
            var parsed = Optional[ProfileKey]()
            try:
                parsed = Optional[ProfileKey](ProfileKey.parse(name))
            except:
                pass
            var row = Optional[Row]()
            try:
                row = Optional[Row](decode(rows[i].row.value))
            except:
                pass
            if not parsed or not row:
                opened._corrupt += 1
                continue
            var bytes = UInt64(len(rows[i].row.value))
            var day = row.value().last_used_day
            opened._set_entry(parsed.value(), bytes, day, day, rows[i].row.version)
            opened._curves.put(parsed.value(), day, fit(row.value().ring))
        return opened^

    def curves(self) -> ProfileCurves:
        """The curves this store keeps current (a handle on the same set)."""
        return self._curves.copy()

    def __len__(self) -> Int:
        """How many keys the store holds."""
        return len(self._index)

    def is_empty(self) -> Bool:
        """Whether the store holds no key."""
        return len(self._index) == 0

    def total_bytes(self) -> UInt64:
        """The bytes of every row held (at most the budget after a write)."""
        return self._total

    def corrupt_rows(self) -> Int:
        """How many rows `open` could not read."""
        return self._corrupt

    def run_ended(
        mut self, key: ProfileKey, series: RunSeries, now_day: UInt64
    ) raises ProfileError -> Admitted:
        """Adds the run `series` of `key`, which ended on its own on `now_day`,
        to the key's ring and writes the row. Rows of the least recently used
        other keys are deleted in the same transaction while the bytes of all
        rows exceed the budget, so a failure leaves nothing half done. A row
        another writer changed meanwhile is read again and the write tried once
        more. Each victim is deleted at the version this store last saw it at:
        one another writer rewrote or deleted since fails the transaction, every
        victim is read again (a rewritten one counts as just used and a deleted
        one leaves the index), and the evictions are planned again, up to eight
        times.

        Raises a store error when the state store fails, a conflict when the row
        was changed again or the victims kept changing through every plan, and
        `too_large` when the row alone does not fit the budget. A run that does
        not enter the ring answers the reason and writes nothing."""
        var admitted = Optional[Run]()
        try:
            admitted = Optional[Run](Run.from_series(series))
        except refused:
            return refused
        var run = admitted.take()
        var name = store_key(key)
        var retried = False
        var replans = 0
        while True:
            var held = self._get(name)
            # A row that cannot be read is replaced by a ring of this run.
            var ring = Ring()
            if held:
                try:
                    ring = decode(held.value().value).ring.copy()
                except:
                    pass
            ring.push_run(run.copy())
            var bytes = encode(now_day, ring)
            var size = UInt64(len(bytes))
            var plan = self._victims(key, size)
            if not plan.fits:
                raise ProfileError.too_large(
                    key.as_str(), size, self._budget_bytes
                )
            # The evictions first and the key's own row last, so the commit's
            # revision is the version of the row it wrote.
            var txn = Txn()
            for i in range(len(plan.victims)):
                txn = txn^.delete(
                    store_key(plan.victims[i].key),
                    Cond.version(plan.victims[i].version),
                )
            var cond = Cond.absent()
            if held:
                cond = Cond.version(held.value().version)
            txn = txn^.put(name.copy(), bytes^, cond)
            var outcome = self._commit(txn^)
            if outcome.is_ok():
                for i in range(len(plan.victims)):
                    self._unlink(plan.victims[i].key)
                    self._curves.remove(plan.victims[i].key)
                var version = Version(outcome.commit().revision.n)
                self._set_entry(key, size, now_day, now_day, version)
                self._curves.put(key, now_day, fit(ring))
                return Admitted.Yes
            if outcome.conflict().key != name:
                # A victim another writer changed or deleted since this store
                # saw it: every victim is read again (one still as seen keeps
                # its place) and the eviction planned again.
                if replans == MAX_EVICTION_REPLANS:
                    raise ProfileError.conflict(key.as_str())
                replans += 1
                for i in range(len(plan.victims)):
                    self._refresh(plan.victims[i].key)
            elif not retried:
                retried = True
            else:
                raise ProfileError.conflict(key.as_str())

    def _refresh(mut self, victim: ProfileKey) raises ProfileError:
        """Reads the row of `victim`, a key of the index, again. A row still at
        the version this store saw keeps its place. A row that is gone leaves the
        index and the curves. A row another writer rewrote is taken as just used:
        it becomes the most recently used key of the later of its two days, with
        the stored row's size and day, and its fit when the row reads."""
        var entry = self._index.get(victim).value()
        var held = self._get(store_key(victim))
        if not held:
            self._unlink(victim)
            self._curves.remove(victim)
            return
        if entry.version == held.value().version:
            return
        var bytes = UInt64(len(held.value().value))
        # A row that cannot be read keeps the day this store knew; the next run
        # of its key replaces it.
        var row = Optional[Row]()
        try:
            row = Optional[Row](decode(held.value().value))
        except:
            pass
        var stored_day = entry.persisted_day
        if row:
            stored_day = row.value().last_used_day
        var used_day = _larger(entry.used_day, stored_day)
        self._set_entry(victim, bytes, used_day, stored_day, held.value().version)
        if row:
            self._curves.put(victim, used_day, fit(row.value().ring))

    def _victims(self, key: ProfileKey, size: UInt64) -> _Plan:
        """The keys to delete, least recently used first, each with the version
        this store last saw its row at, so that a row of `size` bytes for `key`
        fits the budget, and whether it then does."""
        var own = UInt64(0)
        var held = self._index.get(key)
        if held:
            own = held.value().bytes
        var total = self._total - own + size
        var victims = List[_Victim]()
        for i in range(len(self._lru)):
            if total <= self._budget_bytes:
                break
            var name = self._lru.key_at(i).key.copy()
            if name != key:
                var entry = self._index.get(name).value()
                total -= entry.bytes
                victims.append(_Victim(key=name^, version=entry.version))
        return _Plan(victims=victims^, fits=total <= self._budget_bytes)

    def profile(self, key: ProfileKey) raises ProfileError -> Optional[KeyProfile]:
        """What is stored for `key`, read from the state store; empty for a key
        it has no row for. Raises a store error when the read fails and a corrupt
        error when the row is not a profile row."""
        var held = self._get(store_key(key))
        if not held:
            return Optional[KeyProfile]()
        var row = Row(last_used_day=0, ring=Ring())
        try:
            row = decode(held.value().value)
        except source:
            raise ProfileError.corrupt(key.as_str(), source)
        var used = row.last_used_day
        var entry = self._index.get(key)
        if entry:
            used = entry.value().used_day
        var runs = UInt16.MAX
        var count = UInt64(len(row.ring))
        if count < UInt64(UInt16.MAX):
            runs = UInt16(count)
        var size = UInt64(len(held.value().value))
        var bytes = UInt32.MAX
        if size < UInt64(UInt32.MAX):
            bytes = UInt32(size)
        return Optional[KeyProfile](
            KeyProfile(
                runs=runs,
                fit=fit(row.ring),
                last_used_day=used,
                bytes=bytes,
            )
        )

    def touch(mut self, key: ProfileKey, day: UInt64):
        """Records that `key` was used on `day`. In memory only: nothing is
        written (a read must not cost a write); `persist_touches` writes the day
        later. A key the store does not hold is ignored."""
        var found = self._index.get(key)
        if not found:
            return
        var entry = found.value()
        var used_day = _larger(entry.used_day, day)
        self._unlink(key)
        self._set_entry(key, entry.bytes, used_day, entry.persisted_day, entry.version)
        self._curves.touch(key, day)

    def persist_touches(mut self) raises ProfileError -> Int:
        """Writes the last-used day of every key used since its row was last
        written, one write for each such key, and returns how many. The owner
        calls it about once a day, so a key costs at most one write a day for
        being read.

        Raises a store error when a read or write fails, a corrupt error when a
        row is not a profile row, a conflict when another writer changed a row. A
        row that no longer exists is dropped from the index."""
        var due_keys = List[ProfileKey]()
        var due_days = List[UInt64]()
        for i in range(len(self._index)):
            var entry = self._index.value_at(i)
            if entry.used_day > entry.persisted_day:
                due_keys.append(self._index.key_at(i))
                due_days.append(entry.used_day)
        var written = 0
        for i in range(len(due_keys)):
            var key = due_keys[i].copy()
            var day = due_days[i]
            var name = store_key(key)
            var held = self._get(name)
            if not held:
                self._unlink(key)
                self._curves.remove(key)
                continue
            var row = Row(last_used_day=0, ring=Ring())
            try:
                row = decode(held.value().value)
            except source:
                raise ProfileError.corrupt(key.as_str(), source)
            var bytes = encode(day, row.ring)
            var size = UInt64(len(bytes))
            var txn = Txn().put(
                name^, bytes^, Cond.version(held.value().version)
            )
            var outcome = self._commit(txn^)
            if outcome.is_err():
                raise ProfileError.conflict(key.as_str())
            var before = self._index.get(key).value()
            self._unlink(key)
            self._place(
                key,
                _Entry(
                    bytes=size,
                    used_day=before.used_day,
                    used_tick=before.used_tick,
                    persisted_day=day,
                    # The one row the commit wrote.
                    version=Version(outcome.commit().revision.n),
                ),
            )
            written += 1
        return written

    def _get(self, name: String) raises ProfileError -> Optional[Versioned]:
        """The row under `name`, with a store failure as a `ProfileError`."""
        try:
            return self._store[].get(name)
        except e:
            raise ProfileError.store(e)

    def _commit(self, var txn: Txn) raises ProfileError -> Outcome:
        """Applies `txn`, with a store failure as a `ProfileError`."""
        try:
            return self._store[].txn(txn^)
        except e:
            raise ProfileError.store(e)

    def _unlink(mut self, key: ProfileKey):
        """Takes `key` out of the index and the recency order (a key that is not
        there is left alone)."""
        var old = self._index.remove(key)
        if old:
            self._total -= old.value().bytes
            _ = self._lru.remove(
                _Lru(
                    day=old.value().used_day,
                    tick=old.value().used_tick,
                    key=key.copy(),
                )
            )

    def _set_entry(
        mut self,
        key: ProfileKey,
        bytes: UInt64,
        used_day: UInt64,
        persisted_day: UInt64,
        version: Version,
    ):
        """Puts `key` in the index as the most recently used of its day, with its
        row of `bytes` at `version`; `used_day` is the day it was last used and
        `persisted_day` the day its stored row holds."""
        self._unlink(key)
        self._tick += 1
        self._place(
            key,
            _Entry(
                bytes=bytes,
                used_day=used_day,
                used_tick=self._tick,
                persisted_day=persisted_day,
                version=version,
            ),
        )

    def _place(mut self, key: ProfileKey, entry: _Entry):
        """Puts `key` in the index and the recency order as `entry` says (it is
        not in either)."""
        self._total += entry.bytes
        _ = self._lru.insert(
            _Lru(day=entry.used_day, tick=entry.used_tick, key=key.copy())
        )
        _ = self._index.insert(key.copy(), entry)
