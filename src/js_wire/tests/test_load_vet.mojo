# =============================================================================
# test_load_vet.mojo: the rules `NodeLoad.vet` applies (load.mojo): every rule
# has a test, and the size of a load at every cap.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.error import Rule, ValidationError
from js_wire.limits import (
    HEARTBEAT_BODY_BUDGET,
    MAX_LEASE_REF_LEN,
    MAX_LOAD_BYTES,
    MAX_LOAD_LEASES,
    MAX_LOAD_MINUTES,
    MAX_LOAD_SECONDS,
    MAX_MEMORY_BYTES,
    TAIL_MINUTE,
)
from js_wire.load import LeaseClock, LeaseMinute, LoadDrops, NodeLoad, lease_parts
from js_wire.refusal import INVALID_HEARTBEAT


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

def _bad_ids() -> List[String]:
    return _strs("", "01-1", "+1-1", "1-", "-1", "1-1-1", "1.1", "1-18446744073709551616")


def _one(value: String) -> List[String]:
    var out = List[String]()
    out.append(value)
    return out^


def _minute(lease: String, minute: UInt16, mean: UInt32, peak: UInt32, ws: UInt64) -> LeaseMinute:
    return LeaseMinute(lease, minute, mean, peak, ws)


def _load() -> NodeLoad:
    var l = NodeLoad(7, 9_000_000, 4_500_000, 3221225472)
    l.host_cpu_usec = UInt64(40_500_000)
    l.active_file_bytes = 1048576
    l.actions_cpu_limited = True
    l.covered.append("3-4")
    l.clocks.append(LeaseClock("3-4", 1_000_000))
    l.minutes.append(LeaseMinute("3-4", 2, 1500, 2500, 2147483648))
    return l^


def _with(minutes: List[LeaseMinute], clocks: List[LeaseClock], covered: List[String]) -> NodeLoad:
    var l = _load()
    l.minutes = minutes.copy()
    l.clocks = clocks.copy()
    l.covered = covered.copy()
    return l^


def _fault(mut load: NodeLoad) -> Optional[ValidationError]:
    try:
        load.vet()
    except e:
        return e
    return None


def _vetted(var load: NodeLoad) raises -> NodeLoad:
    load.vet()
    return load^


def _expect_fault(mut load: NodeLoad, field: StaticString) raises:
    var err = _fault(load)
    assert_true(err.__bool__())
    var e = err.value()
    assert_equal(e.field, field)
    assert_true(e.rule == Rule.OutOfRange)
    assert_equal(e.code, INVALID_HEARTBEAT)


def _drops(invalid: UInt32, duplicate: UInt32, over_cap: UInt32) -> LoadDrops:
    return LoadDrops(0, invalid, duplicate, over_cap)


def _ids(n: Int) -> List[String]:
    var out = List[String]()
    for i in range(n):
        out.append("1-" + String(i))
    return out^


def test_an_honest_load_passes_vet_untouched() raises:
    """An honest load passes `vet` untouched with nothing dropped."""
    var got = _load()
    got.vet()
    assert_equal(got.encode(), _load().encode())
    assert_equal(got.dropped.total(), 0)


def test_scalar_bounds() raises:
    """Each memory scalar passes at `MAX_MEMORY_BYTES` and fails one above
    with its own field name, the rule `OutOfRange` and `invalid-heartbeat`;
    counters are unbounded."""
    var at_cap = _load()
    at_cap.working_set_bytes = MAX_MEMORY_BYTES
    at_cap.active_file_bytes = MAX_MEMORY_BYTES
    at_cap.host_nonfile_bytes = MAX_MEMORY_BYTES
    at_cap.host_swap_used_bytes = MAX_MEMORY_BYTES
    at_cap.jobs_memory_bytes = MAX_MEMORY_BYTES
    at_cap.nonjob_memory_bytes = MAX_MEMORY_BYTES
    at_cap.agent_rss_bytes = MAX_MEMORY_BYTES
    at_cap.vet()

    var over = MAX_MEMORY_BYTES + 1
    var ws = _load()
    ws.working_set_bytes = over
    _expect_fault(ws, "heartbeat.load.working_set_bytes")
    var active = _load()
    active.active_file_bytes = over
    _expect_fault(active, "heartbeat.load.active_file_bytes")
    var nonfile = _load()
    nonfile.host_nonfile_bytes = over
    _expect_fault(nonfile, "heartbeat.load.host_nonfile_bytes")
    var swap = _load()
    swap.host_swap_used_bytes = over
    _expect_fault(swap, "heartbeat.load.host_swap_used_bytes")
    var jobs = _load()
    jobs.jobs_memory_bytes = over
    _expect_fault(jobs, "heartbeat.load.jobs_memory_bytes")
    var nonjob = _load()
    nonjob.nonjob_memory_bytes = over
    _expect_fault(nonjob, "heartbeat.load.nonjob_memory_bytes")
    var rss = _load()
    rss.agent_rss_bytes = over
    _expect_fault(rss, "heartbeat.load.agent_rss_bytes")

    var counters = _load()
    counters.seq = UInt64.MAX
    counters.mono_usec = UInt64.MAX
    counters.cpu_usage_usec = UInt64.MAX
    counters.host_cpu_usec = UInt64.MAX
    counters.host_cpu_pressure_some_usec = UInt64.MAX
    counters.actions_oom_events = UInt64.MAX
    counters.vet()
    var zeros = _load()
    zeros.host_nonfile_bytes = UInt64(0)
    zeros.nonjob_memory_bytes = UInt64(0)
    zeros.vet()


