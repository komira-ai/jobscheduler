# =============================================================================
# test_from_flags_clients.mojo: a start on flags (part 2 of 3; the others are test_from_flags*.mojo):
# the token, the clients of the job service, the limits, the usage file,
# the store and the remaining settings.
# The checks are `refuse_before_config`, `beside_config` and `config_from_flags`
# (Rust `Config::from_cli` without `--config`, crates/js-lease-server/src/
# config.rs), and the result types of config.mojo.
#
# The ported cases are the unit tests of config/tests.rs
# (`the_default_limits_are_the_flag_defaults`, the token cases), config/
# listen.rs (`an_address_off_the_loopback_needs_tls_and_a_loopback_one_does_not`),
# config/agent_setup.rs (`a_pool_file_naming_join_token_file_leaves_one_line_
# and_is_not_read`), config/tokens_tests.rs (the flag entries) and the
# integration tests of tests/server/agents_flags.rs, placement.rs,
# estimate_feed.rs, job_listen.rs, cold_memory_on.rs, config_pool_refusals.rs
# and host_certs_start.rs that drive flags. Every command line goes through
# `read_flags`, as the program's does; every file is served from memory
# (`MemoryFiles`), so no test touches a real file. The refusal text of each
# check is asserted whole, and the order of the checks by command lines that
# break two rules at once.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.cli import NEED_AGENT_POOL
from js_config.config import (
    DispatchTimes,
    JobLimits,
    Limits,
    ServerConfig,
    usage_setup,
)
from js_config.flags import ServerFlags, read_flags
from js_config.from_flags import (
    beside_config,
    config_from_flags,
    refuse_before_config,
)
from js_config.numbers import BootMode
from js_config.refusal import BadValue
from js_config.secret import SecretFiles
from js_config.text import contains_word, joined

comptime TOKEN = "abcdefghijklmnopqrstuvwxyz-0123456789\r\n"
comptime TOKEN_CI = "ci-token-0123456789-abcdefghijklmnopqrstuvwxyz\n"
comptime TOKEN_MQ = "mq-token-0123456789-abcdefghijklmnopqrstuvwxyz\n"
comptime ARCH = "arch = \"x86_64\"\n"
comptime NO_ARCH = "isa = \"x86-64-v3\"\n"
comptime POOL_CONFIG_REFUSED = "--pool-config: the agentless hosts-file pool was removed: run js-agent on each listed host and use --agent-pool-config, or a [[pool]] of kind = \"joined\" (with its shape and max_machines)"
comptime WAIT_BOUND_REFUSED = "--curve-max-wait-seconds: the curve wait bound was removed: a job whose class books by its curve now waits until its curve fits a host, and is never booked by its flat number instead (drop the setting)"
comptime MODE_REASON = "/p/tok must be a regular file owned by the user running the server and readable only by that user (mode 0600 or 0400), not mode 0644 owned by uid 1000"
comptime ENTRY_MUST = "must be NAME=PATH or NAME:ROLE=PATH, with NAME 1 to 40 bytes of letters, digits, '.', '_' and '-' and ROLE \"client\", \"operator\" or \"reader\""
comptime CLASS_ENTRY_MUST = "must be NAME=CLASS, with NAME a client of --client-token and CLASS \"default\", \"pr-check\", \"target\", \"release\" or \"merge-queue\""
comptime CLASS_MUST = "the class must be \"default\", \"pr-check\", \"target\", \"release\" or \"merge-queue\""
comptime TOKEN_SHORT = "holds a token of 11 bytes; a token must have at least 32 (use a random one)"
comptime NO_ARCH_REFUSED = "the pool's shape cannot be taken as a node by the scheduler (shape does not describe a node: the node report has no \"arch\" entry); give the pool capabilities with an arch"
comptime NOT_LOOPBACK = " is not a loopback address, so --tls-cert and --tls-key are required: a bearer token never crosses a network in clear"
comptime SQLITE_GATE = "/p/store names a sqlite: store, which is accepted only with --allow-sqlite-store: SQLite is for tests and single-node development"
comptime ONE_LINE = "/p/store must hold one line: postgres://..., postgresql://... or sqlite:<absolute path>"


