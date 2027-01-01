# =============================================================================
# server_table.mojo: the `[server]` table of the configuration file.
#
# The port of `read_server` and its helpers (`crates/js-lease-server/src/
# file/server.rs`): every key is read in Rust's order, the first refusal
# wins, and each refusal is Rust's text. A key is read through `Section`
# (head `server.`), which visits keys in sorted byte order as Rust's
# `toml::Table` does.
#
# The alert keys are read as `read_alerts` reads them and kept as `AlertKeys`;
# `config_file.mojo` still refuses `alert_webhook_url` by name, because no
# server of this port sends the store-health or scaler alerts yet.
#
# Durations are `UInt64` milliseconds. `dispatch_lease_secs` stays in seconds,
# as its key says.
# =============================================================================

from toml import TomlKind, TomlValue

from js_config.address import SocketAddr
from js_config._listen_rules import not_loopback_reason, not_private_reason
from js_config.duration import (
    DEFAULT_JOB_ALLOCATION_RETENTION_MS,
    DEFAULT_JOB_FEED_RETENTION,
    DEFAULT_JOB_RETENTION_MS,
    JOB_FEED_RETENTION_MUST,
    JOB_RETENTION_MUST,
    MAX_JOB_WALL_MUST,
    parse_job_feed_retention,
    parse_job_retention,
    parse_max_job_wall,
)
from js_config.keys import server_keys
from js_config.numbers import (
    COLD_MEMORY_LEAST,
    BootMode,
    CpuSlack,
    CurveSetting,
    Curves,
    DEFAULT_ALERT_REPEAT_MS,
    DEFAULT_COLD_CPU_MILLIS,
    DEFAULT_COLD_MEMORY_BYTES,
    DEFAULT_HISTORY_RETENTION_DAYS,
    DEFAULT_PROFILE_STORE_BYTES,
    DEFAULT_SILENCE_LIMIT_MS,
    DEFAULT_UNREACHABLE_AFTER_MS,
    LOG_LEVEL_MUST,
    LogLevel,
    MAX_BALANCE,
    MAX_KEY_SHARE_PERCENT,
    MAX_SILENCE_LIMIT_MS,
    MAX_SLACK_TOLERANCE_PPM,
    MIN_SILENCE_LIMIT_MS,
    OsValue,
    PackLimit,
    Placement,
    WAIT_BOUND_REMOVED,
    cold_cpu_entry,
    cold_entry,
    curve_hosts,
    memory_curve_hosts,
    parse_curves,
    parse_kind_curves,
    placement_given,
)
from js_config.refusal import StartupError
from js_config.section import Section
from js_config.text import sorted_words

comptime _DEFAULT_LISTEN = "127.0.0.1:7300"
"""`server.listen` when the file leaves it out."""

comptime _DEFAULT_SCHEDULER_ID = "js"
"""`server.scheduler_id` when the file leaves it out."""

comptime _DEFAULT_LOG_LEVEL = "info"
"""`server.log_level` when the file leaves it out."""

comptime _SECOND_MS: UInt64 = 1000
comptime _TICK_MS: UInt64 = 5 * _SECOND_MS
comptime _HANDSHAKE_TIMEOUT_MS: UInt64 = 10 * _SECOND_MS
comptime _HEADER_TIMEOUT_MS: UInt64 = 10 * _SECOND_MS
comptime _READ_TIMEOUT_MS: UInt64 = 30 * _SECOND_MS
comptime _WRITE_TIMEOUT_MS: UInt64 = 10 * _SECOND_MS
comptime _DRAIN_TIMEOUT_MS: UInt64 = 10 * _SECOND_MS
comptime _DRAIN_HOLD_MS: UInt64 = 15 * _SECOND_MS
comptime _DEFAULT_MAX_CONNECTIONS: UInt64 = 256
comptime _DEFAULT_MAX_REQUESTS: UInt64 = 100
comptime _U16_MAX: UInt64 = 65535
comptime _U32_MAX: UInt64 = 4294967295
comptime _U64_MAX: UInt64 = 18446744073709551615
comptime _COLD_CPU_LEAST: UInt64 = 250
comptime _MOST_LEASE_SECS: UInt64 = 3600
comptime _DEFAULT_LEASE_SECS: UInt64 = 10
comptime _MOST_RECHECK_MS: UInt64 = 4999
comptime _DEFAULT_RECHECK_MS: UInt64 = 500
comptime _LONGEST_LEASE_WALL_MS: UInt64 = 30 * 24 * 3600 * _SECOND_MS
"""The longest `max_lease_wall`: 30 days."""

