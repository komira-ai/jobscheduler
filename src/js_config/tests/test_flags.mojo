# =============================================================================
# test_flags.mojo: `read_flags`, the typed values of the command line, and
# every refusal a flag's parser or range makes of its text, as clap writes it
# (`error: invalid value '<text>' for '<flag> <NAME>': <reason>`).
#
# Ported from crates/js-lease-server: `the_default_limits_are_the_flag_defaults`
# (src/config/tests.rs); `the_flags_are_carried_as_given_and_absent_they_are_none`
# and `values_outside_the_ranges_and_flags_without_a_pool_are_refused`
# (tests/server/tunings.rs), `values_outside_the_ranges_or_not_whole_numbers_are_refused`
# (src/config/tunings_tests.rs); `max_job_wall_*`, `job_retention_*` and
# `job_feed_retention_*` (src/config/job_wall.rs, retention.rs,
# feed_retention.rs: the flag refuses what the parser refuses, naming the flag,
# status 2); the cold flags' cases (src/sched/cold_tests.rs); the placement
# flag (tests/server/placement.rs); the conflict of `--estimate-feed` with
# `--usage-off` (tests/server/estimate_feed.rs); the log level (src/config/
# log_level.rs); the curve flags (src/config/placement_curves.rs) and the
# cpu slack and pack limit flags. Added: the end of every range and the value
# one past it, every duration flag, every default, the required flags.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.cli import PROGRAM
from js_config.config import Limits
from js_config.flags import ServerFlags, read_flags
from js_config.numbers import placement_given
from js_config.text import joined

comptime VERSION = "0.1.0"
comptime MORE = "\n\nFor more information, try '--help'.\n"
comptime USAGE = "\n\nUsage: js-lease-server [OPTIONS]"
comptime DURATION = "is not a positive duration such as 600, 600s, 250ms, 10m or 1h"
comptime RETENTION = "must be a duration of at least one minute, such as 7d, 36h or 90m"
comptime WALL = "must be a duration of at least one second, such as 30d, 12h or 90m"
comptime FEED = "must be a whole number of feed changes to keep, at least 1, such as 100000"
comptime U32_MAX = "4294967295"
comptime U64_MAX = "18446744073709551615"


def _base() -> List[String]:
    """The flags that must be given when `--config` is not."""
    return ["--state-file=a", "--boot=resume", "--token-file=c"]


def _with(extra: List[String]) -> List[String]:
    var out = _base()
    for arg in extra:
        out.append(arg.copy())
    return out^


def _read(extra: List[String]) raises -> ServerFlags:
    return read_flags(_with(extra), String(VERSION))


def _refusal_of(args: List[String]) -> String:
    """The text of the refusal of the whole `args`; `accepted` when read."""
    try:
        _ = read_flags(args, String(VERSION))
    except e:
        return e.text.copy()
    return String("accepted")


def _refusal(extra: List[String]) -> String:
    """The text of the refusal of the required flags and `extra`."""
    return _refusal_of(_with(extra))


def _status(extra: List[String]) -> Int:
    try:
        _ = read_flags(_with(extra), String(VERSION))
    except e:
        return e.exit_status
    return -1


def _invalid(spec: String, value: String, reason: String) -> String:
    """The refusal clap gives for `value` of the flag `spec`."""
    return String(
        "error: invalid value '", value, "' for '", spec, "': ", reason, MORE
    )


def _quoted(text: String) -> String:
    """`text` as Rust's `{:?}` writes a text with nothing to escape."""
    return String('"', text, '"')


def _expect_invalid(
    flag: String, spec: String, value: String, reason: String
) raises:
    assert_equal(
        _refusal([String("--", flag, "=", value)]), _invalid(spec, value, reason)
    )


def _expect_range(
    flag: String,
    spec: String,
    range_text: String,
    ok: List[String],
    past: List[String],
) raises:
    """Each of `ok` is read; each of `past` is refused as `<value> is not in
    <range_text>`."""
    for value in ok:
        assert_equal(_refusal([String("--", flag, "=", value)]), "accepted")
    for value in past:
        _expect_invalid(
            flag, spec, value, String(value, " is not in ", range_text)
        )


def _names(values: List[String]) -> String:
    return joined(values, ",")


def _list(flags: ServerFlags, which: Int) -> String:
    """`os=value` of the cold entries, joined: 0 memory, 1 cpu."""
    var out = List[String]()
    if which == 0:
        for entry in flags.cold_memory_bytes_on:
            out.append(entry.os + "=" + String(entry.value))
    else:
        for entry in flags.cold_cpu_millis_on:
            out.append(entry.os + "=" + String(entry.value))
    return joined(out, ",")


def _placed(flags: ServerFlags) -> String:
    """What `--placement` leaves: `none`, its warning, or its refusal."""
    try:
        var warning = placement_given(flags.placement.copy(), String("--placement"))
        if warning:
            return warning.value().copy()
        return String("none")
    except e:
        return String(e)


# =============================================================================
# Defaults and carried values.
# =============================================================================


