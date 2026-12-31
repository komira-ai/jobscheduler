# =============================================================================
# test_from_flags.mojo: a start on flags (part 1 of 3; the others are test_from_flags*.mojo):
# a flag beside `--config`, the removed flags, the registration flags, the
# warnings, TLS and the listeners.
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

# --- beside --config ---------------------------------------------------------


def test_a_flag_beside_config_is_refused_naming_the_key_that_takes_its_place() raises:
    var cases = List[List[String]]()
    cases.append(["--token-file", "/p/tok"])
    cases.append(["--agent-pool-config", "/p/pool.toml"])
    cases.append(["--agent-token-file", "/p/agent"])
    cases.append(["--require-host-credential"])
    cases.append(["--client-token", "ci=/p/ci"])
    cases.append(["--client-class", "ci=release"])
    cases.append(["--job-listen", "127.0.0.1:7302"])
    cases.append(["--allow-sqlite-store"])
    cases.append(["--agent-hello-burst", "5"])
    var wanted = List[String]()
    wanted.append(
        "--token-file: not allowed with --config; set server.client_token_file"
    )
    wanted.append(
        "--agent-pool-config: not allowed with --config; add a [[pool]] with"
        " an elastic provider"
    )
    wanted.append(
        "--agent-token-file: not allowed with --config; drop it, as it does"
        " nothing: agents are admitted by host certificate only"
    )
    wanted.append(
        "--require-host-credential: not allowed with --config; drop it, as it"
        " does nothing: agents are admitted by host certificate only"
    )
    wanted.append(
        "--client-token: not allowed with --config; add a [[client]] table"
    )
    wanted.append(
        "--client-class: not allowed with --config; set the class key of its"
        " [[client]] table"
    )
    wanted.append("--job-listen: not allowed with --config; set server.job_listen")
    wanted.append(
        "--allow-sqlite-store: not allowed with --config; set"
        " server.allow_sqlite_store"
    )
    wanted.append(
        "--agent-hello-burst: not allowed with --config; set"
        " server.agent_hello_burst"
    )
    for i in range(len(cases)):
        var args = List[String]()
        args.append("--config")
        args.append("/p/js.toml")
        for a in cases[i]:
            args.append(a.copy())
        assert_equal(_before_config(args), wanted[i])


def test_beside_config_is_the_refusal_of_a_flag_with_the_config_flag() raises:
    var refused = beside_config(String("--client-token"))
    assert_equal(refused.flag, "--config")
    assert_equal(
        String(refused),
        "--client-token: not allowed with --config; add a [[client]] table",
    )
    assert_equal(
        String(beside_config(String("--tick"))),
        "--tick: not allowed with --config; set server.tick",
    )


def test_the_first_flag_typed_beside_config_is_the_one_named() raises:
    var typed = List[String]()
    typed.append("--tick")
    typed.append("1s")
    typed.append("--listen")
    typed.append("127.0.0.1:7301")
    typed.append("--config")
    typed.append("/p/js.toml")
    assert_equal(
        _before_config(typed),
        "--tick: not allowed with --config; set server.tick",
    )
    var config_first = List[String]()
    config_first.append("--listen")
    config_first.append("127.0.0.1:7301")
    config_first.append("--config")
    config_first.append("/p/js.toml")
    assert_equal(
        _before_config(config_first),
        "--listen: not allowed with --config; set server.listen",
    )


def test_a_flag_given_its_default_value_beside_config_is_still_refused() raises:
    var args = List[String]()
    args.append("--config")
    args.append("/p/js.toml")
    args.append("--listen")
    args.append("127.0.0.1:7300")
    assert_equal(
        _before_config(args),
        "--listen: not allowed with --config; set server.listen",
    )


def test_config_alone_passes_the_checks_before_the_file_is_read() raises:
    var args = List[String]()
    args.append("--config")
    args.append("/p/js.toml")
    assert_equal(_before_config(args), "accepted")


# --- the removed flags -------------------------------------------------------


def test_the_removed_pool_config_flag_is_refused_whatever_its_value() raises:
    var files = _files()
    var with_hosts = _plus(["--pool-config", "/p/hosts.toml"])
    assert_equal(_refusal(with_hosts, files), POOL_CONFIG_REFUSED)
    assert_equal(_refusal_flag(with_hosts, files), "--pool-config")
    assert_equal(
        _refusal(_plus_no_pool(["--pool-config", "/p/hosts.toml"]), files),
        POOL_CONFIG_REFUSED,
    )
    assert_equal(
        _refusal(_plus(["--pool-config", "/no/such/file"]), files),
        POOL_CONFIG_REFUSED,
    )
    assert_equal(String(POOL_CONFIG_REFUSED).find("hosts.toml").or_else(-1), -1)


