# =============================================================================
# flags.mojo: the typed values of the command line.
#
# `read_flags` parses the arguments with the command `cli.server_command`
# declares, then gives each flag's text to the parser the Rust `Cli` names for
# it, in the order the Rust struct declares the flags. A text a parser refuses
# is raised as clap writes it:
#
#     error: invalid value '<text>' for '--flag <NAME>': <reason>
#
# followed by a blank line and `For more information, try '--help'.`, with
# status 2. A range of clap's own (`value_parser!(u32).range(..)`) reads the
# text as i64 (or as u64 for a u64 flag) and refuses a value outside it as
# `<value> is not in <low>..=<high>`.
#
# After the values, what `cli_flags` cannot declare as clap does: a flag that
# conflicts with another given (`--usage-off` with `--estimate-feed` and
# `--usage-db`; the flag typed first is the one named first, as clap names it),
# then the flags that are required unless `--config` is given. The checks that
# need more than the flags (a file, a flag beside `--config`) are
# `from_flags.mojo`'s.
#
# Where this differs from clap: a text is read as its flag's parser reads it
# in declaration order, so of two refused values the one of the flag declared
# first is raised, where clap raises the one written first.
# =============================================================================

from cli_flags import CliError, CliErrorKind, Command, EXIT_USAGE, Parsed

from js_config.address import SocketAddr
from js_config.cli import given_flags, server_command
from js_config.duration import (
    parse_duration,
    parse_job_feed_retention,
    parse_job_retention,
    parse_max_job_wall,
)
from js_config.numbers import (
    BootMode,
    CpuSlack,
    Curves,
    LogLevel,
    OsValue,
    PackLimit,
    Placement,
    parse_cold_cpu_on,
    parse_cold_on,
    parse_curves,
    parse_kind_curves,
)
from js_config.text import contains_word

comptime _MORE_INFO = "\n\nFor more information, try '--help'.\n"