def test_a_command_line_of_the_required_flags_reads_every_default() raises:
    var flags = _read(List[String]())
    assert_equal(String(flags.listen), "127.0.0.1:7300")
    assert_false(Bool(flags.config))
    assert_equal(flags.state_file.value(), "a")
    assert_equal(flags.boot.value().name(), "resume")
    assert_equal(flags.token_file.value(), "c")
    assert_false(Bool(flags.job_listen))
    assert_false(Bool(flags.metrics_listen))
    assert_false(Bool(flags.ready_listen))
    assert_false(Bool(flags.pool_config))
    assert_equal(len(flags.client_token), 0)
    assert_equal(len(flags.client_class), 0)
    assert_false(Bool(flags.agent_token_file))
    assert_equal(len(flags.agent_pool_config), 0)
    assert_equal(flags.agent_hello_burst, UInt32(60))
    assert_equal(flags.agent_hello_interval, UInt64(1000))
    assert_false(flags.require_host_credential)
    assert_false(Bool(flags.placement))
    assert_false(Bool(flags.cpu_slack))
    assert_false(Bool(flags.pack_limit))
    assert_false(Bool(flags.score_balance))
    assert_false(Bool(flags.score_slack_tolerance_ppm))
    assert_false(Bool(flags.key_share_percent))
    assert_false(Bool(flags.backfill_bounds_enforced))
    assert_false(Bool(flags.backfill_margin))
    assert_equal(flags.placement_curves.name(), "off")
    assert_false(Bool(flags.curve_hosts))
    assert_equal(flags.placement_kind_curves.name(), "on")
    assert_false(Bool(flags.curve_max_wait_seconds))
    assert_false(Bool(flags.memory_curve_hosts))
    assert_equal(flags.cold_cpu_millis, UInt64(22000))
    assert_equal(flags.cold_memory_bytes, UInt64(4294967296))
    assert_equal(len(flags.cold_memory_bytes_on), 0)
    assert_equal(len(flags.cold_cpu_millis_on), 0)
    assert_false(flags.estimate_feed)
    assert_equal(flags.tick, UInt64(5000))
    assert_false(Bool(flags.tls_cert))
    assert_false(Bool(flags.tls_key))
    assert_false(Bool(flags.agent_client_ca))
    assert_equal(flags.max_connections, UInt16(256))
    assert_equal(flags.handshake_timeout, UInt64(10000))
    assert_equal(flags.header_timeout, UInt64(10000))
    assert_equal(flags.read_timeout, UInt64(30000))
    assert_equal(flags.write_timeout, UInt64(10000))
    assert_equal(flags.max_requests, UInt32(100))
    assert_equal(flags.drain_timeout, UInt64(10000))
    assert_equal(flags.drain_hold, UInt64(15000))
    assert_false(Bool(flags.usage_db))
    assert_false(flags.usage_off)
    assert_equal(flags.profile_store_bytes, UInt64(268435456))
    assert_equal(flags.history_retention_days, UInt64(90))
    assert_equal(flags.job_retention, UInt64(604800000))
    assert_equal(flags.job_feed_retention, UInt64(100000))
    assert_equal(flags.job_allocation_retention, UInt64(1209600000))
    assert_false(Bool(flags.max_job_wall))
    assert_false(Bool(flags.store))
    assert_false(flags.allow_sqlite_store)
    assert_equal(flags.store_unreachable_after, UInt64(60000))
    assert_equal(flags.log_level.name(), "info")
    assert_equal(_names(flags.given), "--state-file,--boot,--token-file")


def test_the_default_limits_are_the_flag_defaults() raises:
    var flags = _read(["--agent-pool-config=b"])
    var limits = Limits.default()
    assert_equal(flags.max_connections, limits.max_connections)
    assert_equal(flags.handshake_timeout, limits.handshake_timeout_ms)
    assert_equal(flags.header_timeout, limits.header_timeout_ms)
    assert_equal(flags.read_timeout, limits.read_timeout_ms)
    assert_equal(flags.write_timeout, limits.write_timeout_ms)
    assert_equal(flags.max_requests, limits.max_requests)
    assert_equal(flags.drain_timeout, limits.drain_timeout_ms)
    assert_equal(flags.drain_hold, limits.drain_hold_ms)


def test_the_listeners_and_paths_are_carried_as_given() raises:
    var flags = _read([
        "--listen=[::1]:7301", "--job-listen=127.0.0.1:7302",
        "--metrics-listen=10.0.0.5:9100", "--ready-listen=127.0.0.1:9101",
        "--tls-cert=/cert", "--tls-key", "/key", "--agent-client-ca=/ca",
        "--usage-db=/usage.db", "--store=/store", "--allow-sqlite-store",
        "--agent-token-file=/t", "--pool-config=/p",
        "--curve-max-wait-seconds=300", "--require-host-credential",
    ])
    assert_equal(String(flags.listen), "[::1]:7301")
    assert_equal(String(flags.job_listen.value()), "127.0.0.1:7302")
    assert_equal(String(flags.metrics_listen.value()), "10.0.0.5:9100")
    assert_equal(String(flags.ready_listen.value()), "127.0.0.1:9101")
    assert_equal(flags.tls_cert.value(), "/cert")
    assert_equal(flags.tls_key.value(), "/key")
    assert_equal(flags.agent_client_ca.value(), "/ca")
    assert_equal(flags.usage_db.value(), "/usage.db")
    assert_equal(flags.store.value(), "/store")
    assert_true(flags.allow_sqlite_store)
    assert_false(flags.usage_off)
    assert_true(_read(["--usage-off"]).usage_off)
    assert_equal(flags.agent_token_file.value(), "/t")
    assert_equal(flags.pool_config.value(), "/p")
    assert_equal(flags.curve_max_wait_seconds.value(), "300")
    assert_true(flags.require_host_credential)