def test_minute_record_bounds() raises:
    """A minute 63 is kept and 64 dropped, the working set at its cap is kept
    and one above dropped, a mean equal to the peak is kept and a mean above
    it dropped, and each bad lease id form is dropped with its neighbours
    kept and counted once."""
    var ok = _minute("1-1", 0, 1, 1, 1)
    var next = _minute("1-1", 1, 1, 1, 1)
    var cases = List[LeaseMinute]()
    var kept = List[Bool]()
    cases.append(_minute("1-2", TAIL_MINUTE, 5, 9, 1))
    kept.append(True)
    cases.append(_minute("1-2", TAIL_MINUTE + 1, 5, 9, 1))
    kept.append(False)
    cases.append(_minute("1-2", 0, 5, 9, MAX_MEMORY_BYTES))
    kept.append(True)
    cases.append(_minute("1-2", 0, 5, 9, MAX_MEMORY_BYTES + 1))
    kept.append(False)
    cases.append(_minute("1-2", 0, 9, 9, 1))
    kept.append(True)
    cases.append(_minute("1-2", 0, 10, 9, 1))
    kept.append(False)
    for i in range(len(cases)):
        var got = _vetted(_with(_minutes(ok.copy(), cases[i].copy(), next.copy()), List[LeaseClock](), List[String]()))
        if kept[i]:
            assert_equal(len(got.minutes), 3)
            assert_true(got.dropped == _drops(0, 0, 0))
        else:
            assert_equal(len(got.minutes), 2)
            assert_true(got.dropped == _drops(1, 0, 0))
    for bad in _bad_ids():
        var neighbours = _minutes(_minute("1-1", 0, 1, 1, 1), _minute(bad, 0, 1, 1, 1), _minute("1-2", 0, 1, 1, 1))
        var got = _vetted(_with(neighbours, List[LeaseClock](), List[String]()))
        assert_equal(len(got.minutes), 2)
        assert_true(got.dropped == _drops(1, 0, 0))


def test_clock_and_covered_bounds() raises:
    """A clock started at the reading is kept and one started after it
    dropped, and bad lease ids are dropped from both `clocks` and
    `covered`."""
    var now = _load().mono_usec
    var got = _vetted(
        _with(
            List[LeaseMinute](),
            _clocks(LeaseClock("1-1", now), LeaseClock("1-2", now + 1), LeaseClock("1-3", 0)),
            List[String](),
        )
    )
    assert_equal(len(got.clocks), 2)
    assert_equal(got.clocks[0].lease_id, "1-1")
    assert_equal(got.clocks[1].lease_id, "1-3")
    assert_true(got.dropped == _drops(1, 0, 0))
    for bad in _bad_ids():
        var got = _vetted(
            _with(
                List[LeaseMinute](),
                _clocks(LeaseClock("1-1", 0), LeaseClock(bad, 0)),
                _strs("1-1", bad, "1-2"),
            )
        )
        assert_equal(len(got.clocks), 1)
        assert_equal(len(got.covered), 2)
        assert_equal(got.covered[0], "1-1")
        assert_equal(got.covered[1], "1-2")
        assert_true(got.dropped == _drops(2, 0, 0))


