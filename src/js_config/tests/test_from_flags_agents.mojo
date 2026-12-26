# =============================================================================
# test_from_flags_agents.mojo: a start on flags (part 3 of 3; the others are test_from_flags*.mojo):
# the pools, the placement engine's settings, the cold sizes, the curves
# and the job store setup.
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

# --- the pools ---------------------------------------------------------------


def test_a_pool_file_that_is_missing_or_is_not_toml_is_refused_naming_the_flag() raises:
    var files = _files()
    var absent = _base()
    absent[7] = "/p/absent.toml"
    assert_equal(
        _refusal(absent, files),
        "--agent-pool-config: /p/absent.toml: No such file or directory (os"
        " error 2)",
    )
    assert_equal(_refusal_flag(absent, files), "--agent-pool-config")
    files.put("/p/garbage.toml", "this = is = not toml")
    var garbage = _base()
    garbage[7] = "/p/garbage.toml"
    assert_true(
        _refusal(garbage, files).startswith(
            "--agent-pool-config: /p/garbage.toml: TOML parse error"
        )
    )
    assert_equal(_refusal_flag(garbage, files), "--agent-pool-config")


def test_a_pool_file_that_breaks_a_rule_is_refused_with_the_path_and_the_reason() raises:
    var files = _files()
    files.put(
        "/p/pool.toml",
        _pool("burst", "burst-host", "", ARCH).replace(
            "max_machines = 2", "max_machines = 262145"
        ),
    )
    assert_equal(
        _refusal(_base(), files),
        "--agent-pool-config: /p/pool.toml: max_machines must be from 1 to"
        " 262144",
    )
    files.put("/p/bad-name.toml", _pool("Bad", "burst-host", "", ARCH))
    var named = _base()
    named[7] = "/p/bad-name.toml"
    assert_equal(
        _refusal(named, files),
        "--agent-pool-config: /p/bad-name.toml: name: provider id \"Bad\" must"
        " be 1 to 63 characters of [a-z0-9._-]",
    )


def test_a_pool_the_scheduler_cannot_take_as_a_node_is_refused() raises:
    var files = _files()
    files.put("/p/pool.toml", _pool("burst", "burst-host", "", NO_ARCH))
    assert_equal(
        _refusal(_base(), files), "--agent-pool-config: " + NO_ARCH_REFUSED
    )


def test_later_pools_are_checked_against_the_first() raises:
    var files = _files()
    files.put("/p/mac.toml", _pool("mac", "mac-host", "", "arch = \"arm64\"\n"))
    var args = _base()
    args.append("--agent-pool-config")
    args.append("/p/mac.toml")
    var config = _config(args, files)
    assert_equal(len(config.agents.more), 1)
    assert_equal(String(config.agents.more[0].name), "mac")
    assert_equal(String(config.agents.pool.name), "burst")

    files.put("/p/same-name.toml", _pool("burst", "mac-host", "", ARCH))
    var same = _base()
    same.append("--agent-pool-config")
    same.append("/p/same-name.toml")
    assert_equal(
        _refusal(same, files),
        "--agent-pool-config /p/same-name.toml: name: also the name of an"
        " earlier pool",
    )
    assert_equal(_refusal_flag(same, files), "--config")

    files.put(
        "/p/half.toml",
        _pool("half", "mac-host", "memory_schedulable_percent = 50\n", ARCH),
    )
    var half = _base()
    half.append("--agent-pool-config")
    half.append("/p/half.toml")
    assert_equal(
        _refusal(half, files),
        "--agent-pool-config /p/half.toml: memory_schedulable_percent must be"
        " the first pool's (100): the placement engine books one share of"
        " every host's memory",
    )

    files.put("/p/whole.toml", _pool("whole", "whole-node", "", ARCH))
    var whole = _base()
    whole.append("--agent-pool-config")
    whole.append("/p/whole.toml")
    assert_equal(
        _refusal(whole, files),
        "--agent-pool-config /p/whole.toml: whole-node settings are the first"
        " pool's alone: give this pool a class that is not whole-node, and no"
        " whole-node keys",
    )

    files.put("/p/bare.toml", _pool("burst", "mac-host", "", NO_ARCH))
    var bare = _base()
    bare.append("--agent-pool-config")
    bare.append("/p/bare.toml")
    assert_equal(
        _refusal(bare, files),
        "--agent-pool-config /p/bare.toml: " + NO_ARCH_REFUSED,
    )


