# =============================================================================
# js_store/job_open.mojo -- the job store as the server opens it
# =============================================================================
#
# The port of the open of crates/js-lease-server/src/job_store.rs: one
# `JobStore` over the state store chosen at start, opened once, when the job
# service is on (`--job-listen`, `server.job_listen`).
#
#   * With a state store (`--store`, `server.store`) the tables are rows of
#     that store (`open_kept`); a file `<state file>.jobs` of an earlier start
#     without the setting is not read or changed.
#   * Without one the backend is a SQLite file beside the state file,
#     `<state file>.jobs` (`open_beside`): owner-only (mode 0600; a file already
#     there is kept and made owner-only), because it holds the jobs' specs, which
#     may carry secrets.
#
# Either way the open then boots the store (`booted`): the store's clock is read,
# the job store is made over it (its indexes backfilled, `JobStore.new`), and
# its deadlines are raised for this boot (`JobStore.raise_at_boot`) before the
# server ticks or serves. It then keeps ended jobs for the retention and freed
# allocations for the allocation retention, and logs `INFO the job store is
# open home="..." raised=<n>`. Any error of the open refuses the start, naming
# the flag of the job service's address (`setup.flag`).
#
# Not ported: `history_trim` (the usage history's trim, whose rows come with
# J29), `ServerIds` (a second id source is a type parameter here), and
# `JobSources` (the clock and the ids are arguments). The Rust tests of the open
# that make another server write the tables while the open runs (the boot's
# raise and the index backfill beaten by a writer, the busy tests) are the
# checks of `JobStore.raise_at_boot` and `JobStore.new` that src/js_jobs_suite
# runs against the Mojo job store; here the open's own behaviour is tested.
#
# Differences from the Rust code:
#   * two functions, `open_kept` and `open_beside`, where Rust's `open` takes an
#     `Option` of the kept store: the store's type is a parameter;
#   * the jobs are an `ArcPointer[JobStore]`, shared by the services that serve
#     from it, and `Opened.store` is the state store under them;
#   * the open's log line, and the lines the job store says during the boot's
#     raise, go to the `LogSink` given. The store says nothing during
#     `JobStore.new` (its sink is set after it).
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_config.refusal import StartupError
from js_jobs import IdSource, JobStore, Retention
from js_jobs._log import LogField, LogLevel, LogSink
from js_state import Store, StoreTime
from js_state.sqlite import Options, SqliteStore

from js_store.feed_trim import FeedTrim
from js_store.server_store import owner_only

comptime SUFFIX = ".jobs"
"""The suffix of the job store's file, after the state file's name."""

comptime THE_STATE_STORE = "the state store"
"""What the open log line calls the home of tables kept in the state store."""


@fieldwise_init
struct JobStoreSetup(Copyable, Movable):
    """What the job store is opened with: the flag or key of the job service's
    address (which turned it on, and names it in a refusal), how long an ended
    job is kept (`--job-retention`), how many changes its feed keeps
    (`--job-feed-retention`) and how long a freed allocation's row is kept
    (`--job-allocation-retention`)."""

    var flag: String
    """`--job-listen` or `server.job_listen`."""
    var retention: Retention
    """The window an ended job's record and result are kept for."""
    var feed_retention: UInt64
    """How many of the newest changes of the store's feed the tick keeps."""
    var allocation_retention: Retention
    """The window a freed allocation's row is kept for after its free."""


struct Opened[S: Store, I: IdSource](Movable):
    """The job store as `open_kept` and `open_beside` return it: the tables,
    and the state store under them, which the tick trims the feed of."""

    var jobs: ArcPointer[JobStore[Self.S, Self.I]]
    """The job and allocation tables."""
    var feed: FeedTrim[Self.S]
    """The tick's handle for trimming the store's feed."""
    var store: ArcPointer[Self.S]
    """The state store under the tables."""

    def __init__(
        out self,
        var jobs: ArcPointer[JobStore[Self.S, Self.I]],
        var feed: FeedTrim[Self.S],
        var store: ArcPointer[Self.S],
    ):
        self.jobs = jobs^
        self.feed = feed^
        self.store = store^


