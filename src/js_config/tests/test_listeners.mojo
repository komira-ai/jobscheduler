# =============================================================================
# test_listeners.mojo: what the listeners and the advertised address must be.
#
# The ported cases of `an_address_off_the_loopback_needs_tls_and_a_loopback_one_
# does_not` (crates/js-lease-server/src/config/listen.rs), of the listener
# cases of tests/server/config_refusals.rs (the TLS pair, the clear-text
# refusal and the wildcard warnings, the agent listener that must differ, the
# plain `http://` advertised address) and of the metrics and readiness address
# rules, with `plain_http` on every shape of URL and `status_policy` on a
# private and a public address.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true
from toml import TomlValue, parse_toml

from js_config.address import SocketAddr
from js_config.listeners import (
    check_listeners,
    clear_text,
    not_loopback,
    not_private,
    plain_http,
    status_policy,
)
from js_config.server_table import ServerKeys, read_server

comptime REQUIRED = 'state_file = "js"\nboot = "initialise"\nclient_token_file = "t"\n'
comptime LISTEN_AGENT = 'listen = "127.0.0.1:7300"\nagent_listen = "127.0.0.1:7301"\n'
comptime TLS = 'tls_cert = "/c"\ntls_key = "/k"\n'


def _clear() -> String:
    return String(
        "is not a loopback address, so server.tls_cert and server.tls_key are"
        " required: a bearer token never crosses a network in clear"
    )


def _server(extra: String) raises -> ServerKeys:
    var table = parse_toml((REQUIRED + extra).as_bytes())
    return read_server(table^)


def _addr(text: String) raises -> SocketAddr:
    return SocketAddr.parse(text)


def _checked(extra: String) raises -> String:
    """The refusal of `check_listeners` for the `[server]` table with its
    required keys and `extra`; else `ok` and each warning on a line."""
    var server = _server(extra)
    try:
        var warnings = check_listeners(server)
        var out = String("ok")
        for i in range(len(warnings)):
            out += "\n" + warnings[i]
        return out^
    except e:
        return String(e)


def _or_none(reason: Optional[String]) -> String:
    if reason:
        return reason.value()
    return String("none")


# --- the rules of one address -------------------------------------------------


def test_an_address_off_the_loopback_needs_tls_and_a_loopback_one_does_not() raises:
    var wide = _addr("192.0.2.7:7302")
    assert_equal(
        _or_none(clear_text(wide, False, String("the pair"))),
        "192.0.2.7:7302 is not a loopback address, so the pair are required: a"
        " bearer token never crosses a network in clear",
    )
    assert_equal(_or_none(clear_text(wide, True, String("the pair"))), "none")
    for loopback in ["127.0.0.1:7302", "127.200.0.9:1", "[::1]:7302"]:
        var addr = _addr(String(loopback))
        assert_equal(_or_none(clear_text(addr, False, String("the pair"))), "none", String(loopback))


def test_a_wildcard_address_without_tls_is_refused_as_off_the_loopback() raises:
    assert_equal(
        _or_none(clear_text(_addr("0.0.0.0:7300"), False, String("the pair"))),
        "0.0.0.0:7300 is not a loopback address, so the pair are required: a"
        " bearer token never crosses a network in clear",
    )
    assert_equal(
        _or_none(clear_text(_addr("[::]:7300"), False, String("the pair"))),
        "[::]:7300 is not a loopback address, so the pair are required: a"
        " bearer token never crosses a network in clear",
    )


def test_the_metrics_address_rule_names_what_it_refuses() raises:
    var reason = (
        " is not a private address: the metrics take no token, so they are"
        " served on a private address only"
    )
    assert_equal(
        _or_none(not_private(_addr("192.0.2.1:9100"))), "192.0.2.1:9100" + reason
    )
    assert_equal(
        _or_none(not_private(_addr("[2001:db8::1]:9100"))),
        "[2001:db8::1]:9100" + reason,
    )
    for private in ["127.0.0.1:1", "10.1.2.3:1", "172.16.0.1:1", "192.168.0.1:1", "169.254.0.1:1", "100.64.0.1:1", "[::1]:1", "[fc00::1]:1", "[fe80::1]:1", "0.0.0.0:1", "[::]:1"]:
        assert_equal(_or_none(not_private(_addr(String(private)))), "none", String(private))


