# =============================================================================
# config.mojo: what a start that was allowed to go on decided. The result
# types of `Config::from_cli` and `Config::from_config_file`
# (crates/js-lease-server/src/config.rs and its modules): the connection
# limits, the TLS files, the settings of the agent side and of the usage file,
# and `ServerConfig`, the whole of it.
#
# These are plain data. Every duration is a `UInt64` of milliseconds (the Rust
# `Duration` fields), a count of seconds only where the Rust field is named in
# seconds (`DispatchTimes.lease_secs`). The checks that fill them live in
# `from_flags.mojo` (the command line) and `config_file.mojo` (the file).
# =============================================================================

from js_config.address import SocketAddr
from js_config.clients import Clients
from js_config.numbers import (
    BootMode,
    CpuSlack,
    CurveSetting,
    LogLevel,
    OsValue,
    PackLimit,
)
from js_config.pool_settings import PoolSettings
from js_config.secret import Token
from js_config.store import StoreSetting


@fieldwise_init
struct Limits(Copyable, Movable):
    """What a client may hold open (the Rust `Limits`). The flags set these;
    `Limits.default()` is what the flags default to."""

    var max_connections: UInt16
    """The most connections open at once."""
    var handshake_timeout_ms: UInt64
    """How long a TLS handshake may take."""
    var header_timeout_ms: UInt64
    """How long the head of a request may take to arrive."""
    var read_timeout_ms: UInt64
    """How long a read from a client may make no progress."""
    var write_timeout_ms: UInt64
    """How long a write to a client may make no progress."""
    var max_requests: UInt32
    """The most requests one connection serves."""
    var drain_timeout_ms: UInt64
    """How long a stop waits for requests in flight."""
    var drain_hold_ms: UInt64
    """How long a termination signal is served through before the stop."""

    @staticmethod
    def default() -> Limits:
        """The flags' defaults: 256 connections, 10 s, 10 s, 30 s and 10 s of
        timeouts, 100 requests, a 10 s drain and a 15 s hold."""
        return Limits(
            UInt16(256),
            UInt64(10000),
            UInt64(10000),
            UInt64(30000),
            UInt64(10000),
            UInt32(100),
            UInt64(10000),
            UInt64(15000),
        )


@fieldwise_init
struct TlsFiles(Copyable, Movable):
    """The certificate and key files of `--tls-cert` and `--tls-key`."""

    var cert: String
    """The PEM certificate chain."""
    var key: String
    """The PEM private key."""


@fieldwise_init
struct HelloLimit(Copyable, Movable):
    """How many hellos one host may say: a burst, then one per interval."""

    var burst: UInt32
    """The hellos in a burst."""
    var interval_ms: UInt64
    """How often a host that spent its burst may say one more."""


@fieldwise_init
struct LoadSetting(Copyable, Movable):
    """The placement engine's load settings: each flag or key as given, or its
    default for the two that have one."""

    var cpu_slack: CpuSlack
    """`--cpu-slack`, or 1.1."""
    var pack_limit: PackLimit
    """`--pack-limit`, or 0.5."""
    var score_balance: Optional[UInt32]
    """`--score-balance` as given."""
    var score_slack_tolerance_ppm: Optional[UInt32]
    """`--score-slack-tolerance-ppm` as given."""
    var key_share_percent: Optional[UInt32]
    """`--key-share-percent` as given."""


@fieldwise_init
struct ColdSize(Copyable, Movable):
    """What a job that names no size books while nothing is known of its
    class: the cold CPU and the cold memory."""

    var cpu_millis: UInt64
    """The cold CPU, in millicores."""
    var memory_bytes: UInt64
    """The cold memory, in bytes."""


@fieldwise_init
struct BackfillSetting(Copyable, Movable):
    """What the configuration says of backfill: the two settings, each its
    default when not given, and the ceiling that bounds a job's wall time."""

    var bounds_enforced: Bool
    """Whether the engine trusts a job's wall limit as its end."""
    var margin_ms: UInt64
    """What a backfilled job keeps spare."""
    var max_job_wall_ms: UInt64
    """The most a job's wall limit may be."""


@fieldwise_init
struct JobStoreSetup(Copyable, Movable):
    """The job store's setup when the job service is on."""

    var flag: String
    """What names the job listener in a refusal: `--job-listen`."""
    var retention_ms: UInt64
    """How long an ended job's record is kept."""
    var feed_retention: UInt64
    """How many of the newest feed changes are kept."""
    var allocation_retention_ms: UInt64
    """How long a freed allocation's row is kept."""