struct MemoryFiles(SecretFiles, Copyable, Movable):
    """Files served from memory: the contents by path, and the paths whose
    private read is refused with a given reason (a mode or an owner)."""

    var paths: List[String]
    var contents: List[String]
    var refused: List[String]
    var reasons: List[String]

    def __init__(out self):
        self.paths = List[String]()
        self.contents = List[String]()
        self.refused = List[String]()
        self.reasons = List[String]()

    def put(mut self, path: String, content: String):
        """Serves `content` at `path`, in place of what it served."""
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                self.contents[i] = content.copy()
                return
        self.paths.append(path.copy())
        self.contents.append(content.copy())

    def refuse(mut self, path: String, reason: String):
        """Makes the private read of `path` fail with the whole `reason`."""
        self.refused.append(path.copy())
        self.reasons.append(reason.copy())

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        for i in range(len(self.refused)):
            if self.refused[i] == path:
                raise BadValue(self.reasons[i].copy())
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                var out = List[UInt8]()
                for b in self.contents[i].as_bytes():
                    out.append(b)
                return out^
        raise BadValue(path + ": No such file or directory (os error 2)")

    def read_plain(self, path: String) raises BadValue -> String:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return self.contents[i].copy()
        raise BadValue(String("No such file or directory (os error 2)"))


def _pool(name: String, class_: String, extra: String, caps: String) -> String:
    """A pool file: `extra` is written before the `[shape]` table."""
    return (
        "name = \""
        + name
        + "\"\nclass = \""
        + class_
        + "\"\nmax_machines = 2\n"
        + extra
        + "\n[shape]\ncpu_millis = 8000\nmemory_bytes = 17179869184\n\n"
        + "[capabilities]\n"
        + caps
    )


def _files() -> MemoryFiles:
    var f = MemoryFiles()
    f.put("/p/tok", TOKEN)
    f.put("/p/pool.toml", _pool("burst", "burst-host", "", ARCH))
    return f^


def _base() -> List[String]:
    return [
        "--state-file",
        "/var/js/state",
        "--boot",
        "initialise",
        "--token-file",
        "/p/tok",
        "--agent-pool-config",
        "/p/pool.toml",
    ]


def _without_pool() -> List[String]:
    return [
        "--state-file",
        "/var/js/state",
        "--boot",
        "initialise",
        "--token-file",
        "/p/tok",
    ]


def _plus(extra: List[String]) -> List[String]:
    var out = _base()
    for e in extra:
        out.append(e.copy())
    return out^


def _plus_no_pool(extra: List[String]) -> List[String]:
    var out = _without_pool()
    for e in extra:
        out.append(e.copy())
    return out^


def _flags(args: List[String]) raises -> ServerFlags:
    return read_flags(args, String("0.1.0"))


def _config(args: List[String], files: MemoryFiles) raises -> ServerConfig:
    """The configuration the flags give, through both halves of `from_cli`."""
    var flags = _flags(args)
    refuse_before_config(flags)
    return config_from_flags(flags, files)


def _refusal(args: List[String], files: MemoryFiles) raises -> String:
    """The whole refusal of a start on `args`; `accepted` when it starts."""
    var flags = _flags(args)
    try:
        refuse_before_config(flags)
        _ = config_from_flags(flags, files)
    except e:
        return String(e)
    return String("accepted")


def _refusal_flag(args: List[String], files: MemoryFiles) raises -> String:
    """The `flag()` of the refusal of a start on `args`."""
    var flags = _flags(args)
    try:
        refuse_before_config(flags)
        _ = config_from_flags(flags, files)
    except e:
        return e.flag.copy()
    return String("accepted")


def _refusal_of(flags: ServerFlags, files: MemoryFiles) -> String:
    """The whole refusal of `config_from_flags` on `flags`; `accepted` when
    it starts."""
    try:
        _ = config_from_flags(flags, files)
    except e:
        return String(e)
    return String("accepted")


