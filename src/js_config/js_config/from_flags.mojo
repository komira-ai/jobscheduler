# =============================================================================
# from_flags.mojo: the checks of a start on flags, in the order the Rust
# server makes them (`Config::from_cli` of crates/js-lease-server/src/
# config.rs, with config/listen.rs, config/agent_setup.rs, config/tokens.rs
# and flags.rs). The first refusal wins; a flag beside `--config` is refused
# naming it.
#
# `refuse_before_config` is the head of `from_cli` (the removed flags, then a
# flag beside `--config`); `config_from_flags` is the rest, which is the
# start without `--config`. Secrets and pool files are read through the
# `SecretFiles` the caller gives, so a test serves them from memory.
# =============================================================================

from js_config.address import SocketAddr
from js_config.cli import NEED_AGENT_POOL
from js_config.clients import Clients, clients_from_flags
from js_config.config import (
    AgentSetup,
    BackfillSetting,
    ColdSize,
    DispatchTimes,
    HelloLimit,
    JobLimits,
    JobStoreSetup,
    Limits,
    LoadSetting,
    ServerConfig,
    TlsFiles,
    usage_setup,
)
from js_config.config_file import check_more
from js_config.duration import DEFAULT_MAX_JOB_WALL_MS
from js_config.flags import ServerFlags
from js_config.listeners import (
    clear_text,
    not_loopback,
    not_private,
    status_policy,
)
from js_config.node_report import check_pool
from js_config.numbers import (
    AGENTLESS_REMOVED,
    DEFAULT_BACKFILL_MARGIN_MS,
    WAIT_BOUND_REMOVED,
    CpuSlack,
    CurveSetting,
    OsValue,
    PackLimit,
    curve_hosts,
    estimate_feed_deprecated,
    memory_curve_hosts,
    per_os,
    placement_given,
    retired_ignored,
)
from js_config.pool_file import read_pool_file
from js_config.pool_settings import PoolSettings
from js_config.refusal import StartupError
from js_config.secret import SecretFiles, Token, token_at
from js_config.store import StoreSetting, store_from_flags

comptime _FLAG_PAIR = "--tls-cert and --tls-key"
"""How the flags name the two TLS settings in a refusal."""


def beside_config(flag: String) -> StartupError:
    """The refusal of `flag` given beside `--config`: it names the flag and
    where the file takes its place (Rust `flags::beside_config`)."""
    var instead = String()
    if flag == "--token-file":
        instead = String("set server.client_token_file")
    elif flag == "--agent-pool-config":
        instead = String("add a [[pool]] with an elastic provider")
    elif flag == "--agent-token-file" or flag == "--require-host-credential":
        instead = String(
            "drop it, as it does nothing: agents are admitted by host"
            " certificate only"
        )
    elif flag == "--client-token":
        instead = String("add a [[client]] table")
    elif flag == "--client-class":
        instead = String("set the class key of its [[client]] table")
    else:
        var bare = flag.copy()
        if flag.startswith("--"):
            bare = String(flag[byte=2:])
        instead = "set server." + bare.replace("-", "_")
    return StartupError.at(flag, "not allowed with --config; " + instead)


def refuse_before_config(flags: ServerFlags) raises StartupError:
    """The first checks of `Config::from_cli`, which run whether or not
    `--config` is given: the removed `--pool-config`, the removed
    `--curve-max-wait-seconds` (whatever its value), and, with `--config`, the
    first flag typed beside it."""
    if flags.pool_config:
        raise StartupError.new("--pool-config", String(AGENTLESS_REMOVED))
    if flags.curve_max_wait_seconds:
        raise StartupError.new(
            "--curve-max-wait-seconds", String(WAIT_BOUND_REMOVED)
        )
    if flags.config and len(flags.given) > 0:
        raise beside_config(flags.given[0])


def _need_agent_pool(flags: ServerFlags) raises StartupError:
    """Refuses a flag of agent registration given without
    `--agent-pool-config`, which alone turns registration on."""
    if len(flags.agent_pool_config) > 0:
        return
    var needing = NEED_AGENT_POOL()
    for flag in flags.given:
        for needs in needing:
            if flag == needs:
                raise StartupError.at(flag, "requires --agent-pool-config")