struct ServerFlags(Copyable, Movable):
    """Every flag of the command line, read: its value, or its default. A
    flag that is optional in the Rust `Cli` is an `Optional`; a duration is a
    count of milliseconds; a repeatable flag is a list. `given` is the flags
    typed besides `--config`."""

    var config: Optional[String]
    """`--config`: the configuration file."""
    var listen: SocketAddr
    """`--listen`."""
    var job_listen: Optional[SocketAddr]
    """`--job-listen`."""
    var metrics_listen: Optional[SocketAddr]
    """`--metrics-listen`."""
    var ready_listen: Optional[SocketAddr]
    """`--ready-listen`."""
    var state_file: Optional[String]
    """`--state-file`."""
    var boot: Optional[BootMode]
    """`--boot`."""
    var pool_config: Optional[String]
    """`--pool-config`, which is refused when given."""
    var token_file: Optional[String]
    """`--token-file`."""
    var client_token: List[String]
    """Each `--client-token`, `NAME=PATH`, as typed."""
    var client_class: List[String]
    """Each `--client-class`, `NAME=CLASS`, as typed."""
    var agent_token_file: Optional[String]
    """`--agent-token-file`, which is ignored."""
    var agent_pool_config: List[String]
    """Each `--agent-pool-config`."""
    var agent_hello_burst: UInt32
    """`--agent-hello-burst`, from 1."""
    var agent_hello_interval: UInt64
    """`--agent-hello-interval`, in milliseconds."""
    var require_host_credential: Bool
    """`--require-host-credential`, which is ignored."""
    var placement: Optional[Placement]
    """`--placement`."""
    var cpu_slack: Optional[CpuSlack]
    """`--cpu-slack`."""
    var pack_limit: Optional[PackLimit]
    """`--pack-limit`."""
    var score_balance: Optional[UInt32]
    """`--score-balance`, from 0 to 4."""
    var score_slack_tolerance_ppm: Optional[UInt32]
    """`--score-slack-tolerance-ppm`, from 0 to 1000000."""
    var key_share_percent: Optional[UInt32]
    """`--key-share-percent`, from 0 to 100."""
    var backfill_bounds_enforced: Optional[Bool]
    """`--backfill-bounds-enforced`."""
    var backfill_margin: Optional[UInt64]
    """`--backfill-margin`, in milliseconds."""
    var placement_curves: Curves
    """`--placement-curves`; off unless given."""
    var curve_hosts: Optional[List[String]]
    """The names of `--curve-hosts`, split at the commas, as typed."""
    var placement_kind_curves: Curves
    """`--placement-kind-curves`; on unless given."""
    var curve_max_wait_seconds: Optional[String]
    """`--curve-max-wait-seconds`, which is refused when given."""
    var memory_curve_hosts: Optional[List[String]]
    """The names of `--memory-curve-hosts`, split at the commas, as typed."""
    var cold_cpu_millis: UInt64
    """`--cold-cpu-millis`, from 250 to 4294967295."""
    var cold_memory_bytes: UInt64
    """`--cold-memory-bytes`, from 1073741824."""
    var cold_memory_bytes_on: List[OsValue]
    """Each `--cold-memory-bytes-on`, in the order typed."""
    var cold_cpu_millis_on: List[OsValue]
    """Each `--cold-cpu-millis-on`, in the order typed."""
    var estimate_feed: Bool
    """`--estimate-feed`, which does nothing."""
    var tick: UInt64
    """`--tick`, in milliseconds."""
    var tls_cert: Optional[String]
    """`--tls-cert`."""
    var tls_key: Optional[String]
    """`--tls-key`."""
    var agent_client_ca: Optional[String]
    """`--agent-client-ca`."""
    var max_connections: UInt16
    """`--max-connections`, from 1."""
    var handshake_timeout: UInt64
    """`--handshake-timeout`, in milliseconds."""
    var header_timeout: UInt64
    """`--header-timeout`, in milliseconds."""
    var read_timeout: UInt64
    """`--read-timeout`, in milliseconds."""
    var write_timeout: UInt64
    """`--write-timeout`, in milliseconds."""
    var max_requests: UInt32
    """`--max-requests`, from 1."""
    var drain_timeout: UInt64
    """`--drain-timeout`, in milliseconds."""
    var drain_hold: UInt64
    """`--drain-hold`, in milliseconds."""
    var usage_db: Optional[String]
    """`--usage-db`."""
    var usage_off: Bool
    """`--usage-off`."""
    var profile_store_bytes: UInt64
    """`--profile-store-bytes`, from 1."""
    var history_retention_days: UInt64
    """`--history-retention-days`, from 1."""
    var job_retention: UInt64
    """`--job-retention`, in milliseconds."""
    var job_feed_retention: UInt64
    """`--job-feed-retention`, a count of feed changes."""
    var job_allocation_retention: UInt64
    """`--job-allocation-retention`, in milliseconds."""
    var max_job_wall: Optional[UInt64]
    """`--max-job-wall`, in milliseconds."""
    var store: Optional[String]
    """`--store`."""
    var allow_sqlite_store: Bool
    """`--allow-sqlite-store`."""
    var store_unreachable_after: UInt64
    """`--store-unreachable-after`, in milliseconds."""
    var log_level: LogLevel
    """`--log-level`; info unless given."""
    var given: List[String]
    """The flags typed besides `--config`, with their dashes, each once, in
    command-line order (a default is not typed; a flag typed with its default
    value is)."""

    def __init__(out self, var listen: SocketAddr):
        """Every flag at its absence (no value, false, zero, empty) beside
        `listen`; `read_flags` sets each from the command line or its
        default."""
        self.config = Optional[String]()
        self.listen = listen^
        self.job_listen = Optional[SocketAddr]()
        self.metrics_listen = Optional[SocketAddr]()
        self.ready_listen = Optional[SocketAddr]()
        self.state_file = Optional[String]()
        self.boot = Optional[BootMode]()
        self.pool_config = Optional[String]()
        self.token_file = Optional[String]()
        self.client_token = List[String]()
        self.client_class = List[String]()
        self.agent_token_file = Optional[String]()
        self.agent_pool_config = List[String]()
        self.agent_hello_burst = 0
        self.agent_hello_interval = 0
        self.require_host_credential = False
        self.placement = Optional[Placement]()
        self.cpu_slack = Optional[CpuSlack]()
        self.pack_limit = Optional[PackLimit]()
        self.score_balance = Optional[UInt32]()
        self.score_slack_tolerance_ppm = Optional[UInt32]()
        self.key_share_percent = Optional[UInt32]()
        self.backfill_bounds_enforced = Optional[Bool]()
        self.backfill_margin = Optional[UInt64]()
        self.placement_curves = Curves.Off
        self.curve_hosts = Optional[List[String]]()
        self.placement_kind_curves = Curves.On
        self.curve_max_wait_seconds = Optional[String]()
        self.memory_curve_hosts = Optional[List[String]]()
        self.cold_cpu_millis = 0
        self.cold_memory_bytes = 0
        self.cold_memory_bytes_on = List[OsValue]()
        self.cold_cpu_millis_on = List[OsValue]()
        self.estimate_feed = False
        self.tick = 0
        self.tls_cert = Optional[String]()
        self.tls_key = Optional[String]()
        self.agent_client_ca = Optional[String]()
        self.max_connections = 0
        self.handshake_timeout = 0
        self.header_timeout = 0
        self.read_timeout = 0
        self.write_timeout = 0
        self.max_requests = 0
        self.drain_timeout = 0
        self.drain_hold = 0
        self.usage_db = Optional[String]()
        self.usage_off = False
        self.profile_store_bytes = 0
        self.history_retention_days = 0
        self.job_retention = 0
        self.job_feed_retention = 0
        self.job_allocation_retention = 0
        self.max_job_wall = Optional[UInt64]()
        self.store = Optional[String]()
        self.allow_sqlite_store = False
        self.store_unreachable_after = 0
        self.log_level = LogLevel.Info
        self.given = List[String]()