def _flag_of(flags: ServerFlags, files: MemoryFiles) -> String:
    """The `flag()` of the refusal of `config_from_flags` on `flags`."""
    try:
        _ = config_from_flags(flags, files)
    except e:
        return e.flag.copy()
    return String("accepted")


def _before_config(args: List[String]) raises -> String:
    """The refusal of `refuse_before_config` alone; `accepted` when none."""
    var flags = _flags(args)
    try:
        refuse_before_config(flags)
    except e:
        return String(e)
    return String("accepted")


def _warnings(config: ServerConfig) -> String:
    return joined(config.warnings, "\n")


def _ignored(item: String) -> String:
    return item + " is ignored: agents are admitted by host certificate only (drop it)"

# --- the token ---------------------------------------------------------------


def test_the_token_file_is_read_and_its_line_break_is_dropped() raises:
    var config = _config(_base(), _files())
    assert_equal(len(config.token.bytes), 37)
    assert_equal(config.state_file, "/var/js/state")
    assert_equal(config.boot.name(), "initialise")


def test_a_token_file_the_host_refuses_is_refused_naming_the_flag() raises:
    var files = _files()
    files.refuse("/p/tok", MODE_REASON)
    assert_equal(_refusal(_base(), files), "--token-file: " + MODE_REASON)
    assert_equal(_refusal_flag(_base(), files), "--token-file")
    var absent = MemoryFiles()
    absent.put("/p/pool.toml", _pool("burst", "burst-host", "", ARCH))
    assert_equal(
        _refusal(_base(), absent),
        "--token-file: /p/tok: No such file or directory (os error 2)",
    )


def test_a_token_that_is_empty_or_unprintable_or_short_is_refused() raises:
    var files = _files()
    files.put("/p/tok", " \r\n")
    assert_equal(_refusal(_base(), files), "--token-file: /p/tok is empty")
    var unprintable = List[String]()
    unprintable.append("two\nlines\n")
    unprintable.append("has space")
    unprintable.append(" leading")
    unprintable.append("tab\tinside")
    unprintable.append("café")
    for text in unprintable:
        var fresh = MemoryFiles()
        fresh.put("/p/tok", text)
        fresh.put("/p/pool.toml", _pool("burst", "burst-host", "", ARCH))
        assert_equal(
            _refusal(_base(), fresh),
            "--token-file: /p/tok must hold one token of printable ASCII with"
            " no space or line break inside it",
        )
    var short = MemoryFiles()
    short.put("/p/tok", "short-token")
    short.put("/p/pool.toml", _pool("burst", "burst-host", "", ARCH))
    assert_equal(_refusal(_base(), short), "--token-file: /p/tok " + TOKEN_SHORT)


