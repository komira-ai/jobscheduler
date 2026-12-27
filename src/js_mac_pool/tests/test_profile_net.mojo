# =============================================================================
# test_profile_net.mojo: the network levels of a profile: a job's host ports,
# the unix-socket rules of the run directory, the named semaphores, and the
# meeting of two levels.
#
# Ports these tests of crates/js-mac-pool/tests/profile.rs, in its order:
# host_ports_at_off_add_one_loopback_rule_per_port,
# host_ports_at_ports_join_the_levels_ports,
# host_ports_add_nothing_where_loopback_is_open,
# host_ports_outlive_a_narrowing_and_the_last_given_win,
# the_run_unix_rules_precede_the_read_denies_socket_denies,
# a_run_creates_a_named_semaphore_only_under_the_multiprocessing_prefix and
# a_narrowing_meets_levels_and_never_raises_one;
# and this test of crates/js-mac-pool/tests/job_profile.rs:
# a_remote_level_narrows_by_rank_and_by_shared_ports.
#
# Differences from the Rust tests: a level is compared with `==` on `Net`, and
# the cases of a table are made by a helper that takes the three levels.
#
# Tests with no Rust counterpart: a_level_writes_its_name_and_ports and
# a_port_both_lists_name_is_one_rule.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_pool import Narrowing, Net, Policy
from js_mac_pool.testing import caps, count_of, find_in, golden, layout, lines_of, ports, position_of, text_of, u16s


def _loopback_rules(list: List[UInt16]) -> String:
    """The `localhost:PORT` rule of each port, in the order given."""
    var out = String()
    for i in range(len(list)):
        out += '(allow network* (remote ip "localhost:' + String(Int(list[i])) + '"))\n'
    return out^


def test_host_ports_at_off_add_one_loopback_rule_per_port() raises:
    var policy = Policy.base(layout(), caps(Net.off())).with_host_ports(ports(u16s(5432, 80, 5432)))
    assert_true(policy.net() == Net.off())
    assert_equal(text_of(policy), golden("open_off_host_ports.sb"))


def test_host_ports_at_ports_join_the_levels_ports() raises:
    var policy = Policy.base(layout(), caps(Net.with_ports(ports(u16s(8080, 80))))).with_host_ports(
        ports(u16s(9000, 80))
    )
    var off = golden("open_off.sb")
    var syslog = String('(allow network-outbound (literal "/private/var/run/syslog"))\n')
    assert_equal(count_of(off, syslog), 1)
    var want = off.replace(syslog, syslog + _loopback_rules(u16s(80, 8080, 9000)))
    assert_equal(text_of(policy), want)


def test_a_port_both_lists_name_is_one_rule() raises:
    var policy = Policy.base(layout(), caps(Net.with_ports(ports(u16s(8080, 80))))).with_host_ports(
        ports(u16s(9000, 80))
    )
    var text = text_of(policy)
    assert_equal(count_of(text, 'localhost:80"'), 1)
    assert_equal(count_of(text, 'localhost:8080"'), 1)
    assert_equal(count_of(text, 'localhost:9000"'), 1)


def _open_levels() raises -> List[Net]:
    var out = List[Net]()
    out.append(Net.loopback())
    out.append(Net.loopback_unix())
    out.append(Net.remote(ports(u16s(443))))
    out.append(Net.on())
    return out^


def test_host_ports_add_nothing_where_loopback_is_open() raises:
    var nets = _open_levels()
    for i in range(len(nets)):
        var without = Policy.base(layout(), caps(nets[i].copy()))
        var with_ports = without.with_host_ports(ports(u16s(5432)))
        assert_equal(text_of(with_ports), text_of(without), String(nets[i]))
        assert_false("localhost:5432" in text_of(with_ports), String(nets[i]))


