# =============================================================================
# test_numbers.mojo: the small value readers of the server's flags and keys.
#
# The ported cases of `the_default_is_js_scheds_and_values_are_thousandths_
# above_the_cores`, `values_outside_one_to_two_or_not_decimals_are_refused`,
# `a_slack_prints_as_its_multiplier` (config/cpu_slack.rs),
# `the_default_is_js_scheds_and_values_are_thousandths_of_the_capacity`,
# `values_outside_zero_to_one_or_not_decimals_are_refused`,
# `a_limit_prints_as_its_fraction` (config/pack_limit.rs),
# `each_name_is_its_level_and_any_other_text_is_none` (config/log_level.rs),
# `the_warning_names_the_flag_or_the_key_to_drop_in_full`
# (config/estimate_feed.rs), `the_line_names_the_item_and_why_it_is_ignored`
# (config/retired.rs), `the_three_values_are_read_and_any_other_is_refused_in_
# full`, `the_three_kind_values_are_read_and_any_other_is_refused_in_full`,
# `the_host_list_is_read_and_refused_by_one_path` and `the_memory_host_list_is_
# read_like_the_curve_list_and_must_sit_inside_it` (config/placement_curves.rs),
# the placement mode of config/placement.rs, and the cold readers of
# config/agent_setup.rs (`parse_cold_on`, `parse_cold_cpu_on`, `cold_entry`,
# `cold_cpu_entry`, `per_os`), with the ends of every range and one past them,
# `cents` of file/section.rs, and the constants the settings default to.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_config.numbers import (
    AGENTLESS_REMOVED,
    BootMode,
    COLD_CPU_LEAST,
    COLD_CPU_MOST,
    COLD_MEMORY_LEAST,
    CpuSlack,
    CurveSetting,
    Curves,
    DEFAULT_ALERT_REPEAT_MS,
    DEFAULT_BACKFILL_MARGIN_MS,
    DEFAULT_COLD_CPU_MILLIS,
    DEFAULT_COLD_MEMORY_BYTES,
    DEFAULT_HELLO_BURST,
    DEFAULT_HELLO_INTERVAL_MS,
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
    MIN_TOKEN_BYTES,
    MIXED_UNSERVED,
    OsValue,
    PackLimit,
    Placement,
    WAIT_BOUND_REMOVED,
    cents,
    cold_cpu_entry,
    cold_entry,
    curve_hosts,
    estimate_feed_deprecated,
    memory_curve_hosts,
    parse_cold_cpu_on,
    parse_cold_on,
    parse_curves,
    parse_kind_curves,
    per_os,
    placement_given,
    retired_ignored,
)