def _tls_files(flags: ServerFlags) raises StartupError -> Optional[TlsFiles]:
    """The files of `--tls-cert` and `--tls-key`, both or neither, and the
    refusal of the first listen address (`--listen`, then `--job-listen`) that
    is off the loopback without them."""
    var files = Optional[TlsFiles]()
    var has_tls = False
    if flags.tls_cert and flags.tls_key:
        has_tls = True
        files = Optional[TlsFiles](
            TlsFiles(
                flags.tls_cert.value().copy(), flags.tls_key.value().copy()
            )
        )
    elif flags.tls_cert:
        raise StartupError.new("--tls-key", "required with --tls-cert")
    elif flags.tls_key:
        raise StartupError.new("--tls-cert", "required with --tls-key")
    var reason = clear_text(flags.listen, has_tls, String(_FLAG_PAIR))
    if reason:
        raise StartupError.new("--listen", reason.value())
    if flags.job_listen:
        var job_reason = clear_text(
            flags.job_listen.value(), has_tls, String(_FLAG_PAIR)
        )
        if job_reason:
            raise StartupError.new("--job-listen", job_reason.value())
    return files^


def _agent_client_ca(
    flags: ServerFlags, has_tls: Bool
) raises StartupError -> Optional[String]:
    """The CA file of `--agent-client-ca`, refused without TLS: a certificate
    cannot be asked for over plain HTTP."""
    if flags.agent_client_ca and not has_tls:
        raise StartupError.new(
            "--agent-client-ca",
            (
                "requires --tls-cert and --tls-key: a certificate is asked for"
                " over TLS only"
            ),
        )
    return flags.agent_client_ca.copy()


def _read_token[
    F: SecretFiles
](path: String, files: F) raises StartupError -> Token:
    """The token of `--token-file`: owner-only, printable, 32 bytes at
    least."""
    try:
        return token_at(path, files)
    except e:
        raise StartupError.new("--token-file", e.reason)


def _read_pool[
    F: SecretFiles
](path: String, files: F, mut warnings: List[String]) raises StartupError -> PoolSettings:
    """The pool the file at `path` describes. A file that names
    `join_token_file` leaves a line in `warnings`; the file it names is never
    read."""
    var file = read_pool_file(path, files)
    # Accepted and not read, with a warning, as Rust does
    # (crates/js-lease-server/src/config/agent_setup.rs:330-332).
    if file.names_join_token_file:
        warnings.append(retired_ignored(path + ": join_token_file"))
    return file.pool.copy()


def _cold_memory_on(flags: ServerFlags) raises StartupError -> List[OsValue]:
    """`--cold-memory-bytes-on`, each operating system once."""
    try:
        return per_os(flags.cold_memory_bytes_on.copy())
    except e:
        raise StartupError.new("--cold-memory-bytes-on", e.reason)


def _cold_cpu_on(flags: ServerFlags) raises StartupError -> List[OsValue]:
    """`--cold-cpu-millis-on`, each operating system once."""
    try:
        return per_os(flags.cold_cpu_millis_on.copy())
    except e:
        raise StartupError.new("--cold-cpu-millis-on", e.reason)


def _hosts(flags: ServerFlags) raises StartupError -> List[String]:
    """`--curve-hosts`: empty when it names every host."""
    try:
        return curve_hosts(flags.curve_hosts.copy())
    except e:
        raise StartupError.new("--curve-hosts", e.reason)


def _memory_hosts(
    flags: ServerFlags, hosts: List[String]
) raises StartupError -> Optional[List[String]]:
    """`--memory-curve-hosts`, among the hosts `--curve-hosts` names."""
    try:
        return memory_curve_hosts(
            flags.memory_curve_hosts.copy(), hosts, String("--curve-hosts")
        )
    except e:
        raise StartupError.new("--memory-curve-hosts", e.reason)