@fieldwise_init
struct DispatchTimes(Copyable, Movable):
    """What a dispatch poll is timed by."""

    var lease_secs: UInt64
    """How long a claimed message is held, in seconds."""
    var recheck_ms: UInt64
    """How often a held poll reads its queue again."""
    var hold_ms: UInt64
    """How long a poll with nothing to hand out is held."""

    @staticmethod
    def default() -> DispatchTimes:
        """A lease of 10 s, a recheck of 500 ms and a hold of 5000 ms."""
        return DispatchTimes(UInt64(10), UInt64(500), UInt64(5000))


@fieldwise_init
struct JobLimits(Copyable, Movable):
    """The limits the tick's job pass enforces."""

    var max_queue_wait_ms: UInt64
    """How long a queued job waits for a host."""
    var start_timeout_ms: UInt64
    """How long a placed or starting job has to start."""
    var capacity_requeues: UInt64
    """How many times a start refused for capacity goes back to the queue."""
    var capacity_refusal_bar_ms: UInt64
    """How long a job is kept off a host that refused its start."""
    var silence_limit_ms: UInt64
    """How long a host may go unheard before its jobs end as lost."""
    var orphan_after_ms: UInt64
    """How long a host lists a job the store does not know before it ends."""

    @staticmethod
    def default() -> JobLimits:
        """An hour of queue wait, 15 minutes to start, 8 requeues, a 60 s
        bar, 30 minutes of silence and 30 days before an orphan ends."""
        return JobLimits(
            UInt64(3600000),
            UInt64(900000),
            UInt64(8),
            UInt64(60000),
            UInt64(1800000),
            UInt64(2592000000),
        )


@fieldwise_init
struct AgentSetup(Copyable, Movable):
    """What the agent side decided: the pools, the placement engine's
    settings, the job store and the dispatch times."""

    var clients: Clients
    """The clients of the job service."""
    var pool: PoolSettings
    """The first pool."""
    var more: List[PoolSettings]
    """The pools after the first, in the order given."""
    var hello_limit: HelloLimit
    """The hellos one host may say."""
    var load: LoadSetting
    """The placement engine's load settings."""
    var cold: ColdSize
    """The cold size of a job of any operating system."""
    var cold_memory_on: List[OsValue]
    """The cold memory of each operating system named, sorted by name."""
    var cold_cpu_on: List[OsValue]
    """The cold CPU of each operating system named, sorted by name."""
    var curves: CurveSetting
    """Whether the engine learns profiles, and books by them."""
    var backfill: BackfillSetting
    """The backfill settings."""
    var job_limits: JobLimits
    """The limits of the job pass."""
    var jobs: Optional[JobStoreSetup]
    """The job store's setup; none when the job service is off."""
    var dispatch: DispatchTimes
    """The dispatch poll's times."""


@fieldwise_init
struct UsageSetup(Copyable, Movable):
    """What the usage settings decided."""

    var db: Optional[String]
    """The usage file; none when usage is off."""
    var profile_store_bytes: UInt64
    """The most bytes the learned cost curves may take."""
    var history_retention_days: UInt64
    """How many days the record of an ended allocation is kept."""


def _segment_start(bytes: Span[UInt8, _], end: Int) -> Int:
    """The index where the run of non-slash bytes that ends at `end` starts."""
    var start = end
    while start > 0 and bytes[start - 1] != UInt8(ord("/")):
        start -= 1
    return start


def _is_dot(bytes: Span[UInt8, _], start: Int, end: Int) -> Bool:
    """Whether `bytes[start:end]` is the single byte `.`."""
    return end - start == 1 and bytes[start] == UInt8(ord("."))


def _is_dot_dot(bytes: Span[UInt8, _], start: Int, end: Int) -> Bool:
    """Whether `bytes[start:end]` is `..`."""
    return (
        end - start == 2
        and bytes[start] == UInt8(ord("."))
        and bytes[start + 1] == UInt8(ord("."))
    )