def test_a_token_of_31_bytes_is_refused_and_one_of_32_is_taken() raises:
    var short = MemoryFiles()
    short.put("/p/tok", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n\n")
    short.put("/p/pool.toml", _pool("burst", "burst-host", "", ARCH))
    assert_equal(
        _refusal(_base(), short),
        "--token-file: /p/tok holds a token of 31 bytes; a token must have at"
        " least 32 (use a random one)",
    )
    var enough = MemoryFiles()
    enough.put("/p/tok", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n")
    enough.put("/p/pool.toml", _pool("burst", "burst-host", "", ARCH))
    assert_equal(_refusal(_base(), enough), "accepted")


def test_a_missing_token_file_flag_is_refused_after_the_tls_checks() raises:
    var files = _files()
    var flags = _flags(_base())
    flags.token_file = Optional[String]()
    assert_equal(
        _refusal_of(flags, files),
        "--token-file: required unless --config is given",
    )
    assert_equal(_flag_of(flags, files), "--token-file")


def test_a_missing_state_file_flag_is_refused_after_the_pools() raises:
    var files = _files()
    var flags = _flags(_base())
    flags.state_file = Optional[String]()
    assert_equal(
        _refusal_of(flags, files),
        "--state-file: required unless --config is given",
    )
    var no_pool = _flags(_without_pool())
    no_pool.state_file = Optional[String]()
    assert_equal(
        _refusal_of(no_pool, files),
        "--agent-pool-config: required: a server serves the hosts that run"
        " js-agent and register",
    )


def test_a_missing_boot_flag_is_refused_last() raises:
    var files = _files()
    var flags = _flags(_base())
    flags.boot = Optional[BootMode]()
    assert_equal(
        _refusal_of(flags, files), "--boot: required unless --config is given"
    )


def test_the_token_is_refused_before_the_missing_pool() raises:
    var files = _files()
    files.refuse("/p/tok", MODE_REASON)
    assert_equal(
        _refusal(_without_pool(), files), "--token-file: " + MODE_REASON
    )


# --- the clients of the job service ------------------------------------------


def _with_clients() -> MemoryFiles:
    var files = _files()
    files.put("/p/ci", TOKEN_CI)
    files.put("/p/mq", TOKEN_MQ)
    return files^


def test_a_client_token_needs_the_job_listener() raises:
    assert_equal(
        _refusal(_plus(["--client-token", "ci=/p/ci"]), _with_clients()),
        "--client-token: requires --job-listen",
    )


def test_client_tokens_add_clients_after_the_default() raises:
    var args = _plus(["--job-listen", "127.0.0.1:7302"])
    args.append("--client-token")
    args.append("ci=/p/ci")
    args.append("--client-token")
    args.append("rd:reader=/p/mq")
    var config = _config(args, _with_clients())
    assert_equal(len(config.clients.each), 3)
    assert_equal(config.clients.each[0].name, "default")
    assert_equal(String(config.clients.each[0].role.name()), "operator")
    assert_equal(config.clients.each[0].place, "the client of --token-file")
    assert_equal(config.clients.each[1].name, "ci")
    assert_equal(String(config.clients.each[1].role.name()), "client")
    assert_equal(config.clients.each[1].place, "--client-token ci")
    assert_equal(config.clients.each[2].name, "rd")
    assert_equal(String(config.clients.each[2].role.name()), "reader")
    assert_equal(len(config.agents.clients.each), 3)
    assert_equal(len(_config(_base(), _files()).clients.each), 1)


def test_a_client_token_entry_that_is_not_name_equals_path_is_refused_by_position() raises:
    var listen: List[String] = ["--job-listen", "127.0.0.1:7302"]
    var bad_name = _plus(listen)
    bad_name.append("--client-token")
    bad_name.append("bad name=/p/ci")
    assert_equal(
        _refusal(bad_name, _with_clients()),
        "--client-token: entry 1: " + ENTRY_MUST,
    )
    var second = _plus(listen)
    second.append("--client-token")
    second.append("ci=/p/ci")
    second.append("--client-token")
    second.append("just-a-path")
    assert_equal(
        _refusal(second, _with_clients()),
        "--client-token: entry 2: " + ENTRY_MUST,
    )
    var bad_role = _plus(listen)
    bad_role.append("--client-token")
    bad_role.append("ci:Operator=/p/ci")
    assert_equal(
        _refusal(bad_role, _with_clients()),
        "--client-token: entry 1: " + ENTRY_MUST,
    )


def test_a_client_token_name_taken_or_a_token_shared_is_refused_naming_the_other() raises:
    var listen: List[String] = ["--job-listen", "127.0.0.1:7302"]
    var twice = _plus(listen)
    twice.append("--client-token")
    twice.append("ci=/p/ci")
    twice.append("--client-token")
    twice.append("ci=/p/mq")
    assert_equal(
        _refusal(twice, _with_clients()),
        "--client-token: ci: also the name of --client-token ci",
    )
    var default_name = _plus(listen)
    default_name.append("--client-token")
    default_name.append("default=/p/ci")
    assert_equal(
        _refusal(default_name, _with_clients()),
        "--client-token: default: also the name of the client of --token-file",
    )
    var files = _with_clients()
    files.put("/p/same", TOKEN_CI)
    var same = _plus(listen)
    same.append("--client-token")
    same.append("ci=/p/ci")
    same.append("--client-token")
    same.append("ops=/p/same")
    assert_equal(
        _refusal(same, files),
        "--client-token: ops: holds the same token as --client-token ci; each"
        " client needs its own token",
    )
    files.put("/p/default-twin", TOKEN)
    var twin = _plus(listen)
    twin.append("--client-token")
    twin.append("ci=/p/default-twin")
    assert_equal(
        _refusal(twin, files),
        "--client-token: ci: holds the same token as the client of"
        " --token-file; each client needs its own token",
    )


def test_a_client_token_file_that_is_short_or_refused_is_refused_naming_the_client() raises:
    var listen: List[String] = ["--job-listen", "127.0.0.1:7302"]
    var files = _with_clients()
    files.put("/p/short", "short-token")
    var short = _plus(listen)
    short.append("--client-token")
    short.append("ci=/p/short")
    assert_equal(
        _refusal(short, files),
        "--client-token: ci: /p/short " + TOKEN_SHORT,
    )
    files.refuse("/p/ci", "/p/ci must be a regular file owned by the user running the server and readable only by that user (mode 0600 or 0400), not mode 0644 owned by uid 1000")
    var mode = _plus(listen)
    mode.append("--client-token")
    mode.append("ci=/p/ci")
    assert_equal(
        _refusal(mode, files),
        "--client-token: ci: /p/ci must be a regular file owned by the user"
        " running the server and readable only by that user (mode 0600 or"
        " 0400), not mode 0644 owned by uid 1000",
    )
    var missing = _plus(listen)
    missing.append("--client-token")
    missing.append("ci=/p/gone")
    assert_equal(
        _refusal(missing, _with_clients()),
        "--client-token: ci: /p/gone: No such file or directory (os error 2)",
    )


def test_client_classes_are_given_to_named_clients_only() raises:
    var listen: List[String] = ["--job-listen", "127.0.0.1:7302"]
    var ok = _plus(listen)
    ok.append("--client-token")
    ok.append("kbf-mq=/p/mq")
    ok.append("--client-class")
    ok.append("kbf-mq=merge-queue")
    var config = _config(ok, _with_clients())
    assert_equal(String(config.clients.class_of("kbf-mq").name()), "merge-queue")
    assert_equal(String(config.clients.class_of("default").name()), "default")

    var urgent = _plus(listen)
    urgent.append("--client-token")
    urgent.append("kbf-mq=/p/mq")
    urgent.append("--client-class")
    urgent.append("kbf-mq=urgent")
    assert_equal(
        _refusal(urgent, _with_clients()), "--client-class: kbf-mq: " + CLASS_MUST
    )
    var cased = _plus(listen)
    cased.append("--client-token")
    cased.append("kbf-mq=/p/mq")
    cased.append("--client-class")
    cased.append("kbf-mq=Merge-Queue")
    assert_equal(
        _refusal(cased, _with_clients()), "--client-class: kbf-mq: " + CLASS_MUST
    )
    var stranger = _plus(listen)
    stranger.append("--client-class")
    stranger.append("other=merge-queue")
    assert_equal(
        _refusal(stranger, _with_clients()),
        "--client-class: other: no --client-token gives this client",
    )
    var default_class = _plus(listen)
    default_class.append("--client-class")
    default_class.append("default=release")
    assert_equal(
        _refusal(default_class, _with_clients()),
        "--client-class: default: no --client-token gives this client",
    )
    var twice = _plus(listen)
    twice.append("--client-token")
    twice.append("kbf-mq=/p/mq")
    twice.append("--client-class")
    twice.append("kbf-mq=merge-queue")
    twice.append("--client-class")
    twice.append("kbf-mq=release")
    assert_equal(
        _refusal(twice, _with_clients()),
        "--client-class: kbf-mq: given twice; a client has one class",
    )


def test_a_client_class_entry_that_is_not_name_equals_class_is_refused_by_position() raises:
    var listen: List[String] = ["--job-listen", "127.0.0.1:7302"]
    var bare = _plus(listen)
    bare.append("--client-class")
    bare.append("kbf-mq")
    assert_equal(
        _refusal(bare, _with_clients()),
        "--client-class: entry 1: " + CLASS_ENTRY_MUST,
    )
    var second = _plus(listen)
    second.append("--client-token")
    second.append("kbf-mq=/p/mq")
    second.append("--client-class")
    second.append("kbf-mq=release")
    second.append("--client-class")
    second.append("=release")
    assert_equal(
        _refusal(second, _with_clients()),
        "--client-class: entry 2: " + CLASS_ENTRY_MUST,
    )
    var spaced = _plus(listen)
    spaced.append("--client-class")
    spaced.append("bad name=release")
    assert_equal(
        _refusal(spaced, _with_clients()),
        "--client-class: entry 1: " + CLASS_ENTRY_MUST,
    )


def test_the_client_refusals_come_before_the_pool_refusals() raises:
    var files = _with_clients()
    files.put("/p/pool.toml", _pool("burst", "burst-host", "", NO_ARCH))
    var args = _plus(["--job-listen", "127.0.0.1:7302"])
    args.append("--client-token")
    args.append("ci=/p/ci")
    args.append("--client-token")
    args.append("ci=/p/mq")
    assert_equal(
        _refusal(args, files),
        "--client-token: ci: also the name of --client-token ci",
    )


# --- limits, usage, the store, the rest ---------------------------------------


def test_the_default_limits_are_the_flag_defaults() raises:
    var from_flags = _config(_base(), _files()).limits.copy()
    var defaults = Limits.default()
    assert_equal(defaults.max_connections, UInt16(256))
    assert_equal(defaults.handshake_timeout_ms, UInt64(10000))
    assert_equal(defaults.header_timeout_ms, UInt64(10000))
    assert_equal(defaults.read_timeout_ms, UInt64(30000))
    assert_equal(defaults.write_timeout_ms, UInt64(10000))
    assert_equal(defaults.max_requests, UInt32(100))
    assert_equal(defaults.drain_timeout_ms, UInt64(10000))
    assert_equal(defaults.drain_hold_ms, UInt64(15000))
    assert_equal(from_flags.max_connections, defaults.max_connections)
    assert_equal(from_flags.handshake_timeout_ms, defaults.handshake_timeout_ms)
    assert_equal(from_flags.header_timeout_ms, defaults.header_timeout_ms)
    assert_equal(from_flags.read_timeout_ms, defaults.read_timeout_ms)
    assert_equal(from_flags.write_timeout_ms, defaults.write_timeout_ms)
    assert_equal(from_flags.max_requests, defaults.max_requests)
    assert_equal(from_flags.drain_timeout_ms, defaults.drain_timeout_ms)
    assert_equal(from_flags.drain_hold_ms, defaults.drain_hold_ms)


def test_the_limit_flags_set_the_limits() raises:
    var config = _config(
        _plus(
            [
                "--max-connections",
                "8",
                "--max-requests",
                "3",
                "--handshake-timeout",
                "2s",
                "--header-timeout",
                "3s",
                "--read-timeout",
                "4s",
                "--write-timeout",
                "500ms",
                "--drain-timeout",
                "6s",
                "--drain-hold",
                "7s",
            ]
        ),
        _files(),
    )
    assert_equal(config.limits.max_connections, UInt16(8))
    assert_equal(config.limits.max_requests, UInt32(3))
    assert_equal(config.limits.handshake_timeout_ms, UInt64(2000))
    assert_equal(config.limits.header_timeout_ms, UInt64(3000))
    assert_equal(config.limits.read_timeout_ms, UInt64(4000))
    assert_equal(config.limits.write_timeout_ms, UInt64(500))
    assert_equal(config.limits.drain_timeout_ms, UInt64(6000))
    assert_equal(config.limits.drain_hold_ms, UInt64(7000))


def test_the_usage_file_is_beside_the_state_file_unless_named_or_off() raises:
    var plain = _config(_base(), _files())
    assert_equal(plain.usage.db.value(), "/var/js/usage.db")
    assert_equal(plain.usage.profile_store_bytes, UInt64(268435456))
    assert_equal(plain.usage.history_retention_days, UInt64(90))
    var named = _config(_plus(["--usage-db", "/x/u.db"]), _files())
    assert_equal(named.usage.db.value(), "/x/u.db")
    var off = _config(_plus(["--usage-off"]), _files())
    assert_false(Bool(off.usage.db))
    var sized = _config(
        _plus(
            [
                "--profile-store-bytes",
                "1048576",
                "--history-retention-days",
                "7",
            ]
        ),
        _files(),
    )
    assert_equal(sized.usage.profile_store_bytes, UInt64(1048576))
    assert_equal(sized.usage.history_retention_days, UInt64(7))


def test_usage_setup_replaces_the_last_component_of_the_state_file() raises:
    var cases = List[List[String]]()
    cases.append(["state", "usage.db"])
    cases.append(["/var/js/state", "/var/js/usage.db"])
    cases.append(["/var/js/state/", "/var/js/usage.db"])
    cases.append(["/state", "/usage.db"])
    cases.append(["/", "/usage.db"])
    cases.append(["", "usage.db"])
    cases.append(["rel/dir/state", "rel/dir/usage.db"])
    cases.append(["a/..", "a/../usage.db"])
    cases.append(["a/b/.", "a/usage.db"])
    cases.append(["a/b/", "a/usage.db"])
    cases.append(["a//b", "a/usage.db"])
    cases.append(["a/./b", "a/usage.db"])
    cases.append(["./state", "./usage.db"])
    cases.append([".", "./usage.db"])
    cases.append(["a/..//", "a/..//usage.db"])
    cases.append(["a/../.", "a/.././usage.db"])
    for entry in cases:
        var setup = usage_setup(
            Optional[String](), False, UInt64(1), UInt64(2), entry[0]
        )
        assert_equal(setup.db.value(), entry[1], entry[0])
    var named = usage_setup(
        Optional[String]("/x/u.db"), False, UInt64(1), UInt64(2), "state"
    )
    assert_equal(named.db.value(), "/x/u.db")
    var off = usage_setup(
        Optional[String]("/x/u.db"), True, UInt64(1), UInt64(2), "state"
    )
    assert_false(Bool(off.db))
    assert_equal(off.profile_store_bytes, UInt64(1))
    assert_equal(off.history_retention_days, UInt64(2))


def test_sqlite_needs_its_gate_and_a_gate_alone_needs_a_store() raises:
    var files = _files()
    assert_equal(
        _refusal(_plus(["--allow-sqlite-store"]), files),
        "--allow-sqlite-store: requires --store",
    )
    assert_equal(
        _refusal_flag(_plus(["--allow-sqlite-store"]), files),
        "--allow-sqlite-store",
    )
    files.put("/p/store", "sqlite:/var/js/state.db\n")
    assert_equal(
        _refusal(_plus(["--store", "/p/store"]), files),
        "--store: " + SQLITE_GATE,
    )
    var config = _config(
        _plus(["--store", "/p/store", "--allow-sqlite-store"]), files
    )
    assert_equal(config.store.value().sqlite_path, "/var/js/state.db")
    assert_false(Bool(_config(_base(), files).store))


def test_a_store_file_that_is_missing_or_misshapen_is_refused_naming_the_flag() raises:
    var files = _files()
    assert_equal(
        _refusal(_plus(["--store", "/p/store"]), files),
        "--store: /p/store: No such file or directory (os error 2)",
    )
    files.put("/p/store", "mysql://js:pw-0123@db.example.org/js\n")
    assert_equal(
        _refusal(_plus(["--store", "/p/store"]), files), "--store: " + ONE_LINE
    )
    assert_equal(
        _refusal_flag(_plus(["--store", "/p/store"]), files), "--store"
    )
    files.put("/p/store", "sqlite:relative/state.db\n")
    var gated = _plus(["--store", "/p/store", "--allow-sqlite-store"])
    assert_equal(_refusal(gated, files), "--store: " + ONE_LINE)


def test_a_store_the_server_may_not_read_is_refused_naming_the_flag() raises:
    var files = _files()
    files.put("/p/store", "sqlite:/var/js/state.db\n")
    files.refuse("/p/store", "/p/store must be a regular file owned by the user running the server and readable only by that user (mode 0600 or 0400), not mode 0644 owned by uid 1000")
    assert_equal(
        _refusal(_plus(["--store", "/p/store", "--allow-sqlite-store"]), files),
        "--store: /p/store must be a regular file owned by the user running the"
        " server and readable only by that user (mode 0600 or 0400), not mode"
        " 0644 owned by uid 1000",
    )


def test_the_store_is_checked_before_the_listeners() raises:
    var files = _files()
    var args = _plus(["--allow-sqlite-store", "--metrics-listen", "192.0.2.1:9000"])
    assert_equal(
        _refusal(args, files), "--allow-sqlite-store: requires --store"
    )


def test_the_remaining_settings_default_as_the_flags_do() raises:
    var config = _config(_base(), _files())
    assert_equal(config.listen_flag, "--listen")
    assert_equal(String(config.listen), "127.0.0.1:7300")
    assert_false(Bool(config.agent_listen))
    assert_false(Bool(config.advertise_url))
    assert_false(Bool(config.max_lease_wall_ms))
    assert_equal(config.scheduler_id, "js")
    assert_equal(config.tick_ms, UInt64(5000))
    assert_equal(config.store_unreachable_after_ms, UInt64(60000))
    assert_equal(config.log_level.name(), "info")
    assert_equal(config.boot.name(), "initialise")
    var given = _config(
        _plus(
            [
                "--tick",
                "250ms",
                "--store-unreachable-after",
                "2m",
                "--log-level",
                "debug",
                "--listen",
                "127.0.0.1:7400",
            ]
        ),
        _files(),
    )
    assert_equal(given.tick_ms, UInt64(250))
    assert_equal(given.store_unreachable_after_ms, UInt64(120000))
    assert_equal(given.log_level.name(), "debug")
    assert_equal(String(given.listen), "127.0.0.1:7400")


def test_the_resume_boot_mode_is_carried() raises:
    var args = List[String]()
    args.append("--state-file")
    args.append("/var/js/state")
    args.append("--boot")
    args.append("resume")
    args.append("--token-file")
    args.append("/p/tok")
    args.append("--agent-pool-config")
    args.append("/p/pool.toml")
    assert_equal(_config(args, _files()).boot.name(), "resume")


def main() raises:
    test_the_token_file_is_read_and_its_line_break_is_dropped()
    test_a_token_file_the_host_refuses_is_refused_naming_the_flag()
    test_a_token_that_is_empty_or_unprintable_or_short_is_refused()
    test_a_token_of_31_bytes_is_refused_and_one_of_32_is_taken()
    test_a_missing_token_file_flag_is_refused_after_the_tls_checks()
    test_a_missing_state_file_flag_is_refused_after_the_pools()
    test_a_missing_boot_flag_is_refused_last()
    test_the_token_is_refused_before_the_missing_pool()
    test_a_client_token_needs_the_job_listener()
    test_client_tokens_add_clients_after_the_default()
    test_a_client_token_entry_that_is_not_name_equals_path_is_refused_by_position()
    test_a_client_token_name_taken_or_a_token_shared_is_refused_naming_the_other()
    test_a_client_token_file_that_is_short_or_refused_is_refused_naming_the_client()
    test_client_classes_are_given_to_named_clients_only()
    test_a_client_class_entry_that_is_not_name_equals_class_is_refused_by_position()
    test_the_client_refusals_come_before_the_pool_refusals()
    test_the_default_limits_are_the_flag_defaults()
    test_the_limit_flags_set_the_limits()
    test_the_usage_file_is_beside_the_state_file_unless_named_or_off()
    test_usage_setup_replaces_the_last_component_of_the_state_file()
    test_sqlite_needs_its_gate_and_a_gate_alone_needs_a_store()
    test_a_store_file_that_is_missing_or_misshapen_is_refused_naming_the_flag()
    test_a_store_the_server_may_not_read_is_refused_naming_the_flag()
    test_the_store_is_checked_before_the_listeners()
    test_the_remaining_settings_default_as_the_flags_do()
    test_the_resume_boot_mode_is_carried()
    print("test_from_flags_clients: PASS")
