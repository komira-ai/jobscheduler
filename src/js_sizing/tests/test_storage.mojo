# =============================================================================
# test_storage.mojo: the stored form of a summary, staleness, and the bounds on
# the map.
#
# The ported tests of crates/js-sizing/src/tests/storage.rs:
# a_summary_round_trips, a_corrupt_row_does_not_decode,
# absurd_counters_and_days_do_not_decode, a_corrupt_row_leaves_the_key_cold,
# a_stale_summary_is_no_estimate, idleness_does_not_expire_a_floor,
# the_keys_whose_last_run_is_the_oldest_are_evicted,
# a_run_of_a_held_key_makes_it_the_last_to_go,
# a_loaded_row_counts_as_last_run_on_the_day_it_was_last_seen,
# the_bytes_counted_are_the_keys_bytes_and_stay_under_the_bounds,
# an_instance_is_held_to_its_quota_in_bytes, a_bound_below_one_key_holds_none,
# an_instance_holds_a_quarter_of_256_mib, a_key_with_a_floor_outlives_eviction,
# a_full_safety_table_refuses_and_counts_never_drops,
# an_instance_cannot_flush_another, an_instance_cannot_fill_the_safety_table,
# a_full_table_refuses_another_instance and a_key_names_its_parts.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    Day,
    Estimate,
    Fallback,
    GIB,
    Hint,
    Instance,
    Key,
    Level,
    Outcome,
    PlatformClass,
    Run,
    Shape,
    Summaries,
    Summary,
    MAX_DAY,
    RAISE_ONLY_DAYS,
    MAX_BYTES,
    MAX_BYTES_PER_INSTANCE,
    MAX_PINNED_BYTES,
    STALE_DAYS,
    SUMMARY_LEN,
    checksum,
    decode_summary,
    encode_summary,
    same_bytes,
)


comptime DAY = Day(100)


def _key(basis: Basis, cfg: Optional[UInt64]) -> Key:
    var hash = Optional[Cfg]()
    if cfg:
        hash = Cfg(cfg.value())
    return Key(Instance("main"), PlatformClass("linux-x86_64"), basis, Shape(7), hash)


def _linux(cfg: UInt64) -> Key:
    return _key(Basis.Cgroup, cfg)


def _success(peak: UInt64) -> Run:
    """A success that used `peak`, booked high enough never to have touched its
    limit."""
    var booked = peak
    if booked < 4 * GIB:
        booked = 4 * GIB
    return Run(Outcome.Success, 2000000, peak, booked, None, 0, 0, 0, None, None, False)


def _kill(booked: UInt64, used: UInt64, raised: Optional[UInt64]) -> Run:
    """An own-limit kill of an attempt booked at `booked` that had used
    `used`."""
    var run = _success(0)
    run.outcome = Outcome.OwnLimitKill
    run.peak_memory_bytes = used
    run.booked_memory_bytes = booked
    run.raised_memory_bytes = raised
    return run^