def test_the_readiness_address_rule_names_what_it_refuses() raises:
    var reason = (
        " is not a loopback address: the readiness route takes no token, so it"
        " is served on a loopback address only"
    )
    assert_equal(_or_none(not_loopback(_addr("10.0.0.1:1"))), "10.0.0.1:1" + reason)
    assert_equal(_or_none(not_loopback(_addr("0.0.0.0:1"))), "0.0.0.0:1" + reason)
    assert_equal(_or_none(not_loopback(_addr("[::]:1"))), "[::]:1" + reason)
    assert_equal(_or_none(not_loopback(_addr("127.0.0.1:1"))), "none")
    assert_equal(_or_none(not_loopback(_addr("[::1]:1"))), "none")


def test_the_status_pages_are_served_on_a_private_listener_only() raises:
    var warnings = List[String]()
    assert_true(status_policy(String("server.listen"), _addr("10.0.0.1:7300"), warnings))
    assert_equal(len(warnings), 0)
    assert_false(status_policy(String("--listen"), _addr("192.0.2.1:7300"), warnings))
    assert_equal(len(warnings), 1)
    assert_equal(
        warnings[0],
        "server: warning: /v1/pools and /status are not served: --listen"
        " 192.0.2.1:7300 is not a private address",
    )
    assert_false(status_policy(String("server.listen"), _addr("[2001:db8::1]:7300"), warnings))
    assert_equal(
        warnings[1],
        "server: warning: /v1/pools and /status are not served: server.listen"
        " [2001:db8::1]:7300 is not a private address",
    )


# --- plain_http ---------------------------------------------------------------


def test_plain_http_is_http_to_a_host_off_the_loopback() raises:
    assert_true(plain_http(String("http://js.example:7300")))
    assert_true(plain_http(String("http://js.example")))
    assert_true(plain_http(String("http://js.example/path?q=1")))
    assert_true(plain_http(String("http://10.0.0.1:7300")))
    assert_true(plain_http(String("http://[2001:db8::1]:7300")))
    assert_true(plain_http(String("HTTP://js.example:7300")))
    assert_true(plain_http(String("http://user@js.example:7300")))
    assert_true(plain_http(String("http://127.0.0.1.example:7300")))
    assert_true(plain_http(String("http://LOCALHOST:7300")))
    assert_true(plain_http(String("http://localhost.example")))


def test_plain_http_is_false_for_https_and_loopback_hosts() raises:
    assert_false(plain_http(String("https://js.example:7300")))
    assert_false(plain_http(String("http://localhost:7300")))
    assert_false(plain_http(String("http://localhost")))
    assert_false(plain_http(String("http://127.0.0.1:7300")))
    assert_false(plain_http(String("http://127.9.9.9:7300")))
    assert_false(plain_http(String("http://[::1]:7300")))
    assert_false(plain_http(String("http://[::1]")))
    assert_false(plain_http(String("http://user@localhost:7300/x")))


def test_plain_http_is_false_for_a_text_that_is_not_a_url() raises:
    assert_false(plain_http(String("not a url")))
    assert_false(plain_http(String("")))
    assert_false(plain_http(String("js.example:7300")))
    assert_false(plain_http(String("//js.example")))
    assert_false(plain_http(String("/path/only")))
    assert_false(plain_http(String("http://")))
    assert_false(plain_http(String("http:///path")))
    assert_false(plain_http(String("http://js example")))
    assert_false(plain_http(String("http://js.example:port")))
    assert_false(plain_http(String("http://[::1")))
    assert_false(plain_http(String("ftp://js.example")))
    assert_false(plain_http(String("httpx://js.example")))


def test_plain_http_refuses_an_authority_that_does_not_read_as_one() raises:
    # A character no authority may hold, text after a closing bracket that is
    # not a port, and no host before the port.
    assert_false(plain_http(String('http://js"example')))
    assert_false(plain_http(String("http://js<example>")))
    assert_false(plain_http(String("http://[::1]x")))
    assert_false(plain_http(String("http://[::1]x:80")))
    assert_false(plain_http(String("http://:80")))