def test_a_boot_mode_and_a_log_level_are_read_by_their_words() raises:
    var flags = read_flags(
        ["--state-file=a", "--boot=initialise", "--token-file=c"],
        String(VERSION),
    )
    assert_equal(flags.boot.value().name(), "initialise")
    assert_equal(_read(List[String]()).boot.value().name(), "resume")
    for level in ["error", "warn", "info", "debug", "trace"]:
        var read = _read([String("--log-level=", level)])
        assert_equal(read.log_level.name(), level)


def test_the_repeatable_flags_keep_every_value_in_order() raises:
    var flags = _read([
        "--client-token=a=/a", "--client-class=a=release",
        "--agent-pool-config=/p1", "--client-token", "b=/b",
        "--agent-pool-config", "/p2", "--client-class=b=target",
    ])
    assert_equal(_names(flags.client_token), "a=/a,b=/b")
    assert_equal(_names(flags.client_class), "a=release,b=target")
    assert_equal(_names(flags.agent_pool_config), "/p1,/p2")


def test_the_hosts_lists_split_at_commas_and_join_the_repeats() raises:
    var flags = _read([
        "--curve-hosts=h-1,h-2", "--curve-hosts", "h-3",
        "--memory-curve-hosts=h-2",
    ])
    assert_equal(_names(flags.curve_hosts.value()), "h-1,h-2,h-3")
    assert_equal(_names(flags.memory_curve_hosts.value()), "h-2")
    # Empty names are kept, for the check that names the fault.
    var odd = _read(["--curve-hosts=a,,b", "--memory-curve-hosts="])
    assert_equal(len(odd.curve_hosts.value()), 3)
    assert_equal(odd.curve_hosts.value()[1], "")
    assert_equal(len(odd.memory_curve_hosts.value()), 1)
    assert_equal(odd.memory_curve_hosts.value()[0], "")
    var trailing = _read(["--curve-hosts=a,"])
    assert_equal(len(trailing.curve_hosts.value()), 2)
    assert_equal(trailing.curve_hosts.value()[1], "")


def test_the_agent_flags_are_carried_as_given() raises:
    var flags = _read([
        "--agent-hello-burst=5", "--agent-hello-interval=250ms",
        "--placement=js-sched", "--cpu-slack=1.25", "--pack-limit=0.8",
        "--backfill-bounds-enforced=false", "--backfill-margin=2m",
        "--placement-curves=shadow", "--placement-kind-curves=off",
        "--estimate-feed",
    ])
    assert_equal(flags.agent_hello_burst, UInt32(5))
    assert_equal(flags.agent_hello_interval, UInt64(250))
    assert_equal(
        _placed(flags),
        "--placement is deprecated and does nothing: js-sched is the only"
        " placement (drop the flag)",
    )
    assert_equal(flags.cpu_slack.value().above_permille, UInt32(250))
    assert_equal(flags.pack_limit.value().permille, UInt32(800))
    assert_false(flags.backfill_bounds_enforced.value())
    assert_equal(flags.backfill_margin.value(), UInt64(120000))
    assert_equal(flags.placement_curves.name(), "shadow")
    assert_equal(flags.placement_kind_curves.name(), "off")
    assert_true(flags.estimate_feed)
    var on = _read(["--backfill-bounds-enforced=true", "--placement-curves=on"])
    assert_true(on.backfill_bounds_enforced.value())
    assert_equal(on.placement_curves.name(), "on")


def test_the_registry_placement_is_read_for_the_start_to_refuse() raises:
    var flags = _read(["--placement=registry"])
    assert_equal(
        _placed(flags),
        "--placement: the registry placement mode was removed; js-sched is the"
        " only placement (drop the flag)",
    )


def test_each_tuning_is_carried_at_both_ends_of_its_range() raises:
    var low = _read([
        "--score-balance=0", "--score-slack-tolerance-ppm=0",
        "--key-share-percent=0",
    ])
    assert_equal(low.score_balance.value(), UInt32(0))
    assert_equal(low.score_slack_tolerance_ppm.value(), UInt32(0))
    assert_equal(low.key_share_percent.value(), UInt32(0))
    var high = _read([
        "--score-balance=4", "--score-slack-tolerance-ppm=1000000",
        "--key-share-percent=100",
    ])
    assert_equal(high.score_balance.value(), UInt32(4))
    assert_equal(high.score_slack_tolerance_ppm.value(), UInt32(1000000))
    assert_equal(high.key_share_percent.value(), UInt32(100))
    # One alone leaves the others none.
    var one = _read(["--key-share-percent=40"])
    assert_false(Bool(one.score_balance))
    assert_false(Bool(one.score_slack_tolerance_ppm))
    assert_equal(one.key_share_percent.value(), UInt32(40))


def test_the_cold_flags_are_carried_as_given() raises:
    var flags = _read([
        "--cold-cpu-millis=2000", "--cold-memory-bytes=8589934592",
        "--cold-memory-bytes-on=macos=4294967296",
        "--cold-memory-bytes-on=linux=1073741824",
        "--cold-cpu-millis-on=macos=1000",
    ])
    assert_equal(flags.cold_cpu_millis, UInt64(2000))
    assert_equal(flags.cold_memory_bytes, UInt64(8589934592))
    assert_equal(_list(flags, 0), "macos=4294967296,linux=1073741824")
    assert_equal(_list(flags, 1), "macos=1000")


