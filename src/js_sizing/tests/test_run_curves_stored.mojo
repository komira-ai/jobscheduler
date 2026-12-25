# =============================================================================
# test_run_curves_stored.mojo: the stored form of a class's kept runs' series
# (`StoredRunCurves`): a record of its own, version 1, written beside the
# class's other records.
#
# The ported tests of crates/js-sizing/src/tests/run_curves_stored.rs:
# stored_run_curves_round_trip,
# stored_run_curves_that_are_not_exactly_one_record_do_not_decode and
# stored_run_curves_hold_only_series_a_class_keeps.
#
# A test with no Rust counterpart, for what Rust gets from its derives:
# stored_run_curves_are_equal_only_when_both_resources_are.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    CPU_UNIT,
    ClassCurve,
    Profile,
    RunCurves,
    RunSeries,
    StoredRunCurves,
    TailSpans,
)


def _varint(value: UInt64) -> List[UInt8]:
    """The unsigned LEB128 varint of `value`, as the stored forms write it."""
    var out = List[UInt8]()
    var rest = value
    while rest >= 0x80:
        out.append(UInt8(rest & 0x7F) | 0x80)
        rest >>= 7
    out.append(UInt8(rest))
    return out^


def _cat(*parts: List[UInt8]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(parts)):
        for k in range(len(parts[i])):
            out.append(parts[i][k])
    return out^