def _agents[
    F: SecretFiles
](
    flags: ServerFlags,
    clients: Clients,
    files: F,
    mut warnings: List[String],
) raises StartupError -> AgentSetup:
    """What `--agent-pool-config` and the flags beside it decided. The pools
    are read and checked first, then the per-system cold sizes, then the curve
    hosts."""
    var paths = flags.agent_pool_config.copy()
    if len(paths) == 0:
        raise StartupError.new(
            "--agent-pool-config",
            "required: a server serves the hosts that run js-agent and register",
        )
    var pool = _read_pool(paths[0], files, warnings)
    check_pool(pool, String("--agent-pool-config"))
    var more = List[PoolSettings]()
    for i in range(1, len(paths)):
        var place = "--agent-pool-config " + paths[i]
        var next = _read_pool(paths[i], files, warnings)
        check_pool(next, place)
        check_more(pool, more, next, place)
        more.append(next^)

    var slack = CpuSlack.default()
    if flags.cpu_slack:
        slack = flags.cpu_slack.value()
    var pack = PackLimit.default()
    if flags.pack_limit:
        pack = flags.pack_limit.value()
    var load = LoadSetting(
        slack,
        pack,
        flags.score_balance.copy(),
        flags.score_slack_tolerance_ppm.copy(),
        flags.key_share_percent.copy(),
    )

    var cold_memory_on = _cold_memory_on(flags)
    var cold_cpu_on = _cold_cpu_on(flags)

    var hosts = _hosts(flags)
    var memory_hosts = _memory_hosts(flags, hosts)
    var curves = CurveSetting(
        flags.placement_curves,
        flags.placement_kind_curves,
        hosts^,
        memory_hosts^,
    )

    var max_job_wall = UInt64(DEFAULT_MAX_JOB_WALL_MS)
    if flags.max_job_wall:
        max_job_wall = flags.max_job_wall.value()
    var bounds_enforced = True
    if flags.backfill_bounds_enforced:
        bounds_enforced = flags.backfill_bounds_enforced.value()
    var margin = UInt64(DEFAULT_BACKFILL_MARGIN_MS)
    if flags.backfill_margin:
        margin = flags.backfill_margin.value()

    var jobs = Optional[JobStoreSetup]()
    if flags.job_listen:
        jobs = Optional[JobStoreSetup](
            JobStoreSetup(
                String("--job-listen"),
                flags.job_retention,
                flags.job_feed_retention,
                flags.job_allocation_retention,
            )
        )

    return AgentSetup(
        clients.copy(),
        pool^,
        more^,
        HelloLimit(
            UInt32(flags.agent_hello_burst), flags.agent_hello_interval
        ),
        load^,
        ColdSize(flags.cold_cpu_millis, flags.cold_memory_bytes),
        cold_memory_on^,
        cold_cpu_on^,
        curves^,
        BackfillSetting(bounds_enforced, margin, max_job_wall),
        JobLimits.default(),
        jobs^,
        DispatchTimes.default(),
    )


def _store[
    F: SecretFiles
](flags: ServerFlags, files: F) raises StartupError -> Optional[StoreSetting]:
    """The store of `--store`; `--allow-sqlite-store` alone is refused."""
    if not flags.store and flags.allow_sqlite_store:
        raise StartupError.new("--allow-sqlite-store", "requires --store")
    return store_from_flags(
        flags.store.copy(), flags.allow_sqlite_store, files
    )


def _metrics_listen(
    flags: ServerFlags,
) raises StartupError -> Optional[SocketAddr]:
    """`--metrics-listen`: a private address only, it takes no token."""
    if flags.metrics_listen:
        var reason = not_private(flags.metrics_listen.value())
        if reason:
            raise StartupError.new("--metrics-listen", reason.value())
    return flags.metrics_listen.copy()


def _ready_listen(
    flags: ServerFlags,
) raises StartupError -> Optional[SocketAddr]:
    """`--ready-listen`: a loopback address only, it takes no token."""
    if flags.ready_listen:
        var reason = not_loopback(flags.ready_listen.value())
        if reason:
            raise StartupError.new("--ready-listen", reason.value())
    return flags.ready_listen.copy()


