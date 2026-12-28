# =============================================================================
# test_sched_usage.mojo: the measured and predicted load of a node
# (`NodeLoad`), the per-minute records of a lease, the learned `Curve` of an
# action key, `RunEnd`, the `CurveSource` and `KeySource` traits with their
# empty implementations, and the fixed FNV-1a `key_hash` of an action key.
#
# The ported cases of every test of the `tests` module of
# crates/js-types/src/sched/usage.rs, followed by tests of the lines they leave
# unrun: the text of a `CurveTooLong`, the text of each `RunEnd`, the equality
# of each record field by field, the defaults, and the edges of the arithmetic.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types.sched.lease import LeaseId
from js_types.sched.work import WorkKey
from js_types.sched.usage import (
    MAX_CURVE_POINTS,
    STALE_WINDOWS,
    Curve,
    CurveSource,
    CurveTooLong,
    KeySource,
    LeaseClock,
    LeaseCost,
    LeaseMinute,
    MinutePoint,
    NoCurves,
    NoKeys,
    NodeLoad,
    RunEnd,
    key_hash,
)


# ---- helpers ---------------------------------------------------------------


def _load(cpu: UInt64, mono: UInt64) -> NodeLoad:
    """A reading with `seq` 1, the given CPU time and clock, and the rest
    default."""
    var n = NodeLoad.default()
    n.seq = 1
    n.cpu_usage_usec = cpu
    n.mono_usec = mono
    return n^


def _later(var n: NodeLoad) -> NodeLoad:
    """The reading one `seq` on."""
    n.seq += 1
    return n^


def _pt(cores_milli: UInt32, working_set_bytes: UInt64) -> MinutePoint:
    return MinutePoint(
        cores_milli=cores_milli, working_set_bytes=working_set_bytes
    )


def _curve(var points: List[MinutePoint]) raises -> Curve:
    """A curve of `points` fitted from 5 runs."""
    return Curve.new(points^, 5)


def _points(count: Int) -> List[MinutePoint]:
    """`count` default points."""
    var out = List[MinutePoint]()
    for _ in range(count):
        out.append(MinutePoint.default())
    return out^


def _is_u32(found: Optional[UInt32], want: UInt32) -> Bool:
    if found:
        return found.value() == want
    return False


def _key(class_: String, dedup: String) -> WorkKey:
    return WorkKey.new(class_, dedup)


def _too_long(var points: List[MinutePoint], runs: UInt16) -> Optional[CurveTooLong]:
    """The refusal of `Curve.new`; none when it accepted."""
    try:
        _ = Curve.new(points^, runs)
    except e:
        return Optional[CurveTooLong](e.copy())
    return Optional[CurveTooLong]()


def _memory_only_too_long(
    var points: List[MinutePoint], runs: UInt16
) -> Optional[CurveTooLong]:
    """The refusal of `Curve.memory_only`; none when it accepted."""
    try:
        _ = Curve.memory_only(points^, runs)
    except e:
        return Optional[CurveTooLong](e.copy())
    return Optional[CurveTooLong]()


def _curve_of[S: CurveSource](source: S, key: WorkKey) -> Optional[Curve]:
    """What a source hands out for `key`, through the trait."""
    return source.curve(key)


def _p90_of[S: CurveSource](source: S, key: WorkKey) -> Optional[UInt32]:
    """The life a source gives for `key`, through the trait."""
    return source.wall_minutes_p90(key)


def _key_of[S: KeySource](source: S, lease: LeaseId) -> Optional[WorkKey]:
    return source.key_of(lease)


def _end_of[S: KeySource](source: S, lease: LeaseId) -> Optional[RunEnd]:
    return source.run_end(lease)


def _is_end(found: Optional[RunEnd], want: RunEnd) -> Bool:
    if found:
        return found.value() == want
    return False


# ---- NodeLoad: busy cores --------------------------------------------------


def test_a_memory_only_curve_says_its_cores_are_unknown() raises:
    var points = List[MinutePoint]()
    points.append(_pt(0, 5))
    points.append(_pt(0, 6))
    var full = Curve.new(points.copy(), 4)
    var mem = Curve.memory_only(points.copy(), 4)
    assert_true(full.cores_known())
    assert_false(mem.cores_known())
    assert_true(mem.points() == points)
    assert_equal(mem.runs(), UInt16(4))
    assert_true(full != mem)
    assert_true(Bool(_memory_only_too_long(_points(MAX_CURVE_POINTS + 1), 4)))


