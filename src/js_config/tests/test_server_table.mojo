# =============================================================================
# test_server_table.mojo: the `[server]` table of the configuration file.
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
    SCHEDULER_ID_MUST,
    _expanded,
    read_server,
    rust_float_text,
)

comptime REQUIRED = 'state_file = "js"\nboot = "initialise"\nclient_token_file = "t"\n'
comptime ACCEPTED = "accepted"


def _known() -> String:
    return String(
        "listen, agent_listen, advertise_url, scheduler_id, state_file, boot,"
        " client_token_file, tls_cert, tls_key, agent_client_ca, tick,"
        " max_lease_wall, max_connections, handshake_timeout, header_timeout,"
        " read_timeout, write_timeout, max_requests, drain_timeout, drain_hold,"
        " agent_hello_burst, agent_hello_interval, require_host_credential,"
        " placement, estimate_feed, cpu_slack, pack_limit,"
        " backfill_bounds_enforced, backfill_margin, score_balance,"
        " score_slack_tolerance_ppm, key_share_percent, cold_cpu_millis,"
        " cold_memory_bytes, cold_memory_bytes_on, cold_cpu_millis_on,"
        " placement_curves, placement_kind_curves, curve_hosts,"
        " memory_curve_hosts, usage_db, usage_off, profile_store_bytes,"
        " history_retention_days, alert_webhook_url, alert_webhook_token_file,"
        " alert_repeat_after, max_spend_per_day_total,"
        " max_spend_per_month_total, max_spend_since_go_total, job_retention,"
        " job_feed_retention, job_allocation_retention, job_listen,"
        " max_job_wall, store, allow_sqlite_store, store_unreachable_after,"
        " log_level, silence_limit, dispatch_lease_secs, dispatch_recheck_ms,"
        " metrics_listen, ready_listen"
    )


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


# --- the removed key, the unknown keys, the required keys --------------------


def test_a_ceiling_above_thirty_days_is_refused_naming_the_key() raises:
    var wall = "server.max_lease_wall: must not be longer than 30 days"
    assert_equal(
        _refusal('max_lease_wall = "30d"'),
        "server.max_lease_wall: must be a positive duration such as 600s, 10m or 1h",
    )
    assert_equal(
        _read('max_lease_wall = "2592000s"').max_lease_wall.value(),
        UInt64(2592000000),
    )
    assert_equal(_refusal('max_lease_wall = "2592001s"'), wall)
    assert_equal(_refusal('max_lease_wall = "2592000001ms"'), wall)
    assert_equal(_refusal('max_lease_wall = "721h"'), wall)
    assert_equal(
        _refusal('max_lease_wall = "soon"'),
        "server.max_lease_wall: must be a positive duration such as 600s, 10m"
        " or 1h",
    )
    assert_equal(
        _refusal("max_lease_wall = 5"),
        "server.max_lease_wall: must be a string",
    )
    assert_false(Bool(_read("").max_lease_wall))


def test_an_unknown_key_is_refused_with_the_whole_list_of_known_keys() raises:
    assert_equal(
        _refusal('status_token_file = "/x"'),
        "server.status_token_file: unknown field; known: " + _known(),
    )


def test_the_first_unknown_key_in_sorted_order_is_the_one_named() raises:
    var said = _refusal('zeta = 1\nalpha = 2')
    assert_true(said.startswith("server.alpha: unknown field; known: "))


def test_a_ttl_key_is_an_unknown_key() raises:
    var known = "known: "
    var keys = List[String]()
    keys.append(String("default_ttl"))
    keys.append(String("max_ttl"))
    for i in range(len(keys)):
        var said = _refusal(keys[i] + ' = "60s"')
        assert_true(
            said.startswith("server." + keys[i] + ": unknown field; " + known),
            said,
        )
        var list = String(said[byte = said.find(known) :])
        assert_false("ttl" in list, said)


