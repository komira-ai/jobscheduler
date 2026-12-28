# =============================================================================
# config_file.mojo: the configuration file of `--config`, read to the same
# `ServerConfig` the flags give.
#
# The port of `file::load` (crates/js-lease-server/src/file.rs) and of
# `Config::from_config_file` (config.rs), for the parts this release serves:
# a `[server]` table, `[[client]]` tables, joined `[[pool]]` tables. The
# parts it does not serve yet are refused by name at the point the Rust
# server reads them, after the Rust checks of that table's shape: an elastic
# `[[pool]]` (no `kind`), a `[budget]` table, a `[[machine_provider]]`, a
# `[[platform]]`, and a `[logs]` table whose sink is not `none`.
#
# The order of the checks is Rust's; the first refusal wins:
#   1. read the file, parse it as TOML (a syntax error says the line only);
#   2. the root keys, the `[server]` table, the shape of every other table;
#   3. `[server]`, `[budget]`, the client token file, the `[[client]]`
#      tables, `[logs]`, `[[machine_provider]]`, `[[platform]]`;
#   4. each `[[pool]]`, then the pool that registers agents is required;
#   5. the listeners; then, as `Config::from_config_file` does, the pools
#      after the first beside the first, the deprecated keys' warnings and
#      the store.
# =============================================================================

from toml import TomlKind, TomlValue, parse_toml

from js_types import ProviderId

from js_config.clients import Clients, read_clients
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
from js_config.duration import DEFAULT_MAX_JOB_WALL_MS
from js_config.joined import read_joined
from js_config.keys import logs_keys, root_keys, total_keys
from js_config.listeners import check_listeners, status_policy
from js_config.node_report import check_pool
from js_config.numbers import (
    AGENTLESS_REMOVED,
    DEFAULT_BACKFILL_MARGIN_MS,
    DEFAULT_HELLO_BURST,
    DEFAULT_HELLO_INTERVAL_MS,
    CpuSlack,
    PackLimit,
    estimate_feed_deprecated,
    placement_given,
    retired_ignored,
)
from js_config.pool_settings import PoolSettings
from js_config.refusal import StartupError, not_served
from js_config.secret import SecretFiles, Token, token_at
from js_config.section import Section
from js_config.server_table import ServerKeys, read_server
from js_config.store import store_from_file
from js_config.text import contains_word, quoted

comptime _NO_POOL = "required: add a [[pool]] whose hosts register agents (a joined or an elastic pool)"
comptime _FIRST_ALONE = "whole-node settings are the first pool's alone: give this pool a class that is not whole-node, and no whole-node keys"


comptime _PROVIDER_KINDS = "ec2, gce, lambdalabs"
"""The provider kinds the Rust server builds, in order: the kinds of
`[budget]`."""


def _check_budgets(
    table: TomlValue, server_day: Optional[UInt64]
) raises StartupError:
    """`read_budgets` of Rust (file/budget.rs): each kind of `[budget]`, in
    sorted order, is a known provider kind whose table has known keys, at
    least one total, and a month total not below the server's day total. This
    release serves no budget, so a `[budget]` that holds a kind is refused by
    name after those checks; an empty one loads."""
    var budget = Section(table.copy(), String("budget."))
    var known = List[String]()
    known.append("ec2")
    known.append("gce")
    known.append("lambdalabs")
    var kinds = budget.keys()
    for kind in kinds:
        var place = String("budget.") + kind
        if not contains_word(known, kind):
            raise StartupError.at(
                place, String("not a provider kind; known: ") + _PROVIDER_KINDS
            )
        var inner = budget.raw(kind).value().copy()
        if inner.kind() != TomlKind.TABLE:
            raise StartupError.at(place, "must be a table")
        var s = Section(inner^, place + ".")
        s.only(total_keys())
        var day = s.spend("max_spend_per_day_total")
        var month = s.spend("max_spend_per_month_total")
        var since_go = s.spend("max_spend_since_go_total")
        if Bool(day) and Bool(month) and month.value() < day.value():
            raise s.fail(
                "max_spend_per_month_total",
                "must not be below max_spend_per_day_total",
            )
        if not day and not month and not since_go:
            raise StartupError.at(place, "sets no total")
        if Bool(server_day) and Bool(month) and month.value() < server_day.value():
            raise s.fail(
                "max_spend_per_month_total",
                "must not be below server.max_spend_per_day_total",
            )
    if len(kinds) > 0:
        raise not_served("budget", "the [budget] table")