def test_a_normal_window_gives_millicores() raises:
    # 15 cpu-seconds in 10 seconds is 1.5 cores.
    var a = _load(1_000_000, 5_000_000)
    var b = _load(16_000_000, 15_000_000)
    assert_true(_is_u32(_later(b^).busy_millicores_since(a), 1500))
    # Rounds down.
    assert_true(
        _is_u32(_later(_load(1, 3)).busy_millicores_since(_load(0, 0)), 333)
    )


def _pressed(cpu: UInt64, mono: UInt64, pressure: UInt64) -> NodeLoad:
    var n = _load(cpu, mono)
    n.cpu_pressure_some_total_usec = pressure
    return n^


def _busy(pressure: UInt64) -> NodeLoad:
    """The later reading of the demand tests: 87 cores busy over 10 seconds."""
    return _later(_pressed(870_000_000, 20_000_000, pressure))


def _demand(now: NodeLoad, earlier: NodeLoad) raises -> UInt32:
    """The demand of the window from `earlier` to `now`, with the busy cores
    that pair gives."""
    var busy = now.busy_millicores_since(earlier)
    assert_true(Bool(busy))
    return now.demand_millicores_since(earlier, busy.value())


def test_the_demand_is_the_busy_cores_and_the_share_that_waited() raises:
    # 87 cores busy with a task waiting all the window is 174 cores, more than
    # an 88-core host has; half the window is 130.5; none is 87.
    var a = _pressed(0, 10_000_000, 1_000)
    assert_true(_is_u32(_busy(1_000).busy_millicores_since(a), 87_000))
    assert_equal(_demand(_busy(1_000), a), UInt32(87_000))
    assert_equal(_demand(_busy(5_001_000), a), UInt32(130_500))
    assert_equal(_demand(_busy(10_001_000), a), UInt32(174_000))
    # Rounds down: 3,333,333 of 10,000,000 us waited is 28,999.99 m; 1 m busy
    # adds 0.
    assert_equal(_demand(_busy(3_334_333), a), UInt32(115_999))
    assert_equal(
        _demand(_later(_pressed(10_000, 20_000_000, 10_000_000)), a),
        UInt32(1),
    )


def test_a_pressure_not_measured_or_going_back_adds_nothing() raises:
    var a = _pressed(0, 10_000_000, 1_000)
    assert_equal(_demand(_busy(99_000_000), a), UInt32(174_000))
    assert_equal(_demand(_busy(0), a), UInt32(87_000))
    assert_equal(_demand(_busy(999), a), UInt32(87_000))
    var unmeasured = _pressed(0, 10_000_000, 0)
    assert_equal(_demand(_busy(9_000_000_000), unmeasured), UInt32(87_000))
    var most = _later(_pressed(UInt64.MAX, 10_000_001, UInt64.MAX))
    assert_equal(_demand(most, a), UInt32.MAX)
    # An empty window adds nothing.
    assert_equal(a.demand_millicores_since(a, 5), UInt32(5))


def test_a_counter_going_backwards_or_an_empty_window_is_none() raises:
    var a = _load(10_000, 10_000)
    assert_false(Bool(_later(_load(9_999, 20_000)).busy_millicores_since(a)))
    assert_false(Bool(_later(_load(20_000, 9_999)).busy_millicores_since(a)))
    assert_false(Bool(_later(_load(20_000, 10_000)).busy_millicores_since(a)))
    assert_false(Bool(_later(a.copy()).busy_millicores_since(a)))


def test_no_cpu_in_a_window_is_zero_cores() raises:
    assert_true(
        _is_u32(_later(_load(7, 20)).busy_millicores_since(_load(7, 10)), 0)
    )