def config_from_flags[
    F: SecretFiles
](flags: ServerFlags, files: F) raises StartupError -> ServerConfig:
    """The start the flags describe, once `--config` is known to be absent
    (and `refuse_before_config` has passed): every check of Rust's
    `Config::from_cli` after its `--config` branch, in its order, the first
    refusal winning. A flag of agent registration needs
    `--agent-pool-config`; `--placement`, `--agent-token-file`,
    `--require-host-credential` and `--estimate-feed` leave their warnings; the
    TLS files, the token, the client tokens, the pools, the usage file and the
    store follow; the metrics and readiness listeners and `--boot` come last,
    so a bad `--metrics-listen` is refused before a missing `--boot`."""
    _need_agent_pool(flags)

    var warnings = List[String]()
    # Accepted and ignored, with a warning, as Rust does: `--placement js-sched`
    # (crates/js-lease-server/src/config.rs:600), `--agent-token-file` (crates/js-lease-server/src/config.rs:601-602),
    # `--require-host-credential` (crates/js-lease-server/src/config.rs:604-605) and
    # `--estimate-feed` (crates/js-lease-server/src/config.rs:607).
    var placed = placement_given(flags.placement.copy(), String("--placement"))
    if placed:
        warnings.append(placed.value())
    if flags.agent_token_file:
        warnings.append(retired_ignored(String("--agent-token-file")))
    if flags.require_host_credential:
        warnings.append(retired_ignored(String("--require-host-credential")))
    var feed = estimate_feed_deprecated(
        flags.estimate_feed, String("--estimate-feed")
    )
    if feed:
        warnings.append(feed.value())

    var tls = _tls_files(flags)
    var has_tls = Bool(tls)
    var agent_client_ca = _agent_client_ca(flags, has_tls)

    if not flags.token_file:
        raise StartupError.new(
            "--token-file", "required unless --config is given"
        )
    var token = _read_token(flags.token_file.value(), files)
    var clients = clients_from_flags(
        token.copy(),
        flags.client_token,
        flags.client_class,
        Bool(flags.job_listen),
        files,
    )
    var limits = Limits(
        flags.max_connections,
        flags.handshake_timeout,
        flags.header_timeout,
        flags.read_timeout,
        flags.write_timeout,
        flags.max_requests,
        flags.drain_timeout,
        flags.drain_hold,
    )
    var agents = _agents(flags, clients, files, warnings)

    if not flags.state_file:
        raise StartupError.new(
            "--state-file", "required unless --config is given"
        )
    var state_file = flags.state_file.value().copy()
    var usage = usage_setup(
        flags.usage_db.copy(),
        flags.usage_off,
        flags.profile_store_bytes,
        flags.history_retention_days,
        state_file,
    )
    var store = _store(flags, files)
    var serves_status = status_policy(
        String("--listen"), flags.listen, warnings
    )

    var metrics_listen = _metrics_listen(flags)
    var ready_listen = _ready_listen(flags)
    if not flags.boot:
        raise StartupError.new("--boot", "required unless --config is given")
    var max_job_wall = UInt64(DEFAULT_MAX_JOB_WALL_MS)
    if flags.max_job_wall:
        max_job_wall = flags.max_job_wall.value()

    return ServerConfig(
        flags.listen.copy(),
        String("--listen"),
        Optional[SocketAddr](),
        flags.job_listen.copy(),
        metrics_listen^,
        ready_listen^,
        Optional[String](),
        warnings^,
        serves_status,
        state_file^,
        flags.boot.value(),
        flags.tick,
        token^,
        clients^,
        tls^,
        agent_client_ca^,
        limits^,
        agents^,
        usage^,
        String("js"),
        Optional[UInt64](),
        flags.job_retention,
        flags.job_feed_retention,
        flags.job_allocation_retention,
        max_job_wall,
        store^,
        flags.store_unreachable_after,
        flags.log_level,
    )
