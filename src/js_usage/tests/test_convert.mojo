# =============================================================================
# test_convert.mojo: the conversions between a reading and the scheduler's types.
#
# The port of the tests of crates/js-usage/src/convert.rs:
# a_fit_becomes_the_curve_with_its_points_and_runs,
# a_reading_becomes_the_node_load_field_for_field,
# a_node_load_becomes_the_reading_field_for_field,
# a_reading_survives_the_node_load_and_back_at_the_extremes,
# the_fields_a_reading_does_not_carry_are_dropped and
# a_minute_index_beyond_u16_refuses_the_reading.
#
# Catches: points reordered or cut, the run count lost, a fit over the limit
# truncated instead of refused; a field of the reading dropped or swapped for
# another of the same type; the lease records not converted; the order of leases,
# clocks or minutes changed; a minute index wrapped into 16 bits; telemetry
# fields a reading cannot carry changing the reading.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import LeaseId
from js_types.sched import LeaseId as SchedLeaseId
from js_types.sched.usage import (
    Curve,
    CurveTooLong,
    LeaseClock,
    LeaseMinute,
    MinutePoint,
    NodeLoad,
)
from js_usage import (
    ClockIn,
    Fit,
    LoadIn,
    MinuteIn,
    MinuteTooLarge,
    clock_in_of,
    curve_of,
    input_lease,
    lease_clock_of,
    lease_minute_of,
    load_in_of,
    minute_in_of,
    node_load_of,
    sched_lease,
)


def _p(c: UInt32, w: UInt64) -> MinutePoint:
    return MinutePoint(cores_milli=c, working_set_bytes=w)


def _lease(term: UInt64, seq: UInt64) raises -> LeaseId:
    return LeaseId.new(term, seq)


def _sched(term: UInt64, seq: UInt64) raises -> SchedLeaseId:
    return SchedLeaseId.from_root(LeaseId.new(term, seq))


def _full_load() raises -> LoadIn:
    var covered = List[LeaseId]()
    covered.append(_lease(1, 2))
    covered.append(_lease(3, 4))
    var minutes = List[MinuteIn]()
    minutes.append(
        MinuteIn(
            lease=_lease(3, 4),
            minute=7,
            mean_cores_milli=100,
            peak_window_milli=200,
            working_set_max_bytes=300,
        )
    )
    minutes.append(
        MinuteIn(
            lease=_lease(5, 6),
            minute=63,
            mean_cores_milli=400,
            peak_window_milli=500,
            working_set_max_bytes=600,
        )
    )
    var clocks = List[ClockIn]()
    clocks.append(ClockIn(lease=_lease(1, 2), started_mono_usec=55))
    clocks.append(ClockIn(lease=_lease(7, 8), started_mono_usec=66))
    return LoadIn(
        seq=11,
        mono_usec=22,
        cpu_usage_usec=33,
        working_set_bytes=44,
        actions_cpu_limited=True,
        covered=covered^,
        minutes=minutes^,
        clocks=clocks^,
    )


def _fit(cores_learned: Bool) -> Fit:
    var points = List[MinutePoint]()
    points.append(_p(1, 2))
    points.append(_p(3, 4))
    return Fit(
        points=points^, cores_learned=cores_learned, runs=7, wall_minutes_p90=2
    )


def _same_points(got: List[MinutePoint], *want: Int) -> Bool:
    """Whether `got` is the points of `want`, two numbers to a point."""
    if len(got) * 2 != len(want):
        return False
    for i in range(len(got)):
        if got[i].cores_milli != UInt32(want[2 * i]):
            return False
        if got[i].working_set_bytes != UInt64(want[2 * i + 1]):
            return False
    return True