def test_the_removed_pool_config_flag_is_refused_beside_config() raises:
    var args = List[String]()
    args.append("--config")
    args.append("/p/js.toml")
    args.append("--pool-config")
    args.append("/p/hosts.toml")
    assert_equal(_before_config(args), POOL_CONFIG_REFUSED)


def test_the_removed_curve_wait_bound_is_refused_whatever_its_value() raises:
    var files = _files()
    for value in ["30", "0", "soon"]:
        var args = _plus(["--curve-max-wait-seconds", String(value)])
        assert_equal(_refusal(args, files), WAIT_BOUND_REFUSED)
        assert_equal(_refusal_flag(args, files), "--curve-max-wait-seconds")
    var beside = List[String]()
    beside.append("--config")
    beside.append("/p/js.toml")
    beside.append("--curve-max-wait-seconds")
    beside.append("30")
    assert_equal(_before_config(beside), WAIT_BOUND_REFUSED)


def test_pool_config_is_refused_before_the_curve_wait_bound() raises:
    var args = _plus(
        ["--curve-max-wait-seconds", "30", "--pool-config", "/p/hosts.toml"]
    )
    assert_equal(_refusal(args, _files()), POOL_CONFIG_REFUSED)


# --- agent registration is turned on by the pool file -----------------------


def test_each_registration_flag_is_refused_without_the_agent_pool() raises:
    var flags = List[String]()
    var values = List[String]()
    flags.append("--agent-hello-burst")
    values.append("5")
    flags.append("--agent-hello-interval")
    values.append("5s")
    flags.append("--require-host-credential")
    values.append("")
    flags.append("--placement")
    values.append("js-sched")
    flags.append("--estimate-feed")
    values.append("")
    flags.append("--cpu-slack")
    values.append("1.5")
    flags.append("--pack-limit")
    values.append("0.5")
    flags.append("--backfill-bounds-enforced")
    values.append("true")
    flags.append("--backfill-margin")
    values.append("5s")
    flags.append("--score-balance")
    values.append("1")
    flags.append("--score-slack-tolerance-ppm")
    values.append("5")
    flags.append("--key-share-percent")
    values.append("5")
    flags.append("--placement-curves")
    values.append("on")
    flags.append("--placement-kind-curves")
    values.append("off")
    flags.append("--curve-hosts")
    values.append("h-1")
    flags.append("--memory-curve-hosts")
    values.append("h-1")
    flags.append("--cold-cpu-millis")
    values.append("1000")
    flags.append("--cold-memory-bytes")
    values.append("2147483648")
    flags.append("--cold-memory-bytes-on")
    values.append("macos=2147483648")
    flags.append("--cold-cpu-millis-on")
    values.append("macos=1000")
    flags.append("--job-listen")
    values.append("127.0.0.1:7302")
    assert_equal(len(flags), len(NEED_AGENT_POOL()))
    var files = _files()
    for i in range(len(flags)):
        assert_true(contains_word(NEED_AGENT_POOL(), flags[i]), flags[i])
        var extra = List[String]()
        extra.append(flags[i].copy())
        if values[i].byte_length() > 0:
            extra.append(values[i].copy())
        assert_equal(
            _refusal(_plus_no_pool(extra), files),
            flags[i] + ": requires --agent-pool-config",
        )
        assert_equal(_refusal(_plus(extra), files), "accepted")


def test_the_stray_registration_flag_named_is_the_first_one_typed() raises:
    var files = _files()
    assert_equal(
        _refusal(
            _plus_no_pool(["--cpu-slack", "1.5", "--agent-hello-burst", "5"]),
            files,
        ),
        "--cpu-slack: requires --agent-pool-config",
    )
    assert_equal(
        _refusal(
            _plus_no_pool(["--agent-hello-burst", "5", "--cpu-slack", "1.5"]),
            files,
        ),
        "--agent-hello-burst: requires --agent-pool-config",
    )


def test_a_start_without_the_agent_pool_names_the_pool_flag() raises:
    var files = _files()
    assert_equal(
        _refusal(_without_pool(), files),
        "--agent-pool-config: required: a server serves the hosts that run"
        " js-agent and register",
    )
    assert_equal(_refusal_flag(_without_pool(), files), "--agent-pool-config")
    assert_equal(_refusal(_base(), files), "accepted")


