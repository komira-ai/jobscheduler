# =============================================================================
# setup.mojo: what `--usage-db`, `--usage-off`, `--profile-store-bytes` and
# `--history-retention-days` (or the file's keys) decide about the usage side,
# and the usage side they build.
#
# The port of crates/js-lease-server/src/usage_setup.rs: `UsageSetup`,
# `DEFAULT_PROFILE_STORE_BYTES`, `next_instance` (`InstanceCounter.next`),
# `usage_db` and `usage_setup` (with `UsageKeys` of crates/js-lease-server/src/file/server.rs).
#
# Differences from the Rust code:
# - Rust's `UsageSetup.build(clock, limits, (kept, jobs))` answers an
#   `Arc<Usage>` over an `Arc<dyn UsageSink>` whichever sink is used, and a flag
#   that says whether the sink keeps its rows in the state store. Mojo has no trait
#   objects, so `build` is three functions, one for each place the sink can be:
#   `build_kept` (a sink the server opens over the state store `kept`: in the
#   store, and its prune's deletes claimed by the `usage-prune` duty of `jobs`),
#   `build_file` (a sink the server opens over the usage file: not in the state
#   store) and `build_supplied` (a sink the caller supplies, which keeps its rows
#   wherever it likes: not in the state store, and no duty is attached). Each
#   answers a `Built` with the flag.
# - `UsageSetup` has no `sink` field: the supplied sink is an argument of
#   `build_supplied`.
# - Rust's `BUILT` is a static counter. Mojo has no mutable statics, so the
#   counter is an `InstanceCounter` that the server makes once and builds every
#   usage side with; copies of it count together.
# - The clock is not read: `now_ms` is an argument of every build.
# =============================================================================

from std.ffi import external_call
from std.memory import ArcPointer

from atomic_alias import AtomicI64
from clock import Clock
from js_config.refusal import StartupError
from js_jobs import IdSource, JobStore
from js_state import Store
from js_state.sqlite import SqliteStore
from js_usage import InstanceTag, Limits, UsageSink

from .hub import Usage
from .node_usage import MILLIS_PER_DAY, NodeUsage
from .open import StoreSetup, open_file, sink_over

comptime DEFAULT_PROFILE_STORE_BYTES: UInt64 = 268_435_456
"""The default of `--profile-store-bytes`."""

comptime USAGE_DB_FILE = "usage.db"
"""The name of the usage file beside the state file, when none is named."""

comptime MILLIS_PER_MINUTE: UInt64 = 60_000
"""Milliseconds in a minute."""


def process_id() -> UInt32:
    """The id of this process."""
    # FFI-BOUNDARY: getpid takes no argument and returns the id by value.
    return UInt32(external_call["getpid", Int32]())


struct InstanceCounter(Copyable, Movable):
    """How many usage sides this process has built: the last part of each one's
    `InstanceTag`, so two servers one process runs (a test's, a simulation's) that
    start in the same millisecond are still two writers. A copy counts with the
    original."""

    var _built: ArcPointer[AtomicI64]

    def __init__(out self):
        """A counter that has counted nothing."""
        self._built = ArcPointer[AtomicI64](AtomicI64(Int64(0)))

    def next(self, started_ms: UInt64) -> InstanceTag:
        """The name of the usage side this process builds now, started at
        `started_ms`: the start, this process's id and how many were built
        before."""
        var nth = self._built[].fetch_add(Int64(1))
        return InstanceTag.started(started_ms, process_id(), UInt32(nth))


@fieldwise_init
struct UsageKeys(Copyable, Movable):
    """The usage keys of `[server]`, as the file gave them, or the flags
    `--usage-db`, `--usage-off`, `--profile-store-bytes` and
    `--history-retention-days`, with their defaults."""

    # The usage file, when one is named.
    var db: Optional[String]
    # Whether usage is off.
    var off: Bool
    # How many bytes of profiles are kept.
    var profile_store_bytes: UInt64
    # How many days a record of an ended allocation is kept.
    var history_retention_days: UInt64


@fieldwise_init
struct Built[S: UsageSink](Movable):
    """What a build of the usage side made: the usage side, or none when usage
    is off, and whether its sink keeps its rows in the state store."""

    # The usage side, or empty when usage is off.
    var usage: Optional[Usage[Self.S]]
    # Whether the sink keeps its rows in the state store.
    var in_store: Bool