def test_plain_http_judges_an_address_that_is_no_ip_as_off_the_loopback() raises:
    # A zone id, an out-of-range octet and a bracket text that is no IPv6
    # address are not loopback addresses, so the URL is plain http off it.
    assert_true(plain_http(String("http://[fe80::1%25eth0]:80")))
    assert_true(plain_http(String("http://999.1.1.1")))
    assert_true(plain_http(String("http://[zz::1]")))
    assert_false(plain_http(String("http://[::1]:80")))


# --- check_listeners ----------------------------------------------------------


def test_the_agent_listener_must_be_given_and_must_differ_from_listen() raises:
    var said = (
        "server.agent_listen: required with an elastic pool; must differ from"
        " server.listen"
    )
    assert_equal(_checked(""), said)
    assert_equal(_checked('listen = "127.0.0.1:7301"\nagent_listen = "127.0.0.1:7301"'), said)
    assert_equal(_checked('agent_listen = "127.0.0.1:7300"'), said)
    assert_equal(_checked(String(LISTEN_AGENT)), "ok")
    assert_equal(_checked('agent_listen = "127.0.0.2:7300"'), "ok")
    assert_equal(_checked('agent_listen = "127.0.0.1:7301"'), "ok")


def test_the_agent_listener_is_checked_before_the_advertised_address() raises:
    assert_equal(
        _checked('advertise_url = "http://js.example:7300"'),
        "server.agent_listen: required with an elastic pool; must differ from"
        " server.listen",
    )


def test_a_plain_http_advertised_address_is_refused() raises:
    var wanted = "server.advertise_url: http:// is refused by agents; use https (or loopback)"
    assert_equal(
        _checked(String(LISTEN_AGENT) + 'advertise_url = "http://js.example:7300"'),
        wanted,
    )
    for url in [
        "https://js.example:7300",
        "http://localhost:7300",
        "http://127.0.0.1:7300",
        "http://[::1]:7300",
        "not a url",
    ]:
        assert_equal(
            _checked(String(LISTEN_AGENT) + 'advertise_url = "' + String(url) + '"'),
            "ok",
            String(url),
        )


def test_the_advertised_address_is_checked_before_the_clear_text_rule() raises:
    assert_equal(
        _checked(
            'listen = "0.0.0.0:7300"\nagent_listen = "127.0.0.1:7301"\n'
            + 'advertise_url = "http://js.example:7300"'
        ),
        "server.advertise_url: http:// is refused by agents; use https (or loopback)",
    )


def test_a_listener_off_the_loopback_without_tls_is_refused_naming_its_key() raises:
    assert_equal(
        _checked('listen = "0.0.0.0:7300"\nagent_listen = "127.0.0.1:7301"'),
        "server.listen: 0.0.0.0:7300 " + _clear(),
    )
    assert_equal(
        _checked('listen = "127.0.0.1:7300"\nagent_listen = "10.1.2.3:7301"'),
        "server.agent_listen: 10.1.2.3:7301 " + _clear(),
    )
    assert_equal(
        _checked(String(LISTEN_AGENT) + 'job_listen = "10.1.2.3:7302"'),
        "server.job_listen: 10.1.2.3:7302 " + _clear(),
    )
    assert_equal(
        _checked('listen = "[2001:db8::1]:7300"\nagent_listen = "127.0.0.1:7301"'),
        "server.listen: [2001:db8::1]:7300 " + _clear(),
    )


def test_the_first_listener_off_the_loopback_is_the_one_named() raises:
    assert_equal(
        _checked(
            'listen = "10.0.0.1:7300"\nagent_listen = "10.0.0.2:7301"\n'
            + 'job_listen = "10.0.0.3:7302"'
        ),
        "server.listen: 10.0.0.1:7300 " + _clear(),
    )
    assert_equal(
        _checked(
            'agent_listen = "10.0.0.2:7301"\njob_listen = "10.0.0.3:7302"'
        ),
        "server.agent_listen: 10.0.0.2:7301 " + _clear(),
    )