# =============================================================================
# Refusals.
# =============================================================================


def _spec(command: Command, name: String) -> String:
    """How clap names the flag `--<name>` in a message: `--name <VALUE>`, or
    `--name` for a switch."""
    var spec = String("--", name)
    for i in range(len(command.flags)):
        if command.flags[i].name == name:
            spec = command.flags[i].spec()
            break
    return spec^


def _refuse(
    command: Command, name: String, value: String, reason: String
) -> CliError:
    """The error clap gives for the value `value` of `--<name>` that its
    parser refuses with `reason`."""
    return CliError(
        CliErrorKind.INVALID_VALUE,
        String("--", name),
        String(
            "error: invalid value '",
            value,
            "' for '",
            _spec(command, name),
            "': ",
            reason,
            _MORE_INFO,
        ),
        EXIT_USAGE,
    )


def _usage_error(
    kind: CliErrorKind, var argument: String, message: String, usage: String
) -> CliError:
    return CliError(
        kind,
        argument^,
        String(
            "error: ",
            message,
            "\n\nUsage: ",
            usage,
            _MORE_INFO,
        ),
        EXIT_USAGE,
    )


# =============================================================================
# Reading one flag.
# =============================================================================


def _opt_string(parsed: Parsed, name: String) raises CliError -> Optional[String]:
    if parsed.has(name):
        return Optional[String](parsed.string(name))
    return Optional[String]()


def _duration(
    command: Command, parsed: Parsed, name: String
) raises CliError -> UInt64:
    var text = parsed.string(name)
    var out = UInt64(0)
    try:
        out = parse_duration(text)
    except e:
        raise _refuse(command, name, text, e.reason)
    return out


def _address(
    command: Command, parsed: Parsed, name: String
) raises CliError -> SocketAddr:
    var text = parsed.string(name)
    try:
        return SocketAddr.parse(text)
    except e:
        raise _refuse(command, name, text, e.reason)


def _optional_address(
    command: Command, parsed: Parsed, name: String
) raises CliError -> Optional[SocketAddr]:
    if not parsed.has(name):
        return Optional[SocketAddr]()
    return Optional[SocketAddr](_address(command, parsed, name))


