# =============================================================================
# test_network.mojo: the declared ports (`check_ports`), the port range, the
# network ceiling of a hello's capabilities, and the JSON of `JobNetwork` and
# `PortMap` (network.mojo).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import JobNetwork, PortMap, TextMap

from js_wire.codec import DecodeError, parse_document, text_of
from js_wire.error import Rule, ValidationError
from js_wire.limits import MAX_EGRESS_PORTS_CAPABILITY_VALUE_LEN, MAX_PORTS, capability_value_max
from js_wire.network import (
    EGRESS_CAPABILITY,
    EGRESS_PORTS_CAPABILITY,
    JOB_PORTS,
    NATIVE_PORTS,
    NetworkCeiling,
    PortFields,
    PortRange,
    check_ports,
    read_job_network,
    read_port_map,
    read_port_maps,
    write_job_network,
    write_port_map,
    write_port_maps,
)
from js_wire.refusal import INVALID_HELLO, INVALID_JOB


def port(host: Int, container: Int) -> PortMap:
    return PortMap(UInt16(host), UInt16(container))


def caps(pairs: List[String]) -> TextMap:
    var out = TextMap()
    var i = 0
    while i + 1 < len(pairs):
        _ = out.insert(pairs[i].copy(), pairs[i + 1].copy())
        i += 2
    return out^


def ranges(texts: List[String]) raises -> List[PortRange]:
    var out = List[PortRange]()
    for t in texts:
        out.append(PortRange.parse(t).value())
    return out^


def ceiling(level: JobNetwork, texts: List[String]) raises -> NetworkCeiling:
    return NetworkCeiling(level, ranges(texts))


def ports_error(fields: PortFields, ports: List[PortMap]) -> ValidationError:
    try:
        check_ports(fields, ports)
    except e:
        return e
    return ValidationError("", Rule.Empty, "accepted")


def expect_ports(fields: PortFields, ports: List[PortMap], field: String, rule: Rule) raises:
    var e = ports_error(fields, ports)
    assert_equal(String(e.field), field)
    assert_true(e.rule == rule, field + ": " + String(e.rule))
    assert_equal(e.code, INVALID_JOB)


def read_error(c: TextMap) -> ValidationError:
    try:
        _ = NetworkCeiling.from_capabilities(c)
    except e:
        return e
    return ValidationError("", Rule.Empty, "accepted")


def expect_read(c: TextMap, field: String, rule: Rule) raises:
    var e = read_error(c)
    assert_equal(String(e.field), field)
    assert_true(e.rule == rule, field + ": " + String(e.rule))
    assert_equal(e.code, INVALID_HELLO)


def many_ports(n: Int) -> List[PortMap]:
    var out = List[PortMap]()
    for i in range(1, n + 1):
        out.append(port(8000 + i, 80))
    return out^


def test_ports_are_validated_naming_the_field() raises:
    """A zero host port, a zero container port, a host port twice and a list
    over the cap are refused `invalid-job` naming the place; sixteen ports, a
    port below 1024 and one container port behind two host ports are valid."""
    expect_ports(JOB_PORTS, [port(0, 80)], "ports[0].host", Rule.OutOfRange)
    expect_ports(JOB_PORTS, [port(8080, 80), port(8081, 0)], "ports[1].container", Rule.OutOfRange)
    expect_ports(JOB_PORTS, [port(8080, 80), port(8081, 81), port(8080, 82)], "ports[2].host", Rule.Duplicate)
    expect_ports(JOB_PORTS, many_ports(17), "ports", Rule.TooMany)
    expect_ports(JOB_PORTS, [port(65535, 65535), port(15, 0)], "ports[1].container", Rule.OutOfRange)
    check_ports(JOB_PORTS, many_ports(MAX_PORTS))
    assert_equal(len(many_ports(MAX_PORTS)), 16)
    check_ports(JOB_PORTS, [port(80, 8080), port(443, 8080), port(1, 65535)])
    check_ports(JOB_PORTS, List[PortMap]())