def test_u64_edges_do_not_overflow_and_saturate() raises:
    var zero = _load(0, 0)
    assert_true(
        _is_u32(
            _later(_load(UInt64.MAX, UInt64.MAX)).busy_millicores_since(zero),
            1000,
        )
    )
    assert_true(
        _is_u32(
            _later(_load(UInt64.MAX, 1)).busy_millicores_since(zero),
            UInt32.MAX,
        )
    )
    assert_true(
        _is_u32(
            _later(_load(UInt64.MAX, UInt64.MAX)).busy_millicores_since(
                _load(UInt64.MAX - 1, UInt64.MAX - 1)
            ),
            1000,
        )
    )


def test_a_reading_whose_seq_does_not_increase_is_none() raises:
    var a = _load(0, 0)
    var b = _load(1_000, 1_000)
    assert_false(Bool(b.busy_millicores_since(a)))
    var older = b.copy()
    older.seq = 0
    assert_false(Bool(older.busy_millicores_since(a)))
    var next = b.copy()
    next.seq = 2
    assert_true(_is_u32(next.busy_millicores_since(a), 1000))


# ---- NodeLoad: admission working set and staleness -------------------------


def _with_file(working_set: UInt64, active_file: UInt64) -> NodeLoad:
    var n = NodeLoad.default()
    n.memory_working_set_bytes = working_set
    n.memory_active_file_bytes = active_file
    return n^


def test_active_file_up_to_its_share_is_counted_in_full() raises:
    # Share is 25% of 1000 = 250.
    assert_equal(_with_file(800, 0).admission_working_set(1000, 250), UInt64(800))
    assert_equal(
        _with_file(800, 249).admission_working_set(1000, 250), UInt64(800)
    )
    assert_equal(
        _with_file(800, 250).admission_working_set(1000, 250), UInt64(800)
    )


def test_active_file_beyond_its_share_is_taken_off() raises:
    assert_equal(
        _with_file(800, 251).admission_working_set(1000, 250), UInt64(799)
    )
    assert_equal(
        _with_file(800, 600).admission_working_set(1000, 250), UInt64(450)
    )
    # A zero share removes all of it; a zero capacity too.
    assert_equal(
        _with_file(800, 600).admission_working_set(1000, 0), UInt64(200)
    )
    assert_equal(
        _with_file(800, 600).admission_working_set(0, 250), UInt64(200)
    )


def test_the_admission_working_set_saturates() raises:
    # The excess is larger than the working set.
    assert_equal(
        _with_file(100, 900).admission_working_set(1000, 250), UInt64(0)
    )
    # Extremes do not overflow.
    assert_equal(
        _with_file(UInt64.MAX, UInt64.MAX).admission_working_set(
            UInt64.MAX, 1000
        ),
        UInt64.MAX,
    )
    assert_equal(
        _with_file(UInt64.MAX, UInt64.MAX).admission_working_set(0, 0),
        UInt64(0),
    )
    assert_equal(
        _with_file(UInt64.MAX, UInt64.MAX).admission_working_set(
            UInt64.MAX, UInt32.MAX
        ),
        UInt64.MAX,
    )


def test_stale_after_three_windows_not_at_three() raises:
    var r = _load(0, 1_000)
    assert_false(r.is_stale(100, 1_000))
    assert_false(r.is_stale(100, 1_300))
    assert_true(r.is_stale(100, 1_301))
    assert_false(r.is_stale(100, 500))
    assert_false(r.is_stale(UInt64.MAX, UInt64.MAX))
    assert_false(r.is_stale(0, 1_000))
    assert_true(r.is_stale(0, 1_001))


# ---- Curve -----------------------------------------------------------------


def test_a_curve_longer_than_the_bound_is_refused() raises:
    var full = Curve.new(_points(MAX_CURVE_POINTS), 1)
    assert_equal(len(full.points()), MAX_CURVE_POINTS)
    var err = _too_long(_points(MAX_CURVE_POINTS + 1), 1)
    assert_true(Bool(err))
    assert_true(err.value() == CurveTooLong(len=65))
    assert_equal(String(err.value()), "a curve holds at most 64 points, got 65")


def test_at_clamps_past_the_end() raises:
    var c = _curve([_pt(100, 1), _pt(900, 2), _pt(300, 3)])
    assert_equal(c.runs(), UInt16(5))
    assert_true(c.at(0).value() == _pt(100, 1))
    assert_true(c.at(1).value() == _pt(900, 2))
    assert_true(c.at(2).value() == _pt(300, 3))
    assert_true(c.at(3).value() == _pt(300, 3))
    assert_true(c.at(UInt32.MAX).value() == _pt(300, 3))