def test_the_limits_and_the_timeouts_are_carried_in_milliseconds() raises:
    var flags = _read([
        "--tick=3s", "--max-connections=7", "--handshake-timeout=3s",
        "--header-timeout=4s", "--read-timeout=5s", "--write-timeout=6s",
        "--max-requests=9", "--drain-timeout=7s", "--drain-hold=8s",
        "--store-unreachable-after=90s", "--profile-store-bytes=5",
        "--history-retention-days=5",
    ])
    assert_equal(flags.tick, UInt64(3000))
    assert_equal(flags.max_connections, UInt16(7))
    assert_equal(flags.handshake_timeout, UInt64(3000))
    assert_equal(flags.header_timeout, UInt64(4000))
    assert_equal(flags.read_timeout, UInt64(5000))
    assert_equal(flags.write_timeout, UInt64(6000))
    assert_equal(flags.max_requests, UInt32(9))
    assert_equal(flags.drain_timeout, UInt64(7000))
    assert_equal(flags.drain_hold, UInt64(8000))
    assert_equal(flags.store_unreachable_after, UInt64(90000))
    assert_equal(flags.profile_store_bytes, UInt64(5))
    assert_equal(flags.history_retention_days, UInt64(5))


def test_the_job_windows_are_carried_in_milliseconds_and_counts() raises:
    var flags = _read([
        "--job-retention=3d", "--job-feed-retention=500",
        "--job-allocation-retention=36h", "--max-job-wall=12h",
    ])
    assert_equal(flags.job_retention, UInt64(259200000))
    assert_equal(flags.job_feed_retention, UInt64(500))
    assert_equal(flags.job_allocation_retention, UInt64(129600000))
    assert_equal(flags.max_job_wall.value(), UInt64(43200000))


def test_given_is_the_typed_flags_and_a_default_is_not_one() raises:
    var flags = _read(["--tick=5s", "--usage-off", "--listen=127.0.0.1:7300"])
    assert_equal(
        _names(flags.given),
        "--state-file,--boot,--token-file,--tick,--usage-off,--listen",
    )
    var config = read_flags(
        ["--config", "js.toml", "--tick=3s"], String(VERSION)
    )
    assert_equal(config.config.value(), "js.toml")
    assert_equal(_names(config.given), "--tick")
    var alone = read_flags(["--config=js.toml"], String(VERSION))
    assert_equal(len(alone.given), 0)


def test_a_flag_beside_config_is_read_and_left_for_the_start_to_refuse() raises:
    # Every flag but --config is read beside it, with a bad value too:
    # the refusal of the flag beside the file is `from_flags`'s.
    var flags = read_flags(
        ["--config=js.toml", "--cpu-slack=1.1", "--listen=127.0.0.1:0"],
        String(VERSION),
    )
    assert_equal(_names(flags.given), "--cpu-slack,--listen")
    assert_equal(
        _refusal_of(["--config=js.toml", "--tick=0"]),
        _invalid("--tick <TICK>", "0", String("\"0\" ", DURATION)),
    )


# =============================================================================
# The required flags and the conflicts.
# =============================================================================


def test_the_flags_required_unless_config_are_named_together() raises:
    assert_equal(
        _refusal_of(List[String]()),
        "error: the following required arguments were not provided:\n"
        "  --state-file <STATE_FILE>\n  --boot <BOOT>\n"
        "  --token-file <TOKEN_FILE>"
        "\n\nUsage: js-lease-server [OPTIONS] --state-file <STATE_FILE>"
        " --boot <BOOT> --token-file <TOKEN_FILE>" + MORE,
    )
    assert_equal(
        _refusal_of(["--state-file=a"]),
        "error: the following required arguments were not provided:\n"
        "  --boot <BOOT>\n  --token-file <TOKEN_FILE>"
        "\n\nUsage: js-lease-server [OPTIONS] --boot <BOOT>"
        " --token-file <TOKEN_FILE>" + MORE,
    )
    assert_equal(
        _refusal_of(["--state-file=a", "--boot=resume"]),
        "error: the following required arguments were not provided:\n"
        "  --token-file <TOKEN_FILE>"
        "\n\nUsage: js-lease-server [OPTIONS] --token-file <TOKEN_FILE>" + MORE,
    )
    assert_equal(
        _refusal_of(["--token-file=c", "--boot=initialise", "--state-file=a"]),
        "accepted",
    )
    assert_equal(
        _refusal_of(["--token-file=c", "--state-file=a"]),
        "error: the following required arguments were not provided:\n"
        "  --boot <BOOT>"
        "\n\nUsage: js-lease-server [OPTIONS] --boot <BOOT>" + MORE,
    )
    assert_equal(
        _refusal_of(["--listen=127.0.0.1:0"]),
        "error: the following required arguments were not provided:\n"
        "  --state-file <STATE_FILE>\n  --boot <BOOT>\n"
        "  --token-file <TOKEN_FILE>"
        "\n\nUsage: js-lease-server [OPTIONS] --state-file <STATE_FILE>"
        " --boot <BOOT> --token-file <TOKEN_FILE>" + MORE,
    )
    assert_equal(_refusal_of(["--config=js.toml"]), "accepted")
    assert_equal(_refusal_of(["--config", "js.toml"]), "accepted")


def test_a_refused_value_is_raised_before_a_missing_required_flag() raises:
    assert_equal(
        _refusal_of(["--tick=0"]),
        _invalid("--tick <TICK>", "0", String("\"0\" ", DURATION)),
    )
    assert_equal(
        _refusal_of(["--score-balance=5"]),
        _invalid("--score-balance <SCORE_BALANCE>", "5", "5 is not in 0..=4"),
    )