def load_config_file[
    F: SecretFiles
](path: String, files: F) raises StartupError -> ServerConfig:
    """Reads and checks the configuration file at `path` (its text through
    `files.read_plain`, every secret file through `files.read_private`) and
    builds the server's configuration from it.

    Nothing here touches the network. A refusal is a `StartupError` that
    names the field at fault and never repeats a value the file holds.
    """
    var place = String("--config ") + path
    var text = _read_text(path, place, files)
    var document = _parse(text, place)
    var root = Section(document^, String(""))
    root.only(root_keys())
    var server_table = root.table("server")
    if not server_table:
        raise root.fail("server", "required: add a [server] table")
    var pools = root.tables("pool")
    var budget = root.table("budget")
    var machine_providers = root.tables("machine_provider")
    var platforms = root.tables("platform")
    var logs = root.table("logs")
    var server = read_server(server_table.value().copy())
    if budget:
        _check_budgets(budget.value().copy(), server.max_spend_per_day_total)
    var token = _client_token(server.client_token_file, files)
    var job_listen_set = False
    if server.job_listen:
        job_listen_set = True
    var client_tables = root.tables("client")
    var clients = read_clients(client_tables, token, job_listen_set, files)
    if logs:
        _check_logs(logs.value().copy())
    if len(machine_providers) > 0:
        raise not_served("machine_provider", "a [[machine_provider]]")
    if len(platforms) > 0:
        raise not_served("platform", "a [[platform]]")

    var registering = List[PoolSettings]()
    var heads = List[String]()
    var names = List[String]()
    var ignored = List[String]()
    for index in range(len(pools)):
        var table = pools[index].copy()
        if not table.has("kind"):
            raise _elastic_refusal(table, index + 1)
        var joined = read_joined(table^)
        for note in joined.ignored:
            ignored.append(note)
        var pool = String("pool ") + quoted(joined.name)
        for seen in names:
            if seen == joined.name:
                raise StartupError.at(
                    pool + ": name", "also the name of an earlier pool"
                )
        names.append(joined.name.copy())
        check_pool(joined.pool, pool)
        registering.append(joined.pool.copy())
        heads.append(pool^)
    if len(registering) == 0:
        raise StartupError.at("pool", _NO_POOL)
    var warnings = check_listeners(server)
    for note in ignored:
        warnings.append(note)

    var more = List[PoolSettings]()
    for index in range(1, len(registering)):
        check_more(registering[0], more, registering[index], heads[index])
        more.append(registering[index].copy())
    # Accepted and ignored, with a warning, as Rust does: `server.placement =
    # "js-sched"` (crates/js-lease-server/src/config.rs:713), `server.require_host_credential`
    # (crates/js-lease-server/src/config.rs:715-716) and `server.estimate_feed`
    # (crates/js-lease-server/src/config.rs:718).
    var placed = placement_given(server.placement, "server.placement")
    if placed:
        warnings.append(placed.value().copy())
    if server.require_host_credential:
        warnings.append(retired_ignored("server.require_host_credential"))
    var feed_on = False
    if server.estimate_feed:
        feed_on = server.estimate_feed.value()
    var feed = estimate_feed_deprecated(feed_on, "server.estimate_feed")
    if feed:
        warnings.append(feed.value().copy())
    if server.alert_webhook_url:
        raise not_served("server.alert_webhook_url", "an alert webhook")
    var store = store_from_file(
        server.store, server.allow_sqlite_store, files
    )
    var usage = usage_setup(
        server.usage_db,
        server.usage_off,
        server.profile_store_bytes,
        server.history_retention_days,
        server.state_file,
    )
    var serves_status = status_policy("server.listen", server.listen, warnings)

    var agents = _agent_setup(server, clients, registering[0], more)
    var max_wall = UInt64(DEFAULT_MAX_JOB_WALL_MS)
    if server.max_job_wall:
        max_wall = server.max_job_wall.value()
    return ServerConfig(
        listen=server.listen.copy(),
        listen_flag=String("server.listen"),
        agent_listen=server.agent_listen.copy(),
        job_listen=server.job_listen.copy(),
        metrics_listen=server.metrics_listen.copy(),
        ready_listen=server.ready_listen.copy(),
        advertise_url=server.advertise_url.copy(),
        warnings=warnings^,
        serves_status=serves_status,
        state_file=server.state_file.copy(),
        boot=server.boot,
        tick_ms=server.tick,
        token=token^,
        clients=clients^,
        tls=_tls_files(server),
        agent_client_ca=server.agent_client_ca.copy(),
        limits=_limits(server),
        agents=agents^,
        usage=usage^,
        scheduler_id=server.scheduler_id.copy(),
        max_lease_wall_ms=server.max_lease_wall,
        job_retention_ms=server.job_retention,
        job_feed_retention=server.job_feed_retention,
        job_allocation_retention_ms=server.job_allocation_retention,
        max_job_wall_ms=max_wall,
        store=store^,
        store_unreachable_after_ms=server.store_unreachable_after,
        log_level=server.log_level,
    )