def test_remaining_max_is_taken_from_the_minute_on() raises:
    var c = _curve([_pt(100, 50), _pt(900, 20), _pt(300, 40), _pt(200, 10)])
    assert_equal(c.remaining_max_cores(0), UInt32(900))
    assert_equal(c.remaining_max_ws(0), UInt64(50))
    assert_equal(c.remaining_max_cores(1), UInt32(900))
    assert_equal(c.remaining_max_ws(1), UInt64(40))
    assert_equal(c.remaining_max_cores(2), UInt32(300))
    assert_equal(c.remaining_max_ws(2), UInt64(40))
    assert_equal(c.remaining_max_cores(3), UInt32(200))
    assert_equal(c.remaining_max_cores(1_000), UInt32(200))
    assert_equal(c.remaining_max_ws(UInt32.MAX), UInt64(10))


def test_an_empty_curve_has_no_point_and_no_demand() raises:
    var c = Curve.new(List[MinutePoint](), 0)
    assert_false(Bool(c.at(0)))
    assert_false(Bool(c.at(UInt32.MAX)))
    assert_equal(c.remaining_max_cores(0), UInt32(0))
    assert_equal(c.remaining_max_ws(7), UInt64(0))


# ---- CurveSource and NoCurves ----------------------------------------------


def test_no_curves_knows_no_key() raises:
    var key = _key("c", "d")
    assert_false(Bool(_curve_of(NoCurves(), key)))
    # No life by default.
    assert_false(Bool(_p90_of(NoCurves(), key)))
    assert_false(Bool(NoCurves().curve(key)))
    assert_false(Bool(NoCurves().wall_minutes_p90(key)))


struct _OneCurve(CurveSource):
    """A source that has a curve for one key only, and keeps the default
    `wall_minutes_p90`."""

    var _curve: Curve
    var _hit: WorkKey

    def __init__(out self, var curve: Curve, var hit: WorkKey):
        self._curve = curve^
        self._hit = hit^

    def curve(self, key: WorkKey) -> Optional[Curve]:
        if key == self._hit:
            return Optional[Curve](self._curve.copy())
        return Optional[Curve]()


def test_a_source_can_hand_out_a_curve() raises:
    var source = _OneCurve(_curve([_pt(1, 1)]), _key("hit", ""))
    assert_true(Bool(_curve_of(source, _key("hit", ""))))
    assert_false(Bool(_curve_of(source, _key("miss", ""))))
    # A source that does not know the life keeps the default.
    assert_false(Bool(_p90_of(source, _key("hit", ""))))


def test_a_handed_out_curve_is_the_curve_of_the_source() raises:
    var source = _OneCurve(_curve([_pt(1, 1), _pt(2, 2)]), _key("hit", ""))
    var got = _curve_of(source, _key("hit", ""))
    assert_true(got.value() == _curve([_pt(1, 1), _pt(2, 2)]))


# ---- key_hash --------------------------------------------------------------


def test_a_key_hash_is_fnv_1a_of_class_separator_dedup() raises:
    # Separator only.
    assert_equal(key_hash(_key("", "")), UInt64(0xAF64724C8602EB6E))
    assert_equal(key_hash(_key("a", "")), UInt64(0x089BC907B544C769))
    assert_equal(key_hash(_key("class", "dedup")), UInt64(0x1A07E5528C450FB8))
    assert_true(key_hash(_key("ab", "c")) != key_hash(_key("a", "bc")))


def _fnv(class_: String, dedup: String) -> UInt64:
    """FNV-1a, written again here: the bytes of the class, 0xff, the bytes of
    the dedup text."""
    var h = UInt64(0xCBF29CE484222325)
    var prime = UInt64(0x00000100000001B3)
    for b in class_.as_bytes():
        h = (h ^ UInt64(b)) * prime
    h = (h ^ UInt64(0xFF)) * prime
    for b in dedup.as_bytes():
        h = (h ^ UInt64(b)) * prime
    return h