def test_estimate_feed_beside_usage_off_is_refused_naming_the_first_typed() raises:
    assert_equal(
        _refusal(["--estimate-feed", "--usage-off"]),
        "error: the argument '--estimate-feed' cannot be used with"
        " '--usage-off'" + USAGE + MORE,
    )
    assert_equal(
        _refusal(["--usage-off", "--estimate-feed"]),
        "error: the argument '--usage-off' cannot be used with"
        " '--estimate-feed'" + USAGE + MORE,
    )
    assert_equal(_status(["--estimate-feed", "--usage-off"]), 2)


def test_usage_db_beside_usage_off_is_refused_with_its_value_name() raises:
    assert_equal(
        _refusal(["--usage-db=/u.db", "--usage-off"]),
        "error: the argument '--usage-db <USAGE_DB>' cannot be used with"
        " '--usage-off'" + USAGE + MORE,
    )
    assert_equal(
        _refusal(["--usage-off", "--usage-db", "/u.db"]),
        "error: the argument '--usage-off' cannot be used with"
        " '--usage-db <USAGE_DB>'" + USAGE + MORE,
    )


def test_usage_off_given_first_names_every_flag_it_conflicts_with() raises:
    assert_equal(
        _refusal(["--usage-off", "--estimate-feed", "--usage-db=/u.db"]),
        "error: the argument '--usage-off' cannot be used with:\n"
        "  --estimate-feed\n  --usage-db <USAGE_DB>" + USAGE + MORE,
    )
    # The two that do not conflict with each other are accepted together.
    assert_equal(
        _refusal(["--estimate-feed", "--usage-db=/u.db"]), "accepted"
    )
    assert_equal(_refusal(["--usage-off"]), "accepted")
    assert_equal(_refusal(["--estimate-feed"]), "accepted")


# =============================================================================
# The ranges: each end, and one past it.
# =============================================================================


def test_agent_hello_burst_is_from_one_to_the_most_a_u32_holds() raises:
    var spec = "--agent-hello-burst <AGENT_HELLO_BURST>"
    _expect_range(
        "agent-hello-burst", spec, String("1..=", U32_MAX),
        ["1", "2", U32_MAX, "+5", "007"], ["0", "4294967296", "-1", "-7"],
    )
    assert_equal(_read(["--agent-hello-burst=1"]).agent_hello_burst, UInt32(1))
    assert_equal(
        _read(["--agent-hello-burst=4294967295"]).agent_hello_burst,
        UInt32(4294967295),
    )


def test_max_connections_is_from_one_to_65535() raises:
    _expect_range(
        "max-connections", "--max-connections <MAX_CONNECTIONS>", "1..=65535",
        ["1", "256", "65535"], ["0", "65536", "-1", "4294967296"],
    )
    assert_equal(_read(["--max-connections=65535"]).max_connections, UInt16(65535))
    assert_equal(_read(["--max-connections=1"]).max_connections, UInt16(1))


def test_max_requests_is_from_one_to_the_most_a_u32_holds() raises:
    _expect_range(
        "max-requests", "--max-requests <MAX_REQUESTS>",
        String("1..=", U32_MAX), ["1", U32_MAX], ["0", "4294967296", "-1"],
    )
    assert_equal(_read(["--max-requests=4294967295"]).max_requests, UInt32(4294967295))


def test_score_balance_is_from_zero_to_four() raises:
    _expect_range(
        "score-balance", "--score-balance <SCORE_BALANCE>", "0..=4",
        ["0", "1", "4"], ["5", "-1", "4294967296", "9223372036854775807"],
    )


def test_score_slack_tolerance_is_from_zero_to_a_million() raises:
    _expect_range(
        "score-slack-tolerance-ppm",
        "--score-slack-tolerance-ppm <SCORE_SLACK_TOLERANCE_PPM>",
        "0..=1000000", ["0", "10000", "1000000"], ["1000001", "-1"],
    )


def test_key_share_percent_is_from_zero_to_a_hundred() raises:
    _expect_range(
        "key-share-percent", "--key-share-percent <KEY_SHARE_PERCENT>",
        "0..=100", ["0", "25", "100"], ["101", "-1"],
    )


def test_cold_cpu_millis_is_from_250_to_the_most_a_u32_holds() raises:
    _expect_range(
        "cold-cpu-millis", "--cold-cpu-millis <COLD_CPU_MILLIS>",
        String("250..=", U32_MAX), ["250", "251", "22000", U32_MAX],
        ["249", "0", "4294967296"],
    )


def test_cold_memory_bytes_is_from_one_gib_to_the_most_a_u64_holds() raises:
    _expect_range(
        "cold-memory-bytes", "--cold-memory-bytes <COLD_MEMORY_BYTES>",
        String("1073741824..=", U64_MAX), ["1073741824", "1073741825", U64_MAX],
        ["1073741823", "0"],
    )


def test_profile_store_bytes_and_history_days_are_from_one() raises:
    _expect_range(
        "profile-store-bytes", "--profile-store-bytes <PROFILE_STORE_BYTES>",
        String("1..=", U64_MAX), ["1", "2", U64_MAX], ["0"],
    )
    _expect_range(
        "history-retention-days",
        "--history-retention-days <HISTORY_RETENTION_DAYS>",
        String("1..=", U64_MAX), ["1", "90", U64_MAX], ["0"],
    )