def check_more(
    first: PoolSettings,
    before: List[PoolSettings],
    pool: PoolSettings,
    place: String,
) raises StartupError:
    """Checks a pool after the first one beside the pools before it: its name
    is not one of theirs; it books the same share of each host's memory as the
    first (the placement engine books one share of every host); and it has no
    whole-node settings (the server's are the first pool's, so a later pool's
    would be read by nothing). `place` is the pool's message head, such as
    `pool "second"`."""
    var taken = first.name == pool.name
    for earlier in before:
        if earlier.name == pool.name:
            taken = True
    if taken:
        raise StartupError.at(place, "name: also the name of an earlier pool")
    var percent = Int(first.memory_percent.get())
    if Int(pool.memory_percent.get()) != percent:
        raise StartupError.at(
            place,
            String("memory_schedulable_percent must be the first pool's (")
            + String(percent)
            + String(
                "): the placement engine books one share of every host's"
                " memory"
            ),
        )
    if pool.whole_node:
        raise StartupError.at(place, _FIRST_ALONE)


def _read_text[
    F: SecretFiles
](path: String, place: String, files: F) raises StartupError -> String:
    """The text of the configuration file, or the refusal that says it cannot
    be read, with the system's reason."""
    try:
        return files.read_plain(path)
    except e:
        raise StartupError.at(place, String("cannot read: ") + e.reason)


def _parse(text: String, place: String) raises StartupError -> TomlValue:
    """The file as a TOML table. A syntax error says the line only: the
    parser's own message can quote the value it stopped at, and the value may
    be a secret."""
    try:
        return parse_toml(text.as_bytes())
    except e:
        var line = e.line
        if line < 1:
            line = 1
        raise StartupError.at(
            place, String("not valid TOML (line ") + String(line) + String(")")
        )


def _client_token[
    F: SecretFiles
](path: String, files: F) raises StartupError -> Token:
    """The token of `server.client_token_file`: the secret-file reason as it
    is, or the token's own refusal."""
    try:
        return token_at(path, files)
    except e:
        raise StartupError.at("server.client_token_file", e.reason)


def _check_logs(var table: TomlValue) raises StartupError:
    """The `[logs]` table: its keys, and its sink. `none` (or no sink) allows
    no other key; `object_store` is a live-log sink, which this release does
    not serve."""
    var s = Section(table^, String("logs."))
    s.only(logs_keys())
    var sink = s.string("sink")
    if not sink or sink.value() == "none":
        var keys = logs_keys()
        for i in range(len(keys)):
            if s.has(keys[i]):
                raise s.fail(keys[i], 'not allowed with logs.sink = "none"')
        return
    if sink.value() == "object_store":
        raise not_served("logs.sink", "a live-log sink")
    raise s.fail("sink", "must be object_store or none")


def _string_of(table: TomlValue, key: String) -> Optional[String]:
    """The string `key` holds, none when the key is absent or not a string."""
    if not table.has(key):
        return None
    try:
        var found = table.get(key).copy()
        if found.kind() != TomlKind.STRING:
            return None
        return found.as_string()
    except:
        return None


def _valid_provider_id(name: String) -> Bool:
    """Whether `name` is a pool name (a provider id)."""
    try:
        _ = ProviderId.new(name)
        return True
    except:
        return False


def _pool_head(table: TomlValue, number: Int) -> String:
    """The head of the messages of a pool table: its name when it is a valid
    one, else its number."""
    var name = _string_of(table, "name")
    if name and _valid_provider_id(name.value()):
        return String("pool ") + quoted(name.value()) + String(": ")
    return String("pool #") + String(number) + String(": ")