def test_a_later_pool_file_that_is_missing_is_refused_naming_it() raises:
    var args = _base()
    args.append("--agent-pool-config")
    args.append("/p/later.toml")
    assert_equal(
        _refusal(args, _files()),
        "--agent-pool-config: /p/later.toml: No such file or directory (os"
        " error 2)",
    )
    assert_equal(_refusal_flag(args, _files()), "--agent-pool-config")


def test_a_later_pool_join_token_file_leaves_its_own_line() raises:
    var files = _files()
    files.put(
        "/p/mac.toml",
        _pool(
            "mac",
            "mac-host",
            "join_token_file = \"/nowhere\"\n",
            "arch = \"arm64\"\n",
        ),
    )
    var args = _base()
    args.append("--agent-pool-config")
    args.append("/p/mac.toml")
    assert_equal(
        _warnings(_config(args, files)),
        _ignored("/p/mac.toml: join_token_file"),
    )


# --- the placement engine's settings ----------------------------------------


def test_the_load_settings_are_the_flags_or_the_engines_defaults() raises:
    var plain = _config(_base(), _files())
    assert_equal(String(plain.agents.load.cpu_slack), "1.1")
    assert_equal(String(plain.agents.load.pack_limit), "0.5")
    assert_false(Bool(plain.agents.load.score_balance))
    assert_false(Bool(plain.agents.load.score_slack_tolerance_ppm))
    assert_false(Bool(plain.agents.load.key_share_percent))
    var given = _config(
        _plus(
            [
                "--cpu-slack",
                "1.5",
                "--pack-limit",
                "0.8",
                "--score-balance",
                "3",
                "--score-slack-tolerance-ppm",
                "250000",
                "--key-share-percent",
                "40",
            ]
        ),
        _files(),
    )
    assert_equal(String(given.agents.load.cpu_slack), "1.5")
    assert_equal(String(given.agents.load.pack_limit), "0.8")
    assert_equal(given.agents.load.score_balance.value(), UInt32(3))
    assert_equal(
        given.agents.load.score_slack_tolerance_ppm.value(), UInt32(250000)
    )
    assert_equal(given.agents.load.key_share_percent.value(), UInt32(40))


def test_the_cold_sizes_default_and_follow_their_flags() raises:
    var plain = _config(_base(), _files())
    assert_equal(plain.agents.cold.cpu_millis, UInt64(22000))
    assert_equal(plain.agents.cold.memory_bytes, UInt64(4294967296))
    assert_equal(len(plain.agents.cold_memory_on), 0)
    assert_equal(len(plain.agents.cold_cpu_on), 0)
    var given = _config(
        _plus(
            [
                "--cold-cpu-millis",
                "1000",
                "--cold-memory-bytes",
                "2147483648",
                "--cold-memory-bytes-on",
                "macos=3221225472",
                "--cold-memory-bytes-on",
                "linux=2147483648",
                "--cold-cpu-millis-on",
                "macos=500",
            ]
        ),
        _files(),
    )
    assert_equal(given.agents.cold.cpu_millis, UInt64(1000))
    assert_equal(given.agents.cold.memory_bytes, UInt64(2147483648))
    assert_equal(len(given.agents.cold_memory_on), 2)
    assert_equal(given.agents.cold_memory_on[0].os, "linux")
    assert_equal(given.agents.cold_memory_on[0].value, UInt64(2147483648))
    assert_equal(given.agents.cold_memory_on[1].os, "macos")
    assert_equal(given.agents.cold_memory_on[1].value, UInt64(3221225472))
    assert_equal(len(given.agents.cold_cpu_on), 1)
    assert_equal(given.agents.cold_cpu_on[0].os, "macos")
    assert_equal(given.agents.cold_cpu_on[0].value, UInt64(500))