def test_duplicates_are_dropped_by_the_right_key() raises:
    """The same lease and minute twice keeps the first; the same lease in two
    minutes and two leases in the same minute are all kept; a repeated clock
    and a repeated covered id are dropped."""
    var got = _vetted(
        _with(
            _minutes(_minute("1-1", 1, 1, 1, 10), _minute("1-1", 1, 2, 2, 20)),
            _clocks(LeaseClock("1-1", 5), LeaseClock("1-1", 6)),
            _strs("1-1", "1-1"),
        )
    )
    assert_equal(len(got.minutes), 1)
    assert_equal(got.minutes[0].ws_max_bytes, 10)
    assert_equal(len(got.clocks), 1)
    assert_equal(got.clocks[0].started_mono_usec, 5)
    assert_equal(len(got.covered), 1)
    assert_true(got.dropped == _drops(0, 3, 0))

    got = _vetted(
        _with(
            _minutes(_minute("1-1", 1, 1, 1, 1), _minute("1-1", 2, 1, 1, 1), _minute("1-2", 1, 1, 1, 1)),
            List[LeaseClock](),
            List[String](),
        )
    )
    assert_equal(len(got.minutes), 3)
    assert_true(got.dropped == _drops(0, 0, 0))


def test_vet_cuts_lists_to_their_caps() raises:
    """A locally built load over a cap is cut to it, counting the excess, and
    a list at its cap is left alone."""
    var minutes = List[LeaseMinute]()
    for id in _ids(MAX_LOAD_MINUTES + 5):
        minutes.append(_minute(id, 0, 1, 1, 1))
    var clocks = List[LeaseClock]()
    for id in _ids(MAX_LOAD_LEASES + 6):
        clocks.append(LeaseClock(id, 0))
    var got = _vetted(_with(minutes, clocks, _ids(MAX_LOAD_LEASES + 7)))
    assert_equal(len(got.minutes), MAX_LOAD_MINUTES)
    assert_equal(len(got.clocks), MAX_LOAD_LEASES)
    assert_equal(len(got.covered), MAX_LOAD_LEASES)
    assert_equal(got.dropped.malformed, 0)
    assert_equal(got.dropped.invalid, 0)
    assert_equal(got.dropped.duplicate, 0)
    assert_equal(got.dropped.over_cap, 18)
    var cap_minutes = List[LeaseMinute]()
    for id in _ids(MAX_LOAD_MINUTES):
        cap_minutes.append(_minute(id, 0, 1, 1, 1))
    var cap_clocks = List[LeaseClock]()
    for id in _ids(MAX_LOAD_LEASES):
        cap_clocks.append(LeaseClock(id, 0))
    var at_cap = _vetted(_with(cap_minutes, cap_clocks, _ids(MAX_LOAD_LEASES)))
    assert_true(at_cap.dropped == _drops(0, 0, 0))


def test_vet_is_idempotent() raises:
    """`vet` twice gives what `vet` once gives and counts nothing new the
    second time."""
    var messy = _with(
        _minutes(_minute("bad", 0, 1, 1, 1), _minute("1-1", 0, 1, 1, 1), _minute("1-1", 0, 1, 1, 1)),
        _clocks(LeaseClock("1-1", UInt64.MAX), LeaseClock("1-2", 0), LeaseClock("1-2", 0)),
        _strs("x", "1-1", "1-1"),
    )
    messy.vet()
    var once = messy.encode()
    assert_true(messy.dropped == _drops(3, 3, 0))
    messy.vet()
    assert_equal(messy.encode(), once)
    assert_true(messy.dropped == _drops(3, 3, 0))


def test_vet_holds_pressure_to_a_thousand_and_each_list_to_its_cap() raises:
    """A pressure list with a value above 1000 goes whole and counts one
    invalid, one at 1000 stays; each per-second list is cut to its cap with
    the excess counted."""
    var ok = _load()
    ok.second_cpu_millis = _u32s(1, 2)
    ok.second_cpu_pressure_some_permille = _u16s(0, 1000)
    ok.vet()
    assert_equal(len(ok.second_cpu_pressure_some_permille), 2)
    assert_equal(ok.dropped.total(), 0)

    var bad = _load()
    bad.second_cpu_millis = _u32s(1, 2, 3)
    bad.second_cpu_pressure_some_permille = _u16s(5, 1001, 7)
    bad.vet()
    assert_equal(len(bad.second_cpu_pressure_some_permille), 0)
    assert_equal(len(bad.second_cpu_millis), 3)
    assert_true(bad.dropped == _drops(1, 0, 0))
    bad.vet()
    assert_true(bad.dropped == _drops(1, 0, 0))

    var long = _load()
    for _ in range(MAX_LOAD_SECONDS + 4):
        long.second_cpu_millis.append(9)
    for _ in range(MAX_LOAD_SECONDS + 5):
        long.second_cpu_pressure_some_permille.append(9)
    long.vet()
    assert_equal(len(long.second_cpu_millis), MAX_LOAD_SECONDS)
    assert_equal(len(long.second_cpu_pressure_some_permille), MAX_LOAD_SECONDS)
    assert_true(long.dropped == _drops(0, 0, 9))