def _within(
    parsed: Parsed, name: String, low: Int64, high: Int64
) raises CliError -> Int64:
    """The i64 `--<name>`, which must be from `low` to `high`: clap's
    `value_parser!(u32).range(..)`."""
    var value = parsed.integer(name)
    if value < low or value > high:
        var refusal = parsed.value_error(
            name, String(value, " is not in ", low, "..=", high)
        )
        raise refusal^
    return value


def _within_unsigned(
    parsed: Parsed, name: String, low: UInt64, high: UInt64
) raises CliError -> UInt64:
    """The u64 `--<name>`, which must be from `low` to `high`: clap's
    `value_parser!(u64).range(..)`."""
    var value = parsed.unsigned(name)
    if value < low or value > high:
        var refusal = parsed.value_error(
            name, String(value, " is not in ", low, "..=", high)
        )
        raise refusal^
    return value


def _tuning(
    parsed: Parsed, name: String, high: Int64
) raises CliError -> Optional[UInt32]:
    """A `--score-*` or `--key-share-percent` flag: none when absent, else a
    whole number from 0 to `high`."""
    if not parsed.has(name):
        return Optional[UInt32]()
    return Optional[UInt32](UInt32(_within(parsed, name, 0, high)))


def _retention(
    command: Command, parsed: Parsed, name: String
) raises CliError -> UInt64:
    var text = parsed.string(name)
    var out = UInt64(0)
    try:
        out = parse_job_retention(text)
    except e:
        raise _refuse(command, name, text, e.reason)
    return out


def _split(text: String) -> List[String]:
    """`text` split at each comma (a text with none is one name, an empty text
    is one empty name)."""
    var out = List[String]()
    var start = 0
    while True:
        var at = text.find(",", start).or_else(-1)
        if at < 0:
            out.append(String(text[byte=start:]))
            break
        out.append(String(text[byte=start:at]))
        start = at + 1
    return out^


def _hosts(parsed: Parsed, name: String) raises CliError -> Optional[List[String]]:
    """The names of a comma-delimited repeatable flag, in the order typed;
    none when the flag is absent."""
    if not parsed.given(name):
        return Optional[List[String]]()
    var out = List[String]()
    for text in parsed.strings(name):
        for part in _split(text):
            out.append(part.copy())
    return Optional[List[String]](out^)


def _cold_memory_on(
    command: Command, parsed: Parsed
) raises CliError -> List[OsValue]:
    var out = List[OsValue]()
    for text in parsed.strings("cold-memory-bytes-on"):
        try:
            out.append(parse_cold_on(text))
        except e:
            raise _refuse(command, "cold-memory-bytes-on", text, e.reason)
    return out^


def _cold_cpu_on(command: Command, parsed: Parsed) raises CliError -> List[OsValue]:
    var out = List[OsValue]()
    for text in parsed.strings("cold-cpu-millis-on"):
        try:
            out.append(parse_cold_cpu_on(text))
        except e:
            raise _refuse(command, "cold-cpu-millis-on", text, e.reason)
    return out^


def _placement(
    command: Command, parsed: Parsed
) raises CliError -> Optional[Placement]:
    """`--placement`: `js-sched`, or `registry` (accepted though hidden)."""
    if not parsed.has("placement"):
        return Optional[Placement]()
    var text = parsed.string("placement")
    if text == "js-sched":
        return Optional[Placement](Placement.JsSched)
    if text == "registry":
        return Optional[Placement](Placement.Registry)
    raise CliError(
        CliErrorKind.INVALID_VALUE,
        String("--placement"),
        String(
            "error: invalid value '",
            text,
            "' for '",
            _spec(command, "placement"),
            "'\n  [possible values: js-sched]",
            _MORE_INFO,
        ),
        EXIT_USAGE,
    )


def _conflicting(flag: String) -> List[String]:
    """The flags `flag` may not be given with."""
    var out = List[String]()
    if flag == "--estimate-feed" or flag == "--usage-db":
        out.append(String("--usage-off"))
    elif flag == "--usage-off":
        out.append(String("--estimate-feed"))
        out.append(String("--usage-db"))
    return out^


