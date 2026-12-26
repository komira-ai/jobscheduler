# =============================================================================
# test_load.mojo: the wire form of a heartbeat's load and how it decodes
# (load.mojo): exact text, defaults, the lease id grammar, and that a bad load
# or record never costs more than itself.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue

from js_wire.codec import DecodeError, parse_document
from js_wire.limits import MAX_LEASE_REF_LEN, MAX_LOAD_LEASES, MAX_LOAD_MINUTES, MAX_LOAD_SECONDS
from js_wire.load import (
    LeaseClock,
    LeaseMinute,
    LoadDrops,
    NodeLoad,
    lease_parts,
    lenient_load,
    sat_add,
)



def _strs(*items: String) -> List[String]:
    var out = List[String]()
    for i in items:
        out.append(i.copy())
    return out^


def _ints(*items: Int) -> List[Int]:
    var out = List[Int]()
    for i in items:
        out.append(i.copy())
    return out^


def _u32s(*items: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    for i in items:
        out.append(i.copy())
    return out^


def _u16s(*items: UInt16) -> List[UInt16]:
    var out = List[UInt16]()
    for i in items:
        out.append(i.copy())
    return out^


def _minutes(*items: LeaseMinute) -> List[LeaseMinute]:
    var out = List[LeaseMinute]()
    for i in items:
        out.append(i.copy())
    return out^


def _clocks(*items: LeaseClock) -> List[LeaseClock]:
    var out = List[LeaseClock]()
    for i in items:
        out.append(i.copy())
    return out^

def _rep(piece: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += piece
    return out^


def _load() -> NodeLoad:
    var l = NodeLoad(7, 9_000_000, 4_500_000, 3221225472)
    l.host_cpu_usec = UInt64(40_500_000)
    l.active_file_bytes = 1048576
    l.actions_cpu_limited = True
    l.covered.append("3-4")
    l.clocks.append(LeaseClock("3-4", 1_000_000))
    l.minutes.append(LeaseMinute("3-4", 2, 1500, 2500, 2147483648))
    return l^


# The four required scalars, one of them replaced by `raw` (left out when
# `raw` is empty), then `extra` members.
def _scalars(key: String, raw: String, extra: String = "") -> String:
    var names = List[String]()
    names.append("seq")
    names.append("mono_usec")
    names.append("cpu_usage_usec")
    names.append("working_set_bytes")
    var values = List[String]()
    values.append("1")
    values.append("2")
    values.append("3")
    values.append("4")
    var out = String("{")
    var first = True
    for i in range(4):
        var value = values[i]
        if names[i] == key:
            value = raw
        if value.byte_length() == 0:
            continue
        if not first:
            out += ","
        first = False
        out += '"' + names[i] + '":' + value
    if extra.byte_length() > 0:
        out += "," + extra
    return out + "}"


def _read(text: String) raises -> Optional[NodeLoad]:
    return lenient_load(parse_document(text))


def _decode(text: String) raises -> NodeLoad:
    var got = _read(text)
    assert_true(got.__bool__())
    return got.take()


def _drops(malformed: UInt32, invalid: UInt32, duplicate: UInt32, over_cap: UInt32) -> LoadDrops:
    return LoadDrops(malformed, invalid, duplicate, over_cap)


def _list_of(item: String, n: Int) -> String:
    var out = String("[")
    for i in range(n):
        if i > 0:
            out += ","
        out += item
    return out + "]"


def test_load_wire_form() raises:
    """A load with every field set writes its members in the declared order
    under their names, and a mean and a peak are not written under each
    other's names."""
    assert_equal(
        _load().encode(),
        '{"seq":7,"mono_usec":9000000,"cpu_usage_usec":4500000,"host_cpu_usec":40500000,'
        '"working_set_bytes":3221225472,"active_file_bytes":1048576,'
        '"actions_cpu_limited":true,"covered":["3-4"],'
        '"clocks":[{"lease_id":"3-4","started_mono_usec":1000000}],'
        '"minutes":[{"lease_id":"3-4","minute":2,"cpu_mean_millis":1500,'
        '"cpu_peak_window_millis":2500,"ws_max_bytes":2147483648}]}',
    )
    assert_equal(_decode(_load().encode()).encode(), _load().encode())


def test_minimal_load_wire_form() raises:
    """A load with only its four required scalars writes no list keys."""
    assert_equal(
        NodeLoad(1, 2, 3, 4).encode(),
        '{"seq":1,"mono_usec":2,"cpu_usage_usec":3,"working_set_bytes":4,"active_file_bytes":0,"actions_cpu_limited":false}',
    )


def test_minimal_load_takes_defaults() raises:
    """A body with four scalars and nothing else decodes to a load whose
    optional scalars and lists are empty."""
    var got = _decode(_scalars("", ""))
    assert_equal(got.encode(), NodeLoad(1, 2, 3, 4).encode())
    assert_equal(got.dropped.total(), 0)
    assert_false(got.host_cpu_usec.__bool__())


def test_the_host_cpu_counter_is_optional_and_read_before_the_actions_one() raises:
    """A load without `host_cpu_usec` decodes with none and a receiver then
    reads the host's CPU from `cpu_usage_usec`; a load with it decodes it and
    the receiver reads that."""
    var old = _decode(_scalars("", ""))
    assert_false(old.host_cpu_usec.__bool__())
    assert_equal(old.node_cpu_usec(), 3)
    var new = _decode(_scalars("", "", '"host_cpu_usec":30'))
    assert_equal(new.host_cpu_usec.value(), 30)
    assert_equal(new.node_cpu_usec(), 30)


def test_unknown_fields_are_ignored_in_load_and_records() raises:
    """A load with unknown keys in itself and in its records decodes to the
    same load."""
    var text = (
        '{"field_from_the_future":{"nested":[1]},"seq":7,"mono_usec":9000000,"cpu_usage_usec":4500000,'
        '"host_cpu_usec":40500000,"working_set_bytes":3221225472,"active_file_bytes":1048576,'
        '"actions_cpu_limited":true,"covered":["3-4"],'
        '"clocks":[{"lease_id":"3-4","started_mono_usec":1000000,"field_from_the_future":"x"}],'
        '"minutes":[{"lease_id":"3-4","minute":2,"cpu_mean_millis":1500,'
        '"cpu_peak_window_millis":2500,"ws_max_bytes":2147483648,"field_from_the_future":1}]}'
    )
    assert_equal(_decode(text).encode(), _load().encode())
    assert_equal(_decode(text).dropped.total(), 0)


def test_the_last_of_a_repeated_member_wins() raises:
    """A member named twice reads as its last value, as a JSON map keeps it."""
    var got = _decode('{"seq":1,"seq":9,"mono_usec":2,"cpu_usage_usec":3,"working_set_bytes":4}')
    assert_equal(got.seq, 9)


def test_lease_parts_table() raises:
    """A lease id is the root `term-seq` form and nothing else: the largest
    ids read, a leading zero, a sign, a missing half, a third part, a
    space, an overflow, a wide digit and a megabyte of text do not."""
    var max = UInt64.MAX
    var one = lease_parts("1-1").value()
    assert_equal(one.term, 1)
    assert_equal(one.seq, 1)
    var zero = lease_parts("0-0").value()
    assert_equal(zero.term + zero.seq, 0)
    var top = lease_parts("18446744073709551615-18446744073709551615").value()
    assert_equal(top.term, max)
    assert_equal(top.seq, max)
    assert_equal(String("18446744073709551615-18446744073709551615").byte_length(), MAX_LEASE_REF_LEN)
    var mixed = lease_parts("12-345").value()
    assert_equal(mixed.term, 12)
    assert_equal(mixed.seq, 345)
    var bad = List[String]()
    bad.append("")
    bad.append("01-1")
    bad.append("1-01")
    bad.append("+1-1")
    bad.append("1-+1")
    bad.append("1-")
    bad.append("-1")
    bad.append("-")
    bad.append("1")
    bad.append("1-1-1")
    bad.append("1.1")
    bad.append("1 -1")
    bad.append(" 1-1")
    bad.append("1-18446744073709551616")
    bad.append("18446744073709551616-1")
    bad.append("１-1")
    bad.append(_rep("1", 1 << 20))
    bad.append("1-" + _rep("1", 21))
    for text in bad:
        assert_false(lease_parts(text).__bool__())


def test_a_load_of_the_wrong_shape_decodes_as_none() raises:
    """A load that is not an object, or lacks a required scalar, or has one of
    another type reads as none, and `{}` is not an all-zero load."""
    var rows = List[String]()
    rows.append("5")
    rows.append('"x"')
    rows.append("[]")
    rows.append("null")
    rows.append("{}")
    rows.append("true")
    var keys = List[String]()
    keys.append("seq")
    keys.append("mono_usec")
    keys.append("cpu_usage_usec")
    keys.append("working_set_bytes")
    for key in keys:
        rows.append(_scalars(key, ""))
        var wrong = List[String]()
        wrong.append('"7"')
        wrong.append("1.5")
        wrong.append("-1")
        wrong.append("null")
        wrong.append("1e3")
        wrong.append("18446744073709551616")
        for w in wrong:
            rows.append(_scalars(key, w))
    for row in rows:
        assert_false(_read(row).__bool__())
    var failed = False
    try:
        _ = NodeLoad.from_json(parse_document("[]"))
    except e:
        failed = True
        assert_equal(String(e), "invalid load")
    assert_true(failed)
    assert_equal(NodeLoad.from_json(parse_document(_scalars("", ""))).seq, 1)


def test_optional_scalars_of_the_wrong_type_take_their_default() raises:
    """An optional scalar that is not a number reads as absent (a count as
    zero, a flag as false) and the rest of the load is kept."""
    var got = _decode(
        _scalars(
            "",
            "",
            '"active_file_bytes":"many","actions_cpu_limited":1,"host_cpu_usec":"x","minutes":[{"lease_id":"3-4","minute":2,"cpu_mean_millis":1,"cpu_peak_window_millis":2,"ws_max_bytes":3}]',
        )
    )
    assert_equal(got.active_file_bytes, 0)
    assert_false(got.actions_cpu_limited)
    assert_false(got.host_cpu_usec.__bool__())
    assert_equal(len(got.minutes), 1)


def test_each_optional_counter_is_optional_and_lenient() raises:
    """Each optional scalar (`host_cpu_pressure_some_usec`,
    `actions_oom_events`, `host_nonfile_bytes`, `host_swap_used_bytes`,
    `jobs_memory_bytes`, `nonjob_memory_bytes`, `agent_rss_bytes`) is left out
    of the text when none, written when held (zero included), read back, and
    reads as none when it is a string, a negative, a fraction or `null`."""
    var names = List[String]()
    names.append("host_cpu_pressure_some_usec")
    names.append("actions_oom_events")
    names.append("host_nonfile_bytes")
    names.append("host_swap_used_bytes")
    names.append("jobs_memory_bytes")
    names.append("nonjob_memory_bytes")
    names.append("agent_rss_bytes")
    var base = _scalars("", "")
    assert_false("host_nonfile_bytes" in _decode(base).encode())
    for name in names:
        for held in _strs("0", "123", "18446744073709551615"):
            var got = _decode(_scalars("", "", '"' + name + '":' + held))
            var text = got.encode()
            assert_true('"' + name + '":' + held in text)
            assert_equal(_decode(text).encode(), text)
        for bad in _strs('"1"', "-1", "1.5", "null"):
            var got = _decode(_scalars("", "", '"' + name + '":' + bad))
            assert_false(name in got.encode())
            assert_equal(got.dropped.total(), 0)


def test_node_memory_is_the_host_figure_when_sent_else_the_working_set() raises:
    """A receiver reads the host's memory from `host_nonfile_bytes` and no
    active file pages when it is sent (zero included), else from the working
    set and the active file bytes."""
    var l = _load()
    var old = l.node_memory_bytes()
    assert_equal(old[0], 3221225472)
    assert_equal(old[1], 1048576)
    l.host_nonfile_bytes = UInt64(7)
    var held = l.node_memory_bytes()
    assert_equal(held[0], 7)
    assert_equal(held[1], 0)
    l.host_nonfile_bytes = UInt64(0)
    var zero = l.node_memory_bytes()
    assert_equal(zero[0], 0)
    assert_equal(zero[1], 0)


def test_decode_leaves_rule_breaking_records_for_vet() raises:
    """Decoding alone never vets: a record that breaks a rule (minute 64, a
    bad lease id) is still present after decode and nothing is counted
    invalid; `vet` then drops both."""
    var got = _decode(
        _scalars(
            "",
            "",
            '"minutes":[{"lease_id":"3-4","minute":64,"cpu_mean_millis":1,"cpu_peak_window_millis":2,"ws_max_bytes":3}],'
            '"clocks":[{"lease_id":"not-a-lease","started_mono_usec":1}]',
        )
    )
    assert_equal(got.minutes[0].minute, 64)
    assert_equal(got.clocks[0].lease_id, "not-a-lease")
    assert_equal(got.dropped.invalid, 0)
    got.vet()
    assert_equal(got.dropped.invalid, 2)
    assert_true(len(got.minutes) == 0 and len(got.clocks) == 0)


def test_a_malformed_record_is_dropped_alone() raises:
    """In each list, one record that does not decode is dropped and counted
    and its neighbours stay: wrong types, `null`, a missing key (each key in
    turn), a minute index or a mean too large for the wire type."""
    var minute = String(
        '{"lease_id":"3-4","minute":2,"cpu_mean_millis":1500,"cpu_peak_window_millis":2500,"ws_max_bytes":2147483648}'
    )
    var clock = String('{"lease_id":"3-4","started_mono_usec":1000000}')
    var minute_bad = List[String]()
    minute_bad.append('{"lease_id":5}')
    minute_bad.append('"str"')
    minute_bad.append("null")
    minute_bad.append("7")
    minute_bad.append("[]")
    minute_bad.append('{"minute":2,"cpu_mean_millis":1500,"cpu_peak_window_millis":2500,"ws_max_bytes":1}')
    minute_bad.append('{"lease_id":"3-4","cpu_mean_millis":1500,"cpu_peak_window_millis":2500,"ws_max_bytes":1}')
    minute_bad.append('{"lease_id":"3-4","minute":2,"cpu_peak_window_millis":2500,"ws_max_bytes":1}')
    minute_bad.append('{"lease_id":"3-4","minute":2,"cpu_mean_millis":1500,"ws_max_bytes":1}')
    minute_bad.append('{"lease_id":"3-4","minute":2,"cpu_mean_millis":1500,"cpu_peak_window_millis":2500}')
    minute_bad.append('{"lease_id":"3-4","minute":70000,"cpu_mean_millis":4294967296,"cpu_peak_window_millis":2500,"ws_max_bytes":1}')
    minute_bad.append('{"lease_id":"3-4","minute":1,"cpu_mean_millis":1,"cpu_peak_window_millis":4294967296,"ws_max_bytes":1}')
    var got = _decode(_scalars("", "", '"minutes":[' + minute + "," + ",".join(minute_bad) + "," + minute + "]"))
    assert_equal(len(got.minutes), 2)
    assert_true(got.dropped == _drops(UInt32(len(minute_bad)), 0, 0, 0))

    var clock_bad = List[String]()
    clock_bad.append('{"lease_id":5}')
    clock_bad.append('"str"')
    clock_bad.append("null")
    clock_bad.append("7")
    clock_bad.append("[]")
    clock_bad.append('{"started_mono_usec":1}')
    clock_bad.append('{"lease_id":"3-4"}')
    got = _decode(_scalars("", "", '"clocks":[' + clock + "," + ",".join(clock_bad) + "," + clock + "]"))
    assert_equal(len(got.clocks), 2)
    assert_true(got.dropped == _drops(UInt32(len(clock_bad)), 0, 0, 0))

    got = _decode(_scalars("", "", '"covered":["3-4",5,null,{},[],true,"3-5"]'))
    assert_equal(len(got.covered), 2)
    assert_true(got.dropped == _drops(5, 0, 0, 0))
    # Any string is a well-formed element at decode; `vet` judges the grammar.
    got = _decode(_scalars("", "", '"covered":["not a lease"]'))
    assert_equal(len(got.covered), 1)
    assert_equal(got.dropped.total(), 0)


def test_a_list_that_is_not_an_array_reads_as_empty() raises:
    """A list that is not an array reads as empty with one `malformed`, and an
    absent list reads as empty with none."""
    var keys = List[String]()
    keys.append("minutes")
    keys.append("clocks")
    keys.append("covered")
    keys.append("second_cpu_millis")
    keys.append("second_cpu_pressure_some_permille")
    for key in keys:
        for wrong in _strs("5", "null", '{"a":1}', '"x"'):
            var got = _decode(_scalars("", "", '"' + key + '":' + wrong))
            assert_true(got.dropped == _drops(1, 0, 0, 0))
            assert_equal(len(got.minutes) + len(got.clocks) + len(got.covered), 0)
            assert_equal(len(got.second_cpu_millis) + len(got.second_cpu_pressure_some_permille), 0)
        assert_true(_decode(_scalars("", "")).dropped == _drops(0, 0, 0, 0))


def _item_of(key: String, i: Int) -> String:
    if key == "minutes":
        return (
            '{"lease_id":"1-'
            + String(i)
            + '","minute":0,"cpu_mean_millis":1,"cpu_peak_window_millis":1,"ws_max_bytes":1}'
        )
    if key == "clocks":
        return '{"lease_id":"1-' + String(i) + '","started_mono_usec":1}'
    return '"1-' + String(i) + '"'


def _kept(got: NodeLoad, key: String) -> Int:
    if key == "minutes":
        return len(got.minutes)
    if key == "clocks":
        return len(got.clocks)
    return len(got.covered)


def test_a_list_over_its_cap_is_cut_not_refused() raises:
    """A list at its cap is kept whole, and one over it is cut to the cap with
    the excess counted as `over_cap`, however long; a bad element past the cap
    counts as over the cap, not as malformed."""
    var keys = List[String]()
    keys.append("minutes")
    keys.append("clocks")
    keys.append("covered")
    var caps = List[Int]()
    caps.append(MAX_LOAD_MINUTES)
    caps.append(MAX_LOAD_LEASES)
    caps.append(MAX_LOAD_LEASES)
    for k in range(3):
        var key = keys[k]
        var cap = caps[k]
        for extra in _ints(0, 1, 1000):
            var n = cap + extra
            var items = String("[")
            for i in range(n):
                if i > 0:
                    items += ","
                items += _item_of(key, i)
            items += "]"
            var got = _decode(_scalars("", "", '"' + key + '":' + items))
            assert_equal(_kept(got, key), cap)
            assert_true(got.dropped == _drops(0, 0, 0, UInt32(extra)))
        var items = _list_of(_item_of(key, 1), cap)
        items = String(items[byte = 0 : items.byte_length() - 1]) + ",null]"
        var got = _decode(_scalars("", "", '"' + key + '":' + items))
        assert_true(got.dropped == _drops(0, 0, 0, 1))


def test_a_hostile_load_decodes_without_error() raises:
    """A load full of nonsense (a megabyte lease id, a minute far past the
    tail, the largest numbers) decodes as a load; only `vet` judges it."""
    var text = _scalars(
        "working_set_bytes",
        "18446744073709551615",
        '"minutes":[{"lease_id":"'
        + _rep("x", 1 << 20)
        + '","minute":60000,"cpu_mean_millis":9,"cpu_peak_window_millis":1,"ws_max_bytes":18446744073709551615}],'
        '"clocks":[{"lease_id":"..","started_mono_usec":18446744073709551615}]',
    )
    var got = _decode(text)
    assert_equal(len(got.minutes), 1)
    assert_equal(got.dropped.total(), 0)


def test_the_second_lists_have_the_exact_wire_form() raises:
    """The two per-second lists come after the minutes, each only when
    non-empty, and read back."""
    var l = _load()
    l.second_cpu_millis = _u32s(1500, 0, 250)
    l.second_cpu_pressure_some_permille = _u16s(10, 0, 1000)
    var text = l.encode()
    assert_true(
        text.endswith(
            '"cpu_peak_window_millis":2500,"ws_max_bytes":2147483648}],'
            '"second_cpu_millis":[1500,0,250],'
            '"second_cpu_pressure_some_permille":[10,0,1000]}'
        )
    )
    assert_equal(_decode(text).encode(), text)
    assert_false("second_cpu" in _load().encode())
    var busy_only = _load()
    busy_only.second_cpu_millis = _u32s(5)
    assert_true(busy_only.encode().endswith('"second_cpu_millis":[5]}'))
    assert_false("pressure" in busy_only.encode())


def test_the_second_lists_at_their_widest_add_their_documented_bytes() raises:
    """The two lists at their widest (sixteen 4294967295 and sixteen 1000) add
    316 bytes to a load."""
    var widest = _load()
    for _ in range(MAX_LOAD_SECONDS):
        widest.second_cpu_millis.append(UInt32.MAX)
        widest.second_cpu_pressure_some_permille.append(1000)
    assert_equal(widest.encode().byte_length() - _load().encode().byte_length(), 316)
    assert_equal(MAX_LOAD_SECONDS, 16)


def test_a_malformed_second_list_or_element_is_dropped_and_counted() raises:
    """An element of a per-second list that is not a number of its type is
    dropped as malformed, a list that is not an array is empty with one
    malformed, and the rest are kept."""
    var got = _decode(_scalars("", "", '"second_cpu_millis":[1,"2",-3,4.5,4294967296,null,7]'))
    assert_equal(len(got.second_cpu_millis), 2)
    assert_equal(got.second_cpu_millis[0], 1)
    assert_equal(got.second_cpu_millis[1], 7)
    assert_true(got.dropped == _drops(5, 0, 0, 0))
    got = _decode(_scalars("", "", '"second_cpu_pressure_some_permille":[1,65536,"x",1000]'))
    assert_equal(len(got.second_cpu_pressure_some_permille), 2)
    assert_equal(got.second_cpu_pressure_some_permille[1], 1000)
    assert_true(got.dropped == _drops(2, 0, 0, 0))


def test_decoding_cuts_each_second_list_to_its_cap() raises:
    """A per-second list at its cap is kept whole and one past it is cut with
    the excess counted as `over_cap`."""
    var got = _decode(_scalars("", "", '"second_cpu_millis":' + _list_of("3", MAX_LOAD_SECONDS)))
    assert_equal(len(got.second_cpu_millis), MAX_LOAD_SECONDS)
    assert_true(got.dropped == _drops(0, 0, 0, 0))
    got = _decode(_scalars("", "", '"second_cpu_millis":' + _list_of("3", MAX_LOAD_SECONDS + 3)))
    assert_equal(len(got.second_cpu_millis), MAX_LOAD_SECONDS)
    assert_true(got.dropped == _drops(0, 0, 0, 3))
    got = _decode(_scalars("", "", '"second_cpu_pressure_some_permille":' + _list_of("3", MAX_LOAD_SECONDS + 2)))
    assert_equal(len(got.second_cpu_pressure_some_permille), MAX_LOAD_SECONDS)
    assert_true(got.dropped == _drops(0, 0, 0, 2))


def test_a_load_of_an_earlier_release_reads_without_the_later_fields() raises:
    """The text an earlier release writes (no host counters, no lists but
    the three records) reads as a load with those fields absent, and a later
    field it does not know is ignored."""
    var text = (
        '{"seq":7,"mono_usec":9000000,"cpu_usage_usec":4500000,"working_set_bytes":3221225472,'
        '"active_file_bytes":1048576,"actions_cpu_limited":true,"covered":["3-4"],'
        '"clocks":[{"lease_id":"3-4","started_mono_usec":1000000}],'
        '"minutes":[{"lease_id":"3-4","minute":2,"cpu_mean_millis":1500,'
        '"cpu_peak_window_millis":2500,"ws_max_bytes":2147483648}],"a_count_of_a_later_release":5}'
    )
    var got = _decode(text)
    var released = _load()
    released.host_cpu_usec = None
    assert_equal(got.encode(), released.encode())


def test_loads_drops_total_adds_every_reason_and_saturates() raises:
    """The total of drops adds every reason and stops at the largest `u32`."""
    assert_equal(_drops(1, 2, 4, 8).total(), 15)
    assert_equal(_drops(UInt32.MAX, UInt32.MAX, 1, 1).total(), UInt32.MAX)
    assert_equal(sat_add(UInt32.MAX, 1), UInt32.MAX)
    assert_equal(sat_add(1, 2), 3)
    assert_true(_drops(1, 2, 3, 4) == _drops(1, 2, 3, 4))
    assert_true(_drops(1, 2, 3, 4) != _drops(1, 2, 3, 5))
    assert_true(_drops(1, 2, 3, 4) != _drops(1, 2, 4, 4))
    assert_true(_drops(1, 2, 3, 4) != _drops(1, 3, 3, 4))
    assert_true(_drops(1, 2, 3, 4) != _drops(0, 2, 3, 4))
    assert_equal(LoadDrops().total(), 0)


def main() raises:
    test_load_wire_form()
    test_minimal_load_wire_form()
    test_minimal_load_takes_defaults()
    test_the_host_cpu_counter_is_optional_and_read_before_the_actions_one()
    test_unknown_fields_are_ignored_in_load_and_records()
    test_the_last_of_a_repeated_member_wins()
    test_lease_parts_table()
    test_a_load_of_the_wrong_shape_decodes_as_none()
    test_optional_scalars_of_the_wrong_type_take_their_default()
    test_each_optional_counter_is_optional_and_lenient()
    test_node_memory_is_the_host_figure_when_sent_else_the_working_set()
    test_decode_leaves_rule_breaking_records_for_vet()
    test_a_malformed_record_is_dropped_alone()
    test_a_list_that_is_not_an_array_reads_as_empty()
    test_a_list_over_its_cap_is_cut_not_refused()
    test_a_hostile_load_decodes_without_error()
    test_the_second_lists_have_the_exact_wire_form()
    test_the_second_lists_at_their_widest_add_their_documented_bytes()
    test_a_malformed_second_list_or_element_is_dropped_and_counted()
    test_decoding_cuts_each_second_list_to_its_cap()
    test_a_load_of_an_earlier_release_reads_without_the_later_fields()
    test_loads_drops_total_adds_every_reason_and_saturates()
    print("test_load: PASS")