struct UsageSetup(Copyable, Movable):
    """What `--usage-db`, `--usage-off`, `--profile-store-bytes` and
    `--history-retention-days` decided."""

    # The usage file; empty when usage is off.
    var db: Optional[String]
    # How many bytes of profiles are kept.
    var profile_store_bytes: UInt64
    # How many days a record of an ended allocation is kept.
    var history_retention_days: UInt64

    def __init__(
        out self,
        var db: Optional[String],
        profile_store_bytes: UInt64,
        history_retention_days: UInt64,
    ):
        """The usage side as `db` (empty for usage off), `profile_store_bytes`
        and `history_retention_days` say."""
        self.db = db^
        self.profile_store_bytes = profile_store_bytes
        self.history_retention_days = history_retention_days

    def _store_setup(
        self, counter: InstanceCounter, now_ms: UInt64
    ) -> StoreSetup:
        """Where the usage store is, with the name of the instance built now."""
        return StoreSetup(
            db=self.db.value().copy(),
            profile_store_bytes=self.profile_store_bytes,
            history_retention_days=self.history_retention_days,
            instance=counter.next(now_ms),
        )

    def build_kept[
        S: Store, I: IdSource
    ](
        self,
        counter: InstanceCounter,
        now_ms: UInt64,
        limits: Limits,
        kept: ArcPointer[S],
        jobs: Optional[ArcPointer[JobStore[S, I]]],
    ) raises StartupError -> Built[NodeUsage[S, I]]:
        """The usage side for hosts the pool books as `limits`, made at
        `now_ms`, over the state store `kept`: the usage rows are rows of it and
        no file is opened, and with the job store `jobs` in it too the prune's
        deletes are claimed by the job store's `usage-prune` duty, so one of the
        servers sharing the store deletes in a period. Empty when usage is off. A
        store whose profiles cannot be read is a refused start naming
        `--usage-db`."""
        if not self.db:
            return Built[NodeUsage[S, I]](
                usage=Optional[Usage[NodeUsage[S, I]]](), in_store=False
            )
        var sink = sink_over[S, I](
            kept,
            self._store_setup(counter, now_ms),
            jobs.copy(),
            now_ms // MILLIS_PER_DAY,
        )
        return Built[NodeUsage[S, I]](
            usage=Optional[Usage[NodeUsage[S, I]]](
                Usage[NodeUsage[S, I]](
                    ArcPointer[NodeUsage[S, I]](sink^),
                    limits,
                    now_ms // MILLIS_PER_MINUTE,
                )
            ),
            in_store=True,
        )

    def build_file[
        K: Clock & Copyable, I: IdSource
    ](
        self,
        counter: InstanceCounter,
        now_ms: UInt64,
        limits: Limits,
        clock: K,
    ) raises StartupError -> Built[NodeUsage[SqliteStore[K], I]]:
        """The usage side over the usage file `db`, which a state store does
        not hold: a file that will not open is a refused start naming
        `--usage-db`. Empty when usage is off."""
        if not self.db:
            return Built[NodeUsage[SqliteStore[K], I]](
                usage=Optional[Usage[NodeUsage[SqliteStore[K], I]]](),
                in_store=False,
            )
        var sink = open_file[K, I](
            self._store_setup(counter, now_ms), clock, now_ms // MILLIS_PER_DAY
        )
        return Built[NodeUsage[SqliteStore[K], I]](
            usage=Optional[Usage[NodeUsage[SqliteStore[K], I]]](
                Usage[NodeUsage[SqliteStore[K], I]](
                    ArcPointer[NodeUsage[SqliteStore[K], I]](sink^),
                    limits,
                    now_ms // MILLIS_PER_MINUTE,
                )
            ),
            in_store=False,
        )

    def build_supplied[
        S: UsageSink
    ](
        self,
        now_ms: UInt64,
        limits: Limits,
        var sink: ArcPointer[S],
    ) -> Built[S]:
        """The usage side over a sink the caller supplies, which keeps its rows
        wherever it likes: it is not in the state store, whatever store is kept.
        Empty when usage is off, though a sink is given."""
        if not self.db:
            return Built[S](usage=Optional[Usage[S]](), in_store=False)
        return Built[S](
            usage=Optional[Usage[S]](
                Usage[S](sink^, limits, now_ms // MILLIS_PER_MINUTE)
            ),
            in_store=False,
        )


def usage_db(off: Bool, var db: Optional[String], state_file: String) -> Optional[String]:
    """The usage file `--usage-db`, `--usage-off` or the file's keys name: none
    when usage is off, else `db` or `usage.db` in the directory of the state
    file."""
    if off:
        return None
    if db:
        return db^
    var end = state_file.byte_length()
    var bytes = state_file.as_bytes()
    # A trailing slash is not part of the file's name.
    while end > 1 and bytes[end - 1] == 0x2F:
        end -= 1
    var cut = end
    while cut > 0 and bytes[cut - 1] != 0x2F:
        cut -= 1
    return Optional[String](String(state_file[byte=0:cut]) + String(USAGE_DB_FILE))


def usage_setup(keys: UsageKeys, state_file: String) -> UsageSetup:
    """What the usage settings decide, for the state file `state_file`."""
    var db = usage_db(keys.off, keys.db.copy(), state_file)
    return UsageSetup(db^, keys.profile_store_bytes, keys.history_retention_days)