def test_a_key_hash_runs_over_the_utf8_bytes_of_both_texts() raises:
    assert_equal(key_hash(_key("\u00e9", "x")), _fnv("\u00e9", "x"))
    assert_equal(key_hash(_key("x", "\u00e9\u4e2d")), _fnv("x", "\u00e9\u4e2d"))
    assert_equal(
        key_hash(_key("\U0001F600", "\U0001F600")),
        _fnv("\U0001F600", "\U0001F600"),
    )
    assert_equal(key_hash(_key("only class", "")), _fnv("only class", ""))
    assert_equal(key_hash(_key("", "only dedup")), _fnv("", "only dedup"))


def test_a_key_hash_is_the_same_for_equal_keys_and_moves_with_either_text() raises:
    var base = key_hash(_key("class", "dedup"))
    assert_equal(base, key_hash(_key("class", "dedup")))
    assert_true(base != key_hash(_key("class", "dedup2")))
    assert_true(base != key_hash(_key("class2", "dedup")))
    assert_true(base != key_hash(_key("dedup", "class")))


# ---- LeaseCost and the records ---------------------------------------------


def _cost() -> LeaseCost:
    return LeaseCost(
        cpu_millis=1,
        memory_bytes=2,
        limit_bytes=3,
        cold=False,
        retry=False,
        key_hash=4,
    )


def test_a_lease_cost_compares_by_every_field() raises:
    var c = _cost()
    assert_true(c == _cost())
    var cpu = _cost()
    cpu.cpu_millis = 9
    assert_true(c != cpu)
    var memory = _cost()
    memory.memory_bytes = 9
    assert_true(c != memory)
    var limit = _cost()
    limit.limit_bytes = 9
    assert_true(c != limit)
    var cold = _cost()
    cold.cold = True
    assert_true(c != cold)
    var retry = _cost()
    retry.retry = True
    assert_true(c != retry)
    var hash = _cost()
    hash.key_hash = 9
    assert_true(c != hash)
    assert_false(LeaseCost.default().retry)
    assert_equal(LeaseCost.default().cpu_millis, UInt64(0))


def test_the_default_lease_cost_is_all_zero() raises:
    var c = LeaseCost.default()
    assert_equal(c.cpu_millis, UInt64(0))
    assert_equal(c.memory_bytes, UInt64(0))
    assert_equal(c.limit_bytes, UInt64(0))
    assert_false(c.cold)
    assert_false(c.retry)
    assert_equal(c.key_hash, UInt64(0))


def test_records_compare_by_value() raises:
    var lease = LeaseId.new(1, 2)
    var m = LeaseMinute(
        lease=lease,
        minute=3,
        cpu_mean_millis=4,
        cpu_peak_window_millis=5,
        ws_max_bytes=6,
    )
    var other = m.copy()
    other.minute = 4
    assert_true(m == m.copy())
    assert_true(m != other)
    var c = LeaseClock(lease=lease, started_mono_usec=9)
    var later = c.copy()
    later.started_mono_usec = 10
    assert_true(c != later)
    assert_true(c == c.copy())


def test_a_lease_minute_compares_by_every_field() raises:
    var m = LeaseMinute(
        lease=LeaseId.new(1, 2),
        minute=3,
        cpu_mean_millis=4,
        cpu_peak_window_millis=5,
        ws_max_bytes=6,
    )
    var lease = m.copy()
    lease.lease = LeaseId.new(1, 3)
    assert_true(m != lease)
    var mean = m.copy()
    mean.cpu_mean_millis = 9
    assert_true(m != mean)
    var peak = m.copy()
    peak.cpu_peak_window_millis = 9
    assert_true(m != peak)
    var ws = m.copy()
    ws.ws_max_bytes = 9
    assert_true(m != ws)


def test_a_lease_clock_compares_by_its_lease() raises:
    var c = LeaseClock(lease=LeaseId.new(1, 2), started_mono_usec=9)
    var other = c.copy()
    other.lease = LeaseId.new(2, 2)
    assert_true(c != other)


def test_a_minute_point_compares_by_both_figures() raises:
    assert_true(_pt(1, 2) == _pt(1, 2))
    assert_true(_pt(1, 2) != _pt(2, 2))
    assert_true(_pt(1, 2) != _pt(1, 3))
    assert_true(MinutePoint.default() == _pt(0, 0))