def test_tls_lets_every_listener_off_the_loopback() raises:
    assert_equal(
        _checked('listen = "10.0.0.1:7300"\nagent_listen = "10.0.0.2:7301"\njob_listen = "10.0.0.3:7302"\n' + String(TLS)),
        "ok",
    )


def test_a_wildcard_listener_with_tls_warns_that_it_binds_all_interfaces() raises:
    assert_equal(
        _checked(
            'listen = "0.0.0.0:7300"\nagent_listen = "127.0.0.1:7301"\n' + String(TLS)
        ),
        "ok\nserver: warning: binds all interfaces (server.listen 0.0.0.0:7300);"
        " /v1/pools and /status are served only to private peers",
    )
    assert_equal(
        _checked(
            'listen = "127.0.0.1:7300"\nagent_listen = "0.0.0.0:7301"\n' + String(TLS)
        ),
        "ok\nserver: warning: binds all interfaces (server.agent_listen 0.0.0.0:7301)",
    )
    assert_equal(
        _checked(
            String(LISTEN_AGENT) + 'job_listen = "0.0.0.0:7302"\n' + String(TLS)
        ),
        "ok\nserver: warning: binds all interfaces (server.job_listen 0.0.0.0:7302)",
    )
    assert_equal(
        _checked(
            'listen = "[::]:7300"\nagent_listen = "127.0.0.1:7301"\n' + String(TLS)
        ),
        "ok\nserver: warning: binds all interfaces (server.listen [::]:7300);"
        " /v1/pools and /status are served only to private peers",
    )


def test_every_wildcard_listener_warns_in_listener_order() raises:
    assert_equal(
        _checked(
            'listen = "0.0.0.0:7300"\nagent_listen = "0.0.0.0:7301"\n'
            + 'job_listen = "0.0.0.0:7302"\n' + String(TLS)
        ),
        "ok\nserver: warning: binds all interfaces (server.listen 0.0.0.0:7300);"
        " /v1/pools and /status are served only to private peers\n"
        "server: warning: binds all interfaces (server.agent_listen 0.0.0.0:7301)\n"
        "server: warning: binds all interfaces (server.job_listen 0.0.0.0:7302)",
    )


def test_a_loopback_listener_gives_no_warning() raises:
    assert_equal(
        _checked(
            String(LISTEN_AGENT) + 'job_listen = "127.0.0.1:0"'
        ),
        "ok",
    )
    assert_equal(
        _checked(
            'listen = "[::1]:7300"\nagent_listen = "[::1]:7301"'
        ),
        "ok",
    )


def main() raises:
    test_an_address_off_the_loopback_needs_tls_and_a_loopback_one_does_not()
    test_a_wildcard_address_without_tls_is_refused_as_off_the_loopback()
    test_the_metrics_address_rule_names_what_it_refuses()
    test_the_readiness_address_rule_names_what_it_refuses()
    test_the_status_pages_are_served_on_a_private_listener_only()
    test_plain_http_is_http_to_a_host_off_the_loopback()
    test_plain_http_is_false_for_https_and_loopback_hosts()
    test_plain_http_is_false_for_a_text_that_is_not_a_url()
    test_plain_http_refuses_an_authority_that_does_not_read_as_one()
    test_plain_http_judges_an_address_that_is_no_ip_as_off_the_loopback()
    test_the_agent_listener_must_be_given_and_must_differ_from_listen()
    test_the_agent_listener_is_checked_before_the_advertised_address()
    test_a_plain_http_advertised_address_is_refused()
    test_the_advertised_address_is_checked_before_the_clear_text_rule()
    test_a_listener_off_the_loopback_without_tls_is_refused_naming_its_key()
    test_the_first_listener_off_the_loopback_is_the_one_named()
    test_tls_lets_every_listener_off_the_loopback()
    test_a_wildcard_listener_with_tls_warns_that_it_binds_all_interfaces()
    test_every_wildcard_listener_warns_in_listener_order()
    test_a_loopback_listener_gives_no_warning()
    print("test_listeners: PASS")