def test_a_number_the_parser_cannot_read_is_refused_with_the_rust_reason() raises:
    var spec = "--score-balance <SCORE_BALANCE>"
    _expect_invalid("score-balance", spec, "0.5", "invalid digit found in string")
    _expect_invalid("score-balance", spec, "", "cannot parse integer from empty string")
    _expect_invalid("score-balance", spec, "+", "invalid digit found in string")
    _expect_invalid("score-balance", spec, "-", "invalid digit found in string")
    _expect_invalid("score-balance", spec, " 1", "invalid digit found in string")
    _expect_invalid(
        "score-balance", spec, "9223372036854775808",
        "number too large to fit in target type",
    )
    _expect_invalid(
        "score-balance", spec, "-9223372036854775809",
        "number too small to fit in target type",
    )
    _expect_invalid(
        "key-share-percent", "--key-share-percent <KEY_SHARE_PERCENT>", "25%",
        "invalid digit found in string",
    )
    _expect_invalid(
        "score-slack-tolerance-ppm",
        "--score-slack-tolerance-ppm <SCORE_SLACK_TOLERANCE_PPM>", "",
        "cannot parse integer from empty string",
    )
    var cpu = "--cold-cpu-millis <COLD_CPU_MILLIS>"
    _expect_invalid("cold-cpu-millis", cpu, "-1", "invalid digit found in string")
    _expect_invalid("cold-cpu-millis", cpu, "2k", "invalid digit found in string")
    _expect_invalid(
        "cold-memory-bytes", "--cold-memory-bytes <COLD_MEMORY_BYTES>", "8GiB",
        "invalid digit found in string",
    )
    _expect_invalid(
        "cold-cpu-millis", cpu, "18446744073709551616",
        "number too large to fit in target type",
    )
    _expect_invalid(
        "profile-store-bytes", "--profile-store-bytes <PROFILE_STORE_BYTES>", "",
        "cannot parse integer from empty string",
    )


# =============================================================================
# The parsers.
# =============================================================================


def test_every_duration_flag_refuses_zero_and_reads_the_units() raises:
    var flags = List[String]()
    flags.append("tick")
    flags.append("agent-hello-interval")
    flags.append("handshake-timeout")
    flags.append("header-timeout")
    flags.append("read-timeout")
    flags.append("write-timeout")
    flags.append("drain-timeout")
    flags.append("drain-hold")
    flags.append("store-unreachable-after")
    flags.append("backfill-margin")
    for flag in flags:
        var spec = String(
            "--", flag, " <", flag.upper().replace("-", "_"), ">"
        )
        for bad in ["0", "0s", "", "-1", "1.5s", "7d", "1 s", "10S", "ms"]:
            _expect_invalid(
                flag, spec, String(bad), String(_quoted(String(bad)), " ", DURATION)
            )
        assert_equal(_refusal([String("--", flag, "=250ms")]), "accepted")
        assert_equal(_refusal([String("--", flag, "=90")]), "accepted")
        assert_equal(_refusal([String("--", flag, "=15m")]), "accepted")
        assert_equal(_refusal([String("--", flag, "=2h")]), "accepted")
        assert_equal(_refusal([String("--", flag, "=1ms")]), "accepted")


def test_a_duration_is_carried_in_milliseconds() raises:
    assert_equal(_read(["--tick=90"]).tick, UInt64(90000))
    assert_equal(_read(["--tick=250ms"]).tick, UInt64(250))
    assert_equal(_read(["--tick=15m"]).tick, UInt64(900000))
    assert_equal(_read(["--tick=2h"]).tick, UInt64(7200000))
    assert_equal(_read(["--tick=1ms"]).tick, UInt64(1))
    assert_equal(_read(["--backfill-margin=90s"]).backfill_margin.value(), UInt64(90000))


def test_a_listen_address_that_is_no_socket_address_is_refused() raises:
    for text in ["nope", "127.0.0.1", "127.0.0.1:", "127.0.0.1:65536",
                 "::1:80", "", "1.2.3.4:80x"]:
        _expect_invalid(
            "listen", "--listen <LISTEN>", String(text),
            "invalid socket address syntax",
        )
    _expect_invalid(
        "job-listen", "--job-listen <JOB_LISTEN>", "x",
        "invalid socket address syntax",
    )
    _expect_invalid(
        "metrics-listen", "--metrics-listen <METRICS_LISTEN>", "x",
        "invalid socket address syntax",
    )
    _expect_invalid(
        "ready-listen", "--ready-listen <READY_LISTEN>", "x",
        "invalid socket address syntax",
    )
    assert_equal(_status(["--listen=x"]), 2)


def test_the_cpu_slack_flag_is_read_or_refused_with_the_rust_message() raises:
    for text in ["1", "1.0", "1.1", "1.10", "1.005", "1.999", "2", "2.000", "1.25"]:
        assert_equal(_refusal([String("--cpu-slack=", text)]), "accepted")
    assert_equal(_read(["--cpu-slack=1.005"]).cpu_slack.value().above_permille, UInt32(5))
    assert_equal(_read(["--cpu-slack=2"]).cpu_slack.value().above_permille, UInt32(1000))
    assert_equal(_read(["--cpu-slack=1"]).cpu_slack.value().above_permille, UInt32(0))
    for text in ["", "0.9", "2.001", "3", "abc", "1.", ".5", "1.0001", "-1.1",
                 "+1.1", " 1.1", "1e0", "1,1", "NaN"]:
        _expect_invalid(
            "cpu-slack", "--cpu-slack <CPU_SLACK>", String(text),
            String(
                "cpu_slack must be a multiplier of the cores from 1.0 to 2.0,"
                " with at most three decimals, such as 1.1; got ",
                _quoted(String(text)),
            ),
        )