def test_the_removed_wait_bound_is_refused_whatever_its_value() raises:
    var expected = (
        "server.curve_max_wait_seconds: the curve wait bound was removed: a"
        " job whose class books by its curve now waits until its curve fits a"
        " host, and is never booked by its flat number instead (drop the"
        " setting)"
    )
    var values = List[String]()
    for v in ["0", "30", "300", "301", "-1", "30.5", '"30"', "true"]:
        values.append(String(v))
    for mode in ["off", "shadow", "on"]:
        for i in range(len(values)):
            var extra = (
                'placement_curves = "'
                + String(mode)
                + '"\ncurve_max_wait_seconds = '
                + values[i]
            )
            assert_equal(_refusal(extra), expected, extra)


def test_the_removed_wait_bound_is_told_before_an_unknown_key() raises:
    var said = _refusal("alpha = 1\ncurve_max_wait_seconds = 30")
    assert_true(said.startswith("server.curve_max_wait_seconds: the curve wait bound"))


def test_each_required_key_is_refused_when_absent() raises:
    assert_equal(
        _refusal_of('boot = "initialise"\nclient_token_file = "t"\n'),
        "server.state_file: required",
    )
    assert_equal(
        _refusal_of('state_file = "js"\nclient_token_file = "t"\n'),
        "server.boot: required",
    )
    assert_equal(
        _refusal_of('state_file = "js"\nboot = "initialise"\n'),
        "server.client_token_file: required",
    )
    assert_equal(_refusal_of(""), "server.state_file: required")


def test_a_required_key_of_the_wrong_type_is_refused() raises:
    assert_equal(
        _refusal_of('state_file = 1\nboot = "initialise"\nclient_token_file = "t"'),
        "server.state_file: must be a string",
    )
    assert_equal(
        _refusal_of('state_file = "js"\nboot = 1\nclient_token_file = "t"'),
        "server.boot: must be a string",
    )
    assert_equal(
        _refusal_of('state_file = "js"\nboot = "resume"\nclient_token_file = 1'),
        "server.client_token_file: must be a string",
    )


def test_the_boot_mode_is_initialise_or_resume() raises:
    assert_equal(String(_read("").boot.name()), "initialise")
    var resumed = _refusal_of(
        'state_file = "js"\nboot = "resume"\nclient_token_file = "t"'
    )
    assert_equal(resumed, ACCEPTED)
    for bad in ["later", "Initialise", "", "resume "]:
        assert_equal(
            _refusal_of(
                'state_file = "js"\nclient_token_file = "t"\nboot = "'
                + String(bad)
                + '"'
            ),
            "server.boot: must be initialise or resume",
            String(bad),
        )


# --- listeners ---------------------------------------------------------------


def test_the_listen_addresses_default_and_are_read() raises:
    var s = _read("")
    assert_equal(String(s.listen), "127.0.0.1:7300")
    assert_false(Bool(s.agent_listen))
    assert_false(Bool(s.metrics_listen))
    assert_false(Bool(s.ready_listen))
    assert_false(Bool(s.job_listen))
    var t = _read(
        'listen = "10.0.0.1:1"\nagent_listen = "[::1]:7301"\njob_listen ='
        ' "127.0.0.1:0"'
    )
    assert_equal(String(t.listen), "10.0.0.1:1")
    assert_equal(String(t.agent_listen.value()), "[::1]:7301")
    assert_equal(String(t.job_listen.value()), "127.0.0.1:0")


def test_an_address_that_is_not_an_address_is_refused_naming_the_key() raises:
    var form = "must be an address such as 127.0.0.1:7300"
    for key in ["listen", "agent_listen", "job_listen", "metrics_listen", "ready_listen"]:
        var k = String(key)
        assert_equal(
            _refusal(k + ' = "here"'), "server." + k + ": " + form, k
        )
        assert_equal(
            _refusal(k + ' = "127.0.0.1"'), "server." + k + ": " + form, k
        )
        assert_equal(
            _refusal(k + ' = "127.0.0.1:65536"'), "server." + k + ": " + form, k
        )
        assert_equal(
            _refusal(k + " = 7301"), "server." + k + ": must be a string", k
        )