comptime SILENCE_LIMIT_MUST = "must be from 10m to 7d"
"""What a `silence_limit` must be, which a refusal says without repeating the
value."""

comptime SCHEDULER_ID_MUST = "an id is 1 to 64 letters, digits, '.', '_' or '-'"
"""What a `scheduler_id` must be."""


@fieldwise_init
struct AlertKeys(Copyable, Movable):
    """The alert keys of `[server]`: where each alert the scaler raises is
    POSTed, and the file that holds the bearer token the receiver wants, when
    it wants one."""

    var webhook_url: String
    """`alert_webhook_url`: where each alert is POSTed."""
    var token_file: Optional[String]
    """`alert_webhook_token_file`, as written; none when not given."""
    var repeat_after: UInt64
    """`alert_repeat_after` in milliseconds: how often an alert that keeps
    holding is sent again; one hour when not given."""


@fieldwise_init
struct ServerKeys(Copyable, Movable):
    """Every value `[server]` gives, after its defaults. A field is named as
    its key; a duration is milliseconds; a field the file may leave out with
    no default of its own is an `Optional`."""

    var listen: SocketAddr
    """`listen`: where the server listens; 127.0.0.1:7300 by default."""
    var agent_listen: Optional[SocketAddr]
    """`agent_listen`: where hosts register their agents."""
    var metrics_listen: Optional[SocketAddr]
    """`metrics_listen`: where the metrics are served; a private address."""
    var ready_listen: Optional[SocketAddr]
    """`ready_listen`: where the readiness route is served; loopback."""
    var advertise_url: Optional[String]
    """`advertise_url`: the address hosts are told to dial, not checked here."""
    var scheduler_id: String
    """`scheduler_id`: 1 to 64 letters, digits, `.`, `_` or `-`; `js`."""
    var state_file: String
    """`state_file`: the lease file's path."""
    var boot: BootMode
    """`boot`: initialise or resume."""
    var client_token_file: String
    """`client_token_file`: the file of the default client's token."""
    var tls_cert: Optional[String]
    """`tls_cert`: the PEM certificate chain; given with `tls_key` or not at
    all."""
    var tls_key: Optional[String]
    """`tls_key`: the PEM private key."""
    var agent_client_ca: Optional[String]
    """`agent_client_ca`: the CA file of the hosts' certificates; only with
    TLS."""
    var tick: UInt64
    """`tick` in milliseconds; 5 s."""
    var max_connections: UInt16
    """`max_connections`: 1 to 65535; 256."""
    var max_requests: UInt32
    """`max_requests`: 1 to 4294967295; 100."""
    var handshake_timeout: UInt64
    """`handshake_timeout` in milliseconds; 10 s."""
    var header_timeout: UInt64
    """`header_timeout` in milliseconds; 10 s."""
    var read_timeout: UInt64
    """`read_timeout` in milliseconds; 30 s."""
    var write_timeout: UInt64
    """`write_timeout` in milliseconds; 10 s."""
    var drain_timeout: UInt64
    """`drain_timeout` in milliseconds; 10 s."""
    var drain_hold: UInt64
    """`drain_hold` in milliseconds; 15 s."""
    var agent_hello_burst: Optional[UInt32]
    """`agent_hello_burst`: 1 to 4294967295, when given."""
    var agent_hello_interval: Optional[UInt64]
    """`agent_hello_interval` in milliseconds, when given."""
    var require_host_credential: Optional[Bool]
    """`require_host_credential`: retired; accepted and not read."""
    var placement: Optional[Placement]
    """`placement`: the deprecated key; only `js-sched` is taken."""
    var estimate_feed: Optional[Bool]
    """`estimate_feed`: the deprecated key, when given."""
    var cpu_slack: Optional[CpuSlack]
    """`cpu_slack`, when given."""
    var pack_limit: Optional[PackLimit]
    """`pack_limit`, when given."""
    var backfill_bounds_enforced: Optional[Bool]
    """`backfill_bounds_enforced`, when given."""
    var backfill_margin: Optional[UInt64]
    """`backfill_margin` in milliseconds, when given."""
    var score_balance: Optional[UInt32]
    """`score_balance`: 0 to 4, when given."""
    var score_slack_tolerance_ppm: Optional[UInt32]
    """`score_slack_tolerance_ppm`: 0 to 1000000, when given."""
    var key_share_percent: Optional[UInt32]
    """`key_share_percent`: 0 to 100, when given."""
    var cold_cpu_millis: UInt64
    """`cold_cpu_millis`: 250 to 4294967295; 22000."""
    var cold_memory_bytes: UInt64
    """`cold_memory_bytes`: from 1 GiB; 4 GiB."""
    var cold_memory_bytes_on: List[OsValue]
    """`cold_memory_bytes_on`: bytes by operating system, sorted by name."""
    var cold_cpu_millis_on: List[OsValue]
    """`cold_cpu_millis_on`: millicores by operating system, sorted by name."""
    var curves: CurveSetting
    """`placement_curves`, `placement_kind_curves`, `curve_hosts` and
    `memory_curve_hosts`."""
    var job_listen: Optional[SocketAddr]
    """`job_listen`: where the job service is served; off when absent."""
    var usage_db: Optional[String]
    """`usage_db`: the usage database's path."""
    var usage_off: Bool
    """`usage_off`: false unless given."""
    var profile_store_bytes: UInt64
    """`profile_store_bytes`: 1 or more; 268435456."""
    var history_retention_days: UInt64
    """`history_retention_days`: 1 or more; 90."""
    var max_spend_per_day_total: Optional[UInt64]
    """`max_spend_per_day_total` in cents, above zero, when given."""
    var max_spend_per_month_total: Optional[UInt64]
    """`max_spend_per_month_total` in cents; not below the day's."""
    var max_spend_since_go_total: Optional[UInt64]
    """`max_spend_since_go_total` in cents, above zero, when given."""
    var alerts: Optional[AlertKeys]
    """The alert keys, when `alert_webhook_url` is given: the file loader
    refuses them by name where the Rust server builds the alert sink, after
    the other checks."""
    var job_retention: UInt64
    """`job_retention` in milliseconds; 7 days."""
    var job_feed_retention: UInt64
    """`job_feed_retention`: a count of feed changes; 100000."""
    var job_allocation_retention: UInt64
    """`job_allocation_retention` in milliseconds; 14 days."""
    var max_job_wall: Optional[UInt64]
    """`max_job_wall` in milliseconds, when given."""
    var store: Optional[String]
    """`store`: the file that holds the store's connection."""
    var allow_sqlite_store: Bool
    """`allow_sqlite_store`: false unless given; needs `store`."""
    var store_unreachable_after: UInt64
    """`store_unreachable_after` in milliseconds; 60 s."""
    var silence_limit: UInt64
    """`silence_limit` in milliseconds, 10 minutes to 7 days; 30 minutes."""
    var dispatch_lease_secs: UInt64
    """`dispatch_lease_secs`, in seconds: 1 to 3600; 10."""
    var dispatch_recheck_ms: UInt64
    """`dispatch_recheck_ms`, in milliseconds: 1 to 4999; 500."""
    var log_level: LogLevel
    """`log_level`; info."""
    var max_lease_wall: Optional[UInt64]
    """`max_lease_wall` in milliseconds, at most 30 days, when given."""

    def has_tls(self) -> Bool:
        """Whether the server has a certificate and a key."""
        return Bool(self.tls_cert) and Bool(self.tls_key)


