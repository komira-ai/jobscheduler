# =============================================================================
# sqlite_backend.mojo: the SQLite store as a back end of the suite.
#
# The `SqliteBackend` of crates/js-state/tests/common/mod.rs (the one the
# crates/js-jobs/tests/sqlite_jobs.rs runner uses), as src/js_state_conformance
# /tests/test_sqlite_conformance.mojo ports it; this is a copy of that struct,
# which a test file cannot export.
#
# Differences from the Rust code: the backend gives every store a directory
# from `mkdtemp` and, as the backend is not mutable, does not keep the list of
# directories to remove them; the files stay in the temporary directory. A
# restart drops the store (its destructor releases the writer lock) and opens
# the same file again, as Rust. `commit_out_of_order` is never called by the job
# store suite (sqlite_jobs.rs says so); it commits in the order given, calling
# `between` in the middle.
# =============================================================================

from std.tempfile import mkdtemp

from clock import ManualClock
from js_state import Conflict, Outcome, Store, Txn
from js_state.sqlite import Options, SqliteStore
from js_state_conformance import Backend, Between


def _commit[S: Store](store: S, var txn: Txn) raises -> Outcome:
    """Commits `txn` on `store`; a store error becomes a plain Error."""
    try:
        return store.txn(txn^)
    except e:
        raise Error(String(e))


struct SqliteBackend(Backend, ImplicitlyCopyable):
    """The suite's factory for the SQLite store: every store gets a directory
    of its own, and a restart closes the store (its files are then as a crash
    leaves them, since every acknowledged group was synced) and opens the same
    file again."""

    comptime S = SqliteStore[ManualClock]

    def __init__(out self):
        """A backend that opens each store in a fresh directory."""
        pass

    def open(self, clock: ManualClock) raises -> Self.S:
        """Opens an empty store in a new directory on a copy of `clock`."""
        var dir = mkdtemp()
        try:
            return SqliteStore[ManualClock].open(
                dir + "/state.db", clock.copy(), Options.default()
            )
        except e:
            raise Error(String(e))

    def restart(self, var store: Self.S) raises -> Self.S:
        """Closes `store` and opens the same file again on the same clock."""
        var path = store.path()
        var clock = store.clock()
        _ = store^
        try:
            return SqliteStore[ManualClock].open(
                path, clock^, Options.default()
            )
        except e:
            raise Error(String(e))

    def commit_out_of_order[
        F: Between
    ](
        self,
        store: Self.S,
        var first: Txn,
        var second: Txn,
        mut between: F,
    ) raises -> Optional[Conflict]:
        """Commits `first`, runs `between`, then commits `second`: one writer
        commits in the order it is given, so there is no out-of-order commit to
        arrange here. A conflict of either transaction is returned."""
        var one = _commit(store, first^)
        if one.is_err():
            return Optional[Conflict](one.conflict())
        between.run()
        var two = _commit(store, second^)
        if two.is_err():
            return Optional[Conflict](two.conflict())
        return Optional[Conflict]()