def test_a_fit_becomes_the_curve_with_its_points_and_runs() raises:  # (ported)
    var curve = curve_of(_fit(True))
    assert_true(_same_points(curve.points(), 1, 2, 3, 4))
    assert_equal(curve.runs(), UInt16(7))
    assert_true(curve.cores_known())

    var memory = curve_of(_fit(False))
    assert_false(memory.cores_known(), "a fit without cores says so")
    assert_true(_same_points(memory.points(), 1, 2, 3, 4))

    var long = _fit(True)
    long.points = List[MinutePoint]()
    for _ in range(65):
        long.points.append(MinutePoint.default())
    var refused = False
    try:
        _ = curve_of(long)
    except e:
        refused = True
        assert_true(e == CurveTooLong(len=65))
    assert_true(refused, "a fit over the limit is refused")


def test_a_reading_becomes_the_node_load_field_for_field() raises:  # (ported)
    var covered = List[LeaseId]()
    covered.append(_lease(1, 2))
    covered.append(_lease(3, 4))
    var minutes = List[MinuteIn]()
    minutes.append(
        MinuteIn(
            lease=_lease(3, 4),
            minute=7,
            mean_cores_milli=100,
            peak_window_milli=200,
            working_set_max_bytes=300,
        )
    )
    var clocks = List[ClockIn]()
    clocks.append(ClockIn(lease=_lease(1, 2), started_mono_usec=55))
    var n = node_load_of(
        LoadIn(
            seq=11,
            mono_usec=22,
            cpu_usage_usec=33,
            working_set_bytes=44,
            actions_cpu_limited=True,
            covered=covered^,
            minutes=minutes^,
            clocks=clocks^,
        )
    )
    assert_equal(n.seq, UInt64(11))
    assert_equal(n.mono_usec, UInt64(22))
    assert_equal(n.cpu_usage_usec, UInt64(33))
    assert_equal(n.memory_working_set_bytes, UInt64(44))
    assert_true(n.actions_cpu_limited)
    assert_equal(len(n.covered), 2)
    assert_true(n.covered[0] == _sched(1, 2))
    assert_true(n.covered[1] == _sched(3, 4))
    assert_equal(len(n.minutes), 1)
    assert_true(
        n.minutes[0]
        == LeaseMinute(
            lease=_sched(3, 4),
            minute=7,
            cpu_mean_millis=100,
            cpu_peak_window_millis=200,
            ws_max_bytes=300,
        )
    )
    assert_equal(len(n.lease_clocks), 1)
    assert_true(
        n.lease_clocks[0]
        == LeaseClock(lease=_sched(1, 2), started_mono_usec=55)
    )
    assert_equal(n.memory_active_file_bytes, UInt64(0))
    assert_equal(n.cpu_throttled_usec, UInt64(0))
    assert_equal(n.cpu_pressure_some_total_usec, UInt64(0))
    assert_equal(n.host_swap_used_bytes, UInt64(0))
    assert_false(Bool(n.jobs_memory_bytes))
    assert_false(Bool(n.nonjob_memory_bytes))


def test_a_node_load_becomes_the_reading_field_for_field() raises:  # (ported)
    var node = node_load_of(_full_load())
    node.memory_active_file_bytes = 77
    node.cpu_throttled_usec = 88
    node.cpu_pressure_some_total_usec = 99
    var back = load_in_of(node)
    assert_true(back == _full_load())
    assert_equal(back.minutes[1].minute, UInt16(63))
    assert_equal(back.clocks[1].started_mono_usec, UInt64(66))


def _extreme_load() raises -> LoadIn:
    var covered = List[LeaseId]()
    covered.append(_lease(UInt64.MAX, UInt64.MAX))
    covered.append(_lease(0, 0))
    var minutes = List[MinuteIn]()
    minutes.append(
        MinuteIn(
            lease=_lease(UInt64.MAX, 0),
            minute=UInt16.MAX,
            mean_cores_milli=UInt32.MAX,
            peak_window_milli=UInt32.MAX,
            working_set_max_bytes=UInt64.MAX,
        )
    )
    var clocks = List[ClockIn]()
    clocks.append(ClockIn(lease=_lease(0, UInt64.MAX), started_mono_usec=UInt64.MAX))
    return LoadIn(
        seq=UInt64.MAX,
        mono_usec=UInt64.MAX,
        cpu_usage_usec=UInt64.MAX,
        working_set_bytes=UInt64.MAX,
        actions_cpu_limited=True,
        covered=covered^,
        minutes=minutes^,
        clocks=clocks^,
    )


