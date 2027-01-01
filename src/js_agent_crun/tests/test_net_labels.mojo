# =============================================================================
# test_net_labels.mojo: the host ports and the network a run's labels record,
# read back at adoption, and what becomes of the host ports of an adopted run.
#
# Ports: the label cases of the tests of crates/js-agent/tests/crun_stand_in/
#   host_ports.rs (a_run_with_a_malformed_host_ports_label_is_removed_with_its_reason,
#   an_adopted_run_with_no_host_ports_asks_nothing, an_adopted_run_with_no_pid_is_offered_nothing,
#   a_restart_offers_the_host_ports_of_an_adopted_run_again and
#   a_run_whose_host_ports_cannot_be_offered_again_is_adopted_and_marked_lost) and
#   network.rs (a_run_with_a_network_label_the_agent_does_not_write_is_removed):
#   the parse of the labels, and what `offer_again` gives with no forwarder.
#
# Differences from the Rust tests: these are unit tests of the functions over
# label maps; the whole pass over a stand-in `crun` is `test_adopt.mojo`. There
# is no forwarder (J19), so a run that records host ports and whose container
# names a pid has lost them (`lost_ports`).
#
# Catches: see the line before each test.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_agent_crun.labels import LABEL_HOST_PORTS, LABEL_NETWORK, LABEL_NETWORK_PORTS
from js_agent_crun.net_labels import (
    HostPort,
    NetLevel,
    answered,
    lost_ports,
    recorded_host_ports,
    recorded_network,
)
from js_types import TextMap


def _ports_why(text: String) -> String:
    """`ok <count>`, or the text of the refusal of the host ports label
    `text`."""
    var labels = TextMap()
    _ = labels.insert(String(LABEL_HOST_PORTS), text.copy())
    try:
        return "ok " + String(len(recorded_host_ports(labels)))
    except e:
        return e.message


def _network_why(level: String, ports: Optional[String]) -> String:
    """`ok`, or the text of the refusal of the network labels."""
    var labels = TextMap()
    _ = labels.insert(String(LABEL_NETWORK), level.copy())
    if ports:
        _ = labels.insert(String(LABEL_NETWORK_PORTS), ports.value().copy())
    try:
        var found = recorded_network(labels)
        return "ok " + found.value().level.name() + " " + String(len(found.value().ports))
    except e:
        return e.message


# Catches: a host port label read as other ports than the start wrote, or a malformed one read as none: `HOST` and
# `HOST:JOB` parse (a `+` may lead a number), each side must be a port and not 0, and any bad entry refuses the whole
# list with the label named; no label is no ports.
def test_a_host_ports_label_is_read_as_the_start_wrote_it() raises:
    var none = TextMap()
    assert_equal(len(recorded_host_ports(none)), 0)
    var labels = TextMap()
    _ = labels.insert(String(LABEL_HOST_PORTS), "8080,9000:80,+7004")
    var ports = recorded_host_ports(labels)
    assert_equal(len(ports), 3)
    assert_true(ports[0] == HostPort(8080, 8080))
    assert_true(ports[1] == HostPort(9000, 80))
    assert_true(ports[2] == HostPort(7004, 7004))
    var refused = "the label jobscheduler.dev/host-ports is not a list of host ports"
    var bad: List[String] = ["x", "0", "80:", "80:0", "1,,2", "", "70000", "1:2:3", "80,"]
    for i in range(len(bad)):
        assert_equal(_ports_why(bad[i]), refused, "label `" + bad[i] + "`")
    assert_equal(_ports_why("65535"), "ok 1")


# Catches: a network label the agent does not write taken as a network (a wired run taken over at another level), or one
# the agent writes refused: the three levels parse by their exact names, the ports must be `HOST:CONTAINER` each not 0,
# the label alone is no ports, and no label is no network.
def test_the_network_labels_are_read_as_the_start_wrote_them() raises:
    var none = TextMap()
    assert_false(Bool(recorded_network(none)))
    assert_equal(_network_why("none", None), "ok none 0")
    assert_equal(_network_why("allow-list", None), "ok allow-list 0")
    assert_equal(_network_why("open", Optional[String]("8080:80,9090:90")), "ok open 2")
    var level = "the label jobscheduler.dev/network is not what the agent writes"
    var ports = "the label jobscheduler.dev/network-ports is not what the agent writes"
    assert_equal(_network_why("bogus", None), level)
    assert_equal(_network_why("Open", None), level, "the names are exact")
    var bad: List[String] = ["x", "", "80", "0:80", "80:0", "70000:1", "80:80,", "1:2:3"]
    for i in range(len(bad)):
        assert_equal(_network_why("open", Optional[String](bad[i].copy())), ports, "ports `" + bad[i] + "`")
    var labels = TextMap()
    _ = labels.insert(String(LABEL_NETWORK), "allow-list")
    _ = labels.insert(String(LABEL_NETWORK_PORTS), "8080:80,9090:90")
    var back = recorded_network(labels).value().copy()
    assert_true(back.level == NetLevel.ALLOW_LIST)
    assert_equal(len(back.ports), 2)
    assert_true(back.ports[0].host == 8080 and back.ports[0].container == 80)
    assert_true(back.ports[1].host == 9090 and back.ports[1].container == 90)


# Catches: host ports of an adopted run taken for offered when there is no forwarder, or a container that is ending taken
# for a loss: a run with no ports loses none; a run whose container names a pid has lost them (this agent offers no host
# port); an ask that failed is "find the container's pid" unless `crun state` answered that the container names no usable
# pid, which is a container that is ending and loses nothing.
def test_the_host_ports_of_an_adopted_run_are_lost_with_no_forwarder() raises:
    var ports = List[HostPort]()
    ports.append(HostPort(8081, 8081))
    ports.append(HostPort(7004, 7004))
    assert_false(Bool(lost_ports(List[HostPort](), Optional[UInt32](5), "")), "no ports")
    assert_equal(lost_ports(ports, Optional[UInt32](4321), "").value(), "this agent offers no host port")
    assert_false(Bool(lost_ports(ports, None, "crun state: no pid in \"\"")), "ending")
    assert_false(Bool(lost_ports(ports, None, "crun state: pid 4294967296 is not a pid")), "ending")
    var unasked = lost_ports(ports, None, "crun: no such container")
    assert_equal(unasked.value(), "find the container's pid: crun: no such container")
    assert_true(answered("crun state: no pid in \"x\""))
    assert_true(answered("crun state: pid 9999999999 is not a pid"))
    assert_false(answered("crun state: the container does not exist"))


def main() raises:
    test_a_host_ports_label_is_read_as_the_start_wrote_it()
    test_the_network_labels_are_read_as_the_start_wrote_them()
    test_the_host_ports_of_an_adopted_run_are_lost_with_no_forwarder()
    print("test_net_labels: PASS")