def _check_conflicts(command: Command, given: List[String]) raises CliError:
    """Refuses the first flag typed that conflicts with another typed, naming
    it first and what it conflicts with after."""
    for i in range(len(given)):
        var present = List[String]()
        for other in _conflicting(given[i]):
            if contains_word(given, other):
                present.append(other.copy())
        if len(present) == 0:
            continue
        var message = String(
            "the argument '",
            _spec(command, String(given[i][byte=2:])),
            "' cannot be used with",
        )
        if len(present) == 1:
            message += String(
                " '", _spec(command, String(present[0][byte=2:])), "'"
            )
        else:
            message += ":"
            for k in range(len(present)):
                message += String(
                    "\n  ", _spec(command, String(present[k][byte=2:]))
                )
        raise _usage_error(
            CliErrorKind.CONFLICT,
            given[i].copy(),
            message,
            String("js-lease-server [OPTIONS]"),
        )


def _check_required(command: Command, parsed: Parsed) raises CliError:
    """Refuses a command line without `--config` that leaves out any of
    `--state-file`, `--boot` and `--token-file`, naming each left out."""
    if parsed.has("config"):
        return
    var missing = List[String]()
    for name in ["state-file", "boot", "token-file"]:
        if not parsed.given(String(name)):
            missing.append(String(name))
    if len(missing) == 0:
        return
    var lines = String()
    var usage = String("js-lease-server [OPTIONS]")
    for i in range(len(missing)):
        lines += String("\n  ", _spec(command, missing[i]))
        usage += String(" ", _spec(command, missing[i]))
    raise _usage_error(
        CliErrorKind.MISSING_REQUIRED,
        String("--", missing[0]),
        String("the following required arguments were not provided:", lines),
        usage,
    )


# =============================================================================
# The whole command line.
# =============================================================================


