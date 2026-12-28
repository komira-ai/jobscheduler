# =============================================================================
# test_network.mojo: the network a job asks for: a level (`JobNetwork`), its
# text form and order, and a declared port (`PortMap`).
#
# The port of the tests of crates/js-types/src/network.rs. The serde test is
# ported against the text form: the wire spelling of a level is `name` and
# `parse`, and an unknown level is a refusal. The JSON of a `PortMap` is not
# ported (no serde in Mojo); its fields are tested instead.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import JobNetwork, PortMap, UnknownJobNetwork


def _levels() -> List[JobNetwork]:
    var out = List[JobNetwork]()
    out.append(JobNetwork.None_)
    out.append(JobNetwork.AllowList)
    out.append(JobNetwork.Open)
    return out^


def _refused(text: String) -> Optional[UnknownJobNetwork]:
    """The refusal `JobNetwork.parse(text)` raises; empty when it takes it."""
    try:
        _ = JobNetwork.parse(text)
    except e:
        return Optional(e.copy())
    return Optional[UnknownJobNetwork]()


def test_levels_round_trip_and_an_unknown_text_is_refused() raises:
    for level in _levels():
        assert_true(JobNetwork.parse(String(level.name())) == level)
        assert_equal(String(level), String(level.name()))
    assert_equal(JobNetwork.AllowList.name(), "allow-list")
    var unknown: List[String] = [
        "",
        "Open",
        "allow_list",
        "on",
        "off",
        "loopback",
        "wide",
    ]
    for text in unknown:
        var refusal = _refused(text)
        assert_true(Bool(refusal), msg=text)
        assert_equal(refusal.value().value, text)
    var said = String(UnknownJobNetwork(String("x")))
    assert_true("none, allow-list, open" in said, msg=said)


def test_the_levels_are_ordered_none_allow_list_open() raises:
    assert_true(JobNetwork.None_ < JobNetwork.AllowList)
    assert_true(JobNetwork.AllowList < JobNetwork.Open)
    assert_true(JobNetwork.None_.is_none())
    assert_false(JobNetwork.AllowList.is_none())
    assert_false(JobNetwork.Open.is_none())


def test_the_wire_spells_the_levels_and_ports() raises:
    # The wire spelling of the levels is their text form, in kebab case.
    var spelled = String()
    var first = True
    for level in _levels():
        if not first:
            spelled += ","
        first = False
        spelled += String(level)
    assert_equal(spelled, "none,allow-list,open")
    assert_true(Bool(_refused("wide")))
    assert_true(Bool(_refused("AllowList")))
    var port = PortMap(host=UInt16(8080), container=UInt16(80))
    assert_equal(port.host, UInt16(8080))
    assert_equal(port.container, UInt16(80))
    assert_true(port == PortMap(host=UInt16(8080), container=UInt16(80)))


# ---- the cases the ported tests leave out -----------------------------------


def test_the_default_level_is_none() raises:
    assert_true(JobNetwork.default() == JobNetwork.None_)
    assert_true(JobNetwork.default().is_none())


def test_each_level_is_written_as_its_name() raises:
    assert_equal(String(JobNetwork.None_), "none")
    assert_equal(String(JobNetwork.AllowList), "allow-list")
    assert_equal(String(JobNetwork.Open), "open")
    assert_equal(JobNetwork.None_.name(), "none")
    assert_equal(JobNetwork.Open.name(), "open")


def test_the_levels_compare_in_every_direction() raises:
    assert_true(JobNetwork.None_ < JobNetwork.Open)
    assert_true(JobNetwork.Open > JobNetwork.None_)
    assert_true(JobNetwork.Open >= JobNetwork.AllowList)
    assert_true(JobNetwork.None_ <= JobNetwork.None_)
    assert_false(JobNetwork.Open < JobNetwork.AllowList)
    assert_false(JobNetwork.AllowList < JobNetwork.None_)
    assert_false(JobNetwork.None_ < JobNetwork.None_)
    assert_true(JobNetwork.None_ != JobNetwork.Open)
    assert_true(JobNetwork.AllowList == JobNetwork.AllowList)


def test_a_refusal_quotes_the_text_as_rust_debug_does() raises:
    assert_equal(
        String(UnknownJobNetwork(String("wide"))),
        'unknown network level "wide"; known: none, allow-list, open',
    )
    assert_equal(
        String(UnknownJobNetwork(String("a\"b\n"))),
        'unknown network level "a\\"b\\n"; known: none, allow-list, open',
    )
    assert_equal(
        String(UnknownJobNetwork(String(""))),
        'unknown network level ""; known: none, allow-list, open',
    )
    assert_true(UnknownJobNetwork(String("a")) == UnknownJobNetwork(String("a")))
    assert_true(UnknownJobNetwork(String("a")) != UnknownJobNetwork(String("b")))


def test_a_level_is_matched_whole_and_in_lower_case() raises:
    var unknown: List[String] = [
        "none ",
        " none",
        "NONE",
        "allow-list\n",
        "allow",
        "allow-lists",
        "ope",
        "opened",
    ]
    for text in unknown:
        assert_true(Bool(_refused(text)), msg=text)


def test_a_port_holds_the_bounds_of_a_port_number() raises:
    var low = PortMap(host=UInt16(1), container=UInt16(1))
    var high = PortMap(host=UInt16(65535), container=UInt16(65535))
    assert_equal(low.host, UInt16(1))
    assert_equal(high.container, UInt16(65535))
    assert_true(low != high)
    assert_true(
        PortMap(host=UInt16(8080), container=UInt16(80))
        != PortMap(host=UInt16(80), container=UInt16(8080))
    )


def test_ports_are_ordered_by_host_then_container() raises:
    var a = PortMap(host=UInt16(80), container=UInt16(9000))
    var b = PortMap(host=UInt16(81), container=UInt16(1))
    var c = PortMap(host=UInt16(81), container=UInt16(2))
    assert_true(a < b)
    assert_true(b < c)
    assert_true(a <= b)
    assert_true(c > b)
    assert_true(c >= b)
    assert_true(b >= b)
    assert_true(b <= b)
    assert_false(c < b)
    assert_false(b < b)
    assert_false(b > c)


def main() raises:
    test_levels_round_trip_and_an_unknown_text_is_refused()
    test_the_levels_are_ordered_none_allow_list_open()
    test_the_wire_spells_the_levels_and_ports()
    test_the_default_level_is_none()
    test_each_level_is_written_as_its_name()
    test_the_levels_compare_in_every_direction()
    test_a_refusal_quotes_the_text_as_rust_debug_does()
    test_a_level_is_matched_whole_and_in_lower_case()
    test_a_port_holds_the_bounds_of_a_port_number()
    test_ports_are_ordered_by_host_then_container()
    print("test_network: PASS")
