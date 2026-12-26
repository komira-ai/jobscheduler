# =============================================================================
# test_life.mojo: `life_minutes`: how many leading minutes at least half of a
# key's recent runs reached.
#
# The ported tests of crates/js-sizing/src/tests/life.rs:
# life_is_the_leading_minutes_at_least_half_of_the_runs_reached,
# runs_under_a_minute_and_an_empty_ring_have_a_life_of_one,
# life_is_clamped_to_the_horizon, life_follows_the_last_32_runs and
# life_survives_storage_and_a_version_1_record_decodes.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    Day,
    GIB,
    Instance,
    Key,
    Outcome,
    PlatformClass,
    Run,
    Shape,
    Summaries,
    Summary,
    LIFE_HORIZON,
    checksum,
    decode_summary,
    encode_summary,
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


def _summary(s: Summaries, key: Key) raises -> Summary:
    var held = s.get(key)
    assert_true(Bool(held))
    return held.value().copy()


comptime MINUTE_US: UInt64 = 60000000


def _lasting(wall_us: UInt64) -> Run:
    """A success that ran for `wall_us`."""
    var run = _success(GIB)
    run.wall_us = wall_us
    return run^


def _life_after(walls: List[UInt64]) -> UInt8:
    """The `life_minutes` of a key after one success per entry of `walls`
    (microseconds)."""
    var k = _linux(1)
    var s = Summaries()
    for i in range(len(walls)):
        _ = s.observe(k, _lasting(walls[i]), DAY, Bounds.default())
    var held = s.get(k)
    if held:
        return held.value().life_minutes()
    return 1


def _reaching(m: UInt64) -> UInt64:
    """A run that reached minute `m` (its wall time is a little over `m`
    minutes)."""
    return m * MINUTE_US + 5000000


def _repeat(wall: UInt64, count: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for _ in range(count):
        out.append(wall)
    return out^


def test_life_is_the_leading_minutes_at_least_half_of_the_runs_reached() raises:
    assert_equal(
        _life_after([_reaching(0), _reaching(3), _reaching(3), _reaching(5)]), UInt8(4)
    )
    # Minute 1 is reached by 2 of 4: exactly half counts; minute 2 by 1 of 4
    # does not.
    assert_equal(
        _life_after([_reaching(0), _reaching(0), _reaching(1), _reaching(1)]), UInt8(2)
    )
    assert_equal(
        _life_after([_reaching(0), _reaching(0), _reaching(0), _reaching(1)]), UInt8(1)
    )


def test_runs_under_a_minute_and_an_empty_ring_have_a_life_of_one() raises:
    var walls: List[UInt64] = [10000000, 59999999, 2000000]
    assert_equal(_life_after(walls), UInt8(1))
    assert_equal(_life_after(List[UInt64]()), UInt8(1))
    assert_equal(Summary(Basis.Cgroup, DAY).life_minutes(), UInt8(1))


def test_life_is_clamped_to_the_horizon() raises:
    assert_equal(_life_after(_repeat(_reaching(120), 6)), UInt8(30))
    assert_equal(_life_after(_repeat(_reaching(1000), 6)), UInt8(30))
    assert_equal(_life_after(_repeat(_reaching(29), 6)), UInt8(30))
    assert_equal(_life_after(_repeat(_reaching(28), 6)), UInt8(29))
    assert_equal(LIFE_HORIZON, UInt8(30))


def test_life_follows_the_last_32_runs() raises:
    var walls = _repeat(_reaching(10), 32)
    assert_equal(_life_after(walls), UInt8(11))
    for _ in range(15):
        walls.append(_reaching(0))
    # 17 of 32 runs still reach minute 10.
    assert_equal(_life_after(walls), UInt8(11))
    walls.append(_reaching(0))
    # 16 of 32 is exactly half.
    assert_equal(_life_after(walls), UInt8(11))
    walls.append(_reaching(0))
    # 15 of 32 is under half.
    assert_equal(_life_after(walls), UInt8(1))


def _resealed(bytes: List[UInt8], length: Int) -> List[UInt8]:
    """The first `length` bytes of `bytes` and the checksum of them."""
    var out = List[UInt8]()
    for i in range(length):
        out.append(bytes[i])
    var sum = checksum(out, length)
    for i in range(8):
        out.append(UInt8((sum >> UInt64(8 * i)) & 0xFF))
    return out^


def test_life_survives_storage_and_a_version_1_record_decodes() raises:
    var k = _linux(1)
    var s = Summaries()
    var walls: List[UInt64] = [_reaching(0), _reaching(3), _reaching(3), _reaching(5)]
    for i in range(4):
        _ = s.observe(k, _lasting(walls[i]), DAY, Bounds.default())
    var summary = _summary(s, k)
    var decoded = decode_summary(encode_summary(summary))
    assert_true(Bool(decoded))
    assert_equal(decoded.value().life_minutes(), UInt8(4))
    # A version 1 record: version byte 1, no minute ring, resealed checksum.
    var bytes = encode_summary(summary)
    var v1 = _resealed(bytes, len(bytes) - 8 - 4 * 32 - 32)
    v1[0] = 1
    v1 = _resealed(v1, len(v1) - 8)
    var old = decode_summary(v1)
    assert_true(Bool(old))
    assert_equal(old.value().samples(), summary.samples())
    assert_equal(old.value().life_minutes(), UInt8(1))
    # A version byte that does not match the length is refused.
    var wrong = v1.copy()
    wrong[0] = 2
    wrong = _resealed(wrong, len(wrong) - 8)
    assert_false(Bool(decode_summary(wrong)))


def main() raises:
    test_life_is_the_leading_minutes_at_least_half_of_the_runs_reached()
    test_runs_under_a_minute_and_an_empty_ring_have_a_life_of_one()
    test_life_is_clamped_to_the_horizon()
    test_life_follows_the_last_32_runs()
    test_life_survives_storage_and_a_version_1_record_decodes()
    print("test_life: PASS")