def read_flags(args: List[String], version: String) raises CliError -> ServerFlags:
    """Reads `args` (the arguments after the program's name) as the server's
    command line: every flag through the parser the Rust `Cli` gives it, then
    the conflicts and the required flags. A refusal, `--help` and `--version`
    are raised as the `CliError` to print (status 2, or 0 for the last two)."""
    var command = server_command(version)
    var parsed = command.parse(args)
    var flags = ServerFlags(_address(command, parsed, "listen"))
    flags.config = _opt_string(parsed, "config")
    flags.job_listen = _optional_address(command, parsed, "job-listen")
    flags.metrics_listen = _optional_address(command, parsed, "metrics-listen")
    flags.ready_listen = _optional_address(command, parsed, "ready-listen")
    flags.state_file = _opt_string(parsed, "state-file")
    if parsed.has("boot"):
        var text = parsed.string("boot")
        # The parser took `text` from the words of the flag's choices, which
        # are the words of `BootMode`.
        flags.boot = BootMode.named(text)
    flags.pool_config = _opt_string(parsed, "pool-config")
    flags.token_file = _opt_string(parsed, "token-file")
    flags.client_token = parsed.strings("client-token")
    flags.client_class = parsed.strings("client-class")
    flags.agent_token_file = _opt_string(parsed, "agent-token-file")
    flags.agent_pool_config = parsed.strings("agent-pool-config")
    flags.agent_hello_burst = UInt32(
        _within(parsed, "agent-hello-burst", 1, 4294967295)
    )
    flags.agent_hello_interval = _duration(command, parsed, "agent-hello-interval")
    flags.require_host_credential = parsed.switch("require-host-credential")
    flags.placement = _placement(command, parsed)
    if parsed.has("cpu-slack"):
        var text = parsed.string("cpu-slack")
        try:
            flags.cpu_slack = Optional[CpuSlack](CpuSlack.parse(text))
        except e:
            raise _refuse(command, "cpu-slack", text, e.reason)
    if parsed.has("pack-limit"):
        var text = parsed.string("pack-limit")
        try:
            flags.pack_limit = Optional[PackLimit](PackLimit.parse(text))
        except e:
            raise _refuse(command, "pack-limit", text, e.reason)
    flags.score_balance = _tuning(parsed, "score-balance", 4)
    flags.score_slack_tolerance_ppm = _tuning(
        parsed, "score-slack-tolerance-ppm", 1000000
    )
    flags.key_share_percent = _tuning(parsed, "key-share-percent", 100)
    if parsed.has("backfill-bounds-enforced"):
        flags.backfill_bounds_enforced = Optional[Bool](
            parsed.string("backfill-bounds-enforced") == "true"
        )
    if parsed.has("backfill-margin"):
        flags.backfill_margin = Optional[UInt64](
            _duration(command, parsed, "backfill-margin")
        )
    var curves = parsed.string("placement-curves")
    try:
        flags.placement_curves = parse_curves(curves)
    except e:
        raise _refuse(command, "placement-curves", curves, e.reason)
    flags.curve_hosts = _hosts(parsed, "curve-hosts")
    var kinds = parsed.string("placement-kind-curves")
    try:
        flags.placement_kind_curves = parse_kind_curves(kinds)
    except e:
        raise _refuse(command, "placement-kind-curves", kinds, e.reason)
    flags.curve_max_wait_seconds = _opt_string(parsed, "curve-max-wait-seconds")
    flags.memory_curve_hosts = _hosts(parsed, "memory-curve-hosts")
    flags.cold_cpu_millis = _within_unsigned(
        parsed, "cold-cpu-millis", 250, 4294967295
    )
    flags.cold_memory_bytes = _within_unsigned(
        parsed, "cold-memory-bytes", 1073741824, UInt64.MAX
    )
    flags.cold_memory_bytes_on = _cold_memory_on(command, parsed)
    flags.cold_cpu_millis_on = _cold_cpu_on(command, parsed)
    flags.estimate_feed = parsed.switch("estimate-feed")
    flags.tick = _duration(command, parsed, "tick")
    flags.tls_cert = _opt_string(parsed, "tls-cert")
    flags.tls_key = _opt_string(parsed, "tls-key")
    flags.agent_client_ca = _opt_string(parsed, "agent-client-ca")
    flags.max_connections = UInt16(_within(parsed, "max-connections", 1, 65535))
    flags.handshake_timeout = _duration(command, parsed, "handshake-timeout")
    flags.header_timeout = _duration(command, parsed, "header-timeout")
    flags.read_timeout = _duration(command, parsed, "read-timeout")
    flags.write_timeout = _duration(command, parsed, "write-timeout")
    flags.max_requests = UInt32(_within(parsed, "max-requests", 1, 4294967295))
    flags.drain_timeout = _duration(command, parsed, "drain-timeout")
    flags.drain_hold = _duration(command, parsed, "drain-hold")
    flags.usage_db = _opt_string(parsed, "usage-db")
    flags.usage_off = parsed.switch("usage-off")
    flags.profile_store_bytes = _within_unsigned(
        parsed, "profile-store-bytes", 1, UInt64.MAX
    )
    flags.history_retention_days = _within_unsigned(
        parsed, "history-retention-days", 1, UInt64.MAX
    )
    flags.job_retention = _retention(command, parsed, "job-retention")
    var feed = parsed.string("job-feed-retention")
    try:
        flags.job_feed_retention = parse_job_feed_retention(feed)
    except e:
        raise _refuse(command, "job-feed-retention", feed, e.reason)
    flags.job_allocation_retention = _retention(
        command, parsed, "job-allocation-retention"
    )
    if parsed.has("max-job-wall"):
        var wall = parsed.string("max-job-wall")
        try:
            flags.max_job_wall = Optional[UInt64](parse_max_job_wall(wall))
        except e:
            raise _refuse(command, "max-job-wall", wall, e.reason)
    flags.store = _opt_string(parsed, "store")
    flags.allow_sqlite_store = parsed.switch("allow-sqlite-store")
    flags.store_unreachable_after = _duration(
        command, parsed, "store-unreachable-after"
    )
    var level = parsed.string("log-level")
    # The parser took `level` from the words of the flag's choices, which
    # are the words of `LogLevel`.
    var named = LogLevel.named(level)
    flags.log_level = named.value()
    flags.given = given_flags(args, command)
    _check_conflicts(command, flags.given)
    _check_required(command, parsed)
    return flags^