def test_vet_errors_never_echo_input() raises:
    """A megabyte in a lease id is dropped as one invalid record in each of
    the three lists, and a scalar error stays a fixed short text."""
    var big = String()
    var chunk = String()
    for _ in range(1024):
        chunk += "a"
    for _ in range(1024):
        big += chunk
    assert_false(lease_parts(big).__bool__())
    var got = _vetted(
        _with(
            _minutes(_minute(big, 0, 1, 1, 1)),
            _clocks(LeaseClock(big, 0)),
            _one(big),
        )
    )
    assert_true(got.dropped == _drops(3, 0, 0))
    assert_true(len(got.minutes) == 0 and len(got.clocks) == 0 and len(got.covered) == 0)
    var ws = _load()
    ws.working_set_bytes = UInt64.MAX
    var err = _fault(ws).value()
    var text = String(err)
    assert_true(text.byte_length() < 100)
    assert_false("aaaa" in text)
    assert_equal(text, "heartbeat.load.working_set_bytes is outside its range")


def _worst_id(i: UInt64) -> String:
    return String(UInt64.MAX - i) + "-" + String(UInt64.MAX)


def test_a_load_at_every_cap_serialises_within_max_load_bytes() raises:
    """A load with every list at its cap, every id the longest form and every
    number at its digit maximum passes `vet` untouched and serialises within
    `MAX_LOAD_BYTES`."""
    var l = NodeLoad(UInt64.MAX, UInt64.MAX, UInt64.MAX, MAX_MEMORY_BYTES)
    l.host_cpu_usec = UInt64.MAX
    l.active_file_bytes = MAX_MEMORY_BYTES
    l.actions_cpu_limited = True
    for i in range(MAX_LOAD_LEASES):
        l.covered.append(_worst_id(UInt64(i)))
        l.clocks.append(LeaseClock(_worst_id(UInt64(i)), UInt64.MAX))
    for i in range(MAX_LOAD_MINUTES):
        l.minutes.append(_minute(_worst_id(UInt64(i)), TAIL_MINUTE, UInt32.MAX, UInt32.MAX, MAX_MEMORY_BYTES))
    for _ in range(MAX_LOAD_SECONDS):
        l.second_cpu_millis.append(UInt32.MAX)
        l.second_cpu_pressure_some_permille.append(1000)
    var before = l.encode()
    l.vet()
    assert_equal(l.encode(), before)
    assert_equal(l.dropped.total(), 0)
    assert_true(l.encode().byte_length() <= MAX_LOAD_BYTES)


def test_cap_table_is_the_documented_one() raises:
    """The caps are the documented ones, and the longest lease id is the
    `u64::MAX-u64::MAX` form."""
    assert_equal(MAX_LOAD_LEASES, 96)
    assert_equal(MAX_LOAD_MINUTES, 64)
    assert_equal(MAX_LOAD_SECONDS, 16)
    assert_equal(TAIL_MINUTE, 63)
    assert_equal(MAX_LEASE_REF_LEN, 41)
    assert_equal(HEARTBEAT_BODY_BUDGET, 65_536)
    assert_equal(MAX_LEASE_REF_LEN, _worst_id(0).byte_length())


def main() raises:
    test_an_honest_load_passes_vet_untouched()
    test_scalar_bounds()
    test_minute_record_bounds()
    test_clock_and_covered_bounds()
    test_duplicates_are_dropped_by_the_right_key()
    test_vet_cuts_lists_to_their_caps()
    test_vet_is_idempotent()
    test_vet_holds_pressure_to_a_thousand_and_each_list_to_its_cap()
    test_vet_errors_never_echo_input()
    test_a_load_at_every_cap_serialises_within_max_load_bytes()
    test_cap_table_is_the_documented_one()
    print("test_load_vet: PASS")