def _trim_end(bytes: Span[UInt8, _], end: Int, floor: Int) -> Int:
    """The end of `bytes[:end]` once the trailing slashes and the `.`
    components are dropped, as `Components::as_path` drops them: a `.` at the
    very start of the path stays, and so does the root slash (`floor`)."""
    var stop = end
    while True:
        while stop > floor and bytes[stop - 1] == UInt8(ord("/")):
            stop -= 1
        var start = _segment_start(bytes, stop)
        if stop > floor and start > 0 and _is_dot(bytes, start, stop):
            stop = start
            continue
        return stop


def _beside(state_file: String) -> String:
    """`usage.db` in the directory of `state_file`, as Rust's
    `Path::with_file_name("usage.db")` makes it: when the last component is a
    name (`file_name()` is some) it is replaced, where repeated slashes, a
    trailing slash and `.` components (but a leading one) are no component;
    when it is `..`, a leading `.` or the root (or the path is empty) nothing
    is removed and the file is pushed after the whole path, with a slash
    between unless the path is empty or ends in one."""
    var bytes = state_file.as_bytes()
    var n = len(bytes)
    var floor = 1 if n > 0 and bytes[0] == UInt8(ord("/")) else 0
    var end = _trim_end(bytes, n, floor)
    var start = _segment_start(bytes, end)
    var named = end > floor and not _is_dot_dot(bytes, start, end)
    if named and _is_dot(bytes, start, end):
        named = False
    var prefix = String(state_file)
    if named:
        var cut = _trim_end(bytes, start, floor)
        prefix = String(state_file[byte=0:cut])
    var m = prefix.byte_length()
    if m == 0 or prefix.as_bytes()[m - 1] == UInt8(ord("/")):
        return prefix + "usage.db"
    return prefix + "/usage.db"


def usage_setup(
    db: Optional[String],
    off: Bool,
    profile_store_bytes: UInt64,
    history_retention_days: UInt64,
    state_file: String,
) -> UsageSetup:
    """The usage setup of `--usage-db`, `--usage-off` and the two limits: no
    file when usage is `off`, else `db` or `usage.db` beside `state_file`."""
    var file = Optional[String]()
    if not off:
        if db:
            file = Optional[String](db.value().copy())
        else:
            file = Optional[String](_beside(state_file))
    return UsageSetup(file^, profile_store_bytes, history_retention_days)


@fieldwise_init
struct ServerConfig(Copyable, Movable):
    """A start that passed every check that needs no running server: the
    flags (or the file) make sense together and the secrets were read from
    owner-only files."""

    var listen: SocketAddr
    """The address the client, operator and status routes are served on."""
    var listen_flag: String
    """What names the listen address in a refusal."""
    var agent_listen: Optional[SocketAddr]
    """The address the agent routes alone are served on."""
    var job_listen: Optional[SocketAddr]
    """The address the job service is served on."""
    var metrics_listen: Optional[SocketAddr]
    """The address the metrics are served on."""
    var ready_listen: Optional[SocketAddr]
    """The address the readiness route is served on."""
    var advertise_url: Optional[String]
    """The URL agents are told to dial."""
    var warnings: List[String]
    """What the server shows as warnings once it runs."""
    var serves_status: Bool
    """Whether `/v1/pools` and `/status` are served: the listen address is
    private."""
    var state_file: String
    """The base path of the state files."""
    var boot: BootMode
    """Whether this is a first start."""
    var tick_ms: UInt64
    """How often the table is ticked."""
    var token: Token
    """The bearer token of `--token-file`."""
    var clients: Clients
    """The clients of the job service."""
    var tls: Optional[TlsFiles]
    """The TLS files."""
    var agent_client_ca: Optional[String]
    """The CA file of the hosts' certificates."""
    var limits: Limits
    """The limits on what a client may hold open."""
    var agents: AgentSetup
    """The agent side."""
    var usage: UsageSetup
    """The usage file and its limits."""
    var scheduler_id: String
    """The name of this scheduler."""
    var max_lease_wall_ms: Optional[UInt64]
    """The most a lease may run."""
    var job_retention_ms: UInt64
    """How long an ended job is kept."""
    var job_feed_retention: UInt64
    """How many of the newest feed changes are kept."""
    var job_allocation_retention_ms: UInt64
    """How long a freed allocation's row is kept."""
    var max_job_wall_ms: UInt64
    """The most a submitted job's wall limit may be."""
    var store: Optional[StoreSetting]
    """The store the state is kept in."""
    var store_unreachable_after_ms: UInt64
    """How long the store paths may fail before `healthz` answers 503."""
    var log_level: LogLevel
    """The least severe level of the lines the server writes."""