def test_the_pack_limit_flag_is_read_or_refused_with_the_rust_message() raises:
    for text in ["0", "0.0", "0.8", "0.80", "0.005", "0.999", "1", "1.000"]:
        assert_equal(_refusal([String("--pack-limit=", text)]), "accepted")
    assert_equal(_read(["--pack-limit=0.65"]).pack_limit.value().permille, UInt32(650))
    for text in ["", "1.001", "1.5", "2", "abc", "1.", ".5", "0.8001", "-0.8",
                 "+0.8", " 0.8", "8e-1", "0,8"]:
        _expect_invalid(
            "pack-limit", "--pack-limit <PACK_LIMIT>", String(text),
            String(
                "pack_limit must be a fraction of the host's capacity from 0.0"
                " to 1.0, with at most three decimals, such as 0.5; got ",
                _quoted(String(text)),
            ),
        )


def test_the_curve_modes_are_exact_words() raises:
    for word in ["off", "shadow", "on"]:
        assert_equal(_refusal([String("--placement-curves=", word)]), "accepted")
        assert_equal(_refusal([String("--placement-kind-curves=", word)]), "accepted")
    for text in ["On", " on", "Shadow", " off", "", "OFF", "yes"]:
        _expect_invalid(
            "placement-curves", "--placement-curves <PLACEMENT_CURVES>",
            String(text),
            String(
                "placement_curves must be off, shadow or on; got ",
                _quoted(String(text)),
            ),
        )
        _expect_invalid(
            "placement-kind-curves",
            "--placement-kind-curves <PLACEMENT_KIND_CURVES>", String(text),
            String(
                "placement_kind_curves must be off, shadow or on; got ",
                _quoted(String(text)),
            ),
        )


def test_the_placement_flag_takes_js_sched_and_registry_only() raises:
    assert_equal(_refusal(["--placement=js-sched"]), "accepted")
    assert_equal(_refusal(["--placement=registry"]), "accepted")
    var said = _refusal(["--placement=elsewhere"])
    assert_equal(
        said,
        "error: invalid value 'elsewhere' for '--placement <PLACEMENT>'\n"
        "  [possible values: js-sched]" + MORE,
    )
    assert_equal(_status(["--placement=elsewhere"]), 2)
    assert_equal(
        _refusal(["--placement=Js-Sched"]),
        "error: invalid value 'Js-Sched' for '--placement <PLACEMENT>'\n"
        "  [possible values: js-sched]" + MORE,
    )


def test_the_job_retention_flags_refuse_what_the_parser_refuses() raises:
    for flag in ["job-retention", "job-allocation-retention"]:
        var spec = String("--", flag, " <", flag.upper().replace("-", "_"), ">")
        for bad in ["0", "0d", "0s", "+7d", "-1d", "-7d", "1.5d", "d", "59s",
                    "59999ms", "soon", "7 d", "7D", "18446744073709551615d", ""]:
            _expect_invalid(flag, spec, String(bad), RETENTION)
        for good in ["1m", "60", "60000ms", "90m", "36h", "1d", "30d"]:
            assert_equal(_refusal([String("--", flag, "=", good)]), "accepted")
    assert_equal(_read(["--job-retention=1m"]).job_retention, UInt64(60000))
    assert_equal(_read(["--job-retention=30d"]).job_retention, UInt64(2592000000))
    assert_equal(_status(["--job-retention=0"]), 2)


def test_the_job_feed_retention_flag_refuses_what_the_parser_refuses() raises:
    var spec = "--job-feed-retention <JOB_FEED_RETENTION>"
    for bad in ["0", "000", "+5", "-5", "1.5", "5d", "5 ", "many", "",
                "18446744073709551616"]:
        _expect_invalid("job-feed-retention", spec, String(bad), FEED)
    for good in ["1", "007", "100000", U64_MAX]:
        assert_equal(
            _refusal([String("--job-feed-retention=", good)]), "accepted"
        )
    assert_equal(_read(["--job-feed-retention=007"]).job_feed_retention, UInt64(7))
    assert_equal(
        _read(["--job-feed-retention=18446744073709551615"]).job_feed_retention,
        UInt64.MAX,
    )


def test_the_max_job_wall_flag_refuses_what_the_parser_refuses() raises:
    var spec = "--max-job-wall <MAX_JOB_WALL>"
    for bad in ["0", "0d", "0s", "-1d", "+1d", "1.5d", "999ms", "soon", "7D"]:
        _expect_invalid("max-job-wall", spec, String(bad), WALL)
    for good in ["30d", "12h", "90m", "3600s", "600", "1s"]:
        assert_equal(_refusal([String("--max-job-wall=", good)]), "accepted")
    assert_equal(_read(["--max-job-wall=1s"]).max_job_wall.value(), UInt64(1000))
    assert_equal(_read(["--max-job-wall=30d"]).max_job_wall.value(), UInt64(2592000000))
    assert_equal(_status(["--max-job-wall=0"]), 2)


def test_the_cold_memory_on_flag_refuses_a_bad_entry_naming_it() raises:
    var spec = "--cold-memory-bytes-on <OS=BYTES>"
    _expect_invalid(
        "cold-memory-bytes-on", spec, "macos",
        "must be OS=BYTES, such as macos=4294967296",
    )
    _expect_invalid(
        "cold-memory-bytes-on", spec, "=4294967296",
        "the operating system is empty",
    )
    _expect_invalid(
        "cold-memory-bytes-on", spec, "macos=1073741823",
        "macos: 1073741823 is below the least, 1073741824 (1 GiB)",
    )
    _expect_invalid(
        "cold-memory-bytes-on", spec, "macos=4GiB",
        "\"4GiB\" is not a whole number of bytes",
    )
    assert_equal(_refusal(["--cold-memory-bytes-on=macos=1073741824"]), "accepted")
    # The entry that is bad is the one named, not the first.
    assert_equal(
        _refusal([
            "--cold-memory-bytes-on=linux=4294967296",
            "--cold-memory-bytes-on=macos=1",
        ]),
        _invalid(spec, "macos=1", "macos: 1 is below the least, 1073741824 (1 GiB)"),
    )