def test_the_hello_limit_flags_set_the_hello_limit() raises:
    var files = _files()
    var plain = _config(_base(), files)
    assert_equal(plain.agents.hello_limit.burst, UInt32(60))
    assert_equal(plain.agents.hello_limit.interval_ms, UInt64(1000))
    var set = _config(
        _plus(["--agent-hello-burst", "5", "--agent-hello-interval", "250ms"]),
        files,
    )
    assert_equal(set.agents.hello_limit.burst, UInt32(5))
    assert_equal(set.agents.hello_limit.interval_ms, UInt64(250))


# --- warnings ---------------------------------------------------------------


def test_placement_js_sched_is_accepted_with_a_warning_and_changes_nothing() raises:
    var files = _files()
    var plain = _config(_base(), files)
    assert_equal(_warnings(plain), "")
    var named = _config(_plus(["--placement", "js-sched"]), files)
    assert_equal(
        _warnings(named),
        "--placement is deprecated and does nothing: js-sched is the only"
        " placement (drop the flag)",
    )
    assert_equal(
        String(named.agents.load.cpu_slack), String(plain.agents.load.cpu_slack)
    )


def test_placement_registry_is_refused_naming_the_flag_to_drop() raises:
    var files = _files()
    var text = "--placement: the registry placement mode was removed; js-sched is the only placement (drop the flag)"
    assert_equal(_refusal(_plus(["--placement", "registry"]), files), text)
    # `flag()` of a refusal made with `at` is `--config`, as in Rust.
    assert_equal(
        _refusal_flag(_plus(["--placement", "registry"]), files), "--config"
    )
    assert_equal(
        _refusal(_plus_no_pool(["--placement", "registry"]), files),
        "--placement: requires --agent-pool-config",
    )
    assert_equal(
        _refusal(_plus_no_pool(["--placement", "js-sched"]), files),
        "--placement: requires --agent-pool-config",
    )


def test_registry_is_refused_before_the_pool_is_read() raises:
    var files = _files()
    files.put("/p/pool.toml", _pool("burst", "burst-host", "", NO_ARCH))
    assert_equal(
        _refusal(_plus(["--placement", "registry"]), files),
        "--placement: the registry placement mode was removed; js-sched is the"
        " only placement (drop the flag)",
    )


def test_the_retired_flags_leave_a_warning_and_their_files_are_not_read() raises:
    var files = _files()
    var agent = _config(_plus(["--agent-token-file", "/nowhere/agent"]), files)
    assert_equal(_warnings(agent), _ignored("--agent-token-file"))
    var credential = _config(_plus(["--require-host-credential"]), files)
    assert_equal(_warnings(credential), _ignored("--require-host-credential"))


def test_estimate_feed_leaves_a_deprecation_warning() raises:
    var config = _config(_plus(["--estimate-feed"]), _files())
    assert_equal(
        _warnings(config),
        "--estimate-feed is deprecated and does nothing: no lease is costed by"
        " an estimate any more (drop the flag)",
    )


def test_warnings_come_in_the_order_the_checks_run() raises:
    var files = _files()
    files.put(
        "/p/pool.toml",
        _pool(
            "burst",
            "burst-host",
            "join_token_file = \"/nowhere/at/all\"\n",
            ARCH,
        ),
    )
    var args = _plus(
        [
            "--listen",
            "192.0.2.7:7300",
            "--tls-cert",
            "/p/cert",
            "--tls-key",
            "/p/key",
            "--estimate-feed",
            "--require-host-credential",
            "--agent-token-file",
            "/nowhere/agent",
            "--placement",
            "js-sched",
        ]
    )
    var config = _config(args, files)
    var wanted = List[String]()
    wanted.append(
        "--placement is deprecated and does nothing: js-sched is the only"
        " placement (drop the flag)"
    )
    wanted.append(_ignored("--agent-token-file"))
    wanted.append(_ignored("--require-host-credential"))
    wanted.append(
        "--estimate-feed is deprecated and does nothing: no lease is costed by"
        " an estimate any more (drop the flag)"
    )
    wanted.append(_ignored("/p/pool.toml: join_token_file"))
    wanted.append(
        "server: warning: /v1/pools and /status are not served: --listen"
        " 192.0.2.7:7300 is not a private address"
    )
    assert_equal(_warnings(config), joined(wanted, "\n"))
    assert_false(config.serves_status)