def test_an_operating_system_given_twice_is_refused_naming_the_flag() raises:
    var files = _files()
    var memory = _plus(
        [
            "--cold-memory-bytes-on",
            "macos=2147483648",
            "--cold-memory-bytes-on",
            "macos=3221225472",
        ]
    )
    assert_equal(
        _refusal(memory, files),
        "--cold-memory-bytes-on: macos is given twice",
    )
    assert_equal(_refusal_flag(memory, files), "--cold-memory-bytes-on")
    var cpu = _plus(
        ["--cold-cpu-millis-on", "macos=500", "--cold-cpu-millis-on", "macos=600"]
    )
    assert_equal(
        _refusal(cpu, files), "--cold-cpu-millis-on: macos is given twice"
    )
    var both = _plus(
        [
            "--cold-cpu-millis-on",
            "macos=500",
            "--cold-cpu-millis-on",
            "macos=600",
            "--cold-memory-bytes-on",
            "macos=2147483648",
            "--cold-memory-bytes-on",
            "macos=3221225472",
        ]
    )
    assert_equal(
        _refusal(both, files), "--cold-memory-bytes-on: macos is given twice"
    )


def test_curve_modes_default_and_follow_their_flags() raises:
    var plain = _config(_base(), _files())
    assert_equal(plain.agents.curves.mode.name(), "off")
    assert_equal(plain.agents.curves.kinds.name(), "on")
    assert_equal(len(plain.agents.curves.hosts), 0)
    assert_false(Bool(plain.agents.curves.memory_hosts))
    var given = _config(
        _plus(
            [
                "--placement-curves",
                "shadow",
                "--placement-kind-curves",
                "off",
                "--curve-hosts",
                "h-2,h-1",
                "--memory-curve-hosts",
                "h-1",
            ]
        ),
        _files(),
    )
    assert_equal(given.agents.curves.mode.name(), "shadow")
    assert_equal(given.agents.curves.kinds.name(), "off")
    assert_equal(joined(given.agents.curves.hosts, ","), "h-1,h-2")
    assert_equal(
        joined(given.agents.curves.memory_hosts.value(), ","), "h-1"
    )


def test_the_curve_host_lists_are_refused_naming_the_flag() raises:
    var files = _files()
    var twice = _plus(["--curve-hosts", "h-1,h-1"])
    assert_equal(
        _refusal(twice, files), "--curve-hosts: names \"h-1\" twice"
    )
    assert_equal(_refusal_flag(twice, files), "--curve-hosts")
    assert_equal(
        _refusal(_plus(["--memory-curve-hosts", "h-1,h-1"]), files),
        "--memory-curve-hosts: names \"h-1\" twice",
    )
    assert_equal(
        _refusal(_plus(["--curve-hosts", "a,"]), files),
        "--curve-hosts: holds an empty name",
    )
    assert_equal(
        _refusal(_plus(["--curve-hosts", "a,Host"]), files),
        "--curve-hosts: host id \"Host\" must be 1 to 63 characters of"
        " [a-z0-9._-]",
    )
    assert_equal(
        _refusal(
            _plus(
                [
                    "--curve-hosts",
                    "h-1",
                    "--memory-curve-hosts",
                    "h-3,h-2,h-1",
                ]
            ),
            files,
        ),
        "--memory-curve-hosts: names \"h-2\", which --curve-hosts does not name",
    )


def test_the_pools_are_read_before_the_cold_sizes_and_those_before_the_curves() raises:
    var files = _files()
    files.put("/p/pool.toml", _pool("burst", "burst-host", "", NO_ARCH))
    var args = _plus(
        [
            "--cold-memory-bytes-on",
            "macos=2147483648",
            "--cold-memory-bytes-on",
            "macos=3221225472",
        ]
    )
    assert_equal(_refusal(args, files), "--agent-pool-config: " + NO_ARCH_REFUSED)
    var cold_and_curves = _plus(
        [
            "--cold-cpu-millis-on",
            "macos=500",
            "--cold-cpu-millis-on",
            "macos=600",
            "--curve-hosts",
            "h-1,h-1",
        ]
    )
    assert_equal(
        _refusal(cold_and_curves, _files()),
        "--cold-cpu-millis-on: macos is given twice",
    )


def test_the_backfill_setting_defaults_and_follows_its_flags() raises:
    var plain = _config(_base(), _files())
    assert_true(plain.agents.backfill.bounds_enforced)
    assert_equal(plain.agents.backfill.margin_ms, UInt64(60000))
    assert_equal(plain.agents.backfill.max_job_wall_ms, UInt64(2592000000))
    assert_equal(plain.max_job_wall_ms, UInt64(2592000000))
    var given = _config(
        _plus(
            [
                "--backfill-bounds-enforced",
                "false",
                "--backfill-margin",
                "5s",
                "--max-job-wall",
                "1h",
            ]
        ),
        _files(),
    )
    assert_false(given.agents.backfill.bounds_enforced)
    assert_equal(given.agents.backfill.margin_ms, UInt64(5000))
    assert_equal(given.agents.backfill.max_job_wall_ms, UInt64(3600000))
    assert_equal(given.max_job_wall_ms, UInt64(3600000))


