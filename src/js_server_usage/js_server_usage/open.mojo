# =============================================================================
# open.mojo: where the usage store is, and how the sink over it is opened.
#
# The port of `StoreSetup`, `open`, `sink_over` and `no_names` of
# crates/js-lease-server/src/usage_js.rs. The sink is over the state store the
# rest of the server's state is in when there is one (`sink_over`), else over the
# SQLite file the setup names (`open_file`). A file that cannot be opened (another
# process holds it, a network filesystem, not a state store) is a refused start
# naming `--usage-db`, and so is a store whose stored profiles cannot be read.
#
# Differences from the Rust code:
# - Rust's `open(setup, kept, today)` answers an `Arc<dyn UsageSink>` whichever
#   store it opened. Mojo has no trait objects, so the two stores are two
#   functions with two result types: `sink_over[S, I]` for a store the caller
#   holds, `open_file[K, I]` for the file, over `SqliteStore[K]` on the clock `K`.
#   The caller knows which one it opened.
# - `StoreSetup` holds no `names` (see node_usage.mojo; `NoNames` is the
#   `KeyMap` of a server whose caller has named none) and no prune duty: the duty
#   is the job store over the same state store, whose type is that of the store
#   opened, so it is an argument of `sink_over`. A file the server opens itself
#   has none.
# - The "usage is recorded" log line is `recorded_line`, returned for the caller
#   to write.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_config.refusal import StartupError
from js_jobs import IdSource, JobStore
from js_state import Store
from js_state.sqlite import Options, SqliteStore
from js_types.sched import WorkKey
from js_usage import InstanceTag, KeyMap, ProfileKey

from .node_usage import NodeUsage
from .report import Line, LineLevel

comptime USAGE_DB_FLAG = "--usage-db"
"""The flag a refused usage store names."""


struct NoNames(KeyMap, Copyable):
    """The map of a server whose caller has named no profile: no work key has
    one, so every key is charged flat."""

    def __init__(out self):
        """The map that names nothing."""
        pass

    def map(self, key: WorkKey) -> Optional[ProfileKey]:
        """Names no profile."""
        return None


@fieldwise_init
struct StoreSetup(Copyable, Movable):
    """Where the usage store is and how large the profile part of it may grow."""

    # The usage file (`--usage-db`).
    var db: String
    # How many bytes of profiles are kept (`--profile-store-bytes`).
    var profile_store_bytes: UInt64
    # How many days a record of an ended allocation is kept
    # (`--history-retention-days`).
    var history_retention_days: UInt64
    # The name of this instance's own rows of the node series.
    var instance: InstanceTag


def sink_over[
    S: Store, I: IdSource
](
    store: ArcPointer[S],
    setup: StoreSetup,
    var prune_duty: Optional[ArcPointer[JobStore[S, I]]],
    today: UInt64,
) raises StartupError -> NodeUsage[S, I]:
    """The sink over the opened `store`, its prune's deletes claimed by the
    `usage-prune` duty of `prune_duty` when there is one; a store whose profiles
    cannot be read is a refused start naming `--usage-db`."""
    try:
        return (
            NodeUsage[S, I](store.copy(), setup.profile_store_bytes, today)
            .with_history_retention_days(setup.history_retention_days)
            .writing_as(setup.instance.copy())
            .with_prune_duty(prune_duty^)
        )
    except e:
        raise StartupError.new(String(USAGE_DB_FLAG), String(e))


def _file[
    K: Clock & Copyable
](path: String, clock: K) raises StartupError -> SqliteStore[K]:
    """The SQLite store at `path`, whose failure to open refuses the start."""
    try:
        return SqliteStore[K].open(path, clock, Options.default())
    except e:
        raise StartupError.new(String(USAGE_DB_FLAG), String(e))


def open_file[
    K: Clock & Copyable, I: IdSource
](setup: StoreSetup, clock: K, today: UInt64) raises StartupError -> NodeUsage[
    SqliteStore[K], I
]:
    """The sink over the SQLite file `setup.db`, which takes no writer lock and
    has no prune duty (its one writer deletes at every prune). A file that cannot
    be opened is a refused start naming `--usage-db`."""
    return sink_over[SqliteStore[K], I](
        ArcPointer[SqliteStore[K]](_file(setup.db, clock)),
        setup,
        Optional[ArcPointer[JobStore[SqliteStore[K], I]]](),
        today,
    )


def recorded_line(setup: StoreSetup, prune_claimed: Bool) -> Line:
    """The line the server logs once usage is recorded."""
    var claimed = String("false")
    if prune_claimed:
        claimed = "true"
    return Line(
        LineLevel.Info,
        "usage is recorded db="
        + setup.db
        + " profile_store_bytes="
        + String(setup.profile_store_bytes)
        + " history_retention_days="
        + String(setup.history_retention_days)
        + " instance="
        + setup.instance.as_str()
        + " prune_claimed="
        + claimed,
    )