def test_a_private_listen_address_serves_the_status_routes() raises:
    var config = _config(_base(), _files())
    assert_true(config.serves_status)
    assert_equal(_warnings(config), "")
    assert_equal(config.listen_flag, "--listen")
    for addr in ["10.1.2.3:7300", "100.64.0.1:7300", "169.254.1.1:7300"]:
        var args = _plus(["--listen", String(addr), "--tls-cert", "/c"])
        args.append("--tls-key")
        args.append("/k")
        assert_true(_config(args, _files()).serves_status)


def test_a_pool_file_naming_join_token_file_leaves_one_line_and_is_not_read() raises:
    var files = _files()
    var plain = _config(_base(), files)
    assert_equal(_warnings(plain), "")
    files.put(
        "/p/pool.toml",
        _pool(
            "burst",
            "burst-host",
            "join_token_file = \"/nowhere/at/all\"\n",
            ARCH,
        ),
    )
    var named = _config(_base(), files)
    assert_equal(
        _warnings(named), _ignored("/p/pool.toml: join_token_file")
    )
    assert_equal(
        String(named.agents.pool.name), String(plain.agents.pool.name)
    )


# --- TLS and listeners -------------------------------------------------------


def test_a_certificate_needs_its_key_and_a_key_its_certificate() raises:
    var files = _files()
    assert_equal(
        _refusal(_plus(["--tls-cert", "/p/cert"]), files),
        "--tls-key: required with --tls-cert",
    )
    assert_equal(
        _refusal_flag(_plus(["--tls-cert", "/p/cert"]), files), "--tls-key"
    )
    assert_equal(
        _refusal(_plus(["--tls-key", "/p/key"]), files),
        "--tls-cert: required with --tls-key",
    )
    var config = _config(_plus(["--tls-cert", "/p/cert", "--tls-key", "/p/key"]), files)
    assert_true(Bool(config.tls))
    assert_equal(config.tls.value().cert, "/p/cert")
    assert_equal(config.tls.value().key, "/p/key")
    assert_false(Bool(_config(_base(), files).tls))


def test_a_listen_address_off_the_loopback_needs_tls() raises:
    var files = _files()
    for wide in ["0.0.0.0:7300", "192.0.2.7:7300", "[::]:7300"]:
        assert_equal(
            _refusal(_plus(["--listen", String(wide)]), files),
            "--listen: " + String(wide) + NOT_LOOPBACK,
        )
        assert_equal(
            _refusal_flag(_plus(["--listen", String(wide)]), files), "--listen"
        )
        var with_tls = _plus(["--listen", String(wide)])
        with_tls.append("--tls-cert")
        with_tls.append("/p/cert")
        with_tls.append("--tls-key")
        with_tls.append("/p/key")
        assert_equal(_refusal(with_tls, files), "accepted")
    for loopback in ["127.0.0.1:7300", "[::1]:7300", "127.9.9.9:1"]:
        assert_equal(
            _refusal(_plus(["--listen", String(loopback)]), files), "accepted"
        )


def test_a_job_listen_address_off_the_loopback_needs_tls() raises:
    var files = _files()
    for wide in ["0.0.0.0:7302", "192.0.2.1:7302", "[::]:7302"]:
        assert_equal(
            _refusal(_plus(["--job-listen", String(wide)]), files),
            "--job-listen: " + String(wide) + NOT_LOOPBACK,
        )
        assert_equal(
            _refusal_flag(_plus(["--job-listen", String(wide)]), files),
            "--job-listen",
        )
    for loopback in ["127.0.0.1:7302", "[::1]:7302", "127.9.9.9:1"]:
        assert_equal(
            _refusal(_plus(["--job-listen", String(loopback)]), files),
            "accepted",
        )


def test_listen_is_checked_before_job_listen_and_the_tls_pair_before_both() raises:
    var files = _files()
    assert_equal(
        _refusal(
            _plus(["--listen", "192.0.2.7:7300", "--job-listen", "0.0.0.0:7302"]),
            files,
        ),
        "--listen: 192.0.2.7:7300" + NOT_LOOPBACK,
    )
    assert_equal(
        _refusal(
            _plus(["--listen", "192.0.2.7:7300", "--tls-cert", "/p/cert"]),
            files,
        ),
        "--tls-key: required with --tls-cert",
    )


def test_an_agent_client_ca_needs_tls() raises:
    var files = _files()
    assert_equal(
        _refusal(_plus(["--agent-client-ca", "/p/ca"]), files),
        "--agent-client-ca: requires --tls-cert and --tls-key: a certificate is"
        " asked for over TLS only",
    )
    assert_equal(
        _refusal_flag(_plus(["--agent-client-ca", "/p/ca"]), files),
        "--agent-client-ca",
    )
    var with_tls = _plus(["--agent-client-ca", "/p/ca"])
    with_tls.append("--tls-cert")
    with_tls.append("/p/cert")
    with_tls.append("--tls-key")
    with_tls.append("/p/key")
    var config = _config(with_tls, files)
    assert_equal(config.agent_client_ca.value(), "/p/ca")
    assert_false(Bool(_config(_base(), files).agent_client_ca))


