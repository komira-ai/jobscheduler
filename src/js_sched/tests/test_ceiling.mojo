# =============================================================================
# test_ceiling.mojo: the network a host advertises and whether a job is within
# it.
#
# The port of the two tests of crates/js-sched/src/ceiling.rs (its `tests`
# module):
# capabilities_without_the_keys_or_unreadable_read_as_ceiling_none and
# within_ceiling_names_the_level_or_the_first_port_outside.
#
# Differences from the Rust tests: `within_ceiling` returns an
# `Optional[BeyondCeiling]` (empty when within) where Rust returns a `Result`;
# the Rust `{unreadable:?}` message of the loop is the position in the list.
#
# Catches: a host from before the keys, or one with a broken value, read as
# having a network; a check that reads a range as open at an end, or reports
# the wrong refusal first.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.ceiling import BeyondCeiling, ceiling_of, within_ceiling
from js_types import JobNetwork, TextMap
from js_wire import NetworkCeiling, PortRange


def _caps(pairs: List[String]) -> TextMap:
    var out = TextMap()
    var i = 0
    while i + 1 < len(pairs):
        _ = out.insert(pairs[i].copy(), pairs[i + 1].copy())
        i += 2
    return out^


def _ports(items: List[Int]) -> List[UInt16]:
    var out = List[UInt16]()
    for item in items:
        out.append(UInt16(item))
    return out^


def test_capabilities_without_the_keys_or_unreadable_read_as_ceiling_none() raises:
    var none = NetworkCeiling()
    assert_true(ceiling_of(TextMap()) == none)
    assert_true(ceiling_of(_caps(["os", "linux"])) == none)
    var read = ceiling_of(
        _caps(["egress", "allow-list", "egress-ports", "80,8000-8010"])
    )
    assert_true(read.level == JobNetwork.AllowList)
    var eighty = PortRange.new(80, 80).value()
    var eight_thousand = PortRange.new(8000, 8010).value()
    assert_equal(len(read.ports), 2)
    assert_true(read.ports[0] == eighty)
    assert_true(read.ports[1] == eight_thousand)
    var unreadable = List[TextMap]()
    unreadable.append(_caps(["egress-ports", "80"]))
    unreadable.append(_caps(["egress", "none", "egress-ports", "80"]))
    unreadable.append(_caps(["egress", "wide"]))
    unreadable.append(_caps(["egress", "open", "egress-ports", "eighty"]))
    for i in range(len(unreadable)):
        assert_true(ceiling_of(unreadable[i]) == none)


def test_within_ceiling_names_the_level_or_the_first_port_outside() raises:
    var none = NetworkCeiling()
    var above = within_ceiling(none, JobNetwork.Open, _ports([8080]))
    assert_true(Bool(above))
    assert_true(above.value() == BeyondCeiling.Network(JobNetwork.Open, JobNetwork.None_))
    assert_equal(String(above.value()), "network open is above the host's ceiling none")
    var ranged = ceiling_of(_caps(["egress", "allow-list", "egress-ports", "8000-8010"]))
    var outside = within_ceiling(ranged, JobNetwork.AllowList, _ports([8000, 8080, 9000]))
    assert_true(Bool(outside))
    assert_true(outside.value() == BeyondCeiling.Port(8080))
    assert_equal(String(outside.value()), "host port 8080 is not one the host forwards")
    var both = within_ceiling(ranged, JobNetwork.Open, _ports([1]))
    assert_true(Bool(both))
    assert_true(
        both.value() == BeyondCeiling.Network(JobNetwork.Open, JobNetwork.AllowList)
    )
    var edges = [7999, 8000, 8010, 8011]
    var inside = List[Bool]()
    inside.append(False)
    inside.append(True)
    inside.append(True)
    inside.append(False)
    for i in range(len(edges)):
        var verdict = within_ceiling(ranged, JobNetwork.AllowList, _ports([edges[i]]))
        assert_equal(not Bool(verdict), inside[i])
    assert_false(Bool(within_ceiling(none, JobNetwork.None_, List[UInt16]())))
    assert_false(Bool(within_ceiling(ranged, JobNetwork.AllowList, List[UInt16]())))


def test_a_refusal_is_told_by_its_variant_and_reads_back_its_fields() raises:
    var network = BeyondCeiling.Network(JobNetwork.Open, JobNetwork.AllowList)
    var port = BeyondCeiling.Port(8080)
    assert_true(network.is_network())
    assert_false(network.is_port())
    assert_true(port.is_port())
    assert_false(port.is_network())
    assert_true(network.asked() == JobNetwork.Open)
    assert_true(network.ceiling() == JobNetwork.AllowList)
    assert_equal(port.port(), UInt16(8080))
    assert_true(network != port)
    assert_true(port != BeyondCeiling.Port(8081))
    assert_true(network != BeyondCeiling.Network(JobNetwork.AllowList, JobNetwork.None_))
    assert_true(network != BeyondCeiling.Network(JobNetwork.Open, JobNetwork.None_))


def main() raises:
    test_capabilities_without_the_keys_or_unreadable_read_as_ceiling_none()
    test_within_ceiling_names_the_level_or_the_first_port_outside()
    test_a_refusal_is_told_by_its_variant_and_reads_back_its_fields()
    print("test_ceiling: PASS")
