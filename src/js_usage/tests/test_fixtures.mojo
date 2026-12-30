# =============================================================================
# test_fixtures.mojo: the stored rows, byte for byte, against the fixture files
# the Rust crate `js-usage` holds under crates/js-usage/tests/fixtures/ (BUCK
# `test_data` stages them here).
#
# The Rust tests of crates/js-usage/tests/fixtures.rs build the same values and
# check the same bytes:
# the_hour_row_is_the_bytes_of_the_file and
# the_profile_row_is_the_bytes_of_the_file and
# the_tail_rows_are_the_bytes_of_the_files and
# the_ended_rows_are_the_bytes_of_the_files. All are ported here: each file is
# decoded to the values the Rust test names, and the same values encode to the
# file's bytes; the tail rows are those a `StoreTailSink` flush stores, and a
# store holding the files loads as the same totals. The ended rows are the row with
# every slot after `used` and a row from before the later slots (it ends after
# `used`): each is the stored form of its row, and a store holding either file
# reads it as its row with nothing skipped.
#
# Catches: an encoder that moves a byte of a row (a stored row must stay
# readable by the Rust build and the reverse), and a decoder that reads a value
# the other build wrote differently.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import Cond, Fake, Txn
from js_types import (
    CpuBasis,
    CpuPrediction,
    CpuSeries,
    CurveMode,
    MemoryBasis,
    MemoryPrediction,
    MemorySeries,
    Prediction,
    Slots,
)
from js_usage import (
    EndedHistory,
    ProfileCurves,
    ProfileKey,
    ProfileStore,
    EndedRow,
    JobOutcome,
    NodeMinute,
    OutcomeReason,
    OutcomeState,
    Ring,
    RunMinute,
    RunSeries,
    StoreTailSink,
    TailDelta,
    TailFlush,
    TailSink,
    TailTotals,
)
from js_usage.history_kit import put_raw, row as ended_row_of, u16s, u32s
from js_usage.history_row import decode as decode_ended, encode as encode_ended
from js_usage.testkit import fresh_fake
from js_types import HostProjection
from js_usage import ended_key
from js_usage.codec import decode, encode
from js_usage.curve_fit import fit
from js_usage.minute import decode_hour, encode_hour

comptime _DIR: String = "src/js_usage/tests/fixtures/"

# The hour the hour row's minutes are within.
comptime _HOUR: UInt64 = 411_000


def _read(name: String) raises -> List[UInt8]:
    """The bytes of the fixture file `name`."""
    with open(_DIR + name, "r") as f:
        return f.read_bytes()


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _hour_rows() -> List[NodeMinute]:
    var rows = List[NodeMinute]()
    rows.append(
        NodeMinute(
            minute=_HOUR * 60,
            cpu_millis=1500,
            ws_max_bytes=0x0102_0304_0506_0708,
            leases=3,
        )
    )
    rows.append(
        NodeMinute(minute=_HOUR * 60 + 5, cpu_millis=0, ws_max_bytes=0, leases=0)
    )
    rows.append(
        NodeMinute(
            minute=_HOUR * 60 + 59,
            cpu_millis=UInt32.MAX,
            ws_max_bytes=UInt64.MAX,
            leases=UInt32.MAX,
        )
    )
    return rows^


def _run(minutes: List[Tuple[UInt32, UInt32, UInt64]], flags: UInt8) -> RunSeries:
    var out = List[RunMinute]()
    for i in range(len(minutes)):
        out.append(
            RunMinute(
                minute=minutes[i][0],
                cores_milli=minutes[i][1],
                ws_bytes=minutes[i][2],
            )
        )
    return RunSeries(minutes=out^, flags=flags)


def _profile_ring() -> Ring:
    """The ring of the profile row: a run of two minutes, a run of five that
    lacks its minute 2 and was under node pressure and censored, and a run of one
    minute at the largest values."""
    var ring = Ring()
    var first = List[Tuple[UInt32, UInt32, UInt64]]()
    first.append((UInt32(0), UInt32(100), UInt64(1) << 40))
    first.append((UInt32(1), UInt32(250), UInt64(7)))
    _ = ring.push(_run(first, 0))
    var second = List[Tuple[UInt32, UInt32, UInt64]]()
    second.append((UInt32(0), UInt32(1), UInt64(1)))
    second.append((UInt32(1), UInt32(2), UInt64(2)))
    second.append((UInt32(3), UInt32(4), UInt64(4)))
    second.append((UInt32(4), UInt32(5), UInt64(5)))
    _ = ring.push(_run(second, 0b11))
    var third = List[Tuple[UInt32, UInt32, UInt64]]()
    third.append((UInt32(0), UInt32.MAX, UInt64.MAX))
    _ = ring.push(_run(third, 0))
    return ring^


def test_the_hour_row_is_the_bytes_of_the_file() raises:  # (ported)
    var file = _read("hour.bin")
    var want = _hour_rows()
    var got = decode_hour(_HOUR, file)
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_true(got[i] == want[i])
    assert_true(_same(encode_hour(want), file))