def test_the_ca_check_comes_before_the_token_is_read() raises:
    var files = _files()
    files.refuse("/p/tok", MODE_REASON)
    assert_equal(
        _refusal(_plus(["--agent-client-ca", "/p/ca"]), files),
        "--agent-client-ca: requires --tls-cert and --tls-key: a certificate is"
        " asked for over TLS only",
    )


def test_the_metrics_listener_must_be_private() raises:
    var files = _files()
    assert_equal(
        _refusal(_plus(["--metrics-listen", "192.0.2.1:9000"]), files),
        "--metrics-listen: 192.0.2.1:9000 is not a private address: the"
        " metrics take no token, so they are served on a private address only",
    )
    assert_equal(
        _refusal_flag(_plus(["--metrics-listen", "192.0.2.1:9000"]), files),
        "--metrics-listen",
    )
    var config = _config(_plus(["--metrics-listen", "10.0.0.1:9000"]), files)
    assert_equal(String(config.metrics_listen.value()), "10.0.0.1:9000")
    assert_false(Bool(_config(_base(), files).metrics_listen))


def test_the_readiness_listener_must_be_loopback() raises:
    var files = _files()
    assert_equal(
        _refusal(_plus(["--ready-listen", "10.0.0.1:9000"]), files),
        "--ready-listen: 10.0.0.1:9000 is not a loopback address: the"
        " readiness route takes no token, so it is served on a loopback"
        " address only",
    )
    var config = _config(_plus(["--ready-listen", "127.0.0.1:0"]), files)
    assert_equal(String(config.ready_listen.value()), "127.0.0.1:0")
    assert_false(Bool(_config(_base(), files).ready_listen))


def test_a_bad_metrics_listener_is_refused_before_a_missing_boot() raises:
    var files = _files()
    var flags = _flags(_plus(["--metrics-listen", "192.0.2.1:9000"]))
    flags.boot = Optional[BootMode]()
    assert_equal(_flag_of(flags, files), "--metrics-listen")


def main() raises:
    test_a_flag_beside_config_is_refused_naming_the_key_that_takes_its_place()
    test_beside_config_is_the_refusal_of_a_flag_with_the_config_flag()
    test_the_first_flag_typed_beside_config_is_the_one_named()
    test_a_flag_given_its_default_value_beside_config_is_still_refused()
    test_config_alone_passes_the_checks_before_the_file_is_read()
    test_the_removed_pool_config_flag_is_refused_whatever_its_value()
    test_the_removed_pool_config_flag_is_refused_beside_config()
    test_the_removed_curve_wait_bound_is_refused_whatever_its_value()
    test_pool_config_is_refused_before_the_curve_wait_bound()
    test_each_registration_flag_is_refused_without_the_agent_pool()
    test_the_stray_registration_flag_named_is_the_first_one_typed()
    test_a_start_without_the_agent_pool_names_the_pool_flag()
    test_the_hello_limit_flags_set_the_hello_limit()
    test_placement_js_sched_is_accepted_with_a_warning_and_changes_nothing()
    test_placement_registry_is_refused_naming_the_flag_to_drop()
    test_registry_is_refused_before_the_pool_is_read()
    test_the_retired_flags_leave_a_warning_and_their_files_are_not_read()
    test_estimate_feed_leaves_a_deprecation_warning()
    test_warnings_come_in_the_order_the_checks_run()
    test_a_private_listen_address_serves_the_status_routes()
    test_a_pool_file_naming_join_token_file_leaves_one_line_and_is_not_read()
    test_a_certificate_needs_its_key_and_a_key_its_certificate()
    test_a_listen_address_off_the_loopback_needs_tls()
    test_a_job_listen_address_off_the_loopback_needs_tls()
    test_listen_is_checked_before_job_listen_and_the_tls_pair_before_both()
    test_an_agent_client_ca_needs_tls()
    test_the_ca_check_comes_before_the_token_is_read()
    test_the_metrics_listener_must_be_private()
    test_the_readiness_listener_must_be_loopback()
    test_a_bad_metrics_listener_is_refused_before_a_missing_boot()
    print("test_from_flags: PASS")
