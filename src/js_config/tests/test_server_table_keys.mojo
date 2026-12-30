# =============================================================================
# test_server_table_keys.mojo: the cold size, curves, usage, totals, alerts
# and job keys of `[server]` (the first part of `[server]` is in
# test_server_table.mojo).
#
# The ported cases of `a_ceiling_above_thirty_days_is_refused_naming_the_key`,
# `the_cold_size_keys_are_read_each_on_its_own_and_refused_out_of_range`,
# `the_cold_memory_of_each_os_is_read_and_refused_out_of_range`,
# `the_cold_cpu_of_each_os_is_read_and_refused_out_of_range` and
# `a_ttl_key_is_an_unknown_key` (crates/js-lease-server/src/file/
# server_tests.rs), and of the `[server]` cases of tests/server/
# config_refusals.rs, cpu_slack.rs, pack_limit.rs, placement_curves.rs,
# metrics_listen.rs and the retention, log level and dispatch tests, with the
# refusal of every key, the end of each range and one past it, and the order
# in which keys are read.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true
from toml import TomlValue, parse_toml

from js_config.numbers import OsValue
from js_config.server_table import (
    ServerKeys,
    SILENCE_LIMIT_MUST,
    read_server,
)

comptime REQUIRED = 'state_file = "js"\nboot = "initialise"\nclient_token_file = "t"\n'
comptime ACCEPTED = "accepted"


def _table(text: String) raises -> TomlValue:
    return parse_toml(text.as_bytes())


def _read(extra: String) raises -> ServerKeys:
    """The `[server]` table with its required keys and `extra`, read."""
    var table = _table(REQUIRED + extra)
    return read_server(table^)


def _refusal_of(text: String) raises -> String:
    """The refusal of the `[server]` table `text`; `accepted` when it reads."""
    var table = _table(text)
    try:
        _ = read_server(table^)
    except e:
        return String(e)
    return String(ACCEPTED)


def _refusal(extra: String) raises -> String:
    """The refusal of the table with its required keys and `extra`."""
    return _refusal_of(REQUIRED + extra)


def _pairs(entries: List[OsValue]) -> String:
    var out = String()
    for i in range(len(entries)):
        if i > 0:
            out += ","
        out += entries[i].os + "=" + String(entries[i].value)
    return out^