def test_host_ports_outlive_a_narrowing_and_the_last_given_win() raises:
    var narrowing = Narrowing()
    narrowing.net = Optional[Net](Net.off())
    var narrowed = Policy.base(layout(), caps(Net.loopback())).with_host_ports(ports(u16s(80, 5432))).narrowed(
        narrowing^
    )
    assert_true(narrowed.net() == Net.off())
    assert_equal(text_of(narrowed), golden("open_off_host_ports.sb"))
    var replaced = Policy.base(layout(), caps(Net.off())).with_host_ports(ports(u16s(7000))).with_host_ports(
        ports(u16s(5432, 80))
    )
    assert_equal(text_of(replaced), golden("open_off_host_ports.sb"))


def test_the_run_unix_rules_precede_the_read_denies_socket_denies() raises:
    var bind = '(allow network-bind (local unix-socket (subpath (param "RUN"))))'
    var deny = '(deny network-bind (local unix-socket (subpath (param "RD_0"))))'
    var tcp = '(allow network-outbound (remote tcp "*:443"))'
    var loopback = '(allow network* (remote ip "localhost:*"))'
    var unix_levels = List[Net]()
    unix_levels.append(Net.loopback_unix())
    unix_levels.append(Net.remote(ports(u16s(443))))
    for i in range(len(unix_levels)):
        var net = unix_levels[i].copy()
        var text = text_of(Policy.base(layout(), caps(net.copy())))
        assert_true(find_in(text, bind) >= 0, String(net))
        assert_true(find_in(text, bind) < find_in(text, deny), String(net))
        assert_true(find_in(text, loopback) < find_in(text, bind), String(net))
        var rules = List[String]()
        rules.append('(allow network-inbound (local unix-socket (subpath (param "RUN"))))')
        rules.append('(allow network-outbound (remote unix-socket (subpath (param "RUN"))))')
        for r in range(len(rules)):
            assert_true(find_in(text, rules[r]) >= 0, rules[r])
            assert_true(find_in(text, rules[r]) < find_in(text, deny), rules[r])
        if net.is_remote():
            assert_true(find_in(text, bind) < find_in(text, tcp), String(net))
    var closed = List[Net]()
    closed.append(Net.off())
    closed.append(Net.with_ports(ports(u16s(443, 444))))
    closed.append(Net.loopback())
    closed.append(Net.on())
    for i in range(len(closed)):
        var text = text_of(Policy.base(layout(), caps(closed[i].copy())))
        assert_false(bind in text, String(closed[i]))


def test_a_run_creates_a_named_semaphore_only_under_the_multiprocessing_prefix() raises:
    var deny = "(deny ipc-posix-sem-create)"
    var grant = '(allow ipc-posix-sem-create (ipc-posix-name-prefix "/mp-"))'
    var nets = List[Net]()
    nets.append(Net.off())
    nets.append(Net.loopback_unix())
    nets.append(Net.remote(ports(u16s(443))))
    nets.append(Net.on())
    for i in range(len(nets)):
        var text = text_of(Policy.base(layout(), caps(nets[i].copy())))
        var lines = lines_of(text)
        var sem = List[String]()
        for l in range(len(lines)):
            if "ipc-posix-sem" in lines[l]:
                sem.append(lines[l])
        assert_equal(len(sem), 2, String(nets[i]))
        assert_equal(sem[0], deny)
        assert_equal(sem[1], grant)
        assert_equal(position_of(lines, grant), position_of(lines, deny) + 1)
        assert_true(position_of(lines, "(allow default)") < position_of(lines, deny))


def _met(base: Net, request: Net, expected: Net) raises:
    var narrowing = Narrowing()
    narrowing.net = Optional[Net](request.copy())
    var narrowed = Policy.base(layout(), caps(base.copy())).narrowed(narrowing^)
    assert_true(narrowed.net() == expected, String(base) + " met with " + String(request))