def test_the_metrics_address_must_be_private() raises:
    var reason = (
        "is not a private address: the metrics take no token, so they are"
        " served on a private address only"
    )
    for public in ["192.0.2.1:9100", "[2001:db8::1]:9100"]:
        var p = String(public)
        assert_equal(
            _refusal('metrics_listen = "' + p + '"'),
            "server.metrics_listen: " + p + " " + reason,
            p,
        )
    for ok in [
        "127.0.0.1:9100",
        "10.0.0.5:9100",
        "172.16.0.1:9100",
        "192.168.1.1:9100",
        "169.254.1.1:9100",
        "100.64.0.1:9100",
        "[fd00::1]:9100",
        "[fe80::1]:9100",
        "[::1]:9100",
        "0.0.0.0:9100",
    ]:
        var a = String(ok)
        assert_equal(_refusal('metrics_listen = "' + a + '"'), ACCEPTED, a)
    for edge in ["172.15.0.1:9100", "172.32.0.1:9100", "100.128.0.1:9100", "100.63.0.1:9100"]:
        var a = String(edge)
        assert_equal(
            _refusal('metrics_listen = "' + a + '"'),
            "server.metrics_listen: " + a + " " + reason,
            a,
        )
    assert_equal(
        String(_read('metrics_listen = "10.0.0.5:9100"').metrics_listen.value()),
        "10.0.0.5:9100",
    )


def test_the_ready_address_must_be_loopback() raises:
    var reason = (
        "is not a loopback address: the readiness route takes no token, so it"
        " is served on a loopback address only"
    )
    for outside in ["10.0.0.5:9100", "0.0.0.0:9100", "[2001:db8::1]:9100"]:
        var a = String(outside)
        assert_equal(
            _refusal('ready_listen = "' + a + '"'),
            "server.ready_listen: " + a + " " + reason,
            a,
        )
    for ok in ["127.0.0.1:9100", "127.9.9.9:1", "[::1]:9100"]:
        var a = String(ok)
        assert_equal(_refusal('ready_listen = "' + a + '"'), ACCEPTED, a)
    assert_equal(
        String(_read('ready_listen = "127.0.0.1:7400"').ready_listen.value()),
        "127.0.0.1:7400",
    )


def test_the_advertised_address_is_a_string_and_is_not_checked_here() raises:
    assert_equal(_refusal("advertise_url = 5"), "server.advertise_url: must be a string")
    assert_equal(_refusal('advertise_url = "not a url"'), ACCEPTED)
    assert_equal(
        _read('advertise_url = "https://js.example:7300"').advertise_url.value(),
        "https://js.example:7300",
    )
    assert_false(Bool(_read("").advertise_url))


def test_the_scheduler_id_defaults_and_is_checked() raises:
    assert_equal(_read("").scheduler_id, "js")
    assert_equal(_read('scheduler_id = "sched.one_2-x"').scheduler_id, "sched.one_2-x")
    assert_equal(_read('scheduler_id = "Upper"').scheduler_id, "Upper")
    var longest = String("")
    for _ in range(64):
        longest += "a"
    assert_equal(_read('scheduler_id = "' + longest + '"').scheduler_id, longest)
    var too_long = longest + "a"
    var reason = "server.scheduler_id: " + String(SCHEDULER_ID_MUST)
    assert_equal(_refusal('scheduler_id = "' + too_long + '"'), reason)
    assert_equal(_refusal('scheduler_id = "has space"'), reason)
    assert_equal(_refusal('scheduler_id = ""'), reason)
    assert_equal(_refusal('scheduler_id = "a/b"'), reason)
    assert_equal(_refusal('scheduler_id = "caf\u00e9"'), reason)
    assert_equal(_refusal("scheduler_id = 5"), "server.scheduler_id: must be a string")
    assert_equal(
        String(SCHEDULER_ID_MUST), "an id is 1 to 64 letters, digits, '.', '_' or '-'"
    )


# --- TLS ---------------------------------------------------------------------