def _list(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


def _add(mut cases: List[List[String]], extra: String, said: String):
    var one = List[String]()
    one.append(extra)
    one.append(said)
    cases.append(one^)


def _check_all(cases: List[List[String]]) raises:
    """Each case is an `extra` and the refusal it must give, whole."""
    for i in range(len(cases)):
        assert_equal(_refusal(cases[i][0]), cases[i][1], cases[i][0])


# --- the cold size -----------------------------------------------------------


def test_the_cold_size_keys_are_read_each_on_its_own() raises:
    var farm = _read("cold_cpu_millis = 2000\ncold_memory_bytes = 8589934592")
    assert_equal(farm.cold_cpu_millis, UInt64(2000))
    assert_equal(farm.cold_memory_bytes, UInt64(8) << 30)
    var least = _read("cold_cpu_millis = 250\ncold_memory_bytes = 1073741824")
    assert_equal(least.cold_cpu_millis, UInt64(250))
    assert_equal(least.cold_memory_bytes, UInt64(1) << 30)
    assert_equal(_read("cold_cpu_millis = 4294967295").cold_cpu_millis, UInt64(4294967295))
    var cpu = _read("cold_cpu_millis = 2000")
    assert_equal(cpu.cold_cpu_millis, UInt64(2000))
    assert_equal(cpu.cold_memory_bytes, UInt64(4) << 30)
    var memory = _read("cold_memory_bytes = 8589934592")
    assert_equal(memory.cold_cpu_millis, UInt64(22000))
    assert_equal(memory.cold_memory_bytes, UInt64(8) << 30)
    assert_equal(
        _read("cold_memory_bytes = 9223372036854775807").cold_memory_bytes,
        UInt64(9223372036854775807),
    )


def test_a_cold_size_out_of_range_is_refused_naming_the_key() raises:
    var cpu = "server.cold_cpu_millis: must be from 250 to 4294967295"
    var memory = "server.cold_memory_bytes: must be from 1073741824 to 18446744073709551615"
    var cases = List[List[String]]()
    _add(cases, "cold_cpu_millis = 249", cpu)
    _add(cases, "cold_cpu_millis = 0", cpu)
    _add(cases, "cold_cpu_millis = 4294967296", cpu)
    _add(cases, "cold_cpu_millis = -1", "server.cold_cpu_millis: must not be negative")
    _add(cases, 'cold_cpu_millis = "2000"', "server.cold_cpu_millis: must be an integer")
    _add(cases, "cold_cpu_millis = 2.5", "server.cold_cpu_millis: must be an integer")
    _add(cases, "cold_memory_bytes = 1073741823", memory)
    _add(cases, "cold_memory_bytes = 0", memory)
    _add(cases, 'cold_memory_bytes = "8GiB"', "server.cold_memory_bytes: must be an integer")
    _add(cases, "cold_memory_bytes = -1", "server.cold_memory_bytes: must not be negative")
    _check_all(cases)


def test_the_cold_memory_of_each_os_is_read() raises:
    assert_equal(len(_read("").cold_memory_bytes_on), 0)
    var both = _read("cold_memory_bytes_on = { macos = 4294967296, linux = 1073741824 }")
    assert_equal(_pairs(both.cold_memory_bytes_on), "linux=1073741824,macos=4294967296")
    assert_equal(len(both.cold_cpu_millis_on), 0)


def test_the_cold_memory_of_each_os_is_refused_out_of_range() raises:
    var key = "server.cold_memory_bytes_on"
    var cases = List[List[String]]()
    _add(cases, 'cold_memory_bytes_on = { macos = "4GiB" }', key + ": macos: must be a whole number of bytes")
    _add(cases, "cold_memory_bytes_on = { macos = -1 }", key + ": macos: must be a whole number of bytes")
    _add(cases, "cold_memory_bytes_on = { macos = 2.5 }", key + ": macos: must be a whole number of bytes")
    _add(cases, "cold_memory_bytes_on = { macos = 1073741823 }",
            key + ": macos: 1073741823 is below the least, 1073741824 (1 GiB)",)
    _add(cases, 'cold_memory_bytes_on = { "" = 4294967296 }', key + ": the operating system is empty")
    _add(cases, "cold_memory_bytes_on = 4294967296", key + ": must be a table")
    _check_all(cases)


def test_the_first_cold_memory_entry_in_sorted_order_is_the_one_refused() raises:
    var said = _refusal(
        'cold_memory_bytes_on = { zeta = "x", alpha = 1073741823 }'
    )
    assert_equal(
        said,
        "server.cold_memory_bytes_on: alpha: 1073741823 is below the least,"
        " 1073741824 (1 GiB)",
    )


def test_the_cold_cpu_of_each_os_is_read_apart_from_the_memory() raises:
    assert_equal(len(_read("").cold_cpu_millis_on), 0)
    var both = _read(
        "cold_cpu_millis_on = { macos = 250, linux = 4294967295 }\n"
        + "cold_memory_bytes_on = { macos = 4294967296 }"
    )
    assert_equal(_pairs(both.cold_cpu_millis_on), "linux=4294967295,macos=250")
    assert_equal(_pairs(both.cold_memory_bytes_on), "macos=4294967296")


def test_the_cold_cpu_of_each_os_is_refused_out_of_range() raises:
    var key = "server.cold_cpu_millis_on"
    var range = "is not from 250 (a quarter core) to 4294967295"
    var cases = List[List[String]]()
    _add(cases, 'cold_cpu_millis_on = { macos = "1000m" }', key + ": macos: must be a whole number of millicores")
    _add(cases, "cold_cpu_millis_on = { macos = -1 }", key + ": macos: must be a whole number of millicores")
    _add(cases, "cold_cpu_millis_on = { macos = 249 }", key + ": macos: 249 " + range)
    _add(cases, "cold_cpu_millis_on = { macos = 4294967296 }", key + ": macos: 4294967296 " + range)
    _add(cases, 'cold_cpu_millis_on = { "" = 1000 }', key + ": the operating system is empty")
    _add(cases, "cold_cpu_millis_on = 1000", key + ": must be a table")
    _check_all(cases)


# --- curves ------------------------------------------------------------------


def test_the_curve_keys_are_read_each_on_its_own() raises:
    var s = _read(
        'placement_curves = "shadow"\nplacement_kind_curves = "off"\n'
        + 'curve_hosts = ["h-2", "h-1"]\nmemory_curve_hosts = ["h-2"]'
    )
    assert_equal(String(s.curves.mode.name()), "shadow")
    assert_equal(String(s.curves.kinds.name()), "off")
    assert_equal(_list(s.curves.hosts), "h-1,h-2")
    assert_equal(_list(s.curves.memory_hosts.value()), "h-2")
    for mode in ["off", "shadow", "on"]:
        var m = String(mode)
        assert_equal(
            String(_read('placement_curves = "' + m + '"').curves.mode.name()), m
        )
        assert_equal(
            String(_read('placement_kind_curves = "' + m + '"').curves.kinds.name()), m
        )
    var alone = _read('memory_curve_hosts = ["h-9"]')
    assert_equal(len(alone.curves.hosts), 0)
    assert_equal(_list(alone.curves.memory_hosts.value()), "h-9")


def test_the_curve_mode_keys_refuse_any_other_value() raises:
    var mode = "must be off, shadow or on; got "
    var cases = List[List[String]]()
    _add(cases, 'placement_curves = "On"', 'server.placement_curves: placement_curves ' + mode + '"On"')
    _add(cases, 'placement_curves = ""', 'server.placement_curves: placement_curves ' + mode + '""')
    _add(cases, "placement_curves = true", "server.placement_curves: must be a string")
    _add(cases, 'placement_kind_curves = "Shadow"',
            'server.placement_kind_curves: placement_kind_curves ' + mode + '"Shadow"',)
    _add(cases, 'placement_kind_curves = ""',
            'server.placement_kind_curves: placement_kind_curves ' + mode + '""',)
    _add(cases, "placement_kind_curves = 1", "server.placement_kind_curves: must be a string")
    _check_all(cases)


def test_the_host_list_refuses_what_names_no_host() raises:
    var long = String("")
    for _ in range(64):
        long += "a"
    var not_id = "must be 1 to 63 characters of [a-z0-9._-]"
    var cases = List[List[String]]()
    _add(cases, "curve_hosts = []", "server.curve_hosts: must name at least one")
    _add(cases, 'curve_hosts = ["a", "a"]', 'server.curve_hosts: names "a" twice')
    _add(cases, 'curve_hosts = [""]', "server.curve_hosts: holds an empty name")
    _add(cases, "curve_hosts = [1]", "server.curve_hosts: must be an array of strings")
    _add(cases, 'curve_hosts = "a"', "server.curve_hosts: must be an array of strings")
    _add(cases, 'curve_hosts = ["Host"]', 'server.curve_hosts: host id "Host" ' + not_id)
    _add(cases, 'curve_hosts = ["' + long + '"]',
            'server.curve_hosts: host id "' + long + '" ' + not_id,)
    _check_all(cases)
    var longest = String("")
    for _ in range(63):
        longest += "a"
    var ok = _read('curve_hosts = ["' + longest + '", "a.b_c-1"]')
    assert_equal(len(ok.curves.hosts), 2)


def test_the_memory_host_list_refuses_what_the_curve_list_refuses() raises:
    var cases = List[List[String]]()
    _add(cases, 'memory_curve_hosts = ["a", "a"]', 'server.memory_curve_hosts: names "a" twice')
    _add(cases, 'memory_curve_hosts = ["a", ""]', "server.memory_curve_hosts: holds an empty name")
    _add(cases, "memory_curve_hosts = []", "server.memory_curve_hosts: must name at least one")
    _add(cases, 'memory_curve_hosts = ["Host"]',
            'server.memory_curve_hosts: host id "Host" must be 1 to 63 characters of [a-z0-9._-]',)
    _add(cases, 'memory_curve_hosts = "h-1"', "server.memory_curve_hosts: must be an array of strings")
    _add(cases, 'curve_hosts = ["h-1"]\nmemory_curve_hosts = ["h-3", "h-1", "h-2"]',
            'server.memory_curve_hosts: names "h-2", which server.curve_hosts does not name',)
    _check_all(cases)
    var inside = _read('curve_hosts = ["h-1", "h-2"]\nmemory_curve_hosts = ["h-2"]')
    assert_equal(_list(inside.curves.memory_hosts.value()), "h-2")


def test_the_curve_keys_are_read_in_their_order() raises:
    # The mode is read before the kinds, the kinds before the hosts.
    var said = _refusal(
        'placement_curves = "x"\nplacement_kind_curves = "y"\ncurve_hosts = []'
    )
    assert_true(said.startswith("server.placement_curves: "))
    var kinds = _refusal('placement_kind_curves = "y"\ncurve_hosts = []')
    assert_true(kinds.startswith("server.placement_kind_curves: "))
    var hosts = _refusal("curve_hosts = []\nmemory_curve_hosts = []")
    assert_equal(hosts, "server.curve_hosts: must name at least one")


# --- usage, totals, alerts ---------------------------------------------------


def test_the_usage_keys_are_read_with_their_bounds() raises:
    var s = _read(
        'usage_db = "/u"\nprofile_store_bytes = 1\nhistory_retention_days = 365'
    )
    assert_equal(s.usage_db.value(), "/u")
    assert_equal(s.profile_store_bytes, UInt64(1))
    assert_equal(s.history_retention_days, UInt64(365))
    assert_true(_read("usage_off = true").usage_off)
    var max = "18446744073709551615"
    # A TOML integer is 64-bit signed, in the Rust reader too: its largest is
    # the most a file can give.
    assert_equal(
        _read("profile_store_bytes = 9223372036854775807").profile_store_bytes,
        UInt64(9223372036854775807),
    )
    var cases = List[List[String]]()
    _add(cases, "profile_store_bytes = 0", "server.profile_store_bytes: must be from 1 to " + max)
    _add(cases, "history_retention_days = 0", "server.history_retention_days: must be from 1 to " + max)
    _add(cases, "profile_store_bytes = -1", "server.profile_store_bytes: must not be negative")
    _add(cases, 'history_retention_days = "x"', "server.history_retention_days: must be an integer")
    _add(cases, "usage_db = 5", "server.usage_db: must be a string")
    _add(cases, 'usage_db = "/u"\nusage_off = true', "server.usage_db: not allowed with server.usage_off")
    _add(cases, "estimate_feed = true\nusage_off = true",
            "server.estimate_feed: not allowed with server.usage_off",)
    _check_all(cases)
    assert_equal(_refusal("estimate_feed = false\nusage_off = true"), ACCEPTED)


def test_the_usage_checks_come_in_their_order() raises:
    var said = _refusal(
        'usage_db = "/u"\nusage_off = true\nestimate_feed = true'
    )
    assert_equal(said, "server.usage_db: not allowed with server.usage_off")


def test_the_spend_totals_are_read_in_cents() raises:
    var s = _read(
        'max_spend_per_day_total = "12.50"\nmax_spend_per_month_total = "100"\n'
        + 'max_spend_since_go_total = "0.01"'
    )
    assert_equal(s.max_spend_per_day_total.value(), UInt64(1250))
    assert_equal(s.max_spend_per_month_total.value(), UInt64(10000))
    assert_equal(s.max_spend_since_go_total.value(), UInt64(1))
    var equal = _read('max_spend_per_day_total = "5"\nmax_spend_per_month_total = "5"')
    assert_equal(equal.max_spend_per_month_total.value(), UInt64(500))


def test_a_month_total_below_the_day_total_is_refused() raises:
    assert_equal(
        _refusal('max_spend_per_day_total = "10.00"\nmax_spend_per_month_total = "9.99"'),
        "server.max_spend_per_month_total: must not be below max_spend_per_day_total",
    )
    assert_equal(
        _refusal('max_spend_per_month_total = "1"'), ACCEPTED
    )
    assert_equal(
        _refusal('max_spend_per_day_total = "10"\nmax_spend_since_go_total = "1"'), ACCEPTED
    )


def test_a_spend_total_is_refused_when_not_a_decimal_above_zero() raises:
    var form = 'must be a decimal with at most two places, such as "12.00"'
    for k in ["max_spend_per_day_total", "max_spend_per_month_total", "max_spend_since_go_total"]:
        var key = String(k)
        assert_equal(_refusal(key + ' = "1.234"'), "server." + key + ": " + form, key)
        assert_equal(_refusal(key + ' = ".5"'), "server." + key + ": " + form, key)
        assert_equal(_refusal(key + ' = "-1"'), "server." + key + ": " + form, key)
        assert_equal(_refusal(key + ' = "0.00"'), "server." + key + ": must be above zero", key)
        assert_equal(_refusal(key + " = 5"), "server." + key + ": must be a string", key)


def test_the_alert_keys_need_the_alert_address() raises:
    assert_equal(
        _refusal('alert_webhook_token_file = "/t"'),
        "server.alert_webhook_token_file: needs server.alert_webhook_url",
    )
    assert_equal(
        _refusal('alert_repeat_after = "1h"'),
        "server.alert_repeat_after: needs server.alert_webhook_url",
    )
    assert_equal(
        _refusal('alert_repeat_after = "1h"\nalert_webhook_token_file = "/t"'),
        "server.alert_webhook_token_file: needs server.alert_webhook_url",
    )
    assert_equal(
        _refusal('alert_repeat_after = "soon"'),
        "server.alert_repeat_after: must be a positive duration such as 600s, 10m"
        " or 1h",
    )
    assert_equal(_refusal("alert_webhook_url = 5"), "server.alert_webhook_url: must be a string")


def test_an_alert_address_alone_is_kept_with_no_token_file_and_an_hour() raises:
    """Asserts `read_alerts`: a URL alone gives AlertKeys with no token file
    and the repeat of one hour (3600000 ms); no URL gives none.
    Catches a repeat default other than an hour and a token file invented."""
    var s = _read('alert_webhook_url = "https://hooks.example/x"')
    var alerts = s.alerts.value().copy()
    assert_equal(alerts.webhook_url, "https://hooks.example/x")
    assert_false(Bool(alerts.token_file))
    assert_equal(alerts.repeat_after, UInt64(3600000))
    assert_false(Bool(_read("").alerts))


def test_the_token_file_and_the_repeat_are_kept_as_written() raises:
    """Asserts the token file's path is kept as written (no check) and the
    repeat is read in milliseconds, with the URL as given.
    Catches a token file dropped (the old none) and a repeat left at the
    default."""
    var s = _read(
        'alert_webhook_url = "https://h/x"\n'
        'alert_webhook_token_file = "secrets/alert-token"\n'
        'alert_repeat_after = "90s"'
    )
    var alerts = s.alerts.value().copy()
    assert_equal(alerts.webhook_url, "https://h/x")
    assert_equal(alerts.token_file.value(), "secrets/alert-token")
    assert_equal(alerts.repeat_after, UInt64(90000))
    var only_file = _read(
        'alert_webhook_url = "https://h/x"\nalert_webhook_token_file = "t"'
    ).alerts.value().copy()
    assert_equal(only_file.token_file.value(), "t")
    assert_equal(only_file.repeat_after, UInt64(3600000))
    var only_repeat = _read(
        'alert_webhook_url = "https://h/x"\nalert_repeat_after = "10m"'
    ).alerts.value().copy()
    assert_false(Bool(only_repeat.token_file))
    assert_equal(only_repeat.repeat_after, UInt64(600000))


def test_a_bad_alert_repeat_is_refused_even_with_a_url() raises:
    """Asserts a repeat that is not a duration is refused with Rust's text
    when the URL is given.
    Catches a repeat read only when it is used."""
    assert_equal(
        _refusal(
            'alert_webhook_url = "https://h/x"\nalert_repeat_after = "soon"'
        ),
        "server.alert_repeat_after: must be a positive duration such as 600s,"
        " 10m or 1h",
    )


# --- the job keys ------------------------------------------------------------


def test_the_job_retention_keys_are_read_in_milliseconds() raises:
    var s = _read(
        'job_retention = "36h"\njob_feed_retention = "007"\n'
        + 'job_allocation_retention = "90m"\nmax_job_wall = "12h"'
    )
    assert_equal(s.job_retention, UInt64(129600000))
    assert_equal(s.job_feed_retention, UInt64(7))
    assert_equal(s.job_allocation_retention, UInt64(5400000))
    assert_equal(s.max_job_wall.value(), UInt64(43200000))
    assert_equal(_read('job_retention = "1m"').job_retention, UInt64(60000))
    assert_equal(_read('job_retention = "30d"').job_retention, UInt64(2592000000))
    assert_equal(_read('max_job_wall = "1s"').max_job_wall.value(), UInt64(1000))


def test_the_job_retention_keys_are_refused_with_what_they_must_be() raises:
    var retention = "must be a duration of at least one minute, such as 7d, 36h or 90m"
    var feed = "must be a whole number of feed changes to keep, at least 1, such as 100000"
    var wall = "must be a duration of at least one second, such as 30d, 12h or 90m"
    var cases = List[List[String]]()
    for bad in ["0", "0d", "59s", "59999ms", "soon", "7D", "+7d", "1.5d", ""]:
        _add(cases, 'job_retention = "' + String(bad) + '"', "server.job_retention: " + retention)
        _add(cases, 'job_allocation_retention = "' + String(bad) + '"',
                "server.job_allocation_retention: " + retention,)
    for bad in ["0", "000", "+5", "-5", "1.5", "5d", "many", "", "18446744073709551616"]:
        _add(cases, 'job_feed_retention = "' + String(bad) + '"', "server.job_feed_retention: " + feed)
    for bad in ["0", "0d", "999ms", "soon", "7D", "+1d", "-1d", "1.5d"]:
        _add(cases, 'max_job_wall = "' + String(bad) + '"', "server.max_job_wall: " + wall)
    _add(cases, "job_retention = 5", "server.job_retention: must be a string")
    _add(cases, "job_feed_retention = 5", "server.job_feed_retention: must be a string")
    _add(cases, "job_allocation_retention = 5", "server.job_allocation_retention: must be a string")
    _add(cases, "max_job_wall = 5", "server.max_job_wall: must be a string")
    _check_all(cases)


def test_the_sqlite_gate_needs_a_store() raises:
    assert_equal(
        _refusal("allow_sqlite_store = true"), "server.allow_sqlite_store: needs server.store"
    )
    var s = _read('store = "/s"\nallow_sqlite_store = true')
    assert_equal(s.store.value(), "/s")
    assert_true(s.allow_sqlite_store)
    assert_equal(_refusal('store = "/s"\nallow_sqlite_store = false'), ACCEPTED)
    assert_equal(_refusal("allow_sqlite_store = false"), ACCEPTED)
    assert_equal(_refusal("store = 5"), "server.store: must be a string")


def test_the_silence_limit_is_ten_minutes_to_seven_days() raises:
    var said = "server.silence_limit: " + String(SILENCE_LIMIT_MUST)
    assert_equal(String(SILENCE_LIMIT_MUST), "must be from 10m to 7d")
    assert_equal(_read('silence_limit = "10m"').silence_limit, UInt64(600000))
    assert_equal(_read('silence_limit = "600s"').silence_limit, UInt64(600000))
    assert_equal(_read('silence_limit = "604800s"').silence_limit, UInt64(604800000))
    assert_equal(_read('silence_limit = "168h"').silence_limit, UInt64(604800000))
    assert_equal(_refusal('silence_limit = "599s"'), said)
    assert_equal(_refusal('silence_limit = "599999ms"'), said)
    assert_equal(_refusal('silence_limit = "604801s"'), said)
    assert_equal(_refusal('silence_limit = "604800001ms"'), said)


def test_the_dispatch_keys_are_read_in_their_ranges() raises:
    var s = _read("dispatch_lease_secs = 3600\ndispatch_recheck_ms = 4999")
    assert_equal(s.dispatch_lease_secs, UInt64(3600))
    assert_equal(s.dispatch_recheck_ms, UInt64(4999))
    var low = _read("dispatch_lease_secs = 1\ndispatch_recheck_ms = 1")
    assert_equal(low.dispatch_lease_secs, UInt64(1))
    assert_equal(low.dispatch_recheck_ms, UInt64(1))
    var cases = List[List[String]]()
    _add(cases, "dispatch_lease_secs = 0", "server.dispatch_lease_secs: must be from 1 to 3600")
    _add(cases, "dispatch_lease_secs = 3601", "server.dispatch_lease_secs: must be from 1 to 3600")
    _add(cases, "dispatch_recheck_ms = 0", "server.dispatch_recheck_ms: must be from 1 to 4999")
    _add(cases, "dispatch_recheck_ms = 5000", "server.dispatch_recheck_ms: must be from 1 to 4999")
    _add(cases, "dispatch_recheck_ms = 'x'", "server.dispatch_recheck_ms: must be an integer")
    _add(cases, "dispatch_lease_secs = -1", "server.dispatch_lease_secs: must not be negative")
    _check_all(cases)


def test_the_log_level_is_one_of_five_exact_names() raises:
    for level in ["error", "warn", "info", "debug", "trace"]:
        var l = String(level)
        assert_equal(String(_read('log_level = "' + l + '"').log_level.name()), l)
    var said = "server.log_level: must be error, warn, info, debug or trace"
    for bad in ["verbose", "INFO", "", "off", "3", "info "]:
        assert_equal(_refusal('log_level = "' + String(bad) + '"'), said, String(bad))
    assert_equal(_refusal("log_level = 3"), "server.log_level: must be a string")


# --- the order in which keys are read ---------------------------------------


def test_the_first_refusal_in_reading_order_wins() raises:
    # `listen` is read before `tick`, `tick` before `max_connections`.
    assert_equal(
        _refusal('tick = "soon"\nlisten = "here"'),
        "server.listen: must be an address such as 127.0.0.1:7300",
    )
    assert_equal(
        _refusal("max_connections = 0\ntick = 0"),
        "server.tick: must be a string",
    )
    assert_equal(
        _refusal("max_requests = 0\nmax_connections = 0"),
        "server.max_connections: must be from 1 to 65535",
    )
    assert_equal(
        _refusal('log_level = "x"\nmax_lease_wall = "31d"'),
        "server.log_level: must be error, warn, info, debug or trace",
    )
    assert_equal(
        _refusal_of('boot = "later"\nclient_token_file = "t"'),
        "server.state_file: required",
    )


def main() raises:
    test_the_cold_size_keys_are_read_each_on_its_own()
    test_a_cold_size_out_of_range_is_refused_naming_the_key()
    test_the_cold_memory_of_each_os_is_read()
    test_the_cold_memory_of_each_os_is_refused_out_of_range()
    test_the_first_cold_memory_entry_in_sorted_order_is_the_one_refused()
    test_the_cold_cpu_of_each_os_is_read_apart_from_the_memory()
    test_the_cold_cpu_of_each_os_is_refused_out_of_range()
    test_the_curve_keys_are_read_each_on_its_own()
    test_the_curve_mode_keys_refuse_any_other_value()
    test_the_host_list_refuses_what_names_no_host()
    test_the_memory_host_list_refuses_what_the_curve_list_refuses()
    test_the_curve_keys_are_read_in_their_order()
    test_the_usage_keys_are_read_with_their_bounds()
    test_the_usage_checks_come_in_their_order()
    test_the_spend_totals_are_read_in_cents()
    test_a_month_total_below_the_day_total_is_refused()
    test_a_spend_total_is_refused_when_not_a_decimal_above_zero()
    test_the_alert_keys_need_the_alert_address()
    test_an_alert_address_alone_is_kept_with_no_token_file_and_an_hour()
    test_the_token_file_and_the_repeat_are_kept_as_written()
    test_a_bad_alert_repeat_is_refused_even_with_a_url()
    test_the_job_retention_keys_are_read_in_milliseconds()
    test_the_job_retention_keys_are_refused_with_what_they_must_be()
    test_the_sqlite_gate_needs_a_store()
    test_the_silence_limit_is_ten_minutes_to_seven_days()
    test_the_dispatch_keys_are_read_in_their_ranges()
    test_the_log_level_is_one_of_five_exact_names()
    test_the_first_refusal_in_reading_order_wins()
    print("test_server_table_keys: PASS")