def rust_float_text(value: Float64) -> String:
    """`value` as Rust's `f64::to_string` writes it: the shortest text that
    reads back, never an exponent, no `.0` on a whole number, `NaN`, `inf` and
    `-inf`."""
    if value != value:
        return String("NaN")
    var text = String(value)
    if "inf" in text:
        if text.startswith("-"):
            return String("-inf")
        return String("inf")
    var at = text.find("e").or_else(-1)
    if at < 0:
        at = text.find("E").or_else(-1)
    if at >= 0:
        text = _expanded(String(text[byte=0:at]), String(text[byte = at + 1 :]))
    if text.endswith(".0"):
        return String(text[byte=0 : text.byte_length() - 2])
    return text^


def _expanded(mantissa: String, exponent: String) -> String:
    """The decimal text of `mantissa` times ten to `exponent`, where the
    mantissa is `[-]d[.ddd]` and the exponent `[+-]dd`."""
    var negative = mantissa.startswith("-")
    var digits = String()
    var whole = 0
    var seen_point = False
    for b in mantissa.as_bytes():
        if b == UInt8(ord(".")):
            seen_point = True
        elif b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
            digits += chr(Int(b))
            if not seen_point:
                whole += 1
    var shift = 0
    var down = False
    for b in exponent.as_bytes():
        if b == UInt8(ord("-")):
            down = True
        elif b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
            shift = shift * 10 + Int(b - UInt8(ord("0")))
    if down:
        shift = -shift
    var point = whole + shift
    var count = digits.byte_length()
    var out = String()
    if point <= 0:
        out = String("0.")
        for _ in range(-point):
            out += "0"
        out += digits
    elif point >= count:
        out = digits.copy()
        for _ in range(point - count):
            out += "0"
    else:
        out = String(digits[byte=0:point]) + "." + String(digits[byte=point:])
    if negative:
        return String("-") + out
    return out^