def test_a_node_load_compares_by_every_field() raises:
    var base = NodeLoad.default()
    assert_true(base == NodeLoad.default())
    var seq = NodeLoad.default()
    seq.seq = 1
    assert_true(base != seq)
    var mono = NodeLoad.default()
    mono.mono_usec = 1
    assert_true(base != mono)
    var cpu = NodeLoad.default()
    cpu.cpu_usage_usec = 1
    assert_true(base != cpu)
    var ws = NodeLoad.default()
    ws.memory_working_set_bytes = 1
    assert_true(base != ws)
    var active = NodeLoad.default()
    active.memory_active_file_bytes = 1
    assert_true(base != active)
    var swap = NodeLoad.default()
    swap.host_swap_used_bytes = 1
    assert_true(base != swap)
    var jobs = NodeLoad.default()
    jobs.jobs_memory_bytes = Optional[UInt64](0)
    assert_true(base != jobs)
    var nonjob = NodeLoad.default()
    nonjob.nonjob_memory_bytes = Optional[UInt64](0)
    assert_true(base != nonjob)
    var covered = NodeLoad.default()
    covered.covered.append(LeaseId.new(1, 1))
    assert_true(base != covered)
    var limited = NodeLoad.default()
    limited.actions_cpu_limited = True
    assert_true(base != limited)
    var throttled = NodeLoad.default()
    throttled.cpu_throttled_usec = 1
    assert_true(base != throttled)
    var pressure = NodeLoad.default()
    pressure.cpu_pressure_some_total_usec = 1
    assert_true(base != pressure)
    var clocks = NodeLoad.default()
    clocks.lease_clocks.append(
        LeaseClock(lease=LeaseId.new(1, 1), started_mono_usec=1)
    )
    assert_true(base != clocks)
    var minutes = NodeLoad.default()
    minutes.minutes.append(
        LeaseMinute(
            lease=LeaseId.new(1, 1),
            minute=0,
            cpu_mean_millis=0,
            cpu_peak_window_millis=0,
            ws_max_bytes=0,
        )
    )
    assert_true(base != minutes)


def test_a_node_load_equal_in_every_field_is_equal() raises:
    var a = NodeLoad.default()
    a.seq = 4
    a.jobs_memory_bytes = Optional[UInt64](7)
    a.covered.append(LeaseId.new(1, 1))
    a.lease_clocks.append(
        LeaseClock(lease=LeaseId.new(1, 1), started_mono_usec=5)
    )
    assert_true(a == a.copy())
    var b = a.copy()
    b.jobs_memory_bytes = Optional[UInt64](8)
    assert_true(a != b)


def test_the_default_node_load_is_empty() raises:
    var n = NodeLoad.default()
    assert_equal(n.seq, UInt64(0))
    assert_equal(n.mono_usec, UInt64(0))
    assert_equal(n.cpu_usage_usec, UInt64(0))
    assert_equal(n.memory_working_set_bytes, UInt64(0))
    assert_equal(n.memory_active_file_bytes, UInt64(0))
    assert_equal(n.host_swap_used_bytes, UInt64(0))
    assert_false(Bool(n.jobs_memory_bytes))
    assert_false(Bool(n.nonjob_memory_bytes))
    assert_equal(len(n.covered), 0)
    assert_false(n.actions_cpu_limited)
    assert_equal(n.cpu_throttled_usec, UInt64(0))
    assert_equal(n.cpu_pressure_some_total_usec, UInt64(0))
    assert_equal(len(n.lease_clocks), 0)
    assert_equal(len(n.minutes), 0)


def test_the_constants_are_three_windows_and_sixty_four_points() raises:
    assert_equal(STALE_WINDOWS, UInt64(3))
    assert_equal(MAX_CURVE_POINTS, 64)


# ---- Curve: boundaries and refusals ----------------------------------------


def test_a_curve_of_the_bound_is_accepted_and_one_more_is_refused_for_both_builders() raises:
    assert_false(Bool(_too_long(_points(MAX_CURVE_POINTS), 1)))
    assert_false(Bool(_memory_only_too_long(_points(MAX_CURVE_POINTS), 1)))
    assert_false(Bool(_too_long(List[MinutePoint](), 1)))
    var plain = _too_long(_points(MAX_CURVE_POINTS + 1), 1)
    var only = _memory_only_too_long(_points(MAX_CURVE_POINTS + 1), 1)
    assert_true(Bool(plain))
    assert_true(Bool(only))
    assert_true(plain.value() == only.value())
    assert_equal(plain.value().len, 65)