def _b(*values: UInt8) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _rep32(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _v32(*values: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _run(ended_ms: UInt64, granularity: UInt64, run_ms: UInt64, points: List[UInt64]) -> List[UInt8]:
    """One stored run: its end time, granularity, length in milliseconds and
    points."""
    var held = List[UInt8]()
    for i in range(len(points)):
        held.extend(_varint(points[i]))
    return _cat(_varint(ended_ms), _varint(granularity), _varint(run_ms), _varint(UInt64(len(points))), held)


def _p(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _rep64(value: UInt64, count: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for _ in range(count):
        out.append(value)
    return out^


def _resource(period: UInt64, runs: List[List[UInt8]]) -> List[UInt8]:
    """One stored resource: its period and its runs."""
    var held = List[UInt8]()
    for i in range(len(runs)):
        held.extend(runs[i].copy())
    return _cat(_varint(period), _varint(UInt64(len(runs))), held)


def _record(cpu: List[UInt8], memory: List[UInt8]) -> List[UInt8]:
    """A record of version 1 of a CPU resource and a memory resource."""
    return _cat(_b(1), cpu, memory)


def _no_runs() -> List[List[UInt8]]:
    return List[List[UInt8]]()


def _one(run: List[UInt8]) -> List[List[UInt8]]:
    var out = List[List[UInt8]]()
    out.append(run.copy())
    return out^


def _many(run: List[UInt8], count: Int) -> List[List[UInt8]]:
    var out = List[List[UInt8]]()
    for _ in range(count):
        out.append(run.copy())
    return out^


def _with_cpu(period: UInt64, runs: List[List[UInt8]]) -> List[UInt8]:
    """A record whose CPU resource holds `runs` at the period `period` and
    whose memory is empty."""
    return _record(_resource(period, runs), _resource(1, _no_runs()))


def _decodes(bytes: List[UInt8]) -> Bool:
    return Bool(StoredRunCurves.decode(bytes))


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


struct _Lived(Movable):
    """Series of runs of both resources: one of 20 points at 1 s, one of 75 at
    16 s ended at the largest time, one of 128 points, one with a partial last
    point, in each resource."""

    var stored: StoredRunCurves

    def __init__(out self) raises:
        var cpu = RunCurves()
        var memory = RunCurves()
        var long = List[UInt32]()
        for n in range(75):
            long.append(UInt32(n * 7 % 300))
        var wide = List[UInt32]()
        for n in range(128):
            wide.append(4000000 + UInt32(n))
        var points = List[List[UInt32]]()
        points.append(_rep32(9, 20))
        points.append(long^)
        points.append(wide^)
        points.append(_v32(3, 1, 4))
        var granularity = List[UInt32]()
        granularity.append(1)
        granularity.append(16)
        granularity.append(1)
        granularity.append(2)
        var run_usec = List[UInt64]()
        run_usec.append(20000000)
        run_usec.append(1190500000)
        run_usec.append(128000000)
        run_usec.append(5000000)
        var ended = List[UInt64]()
        ended.append(5)
        ended.append(18446744073709551615)
        ended.append(1 << 40)
        ended.append(9)
        for i in range(4):
            var series = RunSeries(granularity[i], points[i].copy(), run_usec[i])
            assert_true(cpu.learn(series, ended[i]))
            assert_true(memory.learn(series, ended[i] // 2))
        self.stored = StoredRunCurves(cpu^, memory^)


def test_stored_run_curves_round_trip() raises:
    var lived = _Lived()
    var stored = lived.stored.copy()
    assert_equal(stored.cpu.len(), 4)
    assert_equal(stored.cpu.period_secs(), 16)
    var bytes = stored.encode()
    assert_equal(bytes[0], 1)
    assert_true(_same(bytes, stored.encode()))
    var decoded = StoredRunCurves.decode(bytes)
    assert_true(Bool(decoded) and decoded.value() == stored)
    var empty = StoredRunCurves()
    assert_true(_same(empty.encode(), _b(1, 1, 0, 1, 0)))
    var again = StoredRunCurves.decode(empty.encode())
    assert_true(Bool(again) and again.value() == empty)

    var profile = Profile(CPU_UNIT)
    var ended = List[UInt64]()
    ended.append(5)
    ended.append(18446744073709551615)
    ended.append(1 << 40)
    ended.append(9)
    var points = List[List[UInt32]]()
    points.append(_rep32(9, 20))
    points.append(_rep32(0, 75))
    points.append(_rep32(0, 128))
    points.append(_v32(3, 1, 4))
    var granularity = _v32(1, 16, 1, 2)
    var run_usec = List[UInt64]()
    run_usec.append(20000000)
    run_usec.append(1190500000)
    run_usec.append(128000000)
    run_usec.append(5000000)
    for at in range(4):
        var series = RunSeries(granularity[at], points[at].copy(), run_usec[at])
        assert_true(profile.check_and_learn(series, ended[at], True).learned)
    var from_decoded = ClassCurve.of(profile, decoded.value().cpu, TailSpans(), 1 << 41)
    var from_stored = ClassCurve.of(profile, stored.cpu, TailSpans(), 1 << 41)
    assert_true(Bool(from_decoded) and Bool(from_stored))
    var read_decoded = from_decoded.value().at(0)
    var read_stored = from_stored.value().at(0)
    assert_true(Bool(read_decoded) and Bool(read_stored))
    assert_true(read_decoded.value() == read_stored.value())


def test_stored_run_curves_that_are_not_exactly_one_record_do_not_decode() raises:
    var lived = _Lived()
    var bytes = lived.stored.encode()
    assert_false(_decodes(List[UInt8]()))
    for length in range(len(bytes)):
        var head = List[UInt8]()
        for i in range(length):
            head.append(bytes[i])
        assert_false(_decodes(head))
    assert_false(_decodes(_cat(bytes, _b(0))))
    var later = bytes.copy()
    later[0] = 2
    assert_false(_decodes(later))
    var whole = _with_cpu(1, _one(_run(9, 1, 2000, _p(3, 4))))
    assert_true(_decodes(whole))
    var long_period = _record(_cat(_b(0x81, 0), _b(0)), _resource(1, _no_runs()))
    assert_false(_decodes(long_period))


def test_stored_run_curves_hold_only_series_a_class_keeps() raises:
    assert_true(_decodes(_with_cpu(1, _one(_run(9, 1, 2000, _p(3, 4))))))
    assert_false(_decodes(_with_cpu(1, _one(_run(9, 1, 1000, List[UInt64]())))))
    assert_true(_decodes(_with_cpu(1, _one(_run(9, 1, 128000, _rep64(1, 128))))))
    assert_false(_decodes(_with_cpu(1, _one(_run(9, 1, 129000, _rep64(1, 129))))))
    assert_false(_decodes(_with_cpu(1, _one(_run(9, 3, 4000, _p(3, 4))))))
    assert_false(_decodes(_with_cpu(1, _one(_run(9, 0, 1000, _p(3, 4))))))
    assert_true(_decodes(_with_cpu(1 << 15, _one(_run(9, 1 << 15, 32768000, _p(3))))))
    assert_false(_decodes(_with_cpu(1 << 16, _one(_run(9, 1 << 16, 65536000, _p(3))))))
    assert_false(_decodes(_with_cpu(1, _one(_run(9, 1, 1000, _p(3, 4))))))
    assert_true(_decodes(_with_cpu(1, _one(_run(9, 1, 1001, _p(3, 4))))))
    assert_false(_decodes(_with_cpu(1, _one(_run(9, 1, 2001, _p(3, 4))))))
    assert_false(_decodes(_with_cpu(1, _one(_run(9, 1, 2000, _p(3, 1 << 32))))))
    var two = _run(9, 1, 2000, _p(3, 4))
    assert_true(_decodes(_with_cpu(1, _many(two, 64))))
    assert_false(_decodes(_with_cpu(1, _many(two, 65))))
    assert_false(_decodes(_with_cpu(2, _one(two))))
    assert_false(_decodes(_record(_resource(1, _no_runs()), _resource(2, _one(two)))))
    assert_true(_decodes(_record(_resource(1, _no_runs()), _resource(1, _one(two)))))


def test_stored_run_curves_are_equal_only_when_both_resources_are() raises:
    var lived = _Lived()
    var base = lived.stored.copy()
    assert_true(base == lived.stored)
    assert_false(base != lived.stored)
    var memory_only = StoredRunCurves(RunCurves(), lived.stored.memory.copy())
    var cpu_only = StoredRunCurves(lived.stored.cpu.copy(), RunCurves())
    assert_true(base != memory_only)
    assert_true(base != cpu_only)
    assert_true(base != StoredRunCurves())


def main() raises:
    test_stored_run_curves_round_trip()
    test_stored_run_curves_that_are_not_exactly_one_record_do_not_decode()
    test_stored_run_curves_hold_only_series_a_class_keeps()
    test_stored_run_curves_are_equal_only_when_both_resources_are()
    print("test_run_curves_stored: PASS")