def state_path(state_file: String, suffix: String) -> String:
    """The file beside the state file `state_file` that has `suffix` after its
    name."""
    return state_file + suffix


def _booted[
    S: Store, I: IdSource
](
    store: ArcPointer[S],
    var ids: I,
    log: LogSink,
    flag: String,
    mut raised: Int,
) raises StartupError -> JobStore[S, I]:
    """The job store over `store`, with its indexes backfilled
    (`JobStore.new`) and its deadlines raised for a boot at the store's
    reading now (`JobStore.raise_at_boot`); `raised` is how many rows the raise
    wrote. Before the first tick: an outage longer than a queue wait, a start
    timeout or a retention window fails, ends or deletes nothing at that tick
    (design 6.7, step 7). A failure refuses the start, naming `flag`."""
    var boot = StoreTime.ZERO
    try:
        boot = store[].now()
    except e:
        raise StartupError.new(flag, String(e))
    try:
        var jobs = JobStore[S, I].new(store, ids^).with_log(log)
        raised = jobs.raise_at_boot(boot)
        return jobs^
    except e:
        raise StartupError.new(flag, String(e))


def _open[
    S: Store, I: IdSource
](
    store: ArcPointer[S],
    var ids: I,
    setup: JobStoreSetup,
    home: String,
    log: LogSink,
) raises StartupError -> Opened[S, I]:
    """The job store over `store`, booted, with the windows of `setup`, and the
    line that it is open."""
    var feed = FeedTrim[S](store, setup.feed_retention)
    var raised = 0
    var jobs = _booted(store, ids^, log, setup.flag, raised)
    var kept = jobs^.with_retention(setup.retention).with_allocation_retention(
        setup.allocation_retention
    )
    var fields = List[LogField]()
    fields.append(LogField(String("home"), '"' + home + '"'))
    fields.append(LogField(String("raised"), String(raised)))
    log.say_fields(LogLevel.Info, "the job store is open", fields)
    return Opened[S, I](
        ArcPointer[JobStore[S, I]](kept^), feed^, store.copy()
    )


def open_kept[
    S: Store, I: IdSource
](
    store: ArcPointer[S],
    var ids: I,
    setup: JobStoreSetup,
    log: LogSink,
) raises StartupError -> Opened[S, I]:
    """Opens the job store in the state store `store` (`--store`): the tables
    are rows of it. Raises a refusal naming `setup.flag` for any error of the
    open (a row that cannot be read, a store that fails)."""
    return _open(store, ids^, setup, String(THE_STATE_STORE), log)


def open_beside[
    K: Clock & Copyable, I: IdSource
](
    state_file: String,
    var clock: K,
    var ids: I,
    setup: JobStoreSetup,
    log: LogSink,
) raises StartupError -> Opened[SqliteStore[K], I]:
    """Opens the job store in the SQLite file `<state_file>.jobs`, made
    owner-only first (a file already there is kept), on `clock`. Raises a
    refusal naming `setup.flag`, with the path in its reason, for a file that
    cannot be made owner-only or opened as a state store (a directory in its
    place, another process holding it, a file that is not a state store), and
    for any other error of the open."""
    var path = state_path(state_file, String(SUFFIX))
    try:
        owner_only(path)
    except e:
        raise StartupError.new(setup.flag, path + ": " + String(e))
    var store = _sqlite(path, clock, setup.flag)
    return _open(ArcPointer[SqliteStore[K]](store^), ids^, setup, path, log)


def _sqlite[
    K: Clock & Copyable
](path: String, clock: K, flag: String) raises StartupError -> SqliteStore[K]:
    """The SQLite store at `path`, whose failure to open refuses the start,
    naming `flag`."""
    try:
        return SqliteStore[K].open(path, clock, Options.default())
    except e:
        raise StartupError.new(flag, String(e))