def test_the_certificate_and_the_key_come_as_a_pair() raises:
    assert_equal(
        _refusal('tls_cert = "/c"'), "server.tls_key: required with server.tls_cert"
    )
    assert_equal(
        _refusal('tls_key = "/k"'), "server.tls_cert: required with server.tls_key"
    )
    var s = _read('tls_cert = "/c"\ntls_key = "/k"')
    assert_true(s.has_tls())
    assert_equal(s.tls_cert.value(), "/c")
    assert_equal(s.tls_key.value(), "/k")
    assert_false(_read("").has_tls())
    assert_equal(_refusal("tls_cert = 1"), "server.tls_cert: must be a string")
    assert_equal(
        _refusal('tls_cert = "/c"\ntls_key = 1'), "server.tls_key: must be a string"
    )


def test_the_client_ca_needs_the_certificate_and_the_key() raises:
    var said = (
        "server.agent_client_ca: requires server.tls_cert and server.tls_key:"
        " a certificate is asked for over TLS only"
    )
    assert_equal(_refusal('agent_client_ca = "/ca"'), said)
    assert_equal(_refusal('agent_client_ca = "/ca"\ntls_cert = "/c"'), "server.tls_key: required with server.tls_cert")
    var s = _read('agent_client_ca = "/ca"\ntls_cert = "/c"\ntls_key = "/k"')
    assert_equal(s.agent_client_ca.value(), "/ca")
    assert_false(Bool(_read("").agent_client_ca))


# --- limits and durations ----------------------------------------------------


def test_every_limit_and_duration_has_its_default() raises:
    var s = _read("")
    assert_equal(s.tick, UInt64(5000))
    assert_equal(s.max_connections, UInt16(256))
    assert_equal(s.max_requests, UInt32(100))
    assert_equal(s.handshake_timeout, UInt64(10000))
    assert_equal(s.header_timeout, UInt64(10000))
    assert_equal(s.read_timeout, UInt64(30000))
    assert_equal(s.write_timeout, UInt64(10000))
    assert_equal(s.drain_timeout, UInt64(10000))
    assert_equal(s.drain_hold, UInt64(15000))
    assert_false(Bool(s.agent_hello_burst))
    assert_false(Bool(s.agent_hello_interval))
    assert_false(Bool(s.require_host_credential))
    assert_false(Bool(s.placement))
    assert_false(Bool(s.estimate_feed))
    assert_false(Bool(s.cpu_slack))
    assert_false(Bool(s.pack_limit))
    assert_false(Bool(s.backfill_bounds_enforced))
    assert_false(Bool(s.backfill_margin))
    assert_false(Bool(s.score_balance))
    assert_false(Bool(s.score_slack_tolerance_ppm))
    assert_false(Bool(s.key_share_percent))
    assert_equal(s.cold_cpu_millis, UInt64(22000))
    assert_equal(s.cold_memory_bytes, UInt64(4) << 30)
    assert_equal(len(s.cold_memory_bytes_on), 0)
    assert_equal(len(s.cold_cpu_millis_on), 0)
    assert_equal(String(s.curves.mode.name()), "off")
    assert_equal(String(s.curves.kinds.name()), "on")
    assert_equal(len(s.curves.hosts), 0)
    assert_false(Bool(s.curves.memory_hosts))
    assert_false(Bool(s.usage_db))
    assert_false(s.usage_off)
    assert_equal(s.profile_store_bytes, UInt64(268435456))
    assert_equal(s.history_retention_days, UInt64(90))
    assert_false(Bool(s.max_spend_per_day_total))
    assert_false(Bool(s.max_spend_per_month_total))
    assert_false(Bool(s.max_spend_since_go_total))
    assert_false(Bool(s.alert_webhook_url))
    assert_equal(s.alert_repeat_after, UInt64(3600000))
    assert_equal(s.job_retention, UInt64(604800000))
    assert_equal(s.job_feed_retention, UInt64(100000))
    assert_equal(s.job_allocation_retention, UInt64(1209600000))
    assert_false(Bool(s.max_job_wall))
    assert_false(Bool(s.store))
    assert_false(s.allow_sqlite_store)
    assert_equal(s.store_unreachable_after, UInt64(60000))
    assert_equal(s.silence_limit, UInt64(1800000))
    assert_equal(s.dispatch_lease_secs, UInt64(10))
    assert_equal(s.dispatch_recheck_ms, UInt64(500))
    assert_equal(String(s.log_level.name()), "info")
    assert_false(Bool(s.max_lease_wall))
    assert_equal(s.state_file, "js")
    assert_equal(s.client_token_file, "t")