def test_the_job_limits_and_dispatch_times_are_the_defaults_on_flags() raises:
    var config = _config(_plus(["--max-job-wall", "1h"]), _files())
    var limits = config.agents.job_limits.copy()
    assert_equal(limits.max_queue_wait_ms, UInt64(3600000))
    assert_equal(limits.start_timeout_ms, UInt64(900000))
    assert_equal(limits.capacity_requeues, UInt64(8))
    assert_equal(limits.capacity_refusal_bar_ms, UInt64(60000))
    assert_equal(limits.silence_limit_ms, UInt64(1800000))
    # The orphan window is the default ceiling, not `--max-job-wall`.
    assert_equal(limits.orphan_after_ms, UInt64(2592000000))
    assert_equal(config.agents.dispatch.lease_secs, UInt64(10))
    assert_equal(config.agents.dispatch.recheck_ms, UInt64(500))
    assert_equal(config.agents.dispatch.hold_ms, UInt64(5000))
    assert_equal(JobLimits.default().start_timeout_ms, UInt64(900000))
    assert_equal(DispatchTimes.default().hold_ms, UInt64(5000))


# --- the job service ----------------------------------------------------------


def test_the_job_store_is_set_up_only_with_the_job_listener() raises:
    var plain = _config(_base(), _files())
    assert_false(Bool(plain.agents.jobs))
    assert_false(Bool(plain.job_listen))
    assert_equal(plain.job_retention_ms, UInt64(604800000))
    assert_equal(plain.job_feed_retention, UInt64(100000))
    assert_equal(plain.job_allocation_retention_ms, UInt64(1209600000))
    var on = _config(_plus(["--job-listen", "127.0.0.1:7302"]), _files())
    assert_equal(String(on.job_listen.value()), "127.0.0.1:7302")
    assert_equal(on.agents.jobs.value().flag, "--job-listen")
    assert_equal(on.agents.jobs.value().retention_ms, UInt64(604800000))
    assert_equal(on.agents.jobs.value().feed_retention, UInt64(100000))
    assert_equal(
        on.agents.jobs.value().allocation_retention_ms, UInt64(1209600000)
    )
    var given = _config(
        _plus(
            [
                "--job-listen",
                "127.0.0.1:7302",
                "--job-retention",
                "36h",
                "--job-feed-retention",
                "500",
                "--job-allocation-retention",
                "3d",
            ]
        ),
        _files(),
    )
    assert_equal(given.job_retention_ms, UInt64(129600000))
    assert_equal(given.job_feed_retention, UInt64(500))
    assert_equal(given.job_allocation_retention_ms, UInt64(259200000))
    assert_equal(given.agents.jobs.value().retention_ms, UInt64(129600000))
    assert_equal(given.agents.jobs.value().feed_retention, UInt64(500))
    assert_equal(
        given.agents.jobs.value().allocation_retention_ms, UInt64(259200000)
    )


def main() raises:
    test_a_pool_file_that_is_missing_or_is_not_toml_is_refused_naming_the_flag()
    test_a_pool_file_that_breaks_a_rule_is_refused_with_the_path_and_the_reason()
    test_a_pool_the_scheduler_cannot_take_as_a_node_is_refused()
    test_later_pools_are_checked_against_the_first()
    test_a_later_pool_file_that_is_missing_is_refused_naming_it()
    test_a_later_pool_join_token_file_leaves_its_own_line()
    test_the_load_settings_are_the_flags_or_the_engines_defaults()
    test_the_cold_sizes_default_and_follow_their_flags()
    test_an_operating_system_given_twice_is_refused_naming_the_flag()
    test_curve_modes_default_and_follow_their_flags()
    test_the_curve_host_lists_are_refused_naming_the_flag()
    test_the_pools_are_read_before_the_cold_sizes_and_those_before_the_curves()
    test_the_backfill_setting_defaults_and_follows_its_flags()
    test_the_job_limits_and_dispatch_times_are_the_defaults_on_flags()
    test_the_job_store_is_set_up_only_with_the_job_listener()
    print("test_from_flags_agents: PASS")
