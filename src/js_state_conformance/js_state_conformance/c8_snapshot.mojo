# =============================================================================
# c8_snapshot.mojo: C8 page snapshot: one page is read from one snapshot of
# committed state, so a commit that lands while a page is being read is in all
# of its rows or in none.
#
# The port of crates/js-state/src/conformance/c8_snapshot.rs.
#
# Differences from the Rust code: the racer (`fork_join` thread 0) and the
# reader (thread 1) share one store and three atomic flags. Rust's `SetOnDrop`
# guards, which set a flag on every way out of a thread, are a `try` / `except`
# that sets the flag and then raises again, and the same flag set after the
# loop. `C8_SNAPSHOT_PREFIX` is a constant of `js_state`.
# =============================================================================

from std.memory import Pointer

from atomic_alias import AtomicI32
from clock import ManualClock
from fork_join import ForkJoinBody, fork_join

from js_state import C8_SNAPSHOT_PREFIX, Cond, ScanRange, Store, Txn

from ._say import debug_list
from ._support import (
    commit_of,
    keys_of,
    padded,
    same_strs,
    scan_all,
    text_of,
)
from .backend import Backend

# How many keys the racer rewrites in each of its transactions.
comptime _KEYS = 24

# The page size: large enough that a page spans many rows, small enough that a
# scan has several pages and so several tokens.
comptime _LIMIT = 10

# The fewest whole scans the reader pages through.
comptime _SCANS = 20

# The fewest transactions the racer commits. The reader keeps scanning until
# the racer is done, so on a backend whose commits are slow next to a page read
# the check still gets this many chances for a commit to land inside a page.
comptime _GENERATIONS: UInt64 = 400

# The most transactions the racer commits, so the check ends whatever the
# reader does.
comptime _MAX_GENERATIONS: UInt64 = 100_000


def _key(index: Int) -> String:
    return C8_SNAPSHOT_PREFIX + padded(UInt64(index), 2)


def _generation(generation: UInt64) -> Txn:
    """One transaction that writes `generation` into every key."""
    var txn = Txn()
    for index in range(_KEYS):
        txn = txn^.put(_key(index), String(generation), Cond.any())
    return txn^


struct _Flags(Movable):
    """The three flags of the race: the reader sets `stop` when it is done or
    fails, the reader sets `scanned` after `_SCANS` scans, and the racer sets
    `done` when it is done or fails."""

    var stop: AtomicI32
    var scanned: AtomicI32
    var done: AtomicI32

    def __init__(out self):
        self.stop = AtomicI32(Int32(0))
        self.scanned = AtomicI32(Int32(0))
        self.done = AtomicI32(Int32(0))


struct _Race[S: Store, so: Origin[mut=False], wo: Origin[mut=True]](ForkJoinBody):
    """Thread 0 is the racer, thread 1 the reader."""

    var store: Pointer[Self.S, Self.so]
    var flags: Pointer[_Flags, Self.wo]

    def __init__(
        out self,
        store: Pointer[Self.S, Self.so],
        flags: Pointer[_Flags, Self.wo],
    ):
        self.store = store
        self.flags = flags

    def run(self, tid: Int) raises:
        if tid == 0:
            self._racer()
        else:
            self._reader()

    def _racer(self) raises:
        """Commits one transaction after another, each rewriting every key to
        its own generation, until the reader has scanned enough or stopped."""
        ref store = self.store[]
        ref flags = self.flags[]
        try:
            # The racer outlives the reader's first scans, so every page of
            # those is read while commits keep landing.
            var gen = UInt64(1)
            while gen <= _MAX_GENERATIONS:
                var enough = (
                    gen > _GENERATIONS and flags.scanned.load() != Int32(0)
                )
                if enough or flags.stop.load() != Int32(0):
                    break
                _ = commit_of(
                    store,
                    _generation(gen),
                    "a racer's unconditional commit applies",
                )
                gen += 1
        except e:
            flags.done.store(Int32(1))
            raise Error(String(e))
        flags.done.store(Int32(1))

    def _reader(self) raises:
        """Pages through the prefix until the racer is done, checking every
        page and every scan."""
        ref store = self.store[]
        ref flags = self.flags[]
        try:
            var expected = List[String]()
            for index in range(_KEYS):
                expected.append(_key(index))
            var scans = 0
            while flags.done.load() == Int32(0):
                scans += 1
                if scans >= _SCANS:
                    flags.scanned.store(Int32(1))
                var pages = scan_all(
                    store, ScanRange.new(C8_SNAPSHOT_PREFIX, _LIMIT)
                )
                var keys = List[String]()
                for p in range(len(pages)):
                    ref scanned = pages[p]
                    var one_commit = True
                    var values = List[String]()
                    for r in range(len(scanned.rows)):
                        values.append(text_of(scanned.rows[r].row.value))
                        if (
                            scanned.rows[r].row.value
                            != scanned.rows[0].row.value
                        ):
                            one_commit = False
                    if not one_commit:
                        raise Error(
                            "C8 page snapshot: every row of a page is from one"
                            " commit, though each commit rewrites them all ("
                            + debug_list(values)
                            + ")"
                        )
                    if Bool(scanned.resume) and len(scanned.rows) != _LIMIT:
                        raise Error(
                            "C8 page snapshot: a page with a token is full"
                            " while keys are only rewritten"
                        )
                    keys.extend(keys_of(scanned))
                if not same_strs(keys, expected):
                    raise Error(
                        "C8 page snapshot: a scan under rewrites returns each"
                        " key once, in order"
                    )
        except e:
            flags.stop.store(Int32(1))
            raise Error(String(e))
        flags.stop.store(Int32(1))


def _race[S: Store](store: S) raises:
    """Runs the racer and the reader on `store` and joins them."""
    var flags = _Flags()
    var body = _Race(Pointer(to=store), Pointer(to=flags))
    fork_join(body, 2)


def c8_page_snapshot[B: Backend](backend: B) raises:
    """C8 page snapshot: a racer commits one transaction after another, each
    rewriting every key under `C8_SNAPSHOT_PREFIX` to its own generation, while
    the reader pages through the prefix. Every row of a page must carry one
    generation, a page with a token must be full, and each scan returns every
    key once, in order."""
    var store = backend.open(ManualClock())
    _ = commit_of(store, _generation(0), "seed the C8 snapshot keys")
    _race(store)