def test_a_curve_too_long_says_how_many_points_it_got() raises:
    assert_equal(
        String(CurveTooLong(len=65)),
        "a curve holds at most 64 points, got 65",
    )
    assert_equal(
        String(CurveTooLong(len=1000)),
        "a curve holds at most 64 points, got 1000",
    )
    assert_equal(
        String(CurveTooLong(len=0)), "a curve holds at most 64 points, got 0"
    )
    assert_true(CurveTooLong(len=65) == CurveTooLong(len=65))
    assert_true(CurveTooLong(len=65) != CurveTooLong(len=66))


def test_a_curve_keeps_its_runs_to_the_largest_count() raises:
    var c = Curve.new(_points(1), UInt16.MAX)
    assert_equal(c.runs(), UInt16.MAX)
    assert_true(c.cores_known())
    var m = Curve.memory_only(_points(1), 0)
    assert_equal(m.runs(), UInt16(0))
    assert_false(m.cores_known())


def test_curves_differ_by_points_or_runs() raises:
    var a = _curve([_pt(1, 1)])
    assert_true(a == _curve([_pt(1, 1)]))
    assert_true(a != _curve([_pt(1, 2)]))
    assert_true(a != Curve.new([_pt(1, 1)], 6))
    assert_true(a != _curve([_pt(1, 1), _pt(1, 1)]))


def test_a_one_point_curve_stands_for_every_minute() raises:
    var c = _curve([_pt(7, 70)])
    assert_true(c.at(0).value() == _pt(7, 70))
    assert_true(c.at(1).value() == _pt(7, 70))
    assert_true(c.at(UInt32.MAX).value() == _pt(7, 70))
    assert_equal(c.remaining_max_cores(5), UInt32(7))
    assert_equal(c.remaining_max_ws(5), UInt64(70))


def test_a_memory_only_curve_answers_like_a_plain_one() raises:
    var points: List[MinutePoint] = [_pt(100, 50), _pt(900, 20), _pt(300, 40)]
    var plain = Curve.new(points.copy(), 3)
    var only = Curve.memory_only(points.copy(), 3)
    assert_true(only.at(1).value() == plain.at(1).value())
    assert_equal(only.remaining_max_ws(1), plain.remaining_max_ws(1))
    assert_equal(only.remaining_max_cores(1), plain.remaining_max_cores(1))


# ---- RunEnd ----------------------------------------------------------------


def test_only_a_clean_run_enters_cpu_and_a_clean_or_limit_kill_enters_memory() raises:
    var ends = [
        RunEnd.Clean,
        RunEnd.KilledAtLimit,
        RunEnd.Cancelled,
        RunEnd.Requeued,
        RunEnd.BackstopKilled,
    ]
    var cpu = [True, False, False, False, False]
    var memory = [True, True, False, False, False]
    for i in range(len(ends)):
        assert_equal(ends[i].enters_cpu(), cpu[i], String(ends[i]))
        assert_equal(ends[i].enters_memory(), memory[i], String(ends[i]))


def test_a_run_end_writes_its_variant_name() raises:
    assert_equal(String(RunEnd.Clean), "Clean")
    assert_equal(String(RunEnd.KilledAtLimit), "KilledAtLimit")
    assert_equal(String(RunEnd.Cancelled), "Cancelled")
    assert_equal(String(RunEnd.Requeued), "Requeued")
    assert_equal(String(RunEnd.BackstopKilled), "BackstopKilled")


def test_run_ends_are_equal_only_to_themselves() raises:
    var ends = [
        RunEnd.Clean,
        RunEnd.KilledAtLimit,
        RunEnd.Cancelled,
        RunEnd.Requeued,
        RunEnd.BackstopKilled,
    ]
    for i in range(len(ends)):
        for j in range(len(ends)):
            assert_equal(ends[i] == ends[j], i == j)


# ---- KeySource and NoKeys --------------------------------------------------