def test_the_durations_are_read_in_milliseconds() raises:
    var s = _read(
        'tick = "90"\nhandshake_timeout = "250ms"\nheader_timeout = "2m"\n'
        + 'read_timeout = "1h"\nwrite_timeout = "7s"\ndrain_timeout = "3s"\n'
        + 'drain_hold = "4s"\nagent_hello_interval = "2s"\nbackfill_margin = "5m"\n'
        + 'store_unreachable_after = "9s"'
    )
    assert_equal(s.tick, UInt64(90000))
    assert_equal(s.handshake_timeout, UInt64(250))
    assert_equal(s.header_timeout, UInt64(120000))
    assert_equal(s.read_timeout, UInt64(3600000))
    assert_equal(s.write_timeout, UInt64(7000))
    assert_equal(s.drain_timeout, UInt64(3000))
    assert_equal(s.drain_hold, UInt64(4000))
    assert_equal(s.agent_hello_interval.value(), UInt64(2000))
    assert_equal(s.backfill_margin.value(), UInt64(300000))
    assert_equal(s.store_unreachable_after, UInt64(9000))


def test_a_duration_key_refuses_a_bad_duration_and_a_non_string() raises:
    var form = "must be a positive duration such as 600s, 10m or 1h"
    var keys = List[String]()
    for k in [
        "tick",
        "handshake_timeout",
        "header_timeout",
        "read_timeout",
        "write_timeout",
        "drain_timeout",
        "drain_hold",
        "agent_hello_interval",
        "backfill_margin",
        "store_unreachable_after",
        "silence_limit",
    ]:
        keys.append(String(k))
    for i in range(len(keys)):
        var k = keys[i]
        assert_equal(_refusal(k + ' = "soon"'), "server." + k + ": " + form, k)
        assert_equal(_refusal(k + ' = "0s"'), "server." + k + ": " + form, k)
        assert_equal(_refusal(k + ' = "-5s"'), "server." + k + ": " + form, k)
        assert_equal(_refusal(k + " = 5"), "server." + k + ": must be a string", k)


def test_the_connection_count_is_one_to_sixty_five_thousand() raises:
    var said = "server.max_connections: must be from 1 to 65535"
    assert_equal(_read("max_connections = 1").max_connections, UInt16(1))
    assert_equal(_read("max_connections = 65535").max_connections, UInt16(65535))
    assert_equal(_refusal("max_connections = 0"), said)
    assert_equal(_refusal("max_connections = 65536"), said)
    assert_equal(_refusal("max_connections = 70000"), said)
    assert_equal(
        _refusal('max_connections = "many"'), "server.max_connections: must be an integer"
    )
    assert_equal(
        _refusal("max_connections = -1"), "server.max_connections: must not be negative"
    )


def test_the_request_count_is_one_to_four_billion() raises:
    var said = "server.max_requests: must be from 1 to 4294967295"
    assert_equal(_read("max_requests = 1").max_requests, UInt32(1))
    assert_equal(_read("max_requests = 4294967295").max_requests, UInt32(4294967295))
    assert_equal(_refusal("max_requests = 0"), said)
    assert_equal(_refusal("max_requests = 4294967296"), said)
    assert_equal(_refusal('max_requests = "many"'), "server.max_requests: must be an integer")
    assert_equal(_refusal("max_requests = -1"), "server.max_requests: must not be negative")
    assert_equal(_refusal("max_requests = 1.5"), "server.max_requests: must be an integer")


