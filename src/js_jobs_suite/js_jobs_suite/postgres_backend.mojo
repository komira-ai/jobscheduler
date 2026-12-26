# =============================================================================
# postgres_backend.mojo: the Postgres store as a back end of the suite.
#
# The `PostgresBackend` of crates/js-state/src/postgres/backend.rs (the one the
# crates/js-jobs/tests/postgres_jobs.rs runner uses), as
# src/js_state_conformance/tests/test_postgres_conformance.mojo ports it; this
# is a copy of that struct, which a test file cannot export.
#
# Differences from the Rust code: every store gets a schema of its own, named
# from a `mkdtemp` name (the backend is not mutable and keeps no counter), made
# by the installer's step (`apply` of the embedded migrations); the schemas are
# not dropped one by one. `commit_out_of_order` is never called by the job
# store suite (sqlite_jobs.rs says so); it commits in the order given, calling
# `between` in the middle, as the suite's SQLite backend does, where the Rust
# backend arranges a real out-of-order commit for the state store's
# conformance suite.
# =============================================================================

from std.tempfile import mkdtemp

from clock import ManualClock
from js_state import Conflict, Outcome, Store, Txn
from js_state.postgres import Flaw, PostgresConfig, PostgresStore
from js_state.postgres.schema import apply, embedded, latest_of
from js_state_conformance import Backend, Between


def _commit[S: Store](store: S, var txn: Txn) raises -> Outcome:
    """Commits `txn` on `store`; a store error becomes a plain Error."""
    try:
        return store.txn(txn^)
    except e:
        raise Error(String(e))


def _fresh_name() raises -> String:
    """A schema name no other store of this machine has: `kbf_t` and the last
    part of a new temporary directory's name, in lower case with every other
    character turned to `_`."""
    var dir = mkdtemp()
    var bytes = dir.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("/")):
            start = i + 1
    var name = String("kbf_t")
    for i in range(start, len(bytes)):
        var b = Int(bytes[i])
        if b >= ord("A") and b <= ord("Z"):
            b += 32
        if (b >= ord("a") and b <= ord("z")) or (b >= ord("0") and b <= ord("9")):
            name += chr(b)
        else:
            name += "_"
    return name^


struct PostgresBackend(Backend):
    """The suite's factory for the Postgres store: every store gets a schema of
    its own in the one database, made by the installer's step (`apply` of the
    embedded migrations), and a restart opens the store again."""

    comptime S = PostgresStore[ManualClock]

    # The URL of the database the schemas are made in.
    var url: String
    # The defect the stores this backend opens carry.
    var flaw: Flaw

    def __init__(out self, url: String, flaw: Flaw):
        """A backend on the database at `url` whose stores carry `flaw`."""
        self.url = url
        self.flaw = flaw

    def open(self, clock: ManualClock) raises -> Self.S:
        """Opens an empty store in a new schema on a copy of `clock`."""
        var name = _fresh_name()
        var config: PostgresConfig
        try:
            config = (
                PostgresConfig.parse(self.url)
                .with_schema(name)
                .with_application_name(name)
            )
        except e:
            raise Error(String(e))
        var set = embedded()
        try:
            _ = apply(config, set, latest_of(set))
        except e:
            raise Error(String(e))
        try:
            return (
                PostgresStore[ManualClock]
                .open(config^)
                .with_clock(clock.copy())
                .with_flaw(self.flaw)
            )
        except e:
            raise Error(String(e))

    def restart(self, var store: Self.S) raises -> Self.S:
        """Opens the same schema again on the same clock and flaw."""
        try:
            return store^.reopen()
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
        """Commits `first`, runs `between`, then commits `second`: the job
        store suite never asks for an out-of-order commit, so none is arranged
        here. A conflict of either transaction is returned."""
        var one = _commit(store, first^)
        if one.is_err():
            return Optional[Conflict](one.conflict())
        between.run()
        var two = _commit(store, second^)
        if two.is_err():
            return Optional[Conflict](two.conflict())
        return Optional[Conflict]()