def _heavy_kill() -> Run:
    """The kill that sets a 16 GiB floor (booked 4 GiB, ladder retries at 16
    GiB)."""
    return _kill(4 * GIB, 6 * GIB + GIB // 2, 16 * GIB)


def _busy(par: UInt64, pressure: Optional[UInt16]) -> Run:
    """A success of 1 GiB that used `par` millicores on average."""
    var run = _success(GIB)
    run.cpu_usage_us = par * 2000
    run.node_cpu_pressure_permille = pressure
    return run^


def _feed_on(mut s: Summaries, key: Key, run: Run, times: Int, day: Day):
    for _ in range(times):
        _ = s.observe(key, run, day, Bounds.default())


def _feed(mut s: Summaries, key: Key, run: Run, times: Int):
    _feed_on(s, key, run, times, DAY)


struct _Answer(Copyable, Movable):
    """What `Summaries.estimate` answered: an estimate, or the fallback it
    raised."""

    var ok: Bool
    var fallback: Fallback
    var est: Estimate

    def __init__(out self, ok: Bool, fallback: Fallback, est: Estimate):
        self.ok = ok
        self.fallback = fallback
        self.est = est


def _ask(s: Summaries, key: Key, day: Day, bounds: Bounds, hint: Hint) -> _Answer:
    try:
        return _Answer(True, Fallback.Missing, s.estimate(key, day, bounds, hint))
    except e:
        return _Answer(False, e, Estimate(0, 0, Level.L1, 0))


def _estimate(s: Summaries, key: Key) -> _Answer:
    return _ask(s, key, DAY, Bounds.default(), Hint())


def _expect(answer: _Answer, fallback: Fallback) raises:
    """The answer is the fallback `fallback`."""
    assert_false(answer.ok)
    assert_equal(answer.fallback, fallback)


def _floor(s: Summaries, key: Key) -> UInt64:
    return s.key_floor(key, Bounds.default())


def _summary(s: Summaries, key: Key) raises -> Summary:
    var held = s.get(key)
    assert_true(Bool(held))
    return held.value().copy()


struct Rng(Movable):
    """A small deterministic generator (xorshift64): the tests are repeatable
    and the package itself stays free of randomness."""

    var state: UInt64

    def __init__(out self, seed: UInt64):
        self.state = seed

    def next(mut self) -> UInt64:
        self.state ^= self.state << 13
        self.state ^= self.state >> 7
        self.state ^= self.state << 17
        return self.state

    def below(mut self, n: UInt64) -> UInt64:
        return self.next() % n


def _same_answer(a: _Answer, b: _Answer) -> Bool:
    if a.ok != b.ok:
        return False
    if a.ok:
        return a.est == b.est
    return a.fallback == b.fallback


def _lived_in() raises -> Summary:
    var s = Summaries()
    var k = _linux(1)
    var rng = Rng(7)
    for i in range(700):
        var run: Run
        if rng.below(50) == 0:
            run = _heavy_kill()
        else:
            var peak = Optional[UInt32]()
            if rng.below(2) == 0:
                peak = UInt32(rng.below(40000))
            run = _busy(rng.below(6000) + 1, UInt16(0))
            run.cpu_peak_millis = peak
        _ = s.observe(k, run, Day(DAY.value + UInt32(i // 40)), Bounds.default())
    return _summary(s, k)


def _le(value: UInt64, width: Int) -> List[UInt8]:
    """`value` as `width` little-endian bytes."""
    var out = List[UInt8]()
    for i in range(width):
        out.append(UInt8((value >> UInt64(8 * i)) & 0xFF))
    return out^


def _reseal(bytes: List[UInt8]) -> List[UInt8]:
    """`bytes` with the checksum of their first `SUMMARY_LEN - 8` bytes."""
    var out = bytes.copy()
    var sum = checksum(bytes, SUMMARY_LEN - 8)
    for i in range(8):
        out[SUMMARY_LEN - 8 + i] = UInt8((sum >> UInt64(8 * i)) & 0xFF)
    return out^


def _with(bytes: List[UInt8], at: Int, value: List[UInt8]) -> List[UInt8]:
    """`bytes` with `value` written at `at`, and the checksum made good."""
    var out = bytes.copy()
    for i in range(len(value)):
        out[at + i] = value[i]
    return _reseal(out)


def _head(bytes: List[UInt8], length: Int) -> List[UInt8]:
    """The first `length` bytes of `bytes`."""
    var out = List[UInt8]()
    for i in range(length):
        out.append(bytes[i])
    return out^


def _decodes(bytes: List[UInt8]) -> Bool:
    return Bool(decode_summary(bytes))


def test_a_summary_round_trips() raises:
    var summary = _lived_in()
    assert_true(summary.oom_floor() > 0 and summary.samples() == 700)
    var bytes = encode_summary(summary)
    assert_equal(len(bytes), SUMMARY_LEN)
    assert_true(same_bytes(bytes, encode_summary(summary)))
    var decoded = decode_summary(bytes)
    assert_true(Bool(decoded))
    assert_true(decoded.value() == summary)
    var fresh = Summary(Basis.MacFootprint, Day(3))
    var again = decode_summary(encode_summary(fresh))
    assert_true(Bool(again))
    assert_true(again.value() == fresh)


def test_a_corrupt_row_does_not_decode() raises:
    var bytes = encode_summary(_lived_in())
    assert_false(_decodes(List[UInt8]()))
    assert_false(_decodes(_head(bytes, SUMMARY_LEN - 1)))
    var longer = bytes.copy()
    longer.append(0)
    assert_false(_decodes(longer))
    for at in range(SUMMARY_LEN):
        var flipped = bytes.copy()
        flipped[at] ^= 0x01
        assert_false(_decodes(flipped))
    # Damage that keeps the checksum valid is caught by the field checks.
    # The version.
    assert_false(_decodes(_with(bytes, 0, _le(4, 1))))
    # Version 2 at length 3.
    assert_false(_decodes(_with(bytes, 0, _le(2, 1))))
    # The basis.
    assert_false(_decodes(_with(bytes, 1, _le(3, 1))))
    assert_false(_decodes(_with(bytes, 1, _le(0, 1))))
    var n = UInt64(0)
    for i in range(8):
        n |= UInt64(bytes[2 + i]) << UInt64(8 * i)
    # Anchor and kill after n.
    assert_false(_decodes(_with(bytes, 2, _le(0, 8))))
    # Anchor after n.
    assert_false(_decodes(_with(bytes, 30, _le(n + 1, 8))))
    # Kill after n.
    assert_false(_decodes(_with(bytes, 42, _le(n + 1, 8))))


def test_absurd_counters_and_days_do_not_decode() raises:
    var bytes = encode_summary(_lived_in())
    var huge = _le(UInt64(18446744073709551615), 8)
    # n_total.
    assert_false(_decodes(_with(bytes, 2, huge)))
    # cpu_n.
    assert_false(_decodes(_with(bytes, 10, huge)))
    var day = _le(UInt64(MAX_DAY + 1), 4)
    # last_seen.
    assert_false(_decodes(_with(bytes, 18, day)))
    # floor_day.
    assert_false(_decodes(_with(bytes, 38, day)))
    assert_false(_decodes(_with(bytes, 50, _le(UInt64(MAX_DAY + RAISE_ONLY_DAYS + 1), 4))))
    var stamp_at = SUMMARY_LEN - 8 - 4 * 32 - 32 - 4 * 32 - 8 * 8 - 4 * 8
    # day_stamp.
    assert_false(_decodes(_with(bytes, stamp_at, day)))
    assert_true(_decodes(_with(bytes, 18, _le(UInt64(MAX_DAY), 4))))
    # The state a caller cannot push past the bound: far-future days are
    # clamped.
    var s = Summaries()
    _ = s.observe(_linux(1), _success(GIB), Day(4294967295), Bounds.default())
    assert_equal(_summary(s, _linux(1)).last_seen(), Day(MAX_DAY))
    assert_true(_decodes(encode_summary(_summary(s, _linux(1)))))


def _insert(mut s: Summaries, k: Key, bytes: List[UInt8]) -> Optional[Fallback]:
    """The fallback `insert_encoded` raised, None when it stored the row."""
    try:
        s.insert_encoded(k, bytes)
    except e:
        return e
    return None


def _refused_as_corrupt(mut s: Summaries, k: Key, bytes: List[UInt8]) -> Bool:
    var result = _insert(s, k, bytes)
    return Bool(result) and result.value() == Fallback.Corrupt


def test_a_corrupt_row_leaves_the_key_cold() raises:
    var original = Summaries()
    var k = _linux(1)
    _ = original.observe(k, _heavy_kill(), DAY, Bounds.default())
    _feed(original, k, _success(GIB), 10)
    var bytes = encode_summary(_summary(original, k.l2()))

    var restored = Summaries()
    var bad = bytes.copy()
    bad[40] ^= 0xFF
    assert_true(_refused_as_corrupt(restored, k.l2(), bad))
    assert_true(restored.is_empty())
    _expect(_estimate(restored, k.l2()), Fallback.Missing)
    var mac = _key(Basis.MacFootprint, None)
    assert_true(_refused_as_corrupt(restored, mac, bytes))
    assert_false(Bool(_insert(restored, k.l2(), bytes)))
    assert_equal(len(restored), 1)
    assert_equal(_floor(restored, k), 16 * GIB)
    assert_true(_same_answer(_estimate(restored, k.l2()), _estimate(original, k.l2())))
    # Restoring over a key already held replaces it, wherever it was held.
    var clean = encode_summary(Summary(Basis.Cgroup, DAY))
    assert_false(Bool(_insert(restored, k.l2(), clean)))
    assert_equal(len(restored), 1)
    assert_equal(_floor(restored, k), UInt64(0))
    assert_false(Bool(_insert(restored, k.l2(), bytes)))
    assert_equal(len(restored), 1)


# ---- staleness and the bounds on the map ------------------------------------


def _at(s: Summaries, k: Key, days: UInt32) -> _Answer:
    return _ask(s, k, Day(DAY.value + days), Bounds.default(), Hint())


def test_a_stale_summary_is_no_estimate() raises:
    var s = Summaries()
    var k = _linux(1)
    var b = Bounds.default()
    _expect(_estimate(s, k), Fallback.Missing)
    _feed(s, k, _success(GIB), 5)
    _ = s.observe(k, _heavy_kill(), DAY, b)
    assert_true(_at(s, k, STALE_DAYS).ok)
    _expect(_at(s, k, STALE_DAYS + 1), Fallback.Stale)
    assert_equal(s.key_floor(k, b), 16 * GIB)
    # A clock that reads before the last sighting is not stale.
    assert_true(_ask(s, k, Day(DAY.value - 5), b, Hint()).ok)
    s.expire(Day(DAY.value + STALE_DAYS))
    assert_equal(len(s), 2)
    # A key with no safety state goes the same way when idle.
    _feed(s, _linux(2), _success(GIB), 5)
    assert_equal(len(s), 3)
    s.expire(Day(DAY.value + STALE_DAYS + 1))
    # Only the keys holding a floor remain.
    assert_equal(len(s), 2)


def test_idleness_does_not_expire_a_floor() raises:
    var s = Summaries()
    var k = _linux(1)
    var b = Bounds.default()
    _feed(s, k, _success(GIB), 10)
    _ = s.observe(k, _heavy_kill(), DAY, b)
    var idle = Day(DAY.value + 400)
    _expect(_ask(s, k, idle, b, Hint()), Fallback.Stale)
    assert_equal(s.key_floor(k, b), 16 * GIB)
    s.expire(idle)
    assert_equal(len(s), 2)
    assert_equal(s.key_floor(k, b), 16 * GIB)
    var kept = _summary(s, k)
    assert_equal(kept.samples(), UInt64(0))
    assert_equal(kept.oom_floor(), 16 * GIB)
    # Stripping is idempotent, and a new run revives the key under its floor.
    s.expire(idle)
    assert_true(_summary(s, k) == kept)
    _ = s.observe(k, _success(GIB), idle, b)
    assert_equal(s.key_floor(k, b), 16 * GIB)
    var revived = _ask(s, k, idle, b, Hint())
    assert_true(revived.ok)
    assert_true(revived.est.memory_bytes >= 16 * GIB)


def _shape_key(instance: String, shape: UInt64) -> Key:
    return Key(Instance(instance), PlatformClass("p"), Basis.Cgroup, Shape(shape), None)


def _room(n: Int, key: Key) -> Int:
    """The bytes `n` keys named like `key` take in a table."""
    return n * Summaries.entry_bytes(key)


def _has(s: Summaries, k: Key) -> Bool:
    return Bool(s.get(k))


def test_the_keys_whose_last_run_is_the_oldest_are_evicted() raises:
    var b = Bounds.default()
    var four = _room(4, _shape_key("main", 0))
    var s = Summaries.with_limits(four, four, four)
    var shapes: List[UInt64] = [5, 6, 7, 8]
    var days: List[UInt32] = [10, 11, 12, 13]
    for i in range(4):
        _ = s.observe(_shape_key("main", shapes[i]), _success(GIB), Day(days[i]), b)
    assert_equal(len(s), 4)
    _ = s.observe(_shape_key("main", 9), _success(GIB), Day(14), b)
    assert_equal(len(s), 4)
    assert_false(_has(s, _shape_key("main", 5)))
    assert_true(_has(s, _shape_key("main", 9)))
    _ = s.observe(_shape_key("main", 1), _success(GIB), Day(1), b)
    assert_true(_has(s, _shape_key("main", 1)))
    assert_false(_has(s, _shape_key("main", 6)))
    var two = _room(2, _shape_key("main", 0))
    var tie = Summaries.with_limits(two, two, two)
    var order: List[UInt64] = [3, 2, 4]
    for i in range(3):
        _ = tie.observe(_shape_key("main", order[i]), _success(GIB), Day(1), b)
    # The key run first goes, not the smallest.
    assert_false(_has(tie, _shape_key("main", 3)))
    assert_true(_has(tie, _shape_key("main", 2)))
    assert_true(_has(tie, _shape_key("main", 4)))
    var cfg_two = _room(2, _linux(1))
    var cfg = Summaries.with_limits(cfg_two, cfg_two, cfg_two)
    _ = cfg.observe(_linux(1), _success(GIB), DAY, b)
    assert_equal(len(cfg), 2)
    _ = cfg.observe(_linux(2), _success(GIB), Day(DAY.value + 1), b)
    assert_equal(len(cfg), 2)
    assert_true(_has(cfg, _linux(2)))
    assert_true(_has(cfg, _linux(2).l2()))
    assert_false(_has(cfg, _linux(1)))


def _held_shapes(s: Summaries, instance: String, lo: UInt64, hi: UInt64) -> List[UInt64]:
    """The shapes from `lo` to `hi` that `instance` holds a summary of."""
    var out = List[UInt64]()
    for shape in range(Int(lo), Int(hi) + 1):
        if _has(s, _shape_key(instance, UInt64(shape))):
            out.append(UInt64(shape))
    return out^


def _is_list(found: List[UInt64], expected: List[UInt64]) -> Bool:
    if len(found) != len(expected):
        return False
    for i in range(len(found)):
        if found[i] != expected[i]:
            return False
    return True


def test_a_run_of_a_held_key_makes_it_the_last_to_go() raises:
    var b = Bounds.default()
    var three = _room(3, _shape_key("main", 0))
    var s = Summaries.with_limits(three, three, three)
    var runs: List[UInt64] = [1, 2, 3, 1, 4]
    for i in range(5):
        _ = s.observe(_shape_key("main", runs[i]), _success(GIB), DAY, b)
    var expect: List[UInt64] = [1, 3, 4]
    assert_true(_is_list(_held_shapes(s, "main", 1, 4), expect))


def test_a_loaded_row_counts_as_last_run_on_the_day_it_was_last_seen() raises:
    var b = Bounds.default()
    var three = _room(3, _shape_key("main", 0))
    var s = Summaries.with_limits(three, three, three)
    _ = s.observe(_shape_key("main", 1), _success(GIB), Day(10), b)
    assert_false(Bool(_insert(s, _shape_key("main", 2), encode_summary(Summary(Basis.Cgroup, Day(4))))))
    assert_false(Bool(_insert(s, _shape_key("main", 3), encode_summary(Summary(Basis.Cgroup, Day(12))))))
    _ = s.observe(_shape_key("main", 4), _success(GIB), Day(11), b)
    # The row of day 4 went first.
    var first: List[UInt64] = [1, 3, 4]
    assert_true(_is_list(_held_shapes(s, "main", 1, 6), first))
    _ = s.observe(_shape_key("main", 5), _success(GIB), Day(12), b)
    # Then the key run on day 10.
    var second: List[UInt64] = [3, 4, 5]
    assert_true(_is_list(_held_shapes(s, "main", 1, 6), second))
    assert_false(Bool(_insert(s, _shape_key("main", 6), encode_summary(Summary(Basis.Cgroup, Day(12))))))
    # Then the row of day 12 put before the keys run after it.
    var third: List[UInt64] = [4, 5, 6]
    assert_true(_is_list(_held_shapes(s, "main", 1, 6), third))


def test_the_bytes_counted_are_the_keys_bytes_and_stay_under_the_bounds() raises:
    var b = Bounds.default()
    var instances: List[String] = ["a", "bb", "a-much-longer-client-name"]
    var unit = Summaries.entry_bytes(
        Key(Instance("a"), PlatformClass("linux/x86_64"), Basis.Cgroup, Shape(0), None)
    )
    var most = 40 * unit
    var per = 16 * unit
    var pinned = 8 * unit
    var s = Summaries.with_limits(most, per, pinned)
    var rng = Rng(11)
    for step in range(2000):
        var which = Int(rng.below(3))
        var shape = rng.below(60)
        var cfg = Optional[Cfg]()
        if rng.below(2) == 0:
            cfg = Cfg(shape)
        var k = Key(Instance(instances[which]), PlatformClass("linux/x86_64"), Basis.Cgroup, Shape(shape), cfg)
        var day = Day(DAY.value + UInt32(step // 50))
        var what = rng.below(20)
        if what == 0:
            _ = s.observe(k, _heavy_kill(), day, b)
        elif what == 1:
            var row = encode_summary(Summary(Basis.Cgroup, day))
            assert_false(Bool(_insert(s, k.l2(), row)))
        elif what == 2:
            s.expire(Day(day.value + STALE_DAYS + 1))
        else:
            _ = s.observe(k, _success(GIB), day, b)
        var held = 0
        var keys = s.keys()
        for i in range(len(keys)):
            held += Summaries.entry_bytes(keys[i])
        var counted = s.bytes()
        assert_equal(counted[0] + counted[1], held)
        assert_true(counted[0] <= most and counted[1] <= pinned)
    assert_true(s.unpinned() > 0 and not s.is_empty())


def test_an_instance_is_held_to_its_quota_in_bytes() raises:
    var b = Bounds.default()
    var long_name = String()
    for _ in range(200):
        long_name += "l"
    var per = _room(4, _shape_key(long_name, 0))
    var s = Summaries.with_limits(4 * per, per, 0)
    var short_fits = per // Summaries.entry_bytes(_shape_key("s", 0))
    var long_fits = per // Summaries.entry_bytes(_shape_key(long_name, 0))
    assert_true(short_fits > long_fits)
    for shape in range(40):
        _ = s.observe(_shape_key("s", UInt64(shape)), _success(GIB), DAY, b)
        _ = s.observe(_shape_key(long_name, UInt64(shape)), _success(GIB), DAY, b)
        assert_true(s.bytes()[0] <= 2 * per)
    assert_equal(len(_held_shapes(s, "s", 0, 39)), short_fits)
    assert_equal(len(_held_shapes(s, long_name, 0, 39)), 4)
    assert_true(_has(s, _shape_key("s", 39)) and _has(s, _shape_key(long_name, 39)))


def test_a_bound_below_one_key_holds_none() raises:
    var b = Bounds.default()
    var s = Summaries.with_limits(0, 0, 0)
    var observed = s.observe(_linux(1), _success(GIB), DAY, b)
    assert_false(Bool(observed.memory))
    _ = s.observe(_shape_key("main", 1), _heavy_kill(), DAY, b)
    assert_equal(len(s), 0)
    assert_equal(s.unpinned(), UInt64(1))
    assert_equal(s.bytes()[0], 0)
    assert_equal(s.bytes()[1], 0)


def test_an_instance_holds_a_quarter_of_256_mib() raises:
    assert_equal(MAX_BYTES, 256 << 20)
    assert_equal(MAX_BYTES_PER_INSTANCE, 64 << 20)
    assert_equal(MAX_PINNED_BYTES, 4 << 20)
    var farm = Key(Instance("kbf"), PlatformClass("linux/x86_64"), Basis.Cgroup, Shape(0), None)
    var fits = MAX_BYTES_PER_INSTANCE // Summaries.entry_bytes(farm)
    assert_true(fits >= 60000)
    var b = Bounds.default()
    var s = Summaries()
    var total = fits + 10
    for shape in range(total):
        var k = Key(Instance("kbf"), PlatformClass("linux/x86_64"), Basis.Cgroup, Shape(UInt64(shape)), None)
        _ = s.observe(k, _success(GIB), DAY, b)
    assert_equal(len(s), fits)
    assert_true(s.bytes()[0] <= MAX_BYTES_PER_INSTANCE)
    var at = Key(Instance("kbf"), PlatformClass("linux/x86_64"), Basis.Cgroup, Shape(9), None)
    assert_false(_has(s, at))
    at = Key(Instance("kbf"), PlatformClass("linux/x86_64"), Basis.Cgroup, Shape(10), None)
    assert_true(_has(s, at))
    at = Key(Instance("kbf"), PlatformClass("linux/x86_64"), Basis.Cgroup, Shape(UInt64(total - 1)), None)
    assert_true(_has(s, at))


def test_a_key_with_a_floor_outlives_eviction() raises:
    var b = Bounds.default()
    var first = _shape_key("main", 1)
    var s = Summaries.with_limits(_room(3, first), _room(3, first), _room(4, first))
    _ = s.observe(first, _heavy_kill(), Day(1), b)
    for shape in range(2, 12):
        _ = s.observe(_shape_key("main", UInt64(shape)), _success(GIB), Day(1 + UInt32(shape)), b)
    # Three evictable keys and the one with a floor.
    assert_equal(len(s), 4)
    assert_equal(s.key_floor(first, b), 16 * GIB)


def test_a_full_safety_table_refuses_and_counts_never_drops() raises:
    var b = Bounds.default()
    var unit = _shape_key("main", 0)
    var s = Summaries.with_limits(_room(10, unit), _room(10, unit), _room(8, unit))
    for shape in range(1, 4):
        _ = s.observe(_shape_key("main", UInt64(shape)), _heavy_kill(), Day(UInt32(shape)), b)
    assert_equal(s.unpinned(), UInt64(1))
    assert_equal(len(s), 3)
    for shape in range(1, 4):
        assert_equal(s.key_floor(_shape_key("main", UInt64(shape)), b), 16 * GIB)
    # Observing a pinned key again is not a refusal.
    _ = s.observe(_shape_key("main", 1), _success(GIB), Day(9), b)
    assert_equal(s.unpinned(), UInt64(1))
    assert_equal(len(s), 3)


def test_an_instance_cannot_flush_another() raises:
    var b = Bounds.default()
    var unit = _shape_key("a", 0)
    var s = Summaries.with_limits(_room(6, unit), _room(3, unit), _room(4, unit))
    _ = s.observe(_shape_key("b", 1), _success(GIB), Day(1), b)
    _ = s.observe(_shape_key("b", 2), _success(GIB), Day(2), b)
    for shape in range(20):
        _ = s.observe(_shape_key("a", UInt64(shape)), _success(GIB), Day(3 + UInt32(shape)), b)
    assert_true(_has(s, _shape_key("b", 1)) and _has(s, _shape_key("b", 2)))
    assert_equal(len(_held_shapes(s, "a", 0, 19)), 3)
    assert_equal(len(s), 5)


def test_an_instance_cannot_fill_the_safety_table() raises:
    var b = Bounds.default()
    var unit = _shape_key("a", 0)
    var s = Summaries.with_limits(_room(3, unit), _room(3, unit), _room(8, unit))
    for shape in range(8):
        _ = s.observe(_shape_key("a", UInt64(shape)), _heavy_kill(), Day(1 + UInt32(shape)), b)
    # a holds two of the eight slots.
    assert_equal(s.unpinned(), UInt64(6))
    var theirs = _shape_key("b", 1)
    _ = s.observe(theirs, _heavy_kill(), Day(20), b)
    # b's floor was pinned.
    assert_equal(s.unpinned(), UInt64(6))
    for shape in range(10):
        _ = s.observe(_shape_key("c", UInt64(shape)), _success(GIB), Day(30 + UInt32(shape)), b)
    assert_equal(s.key_floor(theirs, b), 16 * GIB)


def test_a_full_table_refuses_another_instance() raises:
    var b = Bounds.default()
    var unit = _shape_key("a", 0)
    var s = Summaries.with_limits(_room(10, unit), _room(10, unit), _room(8, unit))
    var instances: List[String] = ["a", "a", "b", "b", "c", "c", "d", "d"]
    var shapes: List[UInt64] = [0, 1, 0, 1, 0, 1, 0, 1]
    for i in range(8):
        _ = s.observe(_shape_key(instances[i], shapes[i]), _heavy_kill(), DAY, b)
    assert_equal(s.unpinned(), UInt64(0))
    var late = _shape_key("e", 0)
    _ = s.observe(late, _heavy_kill(), DAY, b)
    assert_equal(s.unpinned(), UInt64(1))
    assert_equal(len(s), 9)
    assert_equal(s.key_floor(late, b), 16 * GIB)


def test_a_key_names_its_parts() raises:
    var key = Key(
        Instance("main"),
        PlatformClass("linux/x86_64"),
        Basis.MacFootprint,
        Shape(7),
        Cfg(9),
    )
    assert_equal(key.instance().as_str(), "main")
    assert_equal(key.platform().as_str(), "linux/x86_64")
    assert_equal(key.basis(), Basis.MacFootprint)
    assert_equal(key.shape(), Shape(7))
    assert_true(Bool(key.cfg()) and key.cfg().value() == Cfg(9))
    assert_false(Bool(key.l2().cfg()))


def main() raises:
    test_a_summary_round_trips()
    test_a_corrupt_row_does_not_decode()
    test_absurd_counters_and_days_do_not_decode()
    test_a_corrupt_row_leaves_the_key_cold()
    test_a_stale_summary_is_no_estimate()
    test_idleness_does_not_expire_a_floor()
    test_the_keys_whose_last_run_is_the_oldest_are_evicted()
    test_a_run_of_a_held_key_makes_it_the_last_to_go()
    test_a_loaded_row_counts_as_last_run_on_the_day_it_was_last_seen()
    test_the_bytes_counted_are_the_keys_bytes_and_stay_under_the_bounds()
    test_an_instance_is_held_to_its_quota_in_bytes()
    test_a_bound_below_one_key_holds_none()
    test_an_instance_holds_a_quarter_of_256_mib()
    test_a_key_with_a_floor_outlives_eviction()
    test_a_full_safety_table_refuses_and_counts_never_drops()
    test_an_instance_cannot_flush_another()
    test_an_instance_cannot_fill_the_safety_table()
    test_a_full_table_refuses_another_instance()
    test_a_key_names_its_parts()
    print("test_storage: PASS")