def _agentless_keys(table: TomlValue) -> Optional[String]:
    """The keys that name the removed agentless hosts-file pool: a `provider`
    table of kind `static`."""
    if not table.has("provider"):
        return None
    try:
        var provider = table.get("provider").copy()
        if provider.kind() != TomlKind.TABLE:
            return None
        var kind = _string_of(provider, "kind")
        if not kind:
            return None
        if kind.value() != "static":
            return None
        if provider.has("hosts_file"):
            return String('provider.kind = "static", provider.hosts_file')
        return String('provider.kind = "static"')
    except:
        return None


def _elastic_refusal(table: TomlValue, number: Int) -> StartupError:
    """The refusal of a `[[pool]]` that has no `kind`: the removed agentless
    pool by its own reason, any other by name as a part this release does not
    serve."""
    var head = _pool_head(table, number)
    var found = _agentless_keys(table)
    if found:
        return StartupError.at(head + found.value(), String(AGENTLESS_REMOVED))
    return not_served(head + String("provider"), "an elastic pool")


def _tls_files(server: ServerKeys) -> Optional[TlsFiles]:
    """The TLS pair `[server]` names, none when it names neither."""
    if server.tls_cert and server.tls_key:
        return TlsFiles(
            cert=server.tls_cert.value().copy(),
            key=server.tls_key.value().copy(),
        )
    return None


def _limits(server: ServerKeys) -> Limits:
    """What a client may hold open, as `[server]` gives it."""
    return Limits(
        max_connections=server.max_connections,
        handshake_timeout_ms=server.handshake_timeout,
        header_timeout_ms=server.header_timeout,
        read_timeout_ms=server.read_timeout,
        write_timeout_ms=server.write_timeout,
        max_requests=server.max_requests,
        drain_timeout_ms=server.drain_timeout,
        drain_hold_ms=server.drain_hold,
    )


def _agent_setup(
    server: ServerKeys,
    clients: Clients,
    first: PoolSettings,
    more: List[PoolSettings],
) -> AgentSetup:
    """The registering side: the pools, the hello limit, the placement
    settings, the cold sizes, the curves, backfill and the job store, each
    `[server]` key given or its default."""
    var burst = UInt32(DEFAULT_HELLO_BURST)
    if server.agent_hello_burst:
        burst = server.agent_hello_burst.value()
    var interval = UInt64(DEFAULT_HELLO_INTERVAL_MS)
    if server.agent_hello_interval:
        interval = server.agent_hello_interval.value()
    var slack = CpuSlack.default()
    if server.cpu_slack:
        slack = server.cpu_slack.value()
    var limit = PackLimit.default()
    if server.pack_limit:
        limit = server.pack_limit.value()
    var enforced = True
    if server.backfill_bounds_enforced:
        enforced = server.backfill_bounds_enforced.value()
    var margin = UInt64(DEFAULT_BACKFILL_MARGIN_MS)
    if server.backfill_margin:
        margin = server.backfill_margin.value()
    var max_wall = UInt64(DEFAULT_MAX_JOB_WALL_MS)
    if server.max_job_wall:
        max_wall = server.max_job_wall.value()
    var job_limits = JobLimits.default()
    job_limits.silence_limit_ms = server.silence_limit
    var dispatch = DispatchTimes.default()
    dispatch.lease_secs = server.dispatch_lease_secs
    dispatch.recheck_ms = server.dispatch_recheck_ms
    var jobs: Optional[JobStoreSetup] = None
    if server.job_listen:
        jobs = JobStoreSetup(
            flag=String("server.job_listen"),
            retention_ms=server.job_retention,
            feed_retention=server.job_feed_retention,
            allocation_retention_ms=server.job_allocation_retention,
        )
    return AgentSetup(
        clients=clients.copy(),
        pool=first.copy(),
        more=more.copy(),
        hello_limit=HelloLimit(burst=burst, interval_ms=interval),
        load=LoadSetting(
            cpu_slack=slack,
            pack_limit=limit,
            score_balance=server.score_balance,
            score_slack_tolerance_ppm=server.score_slack_tolerance_ppm,
            key_share_percent=server.key_share_percent,
        ),
        cold=ColdSize(
            cpu_millis=server.cold_cpu_millis,
            memory_bytes=server.cold_memory_bytes,
        ),
        cold_memory_on=server.cold_memory_bytes_on.copy(),
        cold_cpu_on=server.cold_cpu_millis_on.copy(),
        curves=server.curves.copy(),
        backfill=BackfillSetting(
            bounds_enforced=enforced,
            margin_ms=margin,
            max_job_wall_ms=max_wall,
        ),
        job_limits=job_limits^,
        jobs=jobs^,
        dispatch=dispatch^,
    )