def test_the_profile_row_is_the_bytes_of_the_file() raises:  # (ported)
    var file = _read("profile.bin")
    var ring = _profile_ring()
    var row = decode(file)
    assert_equal(row.last_used_day, UInt64(129))
    assert_equal(len(row.ring), 3)
    assert_true(row.ring == ring)
    assert_true(_same(encode(129, ring), file))

    # A store holding the file: the profile store reads it as the ring's row.
    var store = fresh_fake()
    var key_name = String("usage/key/fixture")
    var put = store[].txn(Txn().put(key_name, file.copy(), Cond.any()))
    assert_true(put.is_ok())
    var profiles = ProfileStore[Fake].open(
        store.copy(), ProfileCurves(), 1 << 20, 129
    )
    var key = ProfileKey.parse("fixture")
    var held = profiles.profile(key).value().copy()
    assert_equal(held.runs, UInt16(3))
    assert_equal(held.last_used_day, UInt64(129))
    assert_equal(held.bytes, UInt32(len(file)))
    assert_true(held.fit == fit(ring))
    assert_true(Bool(held.fit))

    # Writing the row again changes only the day: a touch to day 130 stores the
    # file's bytes with the day's varint 0x81 0x01 replaced by 0x82 0x01.
    profiles.touch(key, 130)
    assert_equal(profiles.persist_touches(), 1)
    var stored = store[].get(key_name).value().value.copy()
    assert_equal(len(stored), len(file))
    assert_equal(stored[0], file[0], msg="the version")
    assert_equal(stored[1], UInt8(0x82), msg="the day 130")
    assert_equal(stored[2], UInt8(0x01), msg="the day 130")
    assert_equal(file[1], UInt8(0x81), msg="the day 129")
    assert_equal(file[2], UInt8(0x01), msg="the day 129")
    for i in range(3, len(file)):
        assert_equal(stored[i], file[i], msg="the runs")


def _tail_edges() -> List[Int64]:
    var edges = List[Int64]()
    for e in [-300_000, -60_000, -10_000, 0, 10_000, 60_000, 300_000]:
        edges.append(Int64(e))
    return edges^


def test_the_tail_rows_are_the_bytes_of_the_files() raises:  # (ported)
    var count = _read("tail_count.bin")
    var sum = _read("tail_sum.bin")
    var edges = _read("tail_edges.bin")
    var delta = TailDelta()
    delta.started_on_marked = 5
    delta.error_sum_ms = -40_000
    var store = fresh_fake()
    var sink = StoreTailSink(store, _tail_edges())
    sink.add(delta)
    assert_true(sink.flush() == TailFlush.Written)
    var prefix = String("usage/tail/")
    assert_true(
        _same(store[].get(prefix + "started_on_marked").value().value, count)
    )
    assert_true(_same(store[].get(prefix + "error_sum_ms").value().value, sum))
    assert_true(
        _same(store[].get(prefix + "error_edges_ms").value().value, edges)
    )

    var fresh = fresh_fake()
    var names = List[String]()
    names.append("started_on_marked")
    names.append("error_sum_ms")
    names.append("error_edges_ms")
    var files = List[List[UInt8]]()
    files.append(count.copy())
    files.append(sum.copy())
    files.append(edges.copy())
    for i in range(3):
        var put = fresh[].txn(Txn().put(prefix + names[i], files[i].copy(), Cond.any()))
        assert_true(put.is_ok())
    var loaded = StoreTailSink(fresh, _tail_edges()).load()
    var expected = TailTotals()
    expected.add(delta)
    assert_true(loaded == expected)


def _ended_full() -> EndedRow:
    """The row of `ended_full.bin`: every field present, so every slot after
    `used` is written."""
    var out = ended_row_of(1_800_000_150_000)
    out.cpu_series = CpuSeries.new(2, u16s(0, 16, 300, 65535), 12_345_678, True)
    out.class_ = Optional[String]("cell//pkg:name build")
    out.attempt = Optional[UInt32](2)
    out.memory_series = MemorySeries.new(
        2, u32s(0, 128, 70_000, Int(UInt32.MAX)), 12_345_678, True
    )
    out.started_ms = Optional[UInt64](1_800_000_000_123)
    out.prediction = Optional[Prediction](
        Prediction(
            at_ms=1_800_000_000_000,
            mode=CurveMode.On,
            cpu=CpuPrediction(2_000, CpuBasis.Named(), True, Optional[Slots]()),
            memory=MemoryPrediction(512, MemoryBasis.Named()),
            host_cpu=Optional[HostProjection](),
            host_memory=Optional[HostProjection](),
        )
    )
    out.end = Optional[JobOutcome](
        JobOutcome(
            state=OutcomeState.Failed,
            reason=Optional[OutcomeReason](OutcomeReason.Memory),
        )
    )
    return out^


def _ended_before() -> EndedRow:
    """The row of `ended_before.bin`: the fields of `_ended_full` up to `used`."""
    var out = _ended_full()
    out.cpu_series = Optional[CpuSeries]()
    out.class_ = Optional[String]()
    out.attempt = Optional[UInt32]()
    out.memory_series = Optional[MemorySeries]()
    out.started_ms = Optional[UInt64]()
    out.prediction = Optional[Prediction]()
    out.end = Optional[JobOutcome]()
    return out^


def _the_ended_row_is_the_bytes_of(name: String, want: EndedRow) raises:
    var bytes = _read(name)
    assert_true(_same(encode_ended(want), bytes), msg=name + " encodes")
    assert_true(decode_ended(bytes) == want, msg=name + " decodes")
    var store = fresh_fake()
    put_raw(store, ended_key(want.actual_end, want.id), bytes)
    var got = EndedHistory(store).range(0, UInt64.MAX, 10)
    assert_equal(got.skipped, UInt64(0))
    assert_equal(len(got.rows), 1)
    assert_true(got.rows[0] == want, msg=name + " reads through the store")


def test_the_ended_rows_are_the_bytes_of_the_files() raises:  # (ported)
    _the_ended_row_is_the_bytes_of("ended_full.bin", _ended_full())
    _the_ended_row_is_the_bytes_of("ended_before.bin", _ended_before())


def main() raises:
    test_the_hour_row_is_the_bytes_of_the_file()
    test_the_profile_row_is_the_bytes_of_the_file()
    test_the_tail_rows_are_the_bytes_of_the_files()
    test_the_ended_rows_are_the_bytes_of_the_files()
    print("test_fixtures: PASS")