def _scheduler_id_ok(text: String) -> Bool:
    var n = text.byte_length()
    if n < 1 or n > 64:
        return False
    for b in text.as_bytes():
        var alnum = (
            (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
            or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
            or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
        )
        if not (
            alnum
            or b == UInt8(ord("."))
            or b == UInt8(ord("_"))
            or b == UInt8(ord("-"))
        ):
            return False
    return True


def _default_listen() raises StartupError -> SocketAddr:
    try:
        return SocketAddr.parse(String(_DEFAULT_LISTEN))
    except e:
        raise StartupError.at(String("server.listen"), e.reason)


def _number_text(
    mut s: Section, key: String, must: String
) raises StartupError -> Optional[String]:
    """The text Rust writes for the float or integer `key` gives; none when
    absent; a string or any other kind is refused with `must`."""
    var raw = s.raw(key)
    if not raw:
        return Optional[String]()
    var value = raw.take()
    var found = Optional[String]()
    try:
        if value.kind() == TomlKind.FLOAT:
            found = Optional[String](rust_float_text(value.as_float()))
        elif value.kind() == TomlKind.INTEGER:
            found = Optional[String](String(value.as_int()))
    except:
        pass
    if not found:
        raise s.fail(key, must)
    return found^


def _read_strings(
    mut s: Section, key: String
) raises StartupError -> Optional[List[String]]:
    """The array of strings `key` gives, unchecked but for its type; none
    when absent."""
    var raw = s.raw(key)
    if not raw:
        return Optional[List[String]]()
    var value = raw.take()
    var items = List[String]()
    var ok = value.kind() == TomlKind.ARRAY
    if ok:
        try:
            for i in range(len(value)):
                var item = value.at(i).copy()
                if item.kind() != TomlKind.STRING:
                    ok = False
                    break
                items.append(item.as_string())
        except:
            ok = False
    if not ok:
        raise s.fail(key, String("must be an array of strings"))
    return Optional[List[String]](items^)


def _whole32(
    mut s: Section, key: String, high: UInt64
) raises StartupError -> Optional[UInt32]:
    var given = s.bounded_given(key, UInt64(0), high)
    if given:
        return Optional[UInt32](UInt32(given.value()))
    return Optional[UInt32]()


def _read_per_os(
    mut s: Section, key: String, unit: String, memory: Bool
) raises StartupError -> List[OsValue]:
    """The table `key` names: each key an operating system as jobs give it
    and each value a whole number its entry check takes; none when absent."""
    var entries = List[OsValue]()
    var found = s.table(key)
    if not found:
        return entries^
    var table = found.take()
    var names = List[String]()
    try:
        names = sorted_words(table.keys())
    except:
        raise s.fail(key, String("must be a table"))
    for i in range(len(names)):
        var os = names[i].copy()
        var number = Optional[UInt64]()
        try:
            var value = table.get(os).copy()
            if value.kind() == TomlKind.INTEGER:
                var n = value.as_int()
                if n >= 0:
                    number = Optional[UInt64](UInt64(n))
        except:
            pass
        if not number:
            raise s.fail(key, os + ": must be a whole number of " + unit)
        try:
            if memory:
                entries.append(cold_entry(os, number.value()))
            else:
                entries.append(cold_cpu_entry(os, number.value()))
        except e:
            raise s.fail(key, e.reason)
    return entries^


def _read_curves(mut s: Section) raises StartupError -> CurveSetting:
    """`placement_curves`, `placement_kind_curves`, `curve_hosts`, then
    `memory_curve_hosts`, each refused as the flag of that name is."""
    var mode = Curves.Off
    var mode_text = s.string("placement_curves")
    if mode_text:
        try:
            mode = parse_curves(mode_text.value())
        except e:
            raise s.fail("placement_curves", e.reason)
    var kinds = Curves.On
    var kinds_text = s.string("placement_kind_curves")
    if kinds_text:
        try:
            kinds = parse_kind_curves(kinds_text.value())
        except e:
            raise s.fail("placement_kind_curves", e.reason)
    var hosts = List[String]()
    var names = _read_strings(s, "curve_hosts")
    try:
        hosts = curve_hosts(names^)
    except e:
        raise s.fail("curve_hosts", e.reason)
    var memory_names = _read_strings(s, "memory_curve_hosts")
    var memory_hosts = Optional[List[String]]()
    try:
        memory_hosts = memory_curve_hosts(
            memory_names^, hosts, String("server.curve_hosts")
        )
    except e:
        raise s.fail("memory_curve_hosts", e.reason)
    return CurveSetting(
        mode=mode^, kinds=kinds^, hosts=hosts^, memory_hosts=memory_hosts^
    )


def _read_metrics_listen(mut s: Section) raises StartupError -> Optional[SocketAddr]:
    var addr = s.address("metrics_listen")
    if not addr:
        return Optional[SocketAddr]()
    var reason = not_private_reason(addr.value())
    if reason:
        raise s.fail("metrics_listen", reason.value())
    return addr^


def _read_ready_listen(mut s: Section) raises StartupError -> Optional[SocketAddr]:
    var addr = s.address("ready_listen")
    if not addr:
        return Optional[SocketAddr]()
    var reason = not_loopback_reason(addr.value())
    if reason:
        raise s.fail("ready_listen", reason.value())
    return addr^


def read_alerts(mut s: Section) raises StartupError -> Optional[AlertKeys]:
    """The alert keys of `s`, as Rust's `read_alerts` reads them: the address,
    the token file and the repeat period in that order. The token file and the
    repeat period mean something only with the address, and are refused
    without it; none when no key is given."""
    var url = s.string("alert_webhook_url")
    var token_file = s.path("alert_webhook_token_file")
    var repeat_after = s.duration("alert_repeat_after")
    if not url:
        if token_file:
            raise s.fail(
                "alert_webhook_token_file",
                String("needs server.alert_webhook_url"),
            )
        if repeat_after:
            raise s.fail(
                "alert_repeat_after", String("needs server.alert_webhook_url")
            )
        return None
    var every = UInt64(DEFAULT_ALERT_REPEAT_MS)
    if repeat_after:
        every = repeat_after.value()
    return Optional[AlertKeys](
        AlertKeys(
            webhook_url=url.take(),
            token_file=token_file^,
            repeat_after=every,
        )
    )


def read_server(var table: TomlValue) raises StartupError -> ServerKeys:
    """The `[server]` table `table`, read as Rust's `read_server` reads it:
    the removed `curve_max_wait_seconds` first, then the unknown keys, then
    each key in Rust's order, the first refusal winning. A key `alert_webhook_url`
    is refused by name after the checks that need it."""
    var s = Section(table^, String("server."))
    # The removed wait bound before the known keys, so that an old file is told
    # it is gone rather than that it is unknown.
    if s.has("curve_max_wait_seconds"):
        raise s.fail("curve_max_wait_seconds", String(WAIT_BOUND_REMOVED))
    s.only(server_keys())

    var listen = _default_listen()
    var listen_given = s.address("listen")
    if listen_given:
        listen = listen_given.take()
    var agent_listen = s.address("agent_listen")
    var metrics_listen = _read_metrics_listen(s)
    var ready_listen = _read_ready_listen(s)
    var advertise_url = s.string("advertise_url")
    var scheduler_given = s.string("scheduler_id")
    var scheduler_id = String(_DEFAULT_SCHEDULER_ID)
    if scheduler_given:
        scheduler_id = scheduler_given.take()
    if not _scheduler_id_ok(scheduler_id):
        raise s.fail("scheduler_id", String(SCHEDULER_ID_MUST))
    var state_file = s.required_path("state_file")
    var boot_text = s.required_string("boot")
    var boot = BootMode.Initialise
    if boot_text == "initialise":
        boot = BootMode.Initialise
    elif boot_text == "resume":
        boot = BootMode.Resume
    else:
        raise s.fail("boot", String("must be initialise or resume"))
    var client_token_file = s.required_path("client_token_file")
    var tls_cert = s.path("tls_cert")
    var tls_key = s.path("tls_key")
    if Bool(tls_cert) and not Bool(tls_key):
        raise s.fail("tls_key", String("required with server.tls_cert"))
    if Bool(tls_key) and not Bool(tls_cert):
        raise s.fail("tls_cert", String("required with server.tls_key"))
    var agent_client_ca = s.path("agent_client_ca")
    if Bool(agent_client_ca) and not Bool(tls_cert):
        raise s.fail(
            "agent_client_ca",
            String(
                "requires server.tls_cert and server.tls_key: a certificate"
                " is asked for over TLS only"
            ),
        )
    var tick = s.duration_or("tick", _TICK_MS)
    var max_connections = s.bounded(
        "max_connections", UInt64(1), _U16_MAX, _DEFAULT_MAX_CONNECTIONS
    )
    var max_requests = s.bounded(
        "max_requests", UInt64(1), _U32_MAX, _DEFAULT_MAX_REQUESTS
    )
    var handshake_timeout = s.duration_or("handshake_timeout", _HANDSHAKE_TIMEOUT_MS)
    var header_timeout = s.duration_or("header_timeout", _HEADER_TIMEOUT_MS)
    var read_timeout = s.duration_or("read_timeout", _READ_TIMEOUT_MS)
    var write_timeout = s.duration_or("write_timeout", _WRITE_TIMEOUT_MS)
    var drain_timeout = s.duration_or("drain_timeout", _DRAIN_TIMEOUT_MS)
    var drain_hold = s.duration_or("drain_hold", _DRAIN_HOLD_MS)
    var burst_given = s.bounded_given("agent_hello_burst", UInt64(1), _U32_MAX)
    var agent_hello_burst = Optional[UInt32]()
    if burst_given:
        agent_hello_burst = Optional[UInt32](UInt32(burst_given.value()))
    var agent_hello_interval = s.duration("agent_hello_interval")
    var require_host_credential = s.boolean("require_host_credential")

    var placement_text = s.string("placement")
    var placement = Optional[Placement]()
    if placement_text:
        var named = placement_text.take()
        if named == "registry":
            _ = placement_given(
                Optional[Placement](Placement.Registry), String("server.placement")
            )
        elif named == "js-sched":
            # Accepted; the start warns that it does nothing, as Rust does
            # (crates/js-lease-server/src/file/server.rs:604).
            placement = Optional[Placement](Placement.JsSched)
        else:
            raise s.fail("placement", String("must be js-sched"))

    var estimate_feed = s.boolean("estimate_feed")
    var cpu_slack = Optional[CpuSlack]()
    var slack_text = _number_text(s, "cpu_slack", "must be a number such as 1.1")
    if slack_text:
        try:
            cpu_slack = Optional[CpuSlack](CpuSlack.parse(slack_text.value()))
        except e:
            raise s.fail("cpu_slack", e.reason)
    var pack_limit = Optional[PackLimit]()
    var limit_text = _number_text(s, "pack_limit", "must be a number such as 0.5")
    if limit_text:
        try:
            pack_limit = Optional[PackLimit](PackLimit.parse(limit_text.value()))
        except e:
            raise s.fail("pack_limit", e.reason)
    var backfill_bounds_enforced = s.boolean("backfill_bounds_enforced")
    var backfill_margin = s.duration("backfill_margin")
    var score_balance = _whole32(s, "score_balance", UInt64(MAX_BALANCE))
    var score_slack_tolerance_ppm = _whole32(
        s, "score_slack_tolerance_ppm", UInt64(MAX_SLACK_TOLERANCE_PPM)
    )
    var key_share_percent = _whole32(
        s, "key_share_percent", UInt64(MAX_KEY_SHARE_PERCENT)
    )
    var cold_cpu_millis = s.bounded(
        "cold_cpu_millis", _COLD_CPU_LEAST, _U32_MAX, UInt64(DEFAULT_COLD_CPU_MILLIS)
    )
    var cold_memory_bytes = s.bounded(
        "cold_memory_bytes",
        UInt64(COLD_MEMORY_LEAST),
        _U64_MAX,
        UInt64(DEFAULT_COLD_MEMORY_BYTES),
    )
    var cold_memory_bytes_on = _read_per_os(
        s, "cold_memory_bytes_on", "bytes", True
    )
    var cold_cpu_millis_on = _read_per_os(
        s, "cold_cpu_millis_on", "millicores", False
    )
    var curves = _read_curves(s)
    var job_listen = s.address("job_listen")

    var usage_db = s.path("usage_db")
    var usage_off = False
    var usage_off_given = s.boolean("usage_off")
    if usage_off_given:
        usage_off = usage_off_given.value()
    var profile_store_bytes = s.bounded(
        "profile_store_bytes",
        UInt64(1),
        _U64_MAX,
        UInt64(DEFAULT_PROFILE_STORE_BYTES),
    )
    var history_retention_days = s.bounded(
        "history_retention_days",
        UInt64(1),
        _U64_MAX,
        UInt64(DEFAULT_HISTORY_RETENTION_DAYS),
    )
    if Bool(usage_db) and usage_off:
        raise s.fail("usage_db", String("not allowed with server.usage_off"))
    # The rule of `--estimate-feed`, kept with the deprecated key: not beside
    # usage off.
    if Bool(estimate_feed) and estimate_feed.value() and usage_off:
        raise s.fail("estimate_feed", String("not allowed with server.usage_off"))

    var max_spend_per_day_total = s.spend("max_spend_per_day_total")
    var max_spend_per_month_total = s.spend("max_spend_per_month_total")
    var max_spend_since_go_total = s.spend("max_spend_since_go_total")
    if Bool(max_spend_per_day_total) and Bool(max_spend_per_month_total):
        if max_spend_per_month_total.value() < max_spend_per_day_total.value():
            raise s.fail(
                "max_spend_per_month_total",
                String("must not be below max_spend_per_day_total"),
            )

    var alerts = read_alerts(s)

    var job_retention = UInt64(DEFAULT_JOB_RETENTION_MS)
    var retention_text = s.string("job_retention")
    if retention_text:
        try:
            job_retention = parse_job_retention(retention_text.value())
        except:
            raise s.fail("job_retention", String(JOB_RETENTION_MUST))
    var job_feed_retention = UInt64(DEFAULT_JOB_FEED_RETENTION)
    var feed_text = s.string("job_feed_retention")
    if feed_text:
        try:
            job_feed_retention = parse_job_feed_retention(feed_text.value())
        except:
            raise s.fail("job_feed_retention", String(JOB_FEED_RETENTION_MUST))
    var job_allocation_retention = UInt64(DEFAULT_JOB_ALLOCATION_RETENTION_MS)
    var allocation_text = s.string("job_allocation_retention")
    if allocation_text:
        try:
            job_allocation_retention = parse_job_retention(allocation_text.value())
        except:
            raise s.fail("job_allocation_retention", String(JOB_RETENTION_MUST))
    var max_job_wall = Optional[UInt64]()
    var wall_text = s.string("max_job_wall")
    if wall_text:
        try:
            max_job_wall = Optional[UInt64](parse_max_job_wall(wall_text.value()))
        except:
            raise s.fail("max_job_wall", String(MAX_JOB_WALL_MUST))

    var store = s.path("store")
    var allow_sqlite_store = False
    var allow_given = s.boolean("allow_sqlite_store")
    if allow_given:
        allow_sqlite_store = allow_given.value()
    if allow_sqlite_store and not Bool(store):
        raise s.fail("allow_sqlite_store", String("needs server.store"))
    var store_unreachable_after = s.duration_or(
        "store_unreachable_after", UInt64(DEFAULT_UNREACHABLE_AFTER_MS)
    )
    var silence_limit = s.duration_or(
        "silence_limit", UInt64(DEFAULT_SILENCE_LIMIT_MS)
    )
    if silence_limit < UInt64(MIN_SILENCE_LIMIT_MS) or silence_limit > UInt64(
        MAX_SILENCE_LIMIT_MS
    ):
        raise s.fail("silence_limit", String(SILENCE_LIMIT_MUST))
    var dispatch_lease_secs = s.bounded(
        "dispatch_lease_secs", UInt64(1), _MOST_LEASE_SECS, _DEFAULT_LEASE_SECS
    )
    var dispatch_recheck_ms = s.bounded(
        "dispatch_recheck_ms", UInt64(1), _MOST_RECHECK_MS, _DEFAULT_RECHECK_MS
    )

    var level_text = String(_DEFAULT_LOG_LEVEL)
    var level_given = s.string("log_level")
    if level_given:
        level_text = level_given.take()
    var level = LogLevel.named(level_text)
    if not level:
        raise s.fail("log_level", String(LOG_LEVEL_MUST))

    var max_lease_wall = s.duration("max_lease_wall")
    if Bool(max_lease_wall) and max_lease_wall.value() > _LONGEST_LEASE_WALL_MS:
        raise s.fail(
            "max_lease_wall", String("must not be longer than 30 days")
        )

    return ServerKeys(
        listen=listen^,
        agent_listen=agent_listen^,
        metrics_listen=metrics_listen^,
        ready_listen=ready_listen^,
        advertise_url=advertise_url^,
        scheduler_id=scheduler_id^,
        state_file=state_file^,
        boot=boot^,
        client_token_file=client_token_file^,
        tls_cert=tls_cert^,
        tls_key=tls_key^,
        agent_client_ca=agent_client_ca^,
        tick=tick,
        max_connections=UInt16(max_connections),
        max_requests=UInt32(max_requests),
        handshake_timeout=handshake_timeout,
        header_timeout=header_timeout,
        read_timeout=read_timeout,
        write_timeout=write_timeout,
        drain_timeout=drain_timeout,
        drain_hold=drain_hold,
        agent_hello_burst=agent_hello_burst^,
        agent_hello_interval=agent_hello_interval^,
        require_host_credential=require_host_credential^,
        placement=placement^,
        estimate_feed=estimate_feed^,
        cpu_slack=cpu_slack^,
        pack_limit=pack_limit^,
        backfill_bounds_enforced=backfill_bounds_enforced^,
        backfill_margin=backfill_margin^,
        score_balance=score_balance^,
        score_slack_tolerance_ppm=score_slack_tolerance_ppm^,
        key_share_percent=key_share_percent^,
        cold_cpu_millis=cold_cpu_millis,
        cold_memory_bytes=cold_memory_bytes,
        cold_memory_bytes_on=cold_memory_bytes_on^,
        cold_cpu_millis_on=cold_cpu_millis_on^,
        curves=curves^,
        job_listen=job_listen^,
        usage_db=usage_db^,
        usage_off=usage_off,
        profile_store_bytes=profile_store_bytes,
        history_retention_days=history_retention_days,
        max_spend_per_day_total=max_spend_per_day_total^,
        max_spend_per_month_total=max_spend_per_month_total^,
        max_spend_since_go_total=max_spend_since_go_total^,
        alerts=alerts^,
        job_retention=job_retention,
        job_feed_retention=job_feed_retention,
        job_allocation_retention=job_allocation_retention,
        max_job_wall=max_job_wall^,
        store=store^,
        allow_sqlite_store=allow_sqlite_store,
        store_unreachable_after=store_unreachable_after,
        silence_limit=silence_limit,
        dispatch_lease_secs=dispatch_lease_secs,
        dispatch_recheck_ms=dispatch_recheck_ms,
        log_level=level.take(),
        max_lease_wall=max_lease_wall^,
    )