def _empty_load() -> LoadIn:
    return LoadIn(
        seq=0,
        mono_usec=0,
        cpu_usage_usec=0,
        working_set_bytes=0,
        actions_cpu_limited=False,
        covered=List[LeaseId](),
        minutes=List[MinuteIn](),
        clocks=List[ClockIn](),
    )


def test_a_reading_survives_the_node_load_and_back_at_the_extremes() raises:  # (ported)
    var loads = List[LoadIn]()
    loads.append(_empty_load())
    loads.append(_extreme_load())
    loads.append(_full_load())
    for i in range(len(loads)):
        var node = node_load_of(loads[i])
        assert_true(load_in_of(node) == loads[i])
        # And the other direction, for a node load with the telemetry fields at 0.
        assert_true(node_load_of(load_in_of(node)) == node)


def test_the_fields_a_reading_does_not_carry_are_dropped() raises:  # (ported)
    var node = node_load_of(_full_load())
    node.memory_active_file_bytes = 7
    node.cpu_throttled_usec = 8
    node.cpu_pressure_some_total_usec = 9
    var again = node_load_of(load_in_of(node))
    assert_equal(again.memory_active_file_bytes, UInt64(0))
    assert_equal(again.cpu_throttled_usec, UInt64(0))
    assert_equal(again.cpu_pressure_some_total_usec, UInt64(0))
    assert_true(again != node)


def test_a_minute_index_beyond_u16_refuses_the_reading() raises:  # (ported)
    var node = node_load_of(_full_load())
    var over = UInt32(UInt16.MAX) + 1
    node.minutes[1].minute = over
    var refused = False
    try:
        _ = load_in_of(node)
    except e:
        refused = True
        assert_equal(e.minute, over)
    assert_true(refused)
    node.minutes[1].minute = UInt32(UInt16.MAX)
    assert_equal(load_in_of(node).minutes[1].minute, UInt16.MAX)
    assert_equal(
        String(MinuteTooLarge(minute=UInt32.MAX)),
        "lease minute 4294967295 does not fit a reading's minute index (at"
        " most 65535)",
    )


def test_a_lease_id_survives_the_two_forms() raises:
    """A lease id converts to the scheduler's form and back unchanged, and a lease
    clock and a lease minute convert on their own.

    Catches the term and the sequence swapped on the way."""
    var id = _lease(9, 4)
    var sched = sched_lease(id)
    assert_equal(sched.term, UInt64(9))
    assert_equal(sched.seq, UInt64(4))
    assert_true(input_lease(sched) == id)
    var clock = clock_in_of(lease_clock_of(ClockIn(lease=id, started_mono_usec=3)))
    assert_true(clock == ClockIn(lease=id, started_mono_usec=3))
    var m = MinuteIn(
        lease=id,
        minute=5,
        mean_cores_milli=1,
        peak_window_milli=2,
        working_set_max_bytes=3,
    )
    assert_true(minute_in_of(lease_minute_of(m)) == m)


def main() raises:
    test_a_fit_becomes_the_curve_with_its_points_and_runs()
    test_a_reading_becomes_the_node_load_field_for_field()
    test_a_node_load_becomes_the_reading_field_for_field()
    test_a_reading_survives_the_node_load_and_back_at_the_extremes()
    test_the_fields_a_reading_does_not_carry_are_dropped()
    test_a_minute_index_beyond_u16_refuses_the_reading()
    test_a_lease_id_survives_the_two_forms()
    print("test_convert: PASS")