def test_no_keys_knows_no_lease() raises:
    var lease = LeaseId.new(1, 1)
    assert_false(Bool(_key_of(NoKeys(), lease)))
    assert_false(Bool(_end_of(NoKeys(), lease)))
    assert_false(Bool(NoKeys().key_of(lease)))
    assert_false(Bool(NoKeys().run_end(lease)))


struct _OneKey(KeySource):
    """A source that knows the lease with `seq` 1 only."""

    def __init__(out self):
        pass

    def key_of(self, lease: LeaseId) -> Optional[WorkKey]:
        if lease.seq == 1:
            return Optional[WorkKey](WorkKey.new(String("c"), String("d")))
        return Optional[WorkKey]()

    def run_end(self, lease: LeaseId) -> Optional[RunEnd]:
        if lease.seq == 1:
            return Optional[RunEnd](RunEnd.Clean)
        return Optional[RunEnd]()


def test_a_key_source_can_answer() raises:
    var source = _OneKey()
    assert_true(Bool(_key_of(source, LeaseId.new(1, 1))))
    assert_true(_is_end(_end_of(source, LeaseId.new(1, 1)), RunEnd.Clean))
    assert_false(Bool(_key_of(source, LeaseId.new(1, 2))))
    assert_false(Bool(_end_of(source, LeaseId.new(1, 2))))


def test_a_key_source_hands_out_the_key_it_knows() raises:
    var source = _OneKey()
    var got = _key_of(source, LeaseId.new(1, 1))
    assert_true(got.value() == _key("c", "d"))


def main() raises:
    test_a_memory_only_curve_says_its_cores_are_unknown()
    test_a_normal_window_gives_millicores()
    test_the_demand_is_the_busy_cores_and_the_share_that_waited()
    test_a_pressure_not_measured_or_going_back_adds_nothing()
    test_a_counter_going_backwards_or_an_empty_window_is_none()
    test_no_cpu_in_a_window_is_zero_cores()
    test_u64_edges_do_not_overflow_and_saturate()
    test_a_reading_whose_seq_does_not_increase_is_none()
    test_active_file_up_to_its_share_is_counted_in_full()
    test_active_file_beyond_its_share_is_taken_off()
    test_the_admission_working_set_saturates()
    test_stale_after_three_windows_not_at_three()
    test_a_curve_longer_than_the_bound_is_refused()
    test_at_clamps_past_the_end()
    test_remaining_max_is_taken_from_the_minute_on()
    test_an_empty_curve_has_no_point_and_no_demand()
    test_no_curves_knows_no_key()
    test_a_source_can_hand_out_a_curve()
    test_a_handed_out_curve_is_the_curve_of_the_source()
    test_a_key_hash_is_fnv_1a_of_class_separator_dedup()
    test_a_key_hash_runs_over_the_utf8_bytes_of_both_texts()
    test_a_key_hash_is_the_same_for_equal_keys_and_moves_with_either_text()
    test_a_lease_cost_compares_by_every_field()
    test_the_default_lease_cost_is_all_zero()
    test_records_compare_by_value()
    test_a_lease_minute_compares_by_every_field()
    test_a_lease_clock_compares_by_its_lease()
    test_a_minute_point_compares_by_both_figures()
    test_a_node_load_compares_by_every_field()
    test_a_node_load_equal_in_every_field_is_equal()
    test_the_default_node_load_is_empty()
    test_the_constants_are_three_windows_and_sixty_four_points()
    test_a_curve_of_the_bound_is_accepted_and_one_more_is_refused_for_both_builders()
    test_a_curve_too_long_says_how_many_points_it_got()
    test_a_curve_keeps_its_runs_to_the_largest_count()
    test_curves_differ_by_points_or_runs()
    test_a_one_point_curve_stands_for_every_minute()
    test_a_memory_only_curve_answers_like_a_plain_one()
    test_only_a_clean_run_enters_cpu_and_a_clean_or_limit_kill_enters_memory()
    test_a_run_end_writes_its_variant_name()
    test_run_ends_are_equal_only_to_themselves()
    test_no_keys_knows_no_lease()
    test_a_key_source_can_answer()
    test_a_key_source_hands_out_the_key_it_knows()
    print("test_sched_usage: PASS")