def test_every_place_of_the_list_names_its_field() raises:
    """A zero host port and a zero container port at each of the sixteen
    places of a list are refused under that place's own field, for a container
    job's list and a native body's."""
    for n in range(MAX_PORTS):
        var host_list = many_ports(MAX_PORTS)
        host_list[n] = port(0, 80)
        expect_ports(JOB_PORTS, host_list, "ports[" + String(n) + "].host", Rule.OutOfRange)
        expect_ports(NATIVE_PORTS, host_list, "native.ports[" + String(n) + "].host", Rule.OutOfRange)
        var container_list = many_ports(MAX_PORTS)
        container_list[n] = port(9000 + n, 0)
        expect_ports(JOB_PORTS, container_list, "ports[" + String(n) + "].container", Rule.OutOfRange)
        expect_ports(NATIVE_PORTS, container_list, "native.ports[" + String(n) + "].container", Rule.OutOfRange)


def test_ports_on_the_native_body_validate_like_the_container_job() raises:
    """The ports of a native body are held to every bound of a container
    job's, with the same rule and code, named under `native.ports`."""
    expect_ports(NATIVE_PORTS, [port(0, 80)], "native.ports[0].host", Rule.OutOfRange)
    expect_ports(NATIVE_PORTS, [port(8080, 80), port(8081, 0)], "native.ports[1].container", Rule.OutOfRange)
    expect_ports(NATIVE_PORTS, [port(8080, 80), port(8081, 81), port(8080, 82)], "native.ports[2].host", Rule.Duplicate)
    expect_ports(NATIVE_PORTS, many_ports(17), "native.ports", Rule.TooMany)
    var container = ports_error(JOB_PORTS, many_ports(17))
    assert_true(container.rule == Rule.TooMany)
    assert_equal(container.code, INVALID_JOB)
    check_ports(NATIVE_PORTS, many_ports(MAX_PORTS))
    check_ports(NATIVE_PORTS, [port(80, 8080), port(443, 8080), port(1, 65535)])


def test_the_ceiling_is_advertised_in_hello() raises:
    """The ceiling an agent writes into its capabilities is the one a server
    reads back: `open` and `none` under `egress`, a list of ports under
    `egress-ports` as `80,8000-8010` (and no key without a port), an absent
    key reads as `none` with no port."""
    var written = TextMap()
    ceiling(JobNetwork.Open, List[String]()).insert_into(written)
    assert_true(written == caps(["egress", "open"]))
    written = TextMap()
    NetworkCeiling().insert_into(written)
    assert_true(written == caps(["egress", "none"]))
    assert_true(NetworkCeiling.from_capabilities(written) == NetworkCeiling())

    var ported = ceiling(JobNetwork.AllowList, ["80", "8000-8010"])
    written = TextMap()
    ported.insert_into(written)
    assert_true(written == caps(["egress", "allow-list", "egress-ports", "80,8000-8010"]))
    assert_true(NetworkCeiling.from_capabilities(written) == ported)
    assert_true(NetworkCeiling.from_capabilities(written) != ceiling(JobNetwork.Open, ["80"]))
    assert_equal(ported.ports_text(), "80,8000-8010")
    assert_true(ported.forwards(80) and ported.forwards(8000) and ported.forwards(8010))
    assert_true(not ported.forwards(81) and not ported.forwards(8011) and not ported.forwards(7999))
    assert_true(ported.allows(JobNetwork.None_) and ported.allows(JobNetwork.AllowList))
    assert_false(ported.allows(JobNetwork.Open))
    assert_true(NetworkCeiling.from_capabilities(caps(["os", "linux"])) == NetworkCeiling())
    assert_equal(EGRESS_CAPABILITY, "egress")
    assert_equal(EGRESS_PORTS_CAPABILITY, "egress-ports")

    var widest = List[String]()
    for n in range(MAX_PORTS):
        widest.append(String(65000 + n) + "-65535")
    var joined = String()
    for i in range(len(widest)):
        if i > 0:
            joined += ","
        joined += widest[i]
    var read = NetworkCeiling.from_capabilities(caps(["egress", "open", "egress-ports", joined]))
    assert_equal(len(read.ports), MAX_PORTS)


def test_an_old_hello_reads_as_ceiling_none() raises:
    """Capabilities that name neither key read as the default ceiling: level
    `none`, no port forwarded, so a job above `none` is never placed there."""
    var read = NetworkCeiling.from_capabilities(TextMap())
    assert_true(read == NetworkCeiling())
    assert_false(read.forwards(8080))
    assert_false(read.allows(JobNetwork.AllowList))
    assert_true(read.allows(JobNetwork.None_))
    assert_equal(read.ports_text(), "")