def test_the_hello_burst_is_one_to_four_billion_when_given() raises:
    var said = "server.agent_hello_burst: must be from 1 to 4294967295"
    assert_equal(_read("agent_hello_burst = 1").agent_hello_burst.value(), UInt32(1))
    assert_equal(
        _read("agent_hello_burst = 4294967295").agent_hello_burst.value(),
        UInt32(4294967295),
    )
    assert_equal(_refusal("agent_hello_burst = 0"), said)
    assert_equal(_refusal("agent_hello_burst = 4294967296"), said)
    assert_equal(
        _refusal('agent_hello_burst = "x"'), "server.agent_hello_burst: must be an integer"
    )


def test_a_boolean_key_refuses_a_non_boolean() raises:
    for k in ["require_host_credential", "estimate_feed", "backfill_bounds_enforced", "usage_off", "allow_sqlite_store"]:
        var key = String(k)
        assert_equal(
            _refusal(key + ' = "yes"'), "server." + key + ": must be true or false", key
        )
        assert_equal(
            _refusal(key + " = 1"), "server." + key + ": must be true or false", key
        )
    assert_true(_read("require_host_credential = true").require_host_credential.value())
    assert_false(_read("require_host_credential = false").require_host_credential.value())
    assert_true(_read("backfill_bounds_enforced = true").backfill_bounds_enforced.value())
    assert_false(_read("backfill_bounds_enforced = false").backfill_bounds_enforced.value())
    assert_true(_read("estimate_feed = true").estimate_feed.value())


# --- placement, slack, limit, tunings ---------------------------------------


def test_the_placement_key_takes_js_sched_and_refuses_the_rest() raises:
    assert_true(Bool(_read('placement = "js-sched"').placement))
    assert_equal(
        _refusal('placement = "registry"'),
        "server.placement: the registry placement mode was removed; js-sched"
        " is the only placement (drop the key)",
    )
    assert_equal(_refusal('placement = "other"'), "server.placement: must be js-sched")
    assert_equal(_refusal('placement = "JS-SCHED"'), "server.placement: must be js-sched")
    assert_equal(_refusal("placement = 3"), "server.placement: must be a string")


def test_the_cpu_slack_is_read_as_the_flag_reads_its_text() raises:
    assert_equal(_read("cpu_slack = 1.1").cpu_slack.value().above_permille, UInt32(100))
    assert_equal(_read("cpu_slack = 1.0").cpu_slack.value().above_permille, UInt32(0))
    assert_equal(_read("cpu_slack = 1.25").cpu_slack.value().above_permille, UInt32(250))
    assert_equal(_read("cpu_slack = 2").cpu_slack.value().above_permille, UInt32(1000))
    assert_equal(_read("cpu_slack = 2.0").cpu_slack.value().above_permille, UInt32(1000))
    assert_equal(_read("cpu_slack = 1").cpu_slack.value().above_permille, UInt32(0))


def test_a_cpu_slack_out_of_range_is_refused_with_its_text() raises:
    var head = (
        "server.cpu_slack: cpu_slack must be a multiplier of the cores from"
        " 1.0 to 2.0, with at most three decimals, such as 1.1; got "
    )
    assert_equal(_refusal("cpu_slack = 0.9"), head + '"0.9"')
    assert_equal(_refusal("cpu_slack = 2.5"), head + '"2.5"')
    assert_equal(_refusal("cpu_slack = 2.001"), head + '"2.001"')
    assert_equal(_refusal("cpu_slack = 3"), head + '"3"')
    assert_equal(_refusal("cpu_slack = 0"), head + '"0"')
    assert_equal(_refusal("cpu_slack = -1"), head + '"-1"')
    assert_equal(_refusal("cpu_slack = nan"), head + '"NaN"')
    assert_equal(_refusal("cpu_slack = inf"), head + '"inf"')
    assert_equal(_refusal("cpu_slack = 1.0001"), head + '"1.0001"')
    assert_equal(_refusal("cpu_slack = 1e3"), head + '"1000"')


