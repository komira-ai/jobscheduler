# =============================================================================
# c1_c2.mojo: clauses C1 (compare-and-set is linearizable) and C2 (a
# transaction applies entirely or not at all).
#
# The port of `c1_linearizable_cas` and `c2_atomic_txn`
# (crates/js-state/src/conformance.rs).
#
# Differences from the Rust code: the C1 racers are `fork_join` threads, each
# counting a win in one shared atomic; a failed assertion is a raised `Error`
# with the Rust assertion's message, and `{C1_RACERS}` in the race message is
# the number 8.
# =============================================================================

from std.memory import Pointer

from atomic_alias import AtomicI64
from clock import ManualClock
from fork_join import ForkJoinBody, fork_join

from js_state import (
    C1_RACERS,
    RACE_KEY,
    Cond,
    Revision,
    Store,
    Txn,
    Version,
)

from ._support import (
    apply_txn,
    bytes_of,
    commit_of,
    conflict_of,
    drain,
    must_value,
    next_value,
    same_changes,
    value,
)
from .backend import Backend


struct _Wins(Movable):
    """The count of racers whose compare-and-set committed."""

    var wins: AtomicI64

    def __init__(out self):
        self.wins = AtomicI64(Int64(0))


struct _Racer[S: Store, so: Origin[mut=False], wo: Origin[mut=True]](ForkJoinBody):
    """One racer: a put on the seed version of the race key."""

    var store: Pointer[Self.S, Self.so]
    var cells: Pointer[_Wins, Self.wo]
    var seed: Version

    def __init__(
        out self,
        store: Pointer[Self.S, Self.so],
        cells: Pointer[_Wins, Self.wo],
        seed: Version,
    ):
        self.store = store
        self.cells = cells
        self.seed = seed

    def run(self, tid: Int) raises:
        ref store = self.store[]
        var txn = Txn().put(
            RACE_KEY, String("racer-") + String(tid), Cond.version(self.seed)
        )
        var outcome = apply_txn(store, txn^)
        if outcome.is_ok():
            ref cells = self.cells[]
            _ = cells.wins.fetch_add(Int64(1))


def _race[S: Store](store: S, seed: Version) raises -> Int:
    """How many of `C1_RACERS` threads won a put on `seed` of the race key."""
    var cells = _Wins()
    var body = _Racer(Pointer(to=store), Pointer(to=cells), seed)
    fork_join(body, Int(C1_RACERS))
    return Int(cells.wins.load())


def c1_linearizable_cas[B: Backend](backend: B) raises:
    """C1: compare-and-set per key is linearizable, with a version never
    reissued."""
    var store = backend.open(ManualClock())

    _ = commit_of(
        store,
        Txn().put("c1/k", "a", Cond.absent()),
        "C1 create: create-if-absent on a fresh key must commit",
    )
    var conflict = conflict_of(
        store,
        Txn().put("c1/k", "b", Cond.absent()),
        "C1 create: create-if-absent on an existing key must conflict",
    )
    if conflict.index != 0:
        raise Error("C1 create: the conflict names the failing operation")
    var held = must_value(store, "c1/k", "c1/k exists")
    if held.value != bytes_of("a"):
        raise Error("C1 create: a conflict wrote")

    var v1 = held.version
    _ = commit_of(
        store,
        Txn().put("c1/k", "b", Cond.version(v1)),
        "C1 version: a put on the current version must commit",
    )
    _ = conflict_of(
        store,
        Txn().put("c1/k", "c", Cond.version(v1)),
        "C1 version: a put on a stale version must conflict",
    )
    var v2 = must_value(store, "c1/k", "c1/k exists").version
    if v1 == v2:
        raise Error("C1 version: a write must change the version")

    _ = commit_of(
        store,
        Txn().delete("c1/k", Cond.version(v2)),
        "C1 delete on the current version",
    )
    if value(store, "c1/k"):
        raise Error("C1 delete: the key must be gone")
    _ = commit_of(
        store,
        Txn().put("c1/k", "d", Cond.absent()),
        "C1 recreate after delete",
    )
    var v3 = must_value(store, "c1/k", "c1/k exists").version
    if v3 == v1:
        raise Error(
            "C1 aba: a recreated key must not reuse the version before the"
            " delete"
        )
    if v3 == v2:
        raise Error(
            "C1 aba: a recreated key must not reuse the version of the delete"
        )
    _ = conflict_of(
        store,
        Txn().put("c1/k", "e", Cond.version(v1)),
        (
            "C1 aba: a stale holder of a deleted version must not match the"
            " new key"
        ),
    )

    _ = commit_of(
        store, Txn().put(RACE_KEY, "seed", Cond.any()), "seed the race key"
    )
    var seed = must_value(store, RACE_KEY, "race key exists").version
    var wins = _race(store, seed)
    if wins != 1:
        raise Error(
            "C1 race: exactly one of "
            + String(Int(C1_RACERS))
            + " concurrent compare-and-sets on one version may win, "
            + String(wins)
            + " did"
        )