def test_the_cold_cpu_on_flag_refuses_a_bad_entry_naming_it() raises:
    var spec = "--cold-cpu-millis-on <OS=MILLIS>"
    var limits = "is not from 250 (a quarter core) to 4294967295"
    _expect_invalid(
        "cold-cpu-millis-on", spec, "macos", "must be OS=MILLIS, such as macos=1000"
    )
    _expect_invalid(
        "cold-cpu-millis-on", spec, "=1000", "the operating system is empty"
    )
    _expect_invalid(
        "cold-cpu-millis-on", spec, "macos=249", String("macos: 249 ", limits)
    )
    _expect_invalid(
        "cold-cpu-millis-on", spec, "macos=4294967296",
        String("macos: 4294967296 ", limits),
    )
    _expect_invalid(
        "cold-cpu-millis-on", spec, "macos=1000m",
        "\"1000m\" is not a whole number of millicores",
    )
    assert_equal(_refusal(["--cold-cpu-millis-on=macos=250"]), "accepted")
    assert_equal(_refusal(["--cold-cpu-millis-on=macos=4294967295"]), "accepted")
    assert_equal(
        _refusal([
            "--cold-cpu-millis-on=linux=1000", "--cold-cpu-millis-on=macos=249",
        ]),
        _invalid(spec, "macos=249", String("macos: 249 ", limits)),
    )


def test_a_system_given_twice_is_read_for_the_start_to_refuse() raises:
    var flags = _read([
        "--cold-memory-bytes-on=macos=4294967296",
        "--cold-memory-bytes-on=macos=8589934592",
    ])
    assert_equal(_list(flags, 0), "macos=4294967296,macos=8589934592")


def test_the_name_of_the_program_is_the_one_the_messages_use() raises:
    assert_equal(String(PROGRAM), "js-lease-server")
    assert_true(
        _refusal(["--no-such-flag"]).startswith(
            "error: unexpected argument '--no-such-flag' found"
        )
    )
    assert_equal(_refusal_of(["--version"]), "js-lease-server 0.1.0\n")


def main() raises:
    test_a_command_line_of_the_required_flags_reads_every_default()
    test_the_default_limits_are_the_flag_defaults()
    test_the_listeners_and_paths_are_carried_as_given()
    test_a_boot_mode_and_a_log_level_are_read_by_their_words()
    test_the_repeatable_flags_keep_every_value_in_order()
    test_the_hosts_lists_split_at_commas_and_join_the_repeats()
    test_the_agent_flags_are_carried_as_given()
    test_the_registry_placement_is_read_for_the_start_to_refuse()
    test_each_tuning_is_carried_at_both_ends_of_its_range()
    test_the_cold_flags_are_carried_as_given()
    test_the_limits_and_the_timeouts_are_carried_in_milliseconds()
    test_the_job_windows_are_carried_in_milliseconds_and_counts()
    test_given_is_the_typed_flags_and_a_default_is_not_one()
    test_a_flag_beside_config_is_read_and_left_for_the_start_to_refuse()
    test_the_flags_required_unless_config_are_named_together()
    test_a_refused_value_is_raised_before_a_missing_required_flag()
    test_estimate_feed_beside_usage_off_is_refused_naming_the_first_typed()
    test_usage_db_beside_usage_off_is_refused_with_its_value_name()
    test_usage_off_given_first_names_every_flag_it_conflicts_with()
    test_agent_hello_burst_is_from_one_to_the_most_a_u32_holds()
    test_max_connections_is_from_one_to_65535()
    test_max_requests_is_from_one_to_the_most_a_u32_holds()
    test_score_balance_is_from_zero_to_four()
    test_score_slack_tolerance_is_from_zero_to_a_million()
    test_key_share_percent_is_from_zero_to_a_hundred()
    test_cold_cpu_millis_is_from_250_to_the_most_a_u32_holds()
    test_cold_memory_bytes_is_from_one_gib_to_the_most_a_u64_holds()
    test_profile_store_bytes_and_history_days_are_from_one()
    test_a_number_the_parser_cannot_read_is_refused_with_the_rust_reason()
    test_every_duration_flag_refuses_zero_and_reads_the_units()
    test_a_duration_is_carried_in_milliseconds()
    test_a_listen_address_that_is_no_socket_address_is_refused()
    test_the_cpu_slack_flag_is_read_or_refused_with_the_rust_message()
    test_the_pack_limit_flag_is_read_or_refused_with_the_rust_message()
    test_the_curve_modes_are_exact_words()
    test_the_placement_flag_takes_js_sched_and_registry_only()
    test_the_job_retention_flags_refuse_what_the_parser_refuses()
    test_the_job_feed_retention_flag_refuses_what_the_parser_refuses()
    test_the_max_job_wall_flag_refuses_what_the_parser_refuses()
    test_the_cold_memory_on_flag_refuses_a_bad_entry_naming_it()
    test_the_cold_cpu_on_flag_refuses_a_bad_entry_naming_it()
    test_a_system_given_twice_is_read_for_the_start_to_refuse()
    test_the_name_of_the_program_is_the_one_the_messages_use()
    print("test_flags: PASS")