def test_a_ceiling_that_cannot_be_read_is_refused_naming_the_key() raises:
    """Capabilities whose ceiling cannot be read are refused `invalid-hello`
    naming the key: a level this version does not know, a port list that is
    not `N` and `LO-HI` items from 1 to 65535, one of more than 16 items, and
    ports with the level `none` (given or absent). The longest list the limit
    allows fits the value cap of its key."""
    expect_read(caps(["egress", "wide"]), "capabilities.egress", Rule.BadChars)
    expect_read(caps(["egress", "Open"]), "capabilities.egress", Rule.BadChars)
    for bad in ["0", "65536", "80-70", "+80", " 80", "80-", "-80", "1-2-3", "80,,81", "x", "", "99999", "123456"]:
        expect_read(caps(["egress", "open", "egress-ports", bad]), "capabilities.egress-ports", Rule.BadChars)
    var many = String()
    for n in range(1, 18):
        if n > 1:
            many += ","
        many += String(n)
    expect_read(caps(["egress", "open", "egress-ports", many]), "capabilities.egress-ports", Rule.TooMany)
    expect_read(caps(["egress-ports", "80"]), "capabilities.egress-ports", Rule.Inconsistent)
    expect_read(caps(["egress", "none", "egress-ports", "80"]), "capabilities.egress-ports", Rule.Inconsistent)
    assert_equal(MAX_EGRESS_PORTS_CAPABILITY_VALUE_LEN, 16 * 11 + 15)
    assert_equal(capability_value_max("egress-ports"), MAX_EGRESS_PORTS_CAPABILITY_VALUE_LEN)


def test_a_port_range_reads_and_prints_n_and_lo_hi() raises:
    """A range reads `N` and `LO-HI` from 1 to 65535 and prints as it reads,
    holds both of its ends, and `new` refuses zero and a range that runs
    backwards."""
    var one = PortRange.parse("80").value()
    assert_equal(Int(one.lo()), 80)
    assert_equal(Int(one.hi()), 80)
    assert_equal(String(one), "80")
    var span = PortRange.parse("8000-8010").value()
    assert_equal(Int(span.lo()), 8000)
    assert_equal(Int(span.hi()), 8010)
    assert_equal(String(span), "8000-8010")
    assert_true(span.contains(8000) and span.contains(8010) and not span.contains(8011))
    assert_true(PortRange.parse("1-65535").value() == PortRange.new(1, 65535).value())
    assert_true(PortRange.parse("1-65535").value() != one)
    assert_false(Bool(PortRange.new(0, 1)))
    assert_false(Bool(PortRange.new(2, 1)))
    assert_true(PortRange.parse("00080").value() == PortRange.new(80, 80).value())
    assert_false(Bool(PortRange.parse("000080")))
    assert_false(Bool(PortRange.parse("0-5")))
    assert_false(Bool(PortRange.parse("5-0")))


def test_writing_a_ceiling_replaces_the_one_before_it() raises:
    """Writing a ceiling replaces the one written before it and leaves the
    rest alone: a ported ceiling followed by one with no port, and by the
    default, leaves no `egress-ports`, and the map reads back as the second
    ceiling; the other capabilities stay."""
    var ported = ceiling(JobNetwork.Open, ["80"])
    var nexts = List[NetworkCeiling]()
    nexts.append(ceiling(JobNetwork.Open, List[String]()))
    nexts.append(NetworkCeiling())
    for i in range(len(nexts)):
        var capabilities = caps(["os", "linux"])
        ported.insert_into(capabilities)
        assert_true(capabilities.contains("egress-ports"))
        nexts[i].insert_into(capabilities)
        var want = caps(["os", "linux"])
        _ = want.insert("egress", String(nexts[i].level.name()))
        assert_true(capabilities == want)
        assert_true(NetworkCeiling.from_capabilities(capabilities) == nexts[i])