def c2_atomic_txn[B: Backend](backend: B) raises:
    """C2: a transaction over several keys applies entirely or not at all."""
    var store = backend.open(ManualClock())

    var commit = commit_of(
        store,
        Txn().put("c2/a", "1", Cond.any()).put("c2/b", "2", Cond.any()).next(
            "c2/n"
        ),
        "C2 commit: an unconditional transaction must commit",
    )
    if len(commit.counters) != 1:
        raise Error("C2 commit: one counter per Next")
    var a = must_value(store, "c2/a", "c2/a written")
    var b = must_value(store, "c2/b", "c2/b written")
    if a.version == b.version:
        raise Error("C2 commit: each row has its own version")
    if a.version.n > commit.revision.n:
        raise Error(
            "C2 commit: the commit revision covers the first row it wrote"
        )
    if b.version.n > commit.revision.n:
        raise Error(
            "C2 commit: the commit revision covers the second row it wrote"
        )

    var rows_before = drain(store, Revision.ZERO).rows.copy()
    # The failing precondition is last, so a store that applies operations one
    # by one has already written the first two when it fails.
    var conflict = conflict_of(
        store,
        Txn()
        .put("c2/a", "X", Cond.any())
        .put("c2/c", "Y", Cond.absent())
        .check("c2/b", Cond.version(Version(UInt64.MAX))),
        (
            "C2 aborted: a transaction with a failing precondition must"
            " conflict"
        ),
    )
    if conflict.index != 2:
        raise Error("C2 aborted: the conflict names the failing operation")
    if must_value(store, "c2/a", "c2/a exists").value != bytes_of("1"):
        raise Error(
            "C2 aborted: a conflicting transaction left one of its writes"
            " behind"
        )
    if value(store, "c2/c"):
        raise Error("C2 aborted: a conflicting transaction left a key behind")
    var rows_after = drain(store, Revision.ZERO).rows.copy()
    if not same_changes(rows_before, rows_after):
        raise Error("C2 aborted: a conflicting transaction wrote feed rows")

    # A counter is part of the transaction: an increment in one that aborts is
    # not kept, so the next transaction gets the very next value (a counter
    # kept outside the transaction, as a database sequence is, skips the
    # aborted one).
    var issued = commit.counters[0]
    var counter_conflict = conflict_of(
        store,
        Txn()
        .next("c2/n")
        .next("c2/fresh")
        .check("c2/b", Cond.version(Version(UInt64.MAX))),
        (
            "C2 counter: a transaction with a failing precondition must"
            " conflict"
        ),
    )
    if counter_conflict.index != 2:
        raise Error("C2 counter: the conflict names the failing operation")
    if next_value(store, "c2/n") != issued + 1:
        raise Error(
            "C2 counter: a counter incremented in an aborted transaction"
            " changed"
        )
    if next_value(store, "c2/fresh") != 1:
        raise Error(
            "C2 counter: a counter first used in an aborted transaction was"
            " created"
        )