def test_a_cpu_slack_that_is_not_a_number_is_refused() raises:
    var said = "server.cpu_slack: must be a number such as 1.1"
    for value in ['"abc"', '""', '"1.1"', "true", "[1]"]:
        assert_equal(_refusal("cpu_slack = " + String(value)), said, String(value))


def test_the_pack_limit_is_read_as_the_flag_reads_its_text() raises:
    assert_equal(_read("pack_limit = 0.8").pack_limit.value().permille, UInt32(800))
    assert_equal(_read("pack_limit = 0.0").pack_limit.value().permille, UInt32(0))
    assert_equal(_read("pack_limit = 0.65").pack_limit.value().permille, UInt32(650))
    assert_equal(_read("pack_limit = 1").pack_limit.value().permille, UInt32(1000))
    assert_equal(_read("pack_limit = 1.0").pack_limit.value().permille, UInt32(1000))
    assert_equal(_read("pack_limit = 0").pack_limit.value().permille, UInt32(0))


def test_a_pack_limit_out_of_range_is_refused_with_its_text() raises:
    var head = (
        "server.pack_limit: pack_limit must be a fraction of the host's"
        " capacity from 0.0 to 1.0, with at most three decimals, such as 0.5;"
        " got "
    )
    assert_equal(_refusal("pack_limit = 1.5"), head + '"1.5"')
    assert_equal(_refusal("pack_limit = 1.001"), head + '"1.001"')
    assert_equal(_refusal("pack_limit = 2"), head + '"2"')
    assert_equal(_refusal("pack_limit = nan"), head + '"NaN"')
    assert_equal(_refusal("pack_limit = 0.0001"), head + '"0.0001"')
    assert_equal(_refusal("pack_limit = -0.5"), head + '"-0.5"')


def test_a_pack_limit_that_is_not_a_number_is_refused() raises:
    var said = "server.pack_limit: must be a number such as 0.5"
    for value in ['"abc"', '""', '"0.8"', "true"]:
        assert_equal(_refusal("pack_limit = " + String(value)), said, String(value))


def test_the_float_text_is_the_text_rust_writes() raises:
    var zero = Float64(0.0)
    var one = Float64(1.0)
    var minus = Float64(-1.0)
    assert_equal(rust_float_text(1.1), "1.1")
    assert_equal(rust_float_text(1.0), "1")
    assert_equal(rust_float_text(0.5), "0.5")
    assert_equal(rust_float_text(2.0), "2")
    assert_equal(rust_float_text(1000.0), "1000")
    assert_equal(rust_float_text(0.0001), "0.0001")
    assert_equal(rust_float_text(-0.5), "-0.5")
    assert_equal(rust_float_text(1e16), "10000000000000000")
    assert_equal(rust_float_text(1e-7), "0.0000001")
    assert_equal(rust_float_text(1.5e-7), "0.00000015")
    assert_equal(rust_float_text(1.25e17), "125000000000000000")
    assert_equal(rust_float_text(zero / zero), "NaN")
    assert_equal(rust_float_text(one / zero), "inf")
    assert_equal(rust_float_text(minus / zero), "-inf")


def test_an_exponent_is_written_out_as_a_decimal_with_its_sign() raises:
    # The point falls inside the digits, beyond them, and before them.
    assert_equal(_expanded("1.2345", "+2"), "123.45")
    assert_equal(_expanded("1.2345", "+0"), "1.2345")
    assert_equal(_expanded("1.5", "+3"), "1500")
    assert_equal(_expanded("1.5", "-7"), "0.00000015")
    # A negative mantissa keeps its sign in each of them.
    assert_equal(_expanded("-1.2345", "+2"), "-123.45")
    assert_equal(_expanded("-1.5", "+3"), "-1500")
    assert_equal(_expanded("-1.5", "-7"), "-0.00000015")
    assert_equal(rust_float_text(-1.5e-7), "-0.00000015")
    assert_equal(rust_float_text(-1e16), "-10000000000000000")