def test_a_narrowing_meets_levels_and_never_raises_one() raises:
    var two = u16s(80, 8080)
    _met(Net.on(), Net.off(), Net.off())
    _met(Net.off(), Net.on(), Net.off())
    _met(Net.on(), Net.loopback(), Net.loopback())
    _met(Net.loopback(), Net.on(), Net.loopback())
    _met(Net.on(), Net.on(), Net.on())
    _met(Net.loopback(), Net.with_ports(ports(two)), Net.with_ports(ports(two)))
    _met(Net.with_ports(ports(two)), Net.loopback(), Net.with_ports(ports(two)))
    _met(Net.with_ports(ports(two)), Net.on(), Net.with_ports(ports(two)))
    _met(Net.with_ports(ports(two)), Net.off(), Net.off())
    _met(Net.with_ports(ports(two)), Net.with_ports(ports(u16s(8080, 9000))), Net.with_ports(ports(u16s(8080))))
    _met(Net.loopback_unix(), Net.on(), Net.loopback_unix())
    _met(Net.on(), Net.loopback_unix(), Net.loopback_unix())
    _met(Net.loopback_unix(), Net.loopback(), Net.loopback())
    _met(Net.loopback(), Net.loopback_unix(), Net.loopback())
    _met(Net.loopback_unix(), Net.off(), Net.off())
    _met(Net.loopback_unix(), Net.loopback_unix(), Net.loopback_unix())
    _met(Net.loopback_unix(), Net.with_ports(ports(two)), Net.with_ports(ports(two)))
    _met(Net.remote(ports(two)), Net.loopback_unix(), Net.loopback_unix())
    _met(Net.loopback_unix(), Net.remote(ports(two)), Net.loopback_unix())
    _met(Net.with_ports(ports(two)), Net.loopback_unix(), Net.with_ports(ports(two)))
    _met(Net.with_ports(ports(two)), Net.with_ports(ports(u16s(9000))), Net.off())


def _narrows(a: Net, b: Net, expected: Net) raises:
    assert_true(a.narrow(b) == expected, String(a) + " " + String(b))


def test_a_remote_level_narrows_by_rank_and_by_shared_ports() raises:
    _narrows(Net.remote(ports(u16s(443))), Net.on(), Net.remote(ports(u16s(443))))
    _narrows(Net.on(), Net.remote(ports(u16s(443))), Net.remote(ports(u16s(443))))
    _narrows(Net.remote(ports(u16s(443))), Net.loopback(), Net.loopback())
    _narrows(Net.remote(ports(u16s(443))), Net.with_ports(ports(u16s(8080))), Net.with_ports(ports(u16s(8080))))
    _narrows(Net.remote(ports(u16s(443))), Net.off(), Net.off())
    _narrows(Net.remote(ports(u16s(443))), Net.loopback_unix(), Net.loopback_unix())
    _narrows(Net.loopback_unix(), Net.remote(ports(u16s(443))), Net.loopback_unix())
    _narrows(Net.remote(ports(u16s(80, 443))), Net.remote(ports(u16s(443, 8980))), Net.remote(ports(u16s(443))))
    _narrows(Net.remote(ports(u16s(80))), Net.remote(ports(u16s(443))), Net.loopback_unix())


def test_a_level_writes_its_name_and_ports() raises:
    assert_equal(String(Net.off()), "Off")
    assert_equal(String(Net.with_ports(ports(u16s(80, 8080)))), "Ports([80, 8080])")
    assert_equal(String(Net.loopback()), "Loopback")
    assert_equal(String(Net.loopback_unix()), "LoopbackUnix")
    assert_equal(String(Net.remote(ports(u16s(443)))), "Remote([443])")
    assert_equal(String(Net.on()), "On")
    assert_true(Net.with_ports(ports(u16s(80))) != Net.remote(ports(u16s(80))))
    assert_true(Net.with_ports(ports(u16s(80))) != Net.with_ports(ports(u16s(81))))


def main() raises:
    test_host_ports_at_off_add_one_loopback_rule_per_port()
    test_host_ports_at_ports_join_the_levels_ports()
    test_a_port_both_lists_name_is_one_rule()
    test_host_ports_add_nothing_where_loopback_is_open()
    test_host_ports_outlive_a_narrowing_and_the_last_given_win()
    test_the_run_unix_rules_precede_the_read_denies_socket_denies()
    test_a_run_creates_a_named_semaphore_only_under_the_multiprocessing_prefix()
    test_a_narrowing_meets_levels_and_never_raises_one()
    test_a_remote_level_narrows_by_rank_and_by_shared_ports()
    test_a_level_writes_its_name_and_ports()
    print("test_profile_net: PASS")