comptime ACCEPTED = "accepted"
comptime ID_SHAPE = " must be 1 to 63 characters of [a-z0-9._-]"
comptime NONE = "<none>"
comptime U64_MAX = UInt64(18446744073709551615)


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _l1(a: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    return out^


def _l2(a: String, b: String) -> List[String]:
    var out = _l1(a)
    out.append(b.copy())
    return out^


def _l3(a: String, b: String, c: String) -> List[String]:
    var out = _l2(a, b)
    out.append(c.copy())
    return out^


def _text(items: List[String]) -> String:
    """The items joined with a comma, to compare a list as text."""
    var out = String("")
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


# ---------------------------------------------------------------------------
# CpuSlack
# ---------------------------------------------------------------------------


def _slack_permille(text: String) raises -> UInt32:
    return CpuSlack.parse(text).above_permille


def _slack_refusal(text: String) -> String:
    try:
        _ = CpuSlack.parse(text)
    except e:
        return String(e)
    return String(ACCEPTED)


def _slack_shown(text: String) raises -> String:
    return String(CpuSlack.parse(text))


def _slack_must(text: String) -> String:
    return (
        String(
            "cpu_slack must be a multiplier of the cores from 1.0 to 2.0, with"
            " at most three decimals, such as 1.1; got "
        )
        + '"'
        + text
        + '"'
    )


def test_the_default_slack_is_a_tenth_above_the_cores() raises:
    assert_equal(CpuSlack.default().above_permille, UInt32(100))
    assert_true(CpuSlack.default() == CpuSlack.parse("1.1"))


def test_a_slack_is_read_as_thousandths_above_the_cores() raises:
    assert_equal(_slack_permille("1"), UInt32(0))
    assert_equal(_slack_permille("1.0"), UInt32(0))
    assert_equal(_slack_permille("1.1"), UInt32(100))
    assert_equal(_slack_permille("1.10"), UInt32(100))
    assert_equal(_slack_permille("1.005"), UInt32(5))
    assert_equal(_slack_permille("1.999"), UInt32(999))
    assert_equal(_slack_permille("2"), UInt32(1000))
    assert_equal(_slack_permille("2.000"), UInt32(1000))
    assert_equal(_slack_permille("1.25"), UInt32(250))
    assert_equal(_slack_permille("001.1"), UInt32(100))


def test_a_slack_outside_one_to_two_or_not_a_decimal_is_refused() raises:
    var bad = List[String]()
    bad.append("")
    bad.append("0.9")
    bad.append("0.999")
    bad.append("2.001")
    bad.append("2.5")
    bad.append("3")
    bad.append("abc")
    bad.append("1.")
    bad.append(".5")
    bad.append("1.0001")
    bad.append("-1.1")
    bad.append("+1.1")
    bad.append(" 1.1")
    bad.append("1.1 ")
    bad.append("1e0")
    bad.append("1,1")
    bad.append("1..1")
    bad.append("1.a")
    bad.append("NaN")
    bad.append("inf")
    bad.append("99999999999999999999")
    bad.append(".")
    bad.append("0")
    bad.append("1.1.1")
    bad.append("1000000000000")
    for i in range(len(bad)):
        assert_equal(_slack_refusal(bad[i]), _slack_must(bad[i]))


def test_a_slack_prints_as_its_multiplier() raises:
    assert_equal(_slack_shown("1"), "1.0")
    assert_equal(_slack_shown("1.1"), "1.1")
    assert_equal(_slack_shown("1.005"), "1.005")
    assert_equal(_slack_shown("1.250"), "1.25")
    assert_equal(_slack_shown("2"), "2.0")
    assert_equal(_slack_shown("1.999"), "1.999")
    assert_equal(String(CpuSlack.default()), "1.1")


# ---------------------------------------------------------------------------
# PackLimit
# ---------------------------------------------------------------------------


def _pack_permille(text: String) raises -> UInt32:
    return PackLimit.parse(text).permille


def _pack_refusal(text: String) -> String:
    try:
        _ = PackLimit.parse(text)
    except e:
        return String(e)
    return String(ACCEPTED)


def _pack_shown(text: String) raises -> String:
    return String(PackLimit.parse(text))


def _pack_must(text: String) -> String:
    return (
        String(
            "pack_limit must be a fraction of the host's capacity from 0.0 to"
            " 1.0, with at most three decimals, such as 0.5; got "
        )
        + '"'
        + text
        + '"'
    )


def test_the_default_pack_limit_is_one_half() raises:
    assert_equal(PackLimit.default().permille, UInt32(500))
    assert_true(PackLimit.default() == PackLimit.parse("0.5"))


def test_a_pack_limit_is_read_as_thousandths_of_the_capacity() raises:
    assert_equal(_pack_permille("0"), UInt32(0))
    assert_equal(_pack_permille("0.0"), UInt32(0))
    assert_equal(_pack_permille("0.8"), UInt32(800))
    assert_equal(_pack_permille("0.80"), UInt32(800))
    assert_equal(_pack_permille("0.005"), UInt32(5))
    assert_equal(_pack_permille("0.999"), UInt32(999))
    assert_equal(_pack_permille("1"), UInt32(1000))
    assert_equal(_pack_permille("1.000"), UInt32(1000))
    assert_equal(_pack_permille("0.65"), UInt32(650))


def test_a_pack_limit_above_one_or_not_a_decimal_is_refused() raises:
    var bad = List[String]()
    bad.append("")
    bad.append("1.001")
    bad.append("1.5")
    bad.append("2")
    bad.append("abc")
    bad.append("1.")
    bad.append(".5")
    bad.append("0.8001")
    bad.append("-0.8")
    bad.append("+0.8")
    bad.append(" 0.8")
    bad.append("0.8 ")
    bad.append("8e-1")
    bad.append("0,8")
    bad.append("0..8")
    bad.append("0.a")
    bad.append("NaN")
    bad.append("inf")
    bad.append("99999999999999999999")
    bad.append(".")
    bad.append("0.5.5")
    bad.append("1000000000000")
    for i in range(len(bad)):
        assert_equal(_pack_refusal(bad[i]), _pack_must(bad[i]))


def test_a_pack_limit_prints_as_its_fraction() raises:
    assert_equal(_pack_shown("0"), "0.0")
    assert_equal(_pack_shown("0.8"), "0.8")
    assert_equal(_pack_shown("0.005"), "0.005")
    assert_equal(_pack_shown("0.250"), "0.25")
    assert_equal(_pack_shown("1"), "1.0")
    assert_equal(String(PackLimit.default()), "0.5")


# ---------------------------------------------------------------------------
# Curves
# ---------------------------------------------------------------------------


def _curves_refusal(text: String) -> String:
    try:
        _ = parse_curves(text)
    except e:
        return String(e)
    return String(ACCEPTED)


def _kinds_refusal(text: String) -> String:
    try:
        _ = parse_kind_curves(text)
    except e:
        return String(e)
    return String(ACCEPTED)


def _curves(text: String) raises -> Curves:
    return parse_curves(text)


def _kinds(text: String) raises -> Curves:
    return parse_kind_curves(text)


def test_the_three_curve_modes_are_read_and_any_other_is_refused_in_full() raises:
    assert_true(_curves("off") == Curves.Off)
    assert_true(_curves("shadow") == Curves.Shadow)
    assert_true(_curves("on") == Curves.On)
    var bad = List[String]()
    bad.append("On")
    bad.append(" on")
    bad.append("Shadow")
    bad.append(" off")
    bad.append("")
    bad.append("on ")
    bad.append("true")
    for i in range(len(bad)):
        assert_equal(
            _curves_refusal(bad[i]),
            String("placement_curves must be off, shadow or on; got ")
            + '"'
            + bad[i]
            + '"',
        )


def test_the_three_kind_curve_modes_are_read_and_any_other_is_refused_in_full() raises:
    assert_true(_kinds("off") == Curves.Off)
    assert_true(_kinds("shadow") == Curves.Shadow)
    assert_true(_kinds("on") == Curves.On)
    var bad = List[String]()
    bad.append("On")
    bad.append(" on")
    bad.append("Shadow")
    bad.append("")
    bad.append("onn")
    for i in range(len(bad)):
        assert_equal(
            _kinds_refusal(bad[i]),
            String("placement_kind_curves must be off, shadow or on; got ")
            + '"'
            + bad[i]
            + '"',
        )


def test_a_curve_mode_writes_its_name() raises:
    assert_equal(Curves.Off.name(), "off")
    assert_equal(Curves.Shadow.name(), "shadow")
    assert_equal(Curves.On.name(), "on")
    assert_equal(String(Curves.Shadow), "shadow")
    assert_false(Curves.Off == Curves.On)


def test_the_default_curve_setting_is_off_with_kind_curves_on_for_every_host() raises:
    var setting = CurveSetting.default()
    assert_true(setting.mode == Curves.Off)
    assert_true(setting.kinds == Curves.On)
    assert_equal(len(setting.hosts), 0)
    assert_false(Bool(setting.memory_hosts))


def _hosts_refusal(names: List[String]) -> String:
    try:
        _ = curve_hosts(Optional[List[String]](names.copy()))
    except e:
        return String(e)
    return String(ACCEPTED)


def _hosts_of(names: List[String]) raises -> String:
    return _text(curve_hosts(Optional[List[String]](names.copy())))


def test_no_curve_hosts_given_is_every_host() raises:
    var every = curve_hosts(Optional[List[String]]())
    assert_equal(len(every), 0)


def test_curve_hosts_are_read_sorted_and_refused_by_one_path() raises:
    assert_equal(_hosts_of(_l2("h-1", "a.b_c-1")), "a.b_c-1,h-1")
    assert_equal(_hosts_of(_l3("c", "a", "b")), "a,b,c")
    assert_equal(_hosts_of(_l1(_rep("a", 63))), _rep("a", 63))
    var long = _rep("a", 64)
    assert_equal(_hosts_refusal(_l2("a", "")), "holds an empty name")
    assert_equal(_hosts_refusal(_l3("a", "b", "a")), 'names "a" twice')
    assert_equal(_hosts_refusal(_l2("a", "Host")), 'host id "Host"' + ID_SHAPE)
    assert_equal(
        _hosts_refusal(_l1(long)),
        String('host id "') + long + '"' + ID_SHAPE,
    )
    assert_equal(_hosts_refusal(_l2("Bad", "")), 'host id "Bad"' + ID_SHAPE)
    assert_equal(_hosts_refusal(List[String]()), "must name at least one")


def _memory_refusal(
    names: List[String], hosts: List[String], curve_name: String
) -> String:
    try:
        _ = memory_curve_hosts(
            Optional[List[String]](names.copy()), hosts, curve_name
        )
    except e:
        return String(e)
    return String(ACCEPTED)


def _memory_of(names: List[String], hosts: List[String]) raises -> String:
    var got = memory_curve_hosts(
        Optional[List[String]](names.copy()), hosts, "--curve-hosts"
    )
    return _text(got.value())


def test_no_memory_curve_hosts_given_is_none_whatever_the_curve_hosts() raises:
    var none_any = memory_curve_hosts(
        Optional[List[String]](), List[String](), "--curve-hosts"
    )
    assert_false(Bool(none_any))
    var none_named = memory_curve_hosts(
        Optional[List[String]](), _l1("h-1"), "--curve-hosts"
    )
    assert_false(Bool(none_named))


def test_memory_curve_hosts_may_be_any_host_when_the_curve_names_none() raises:
    assert_equal(_memory_of(_l1("h-9"), List[String]()), "h-9")
    assert_equal(_memory_of(_l2("h-9", "h-2"), List[String]()), "h-2,h-9")


def test_memory_curve_hosts_must_sit_inside_the_curve_hosts() raises:
    var curve = _l2("h-1", "h-2")
    assert_equal(_memory_of(_l1("h-2"), curve), "h-2")
    assert_equal(_memory_of(_l2("h-2", "h-1"), curve), "h-1,h-2")
    var outside = _l3("h-3", "h-2", "h-4")
    assert_equal(
        _memory_refusal(outside, curve, "--curve-hosts"),
        'names "h-3", which --curve-hosts does not name',
    )
    assert_equal(
        _memory_refusal(outside, curve, "server.curve_hosts"),
        'names "h-3", which server.curve_hosts does not name',
    )
    assert_equal(
        _memory_refusal(_l3("h-3", "h-2", "h-1"), _l1("h-1"), "--curve-hosts"),
        'names "h-2", which --curve-hosts does not name',
    )


def test_memory_curve_hosts_are_read_like_the_curve_hosts() raises:
    var curve = _l2("h-1", "h-2")
    assert_equal(
        _memory_refusal(_l2("a", ""), curve, "--curve-hosts"),
        "holds an empty name",
    )
    assert_equal(
        _memory_refusal(_l2("a", "a"), curve, "--curve-hosts"),
        'names "a" twice',
    )
    assert_equal(
        _memory_refusal(_l1("Host"), curve, "--curve-hosts"),
        'host id "Host"' + ID_SHAPE,
    )
    assert_equal(
        _memory_refusal(List[String](), curve, "--curve-hosts"),
        "must name at least one",
    )
    assert_equal(
        _memory_refusal(_l2("h-1", "h-1"), List[String](), "--curve-hosts"),
        'names "h-1" twice',
    )


# ---------------------------------------------------------------------------
# Log level, boot mode, placement
# ---------------------------------------------------------------------------


def test_each_log_level_name_is_its_level_and_any_other_text_is_none() raises:
    assert_true(LogLevel.named("error").value() == LogLevel.Error)
    assert_true(LogLevel.named("warn").value() == LogLevel.Warn)
    assert_true(LogLevel.named("info").value() == LogLevel.Info)
    assert_true(LogLevel.named("debug").value() == LogLevel.Debug)
    assert_true(LogLevel.named("trace").value() == LogLevel.Trace)
    var bad = List[String]()
    bad.append("INFO")
    bad.append("")
    bad.append("verbose")
    bad.append("off")
    bad.append("3")
    bad.append(" info")
    bad.append("Info")
    for i in range(len(bad)):
        assert_false(Bool(LogLevel.named(bad[i])))


def test_a_log_level_writes_its_name() raises:
    assert_equal(LogLevel.Error.name(), "error")
    assert_equal(LogLevel.Warn.name(), "warn")
    assert_equal(LogLevel.Info.name(), "info")
    assert_equal(LogLevel.Debug.name(), "debug")
    assert_equal(String(LogLevel.Trace), "trace")
    assert_equal(
        String(LOG_LEVEL_MUST), "must be error, warn, info, debug or trace"
    )


def test_a_boot_mode_is_named_exactly() raises:
    assert_true(BootMode.named("initialise").value() == BootMode.Initialise)
    assert_true(BootMode.named("resume").value() == BootMode.Resume)
    assert_false(Bool(BootMode.named("Resume")))
    assert_false(Bool(BootMode.named("initialize")))
    assert_false(Bool(BootMode.named("")))
    assert_equal(BootMode.Initialise.name(), "initialise")
    assert_equal(String(BootMode.Resume), "resume")


def test_a_placement_is_named_exactly() raises:
    assert_true(Placement.named("js-sched").value() == Placement.JsSched)
    assert_true(Placement.named("registry").value() == Placement.Registry)
    assert_false(Bool(Placement.named("JsSched")))
    assert_false(Bool(Placement.named("js_sched")))
    assert_equal(Placement.JsSched.name(), "js-sched")
    assert_equal(String(Placement.Registry), "registry")


def _placement_outcome(given: Optional[Placement], place: String) -> String:
    """The warning, or the refusal as `refused: ...`, or `<none>`."""
    try:
        var warning = placement_given(given, place)
        if warning:
            return warning.value()
        return String(NONE)
    except e:
        return String("refused: ") + String(e)


def test_no_placement_given_leaves_nothing() raises:
    assert_equal(
        _placement_outcome(Optional[Placement](), "--placement"), NONE
    )


def test_the_js_sched_placement_leaves_a_warning_naming_the_flag_or_the_key() raises:
    assert_equal(
        _placement_outcome(Optional[Placement](Placement.JsSched), "--placement"),
        "--placement is deprecated and does nothing: js-sched is the only"
        " placement (drop the flag)",
    )
    assert_equal(
        _placement_outcome(
            Optional[Placement](Placement.JsSched), "server.placement"
        ),
        "server.placement is deprecated and does nothing: js-sched is the only"
        " placement (drop the key)",
    )


def test_the_registry_placement_is_refused_naming_the_flag_or_the_key() raises:
    assert_equal(
        _placement_outcome(Optional[Placement](Placement.Registry), "--placement"),
        "refused: --placement: the registry placement mode was removed;"
        " js-sched is the only placement (drop the flag)",
    )
    assert_equal(
        _placement_outcome(
            Optional[Placement](Placement.Registry), "server.placement"
        ),
        "refused: server.placement: the registry placement mode was removed;"
        " js-sched is the only placement (drop the key)",
    )


# ---------------------------------------------------------------------------
# Warnings and the texts of removed settings
# ---------------------------------------------------------------------------


def _feed_warning(on: Bool, place: String) -> String:
    var warning = estimate_feed_deprecated(on, place)
    if warning:
        return warning.value()
    return String(NONE)


def test_the_estimate_feed_warning_names_the_flag_or_the_key_to_drop_in_full() raises:
    assert_equal(
        _feed_warning(True, "--estimate-feed"),
        "--estimate-feed is deprecated and does nothing: no lease is costed by"
        " an estimate any more (drop the flag)",
    )
    assert_equal(
        _feed_warning(True, "server.estimate_feed"),
        "server.estimate_feed is deprecated and does nothing: no lease is"
        " costed by an estimate any more (drop the key)",
    )
    assert_equal(_feed_warning(False, "--estimate-feed"), NONE)
    assert_equal(_feed_warning(False, "server.estimate_feed"), NONE)


def test_the_ignored_line_names_the_item_and_why_it_is_ignored() raises:
    assert_equal(
        retired_ignored("--agent-token-file"),
        "--agent-token-file is ignored: agents are admitted by host"
        " certificate only (drop it)",
    )
    assert_equal(
        retired_ignored("/etc/pool.toml: join_token_file"),
        "/etc/pool.toml: join_token_file is ignored: agents are admitted by"
        " host certificate only (drop it)",
    )


def test_the_removed_settings_are_refused_with_rusts_text() raises:
    assert_equal(
        String(WAIT_BOUND_REMOVED),
        "the curve wait bound was removed: a job whose class books by its"
        " curve now waits until its curve fits a host, and is never booked by"
        " its flat number instead (drop the setting)",
    )
    assert_equal(
        String(AGENTLESS_REMOVED),
        "the agentless hosts-file pool was removed: run js-agent on each"
        " listed host and use --agent-pool-config, or a [[pool]] of kind ="
        ' "joined" (with its shape and max_machines)',
    )
    assert_equal(
        String(MIXED_UNSERVED),
        "a mixed pool (a class that books part of a host) is not served by"
        " this server yet",
    )


# ---------------------------------------------------------------------------
# Cents
# ---------------------------------------------------------------------------


def _cents(text: String) -> String:
    var got = cents(text)
    if got:
        return String(got.value())
    return String(NONE)


def test_cents_are_digits_with_at_most_two_decimals() raises:
    assert_equal(_cents("5"), "500")
    assert_equal(_cents("5.5"), "550")
    assert_equal(_cents("5.25"), "525")
    assert_equal(_cents("0"), "0")
    assert_equal(_cents("0.01"), "1")
    assert_equal(_cents("0.10"), "10")
    assert_equal(_cents("007.1"), "710")
    assert_equal(_cents("100"), "10000")


def test_cents_of_any_other_shape_are_none() raises:
    var bad = List[String]()
    bad.append("")
    bad.append(".5")
    bad.append("5.")
    bad.append("5.255")
    bad.append("1.2.3")
    bad.append("-1")
    bad.append("+1")
    bad.append("1e2")
    bad.append(" 1")
    bad.append("1 ")
    bad.append("a")
    bad.append("1,5")
    bad.append(".")
    for i in range(len(bad)):
        assert_equal(_cents(bad[i]), NONE)


def test_cents_stop_at_what_a_u64_holds() raises:
    assert_equal(_cents("184467440737095516.15"), "18446744073709551615")
    assert_equal(_cents("184467440737095516.16"), NONE)
    assert_equal(_cents("18446744073709551615"), NONE)
    assert_equal(_cents("184467440737095516"), "18446744073709551600")
    assert_equal(_cents("184467440737095517"), NONE)
    assert_equal(_cents("99999999999999999999"), NONE)


# ---------------------------------------------------------------------------
# The cold sizes
# ---------------------------------------------------------------------------


def _cold_memory_refusal(text: String) -> String:
    try:
        _ = parse_cold_on(text)
    except e:
        return String(e)
    return String(ACCEPTED)


def _cold_cpu_refusal(text: String) -> String:
    try:
        _ = parse_cold_cpu_on(text)
    except e:
        return String(e)
    return String(ACCEPTED)


def _cold_memory(text: String) raises -> OsValue:
    return parse_cold_on(text)


def _cold_cpu(text: String) raises -> OsValue:
    return parse_cold_cpu_on(text)


def test_a_cold_memory_entry_is_an_os_and_bytes() raises:
    var entry = _cold_memory("macos=4294967296")
    assert_equal(entry.os, "macos")
    assert_equal(entry.value, UInt64(4294967296))
    assert_true(entry == OsValue(String("macos"), UInt64(4294967296)))
    assert_equal(_cold_memory("macos=1073741824").value, UInt64(1073741824))
    assert_equal(_cold_memory("macos=+1073741824").value, UInt64(1073741824))
    assert_equal(_cold_memory("macos=18446744073709551615").value, U64_MAX)


def test_a_cold_memory_entry_that_is_malformed_or_too_small_is_refused() raises:
    assert_equal(
        _cold_memory_refusal("macos"),
        "must be OS=BYTES, such as macos=4294967296",
    )
    assert_equal(_cold_memory_refusal(""), "must be OS=BYTES, such as macos=4294967296")
    assert_equal(
        _cold_memory_refusal("macos=abc"), '"abc" is not a whole number of bytes'
    )
    assert_equal(
        _cold_memory_refusal("macos=-1"), '"-1" is not a whole number of bytes'
    )
    assert_equal(
        _cold_memory_refusal("macos="), '"" is not a whole number of bytes'
    )
    assert_equal(
        _cold_memory_refusal("macos=1.5"), '"1.5" is not a whole number of bytes'
    )
    assert_equal(
        _cold_memory_refusal("macos=1 "), '"1 " is not a whole number of bytes'
    )
    assert_equal(
        _cold_memory_refusal("macos=18446744073709551616"),
        '"18446744073709551616" is not a whole number of bytes',
    )
    assert_equal(
        _cold_memory_refusal("a=b=c"), '"b=c" is not a whole number of bytes'
    )
    assert_equal(
        _cold_memory_refusal("=4294967296"), "the operating system is empty"
    )
    assert_equal(
        _cold_memory_refusal("macos=1073741823"),
        "macos: 1073741823 is below the least, 1073741824 (1 GiB)",
    )
    assert_equal(
        _cold_memory_refusal("macos=0"),
        "macos: 0 is below the least, 1073741824 (1 GiB)",
    )


def _entry_refusal(os: String, bytes: UInt64) -> String:
    try:
        _ = cold_entry(os, bytes)
    except e:
        return String(e)
    return String(ACCEPTED)


def test_a_cold_entry_checks_the_name_before_the_bytes() raises:
    assert_equal(
        _entry_refusal("", UInt64(0)), "the operating system is empty"
    )
    assert_equal(
        _entry_refusal("macos", COLD_MEMORY_LEAST - 1),
        "macos: 1073741823 is below the least, 1073741824 (1 GiB)",
    )
    assert_equal(_entry_refusal("macos", COLD_MEMORY_LEAST), ACCEPTED)
    var least = cold_entry("macos", COLD_MEMORY_LEAST)
    assert_equal(least.value, UInt64(1073741824))
    assert_equal(least.os, "macos")


def test_a_cold_cpu_entry_is_an_os_and_millicores() raises:
    var entry = _cold_cpu("macos=1000")
    assert_equal(entry.os, "macos")
    assert_equal(entry.value, UInt64(1000))
    assert_equal(_cold_cpu("macos=250").value, UInt64(250))
    assert_equal(_cold_cpu("macos=4294967295").value, UInt64(4294967295))
    assert_equal(_cold_cpu("macos=+250").value, UInt64(250))


def test_a_cold_cpu_entry_that_is_malformed_or_out_of_range_is_refused() raises:
    assert_equal(
        _cold_cpu_refusal("macos"), "must be OS=MILLIS, such as macos=1000"
    )
    assert_equal(_cold_cpu_refusal(""), "must be OS=MILLIS, such as macos=1000")
    assert_equal(
        _cold_cpu_refusal("macos=abc"),
        '"abc" is not a whole number of millicores',
    )
    assert_equal(
        _cold_cpu_refusal("macos=-1"), '"-1" is not a whole number of millicores'
    )
    assert_equal(
        _cold_cpu_refusal("macos="), '"" is not a whole number of millicores'
    )
    assert_equal(
        _cold_cpu_refusal("macos=18446744073709551616"),
        '"18446744073709551616" is not a whole number of millicores',
    )
    assert_equal(
        _cold_cpu_refusal("=1000"), "the operating system is empty"
    )
    assert_equal(
        _cold_cpu_refusal("macos=249"),
        "macos: 249 is not from 250 (a quarter core) to 4294967295",
    )
    assert_equal(
        _cold_cpu_refusal("macos=0"),
        "macos: 0 is not from 250 (a quarter core) to 4294967295",
    )
    assert_equal(
        _cold_cpu_refusal("macos=4294967296"),
        "macos: 4294967296 is not from 250 (a quarter core) to 4294967295",
    )


def _cpu_entry_refusal(os: String, millis: UInt64) -> String:
    try:
        _ = cold_cpu_entry(os, millis)
    except e:
        return String(e)
    return String(ACCEPTED)


def test_a_cold_cpu_entry_checks_the_name_before_the_millicores() raises:
    assert_equal(
        _cpu_entry_refusal("", UInt64(0)), "the operating system is empty"
    )
    assert_equal(
        _cpu_entry_refusal("linux", COLD_CPU_LEAST - 1),
        "linux: 249 is not from 250 (a quarter core) to 4294967295",
    )
    assert_equal(
        _cpu_entry_refusal("linux", COLD_CPU_MOST + 1),
        "linux: 4294967296 is not from 250 (a quarter core) to 4294967295",
    )
    assert_equal(_cpu_entry_refusal("linux", COLD_CPU_LEAST), ACCEPTED)
    assert_equal(_cpu_entry_refusal("linux", COLD_CPU_MOST), ACCEPTED)
    assert_equal(cold_cpu_entry("linux", COLD_CPU_LEAST).value, UInt64(250))
    assert_equal(
        cold_cpu_entry("linux", COLD_CPU_MOST).value, UInt64(4294967295)
    )


def _entries(a: String, b: String, c: String) -> List[OsValue]:
    var out = List[OsValue]()
    out.append(OsValue(a.copy(), UInt64(1)))
    out.append(OsValue(b.copy(), UInt64(2)))
    out.append(OsValue(c.copy(), UInt64(3)))
    return out^


def test_per_os_sorts_by_name_and_keeps_each_value() raises:
    var on = per_os(_entries("macos", "linux", "windows"))
    assert_equal(len(on), 3)
    assert_equal(on[0].os, "linux")
    assert_equal(on[0].value, UInt64(2))
    assert_equal(on[1].os, "macos")
    assert_equal(on[1].value, UInt64(1))
    assert_equal(on[2].os, "windows")
    assert_equal(on[2].value, UInt64(3))
    assert_equal(len(per_os(List[OsValue]())), 0)


def _per_os_refusal(entries: List[OsValue]) -> String:
    try:
        _ = per_os(entries)
    except e:
        return String(e)
    return String(ACCEPTED)


def test_an_os_given_twice_is_refused_by_name() raises:
    assert_equal(
        _per_os_refusal(_entries("macos", "linux", "macos")),
        "macos is given twice",
    )
    assert_equal(_per_os_refusal(_entries("a", "b", "b")), "b is given twice")
    assert_equal(_per_os_refusal(_entries("a", "b", "c")), ACCEPTED)


# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------


def test_the_constants_are_the_values_the_settings_default_to() raises:
    assert_equal(DEFAULT_COLD_CPU_MILLIS, UInt64(22000))
    assert_equal(DEFAULT_COLD_MEMORY_BYTES, UInt64(4) << 30)
    assert_equal(COLD_MEMORY_LEAST, UInt64(1) << 30)
    assert_equal(COLD_CPU_LEAST, UInt64(250))
    assert_equal(COLD_CPU_MOST, UInt64(UInt32.MAX))
    assert_equal(DEFAULT_HELLO_BURST, UInt32(60))
    assert_equal(DEFAULT_HELLO_INTERVAL_MS, UInt64(1000))
    assert_equal(MIN_TOKEN_BYTES, 32)
    assert_equal(DEFAULT_PROFILE_STORE_BYTES, UInt64(268435456))
    assert_equal(DEFAULT_HISTORY_RETENTION_DAYS, UInt64(90))
    assert_equal(DEFAULT_BACKFILL_MARGIN_MS, UInt64(60000))
    assert_equal(DEFAULT_ALERT_REPEAT_MS, UInt64(3600000))
    assert_equal(DEFAULT_UNREACHABLE_AFTER_MS, UInt64(60000))
    assert_equal(DEFAULT_SILENCE_LIMIT_MS, UInt64(30 * 60 * 1000))
    assert_equal(MIN_SILENCE_LIMIT_MS, UInt64(10 * 60 * 1000))
    assert_equal(MAX_SILENCE_LIMIT_MS, UInt64(7 * 24 * 3600 * 1000))
    assert_equal(MAX_BALANCE, UInt64(4))
    assert_equal(MAX_SLACK_TOLERANCE_PPM, UInt64(1000000))
    assert_equal(MAX_KEY_SHARE_PERCENT, UInt64(100))


def main() raises:
    test_the_default_slack_is_a_tenth_above_the_cores()
    test_a_slack_is_read_as_thousandths_above_the_cores()
    test_a_slack_outside_one_to_two_or_not_a_decimal_is_refused()
    test_a_slack_prints_as_its_multiplier()
    test_the_default_pack_limit_is_one_half()
    test_a_pack_limit_is_read_as_thousandths_of_the_capacity()
    test_a_pack_limit_above_one_or_not_a_decimal_is_refused()
    test_a_pack_limit_prints_as_its_fraction()
    test_the_three_curve_modes_are_read_and_any_other_is_refused_in_full()
    test_the_three_kind_curve_modes_are_read_and_any_other_is_refused_in_full()
    test_a_curve_mode_writes_its_name()
    test_the_default_curve_setting_is_off_with_kind_curves_on_for_every_host()
    test_no_curve_hosts_given_is_every_host()
    test_curve_hosts_are_read_sorted_and_refused_by_one_path()
    test_no_memory_curve_hosts_given_is_none_whatever_the_curve_hosts()
    test_memory_curve_hosts_may_be_any_host_when_the_curve_names_none()
    test_memory_curve_hosts_must_sit_inside_the_curve_hosts()
    test_memory_curve_hosts_are_read_like_the_curve_hosts()
    test_each_log_level_name_is_its_level_and_any_other_text_is_none()
    test_a_log_level_writes_its_name()
    test_a_boot_mode_is_named_exactly()
    test_a_placement_is_named_exactly()
    test_no_placement_given_leaves_nothing()
    test_the_js_sched_placement_leaves_a_warning_naming_the_flag_or_the_key()
    test_the_registry_placement_is_refused_naming_the_flag_or_the_key()
    test_the_estimate_feed_warning_names_the_flag_or_the_key_to_drop_in_full()
    test_the_ignored_line_names_the_item_and_why_it_is_ignored()
    test_the_removed_settings_are_refused_with_rusts_text()
    test_cents_are_digits_with_at_most_two_decimals()
    test_cents_of_any_other_shape_are_none()
    test_cents_stop_at_what_a_u64_holds()
    test_a_cold_memory_entry_is_an_os_and_bytes()
    test_a_cold_memory_entry_that_is_malformed_or_too_small_is_refused()
    test_a_cold_entry_checks_the_name_before_the_bytes()
    test_a_cold_cpu_entry_is_an_os_and_millicores()
    test_a_cold_cpu_entry_that_is_malformed_or_out_of_range_is_refused()
    test_a_cold_cpu_entry_checks_the_name_before_the_millicores()
    test_per_os_sorts_by_name_and_keeps_each_value()
    test_an_os_given_twice_is_refused_by_name()
    test_the_constants_are_the_values_the_settings_default_to()
    print("test_numbers: PASS")