def test_the_scoring_tunings_are_read_in_their_ranges() raises:
    var s = _read(
        "score_balance = 4\nscore_slack_tolerance_ppm = 1000000\nkey_share_percent = 100"
    )
    assert_equal(s.score_balance.value(), UInt32(4))
    assert_equal(s.score_slack_tolerance_ppm.value(), UInt32(1000000))
    assert_equal(s.key_share_percent.value(), UInt32(100))
    var z = _read(
        "score_balance = 0\nscore_slack_tolerance_ppm = 0\nkey_share_percent = 0"
    )
    assert_equal(z.score_balance.value(), UInt32(0))
    assert_equal(z.score_slack_tolerance_ppm.value(), UInt32(0))
    assert_equal(z.key_share_percent.value(), UInt32(0))


def test_the_scoring_tunings_are_refused_one_past_their_ranges() raises:
    var cases = List[List[String]]()
    _add(cases, "score_balance = 5", "server.score_balance: must be from 0 to 4")
    _add(cases, "score_slack_tolerance_ppm = 1000001",
            "server.score_slack_tolerance_ppm: must be from 0 to 1000000",)
    _add(cases, "key_share_percent = 101", "server.key_share_percent: must be from 0 to 100")
    _add(cases, "score_balance = -1", "server.score_balance: must not be negative")
    _add(cases, 'key_share_percent = "x"', "server.key_share_percent: must be an integer")
    _add(cases, "score_slack_tolerance_ppm = 0.5",
            "server.score_slack_tolerance_ppm: must be an integer",)
    _check_all(cases)


def main() raises:
    test_a_ceiling_above_thirty_days_is_refused_naming_the_key()
    test_an_unknown_key_is_refused_with_the_whole_list_of_known_keys()
    test_the_first_unknown_key_in_sorted_order_is_the_one_named()
    test_a_ttl_key_is_an_unknown_key()
    test_the_removed_wait_bound_is_refused_whatever_its_value()
    test_the_removed_wait_bound_is_told_before_an_unknown_key()
    test_each_required_key_is_refused_when_absent()
    test_a_required_key_of_the_wrong_type_is_refused()
    test_the_boot_mode_is_initialise_or_resume()
    test_the_listen_addresses_default_and_are_read()
    test_an_address_that_is_not_an_address_is_refused_naming_the_key()
    test_the_metrics_address_must_be_private()
    test_the_ready_address_must_be_loopback()
    test_the_advertised_address_is_a_string_and_is_not_checked_here()
    test_the_scheduler_id_defaults_and_is_checked()
    test_the_certificate_and_the_key_come_as_a_pair()
    test_the_client_ca_needs_the_certificate_and_the_key()
    test_every_limit_and_duration_has_its_default()
    test_the_durations_are_read_in_milliseconds()
    test_a_duration_key_refuses_a_bad_duration_and_a_non_string()
    test_the_connection_count_is_one_to_sixty_five_thousand()
    test_the_request_count_is_one_to_four_billion()
    test_the_hello_burst_is_one_to_four_billion_when_given()
    test_a_boolean_key_refuses_a_non_boolean()
    test_the_placement_key_takes_js_sched_and_refuses_the_rest()
    test_the_cpu_slack_is_read_as_the_flag_reads_its_text()
    test_a_cpu_slack_out_of_range_is_refused_with_its_text()
    test_a_cpu_slack_that_is_not_a_number_is_refused()
    test_the_pack_limit_is_read_as_the_flag_reads_its_text()
    test_a_pack_limit_out_of_range_is_refused_with_its_text()
    test_a_pack_limit_that_is_not_a_number_is_refused()
    test_the_float_text_is_the_text_rust_writes()
    test_an_exponent_is_written_out_as_a_decimal_with_its_sign()
    test_the_scoring_tunings_are_read_in_their_ranges()
    test_the_scoring_tunings_are_refused_one_past_their_ranges()
    print("test_server_table: PASS")