def test_a_ceiling_with_a_long_port_list_leaves_the_ports_out() raises:
    """A port list that fits the previous value cap is written; the longest
    list this version reads (16 ranges, 191 bytes) is left out, the
    capabilities read as no port and every value stays within the previous
    receiver's 128 bytes."""
    var short = ceiling(JobNetwork.Open, ["80", "8000-8010"])
    var written = caps(["os", "linux"])
    short.insert_into(written)
    assert_equal(written.get("egress-ports").value(), "80,8000-8010")

    var widest = List[String]()
    for n in range(MAX_PORTS):
        widest.append(String(65000 + n) + "-65535")
    var long = ceiling(JobNetwork.Open, widest)
    assert_equal(long.ports_text().byte_length(), MAX_EGRESS_PORTS_CAPABILITY_VALUE_LEN)
    written = caps(["os", "linux"])
    long.insert_into(written)
    assert_false(written.contains("egress-ports"))
    var read = NetworkCeiling.from_capabilities(written)
    assert_true(read.level == JobNetwork.Open)
    assert_equal(len(read.ports), 0)


def test_an_unknown_network_level_fails_to_decode() raises:
    """A level this version does not know, another case, a number or a
    `null` is a decode error and not a level; the three known levels read."""
    for bad in ['"wide"', '"Open"', '"allow_list"', '"on"', '""', "1", "null", "[]"]:
        var got = False
        try:
            _ = read_job_network(parse_document(bad))
        except e:
            got = True
        assert_true(got, bad)
    assert_true(read_job_network(parse_document('"none"')) == JobNetwork.None_)
    assert_true(read_job_network(parse_document('"allow-list"')) == JobNetwork.AllowList)
    assert_true(read_job_network(parse_document('"open"')) == JobNetwork.Open)
    var message = String()
    try:
        _ = read_job_network(parse_document('"wide"'))
    except e:
        message = String(e)
    assert_equal(message, "unknown variant `wide` for `JobNetwork`")


def test_the_wire_spells_the_levels_and_ports() raises:
    """Each level writes as its kebab-case text, a port as
    `{"host":N,"container":N}`, a list of ports as an array, and each reads
    back; a port with a member missing, of the wrong type or out of the `u16`
    range is a decode error, and an unknown member is ignored."""
    var buf = List[UInt8]()
    write_job_network(buf, JobNetwork.AllowList)
    assert_equal(text_of(buf), '"allow-list"')
    buf = List[UInt8]()
    write_job_network(buf, JobNetwork.None_)
    write_job_network(buf, JobNetwork.Open)
    assert_equal(text_of(buf), '"none""open"')

    buf = List[UInt8]()
    write_port_map(buf, port(8080, 80))
    assert_equal(text_of(buf), '{"host":8080,"container":80}')
    var back = read_port_map(parse_document(text_of(buf)))
    assert_true(back == port(8080, 80))
    assert_true(read_port_map(parse_document('{"host":1,"container":2,"x":3}')) == port(1, 2))

    buf = List[UInt8]()
    write_port_maps(buf, [port(80, 8080), port(443, 8080)])
    assert_equal(text_of(buf), '[{"host":80,"container":8080},{"host":443,"container":8080}]')
    var list = read_port_maps(parse_document(text_of(buf)))
    assert_equal(len(list), 2)
    assert_true(list[1] == port(443, 8080))
    buf = List[UInt8]()
    write_port_maps(buf, List[PortMap]())
    assert_equal(text_of(buf), "[]")
    assert_equal(len(read_port_maps(parse_document("[]"))), 0)

    for bad in [
        '{"host":1}',
        '{"container":1}',
        '{"host":"1","container":1}',
        '{"host":65536,"container":1}',
        '{"host":-1,"container":1}',
        "[]",
        "null",
    ]:
        var got = False
        try:
            _ = read_port_map(parse_document(bad))
        except e:
            got = True
        assert_true(got, bad)
    var not_list = False
    try:
        _ = read_port_maps(parse_document("{}"))
    except e:
        not_list = True
    assert_true(not_list)


def main() raises:
    test_ports_are_validated_naming_the_field()
    test_every_place_of_the_list_names_its_field()
    test_ports_on_the_native_body_validate_like_the_container_job()
    test_the_ceiling_is_advertised_in_hello()
    test_an_old_hello_reads_as_ceiling_none()
    test_a_ceiling_that_cannot_be_read_is_refused_naming_the_key()
    test_a_port_range_reads_and_prints_n_and_lo_hi()
    test_writing_a_ceiling_replaces_the_one_before_it()
    test_a_ceiling_with_a_long_port_list_leaves_the_ports_out()
    test_an_unknown_network_level_fails_to_decode()
    test_the_wire_spells_the_levels_and_ports()
    print("test_network: PASS")
