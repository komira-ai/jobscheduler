# =============================================================================
# test_stored_class.mojo: the stored form of a class's profiles (`StoredClass`):
# what a server keeps so that the next server books every class as the last one
# did.
#
# The ported tests of crates/js-sizing/src/tests/stored.rs whose subject is the
# stored class: a_stored_class_round_trips,
# a_stored_class_that_is_not_exactly_one_record_does_not_decode and
# a_stored_class_holds_no_list_longer_than_a_class_keeps. (The tests of the
# stored key are in test_stored_key, of the memory checks in test_memory_windows
# and of the tail spans in test_memory_spans; the stored run curves are in
# test_run_curves_stored and test_stored_fixtures.)
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    CPU_UNIT,
    HeldOut,
    MAX_RUNS,
    MEMORY_UNIT,
    Profile,
    RunSeries,
    SeriesWindow,
    StoredClass,
    Unit,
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


def _b(*values: UInt8) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _rep(value: UInt8, count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.append(value)
    return out^


def _repeat(part: List[UInt8], count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.extend(part.copy())
    return out^


def _cat(*parts: List[UInt8]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(parts)):
        for k in range(len(parts[i])):
            out.append(parts[i][k])
    return out^


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _same_opt(a: Optional[UInt32], b: Optional[UInt32]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return (not Bool(a)) or a.value() == b.value()


def _learned(unit: Unit, runs: Int, secs: Int) -> Profile:
    """A profile in `unit` that learned `runs` runs, each `secs` seconds long
    (some past the 128 s of the start slots), so it holds kept runs, a tail and
    scores."""
    var profile = Profile(unit)
    for run in range(runs):
        var points = List[UInt32]()
        for s in range(secs + run):
            points.append(UInt32(3 + (s + run) % 17))
        var series = RunSeries(1, points^, UInt64(secs + run) * 1000000)
        _ = profile.check_and_learn(series, 1000000 + UInt64(run) * 60000, run % 5 != 0)
    return profile^


def _lived_class() -> StoredClass:
    """A class that learned enough runs to hold every field: kept runs with a
    tail, scores (one of them an overrun or not), both windows with a set and an
    unset flag, and an end time that needs all ten bytes of a varint."""
    var series = SeriesWindow()
    var held_out = HeldOut()
    for n in range(20):
        series.push(n % 3 != 0)
        held_out.push(n % 4 == 0)
    return StoredClass(
        _learned(CPU_UNIT, 80, 150), series^, _learned(MEMORY_UNIT, 12, 40), held_out^, 18446744073709551615
    )


def _decodes(bytes: List[UInt8]) -> Bool:
    return Bool(StoredClass.decode(bytes))


def test_a_stored_class_round_trips() raises:
    var class_ = _lived_class()
    assert_equal(class_.cpu.runs(), MAX_RUNS)
    assert_true(class_.cpu.window().runs > 0)
    assert_true(Bool(class_.cpu.tail(10000000)))
    var bytes = class_.encode()
    assert_true(_same(bytes, class_.encode()))
    var found = StoredClass.decode(bytes)
    assert_true(Bool(found))
    var decoded = found.take()
    assert_true(decoded == class_)
    var at = UInt64(10000000)
    assert_true(_same_opt(decoded.cpu.level(at), class_.cpu.level(at)))
    assert_true(_same_opt(decoded.cpu.slot_p90(3, at), class_.cpu.slot_p90(3, at)))
    assert_true(_same_opt(decoded.memory.tail(at), class_.memory.tail(at)))
    assert_true(Bool(class_.cpu.level(at)) and Bool(class_.cpu.slot_p90(3, at)))
    var empty = StoredClass(Profile(CPU_UNIT), SeriesWindow(), Profile(MEMORY_UNIT), HeldOut(), 0)
    assert_true(_same(empty.encode(), _b(1, 0, 0, 0, 0, 0, 0, 0)))
    var back = StoredClass.decode(empty.encode())
    assert_true(Bool(back) and back.value() == empty)


def test_a_stored_class_that_is_not_exactly_one_record_does_not_decode() raises:
    var bytes = _lived_class().encode()
    assert_false(_decodes(List[UInt8]()))
    for cut in range(len(bytes)):
        var head = List[UInt8]()
        for i in range(cut):
            head.append(bytes[i])
        assert_false(_decodes(head))
    assert_false(_decodes(_cat(bytes, _b(0))))
    var later = bytes.copy()
    later[0] = 2
    assert_false(_decodes(later))
    # The empty class with its last flag-free field, the end time 0, written in
    # two bytes.
    assert_false(_decodes(_b(1, 0, 0, 0, 0, 0, 0, 0x80, 0)))
    # The empty class with a check window of one run whose flag is 2.
    assert_false(_decodes(_b(1, 0, 0, 1, 2, 0, 0, 0, 0)))


def _with_runs(runs: List[List[UInt8]]) -> List[UInt8]:
    """A class whose CPU profile holds the given runs and whose every other
    list is empty."""
    var out = _cat(_b(1), _varint(UInt64(len(runs))))
    for i in range(len(runs)):
        out = _cat(out, runs[i])
    return _cat(out, _rep(0, 6))


def _run(slots: List[UInt64], covered: UInt64, tail_peak: UInt64) -> List[UInt8]:
    """One kept run: its end, its slots, the seconds of its last slot and four
    counters."""
    var out = _cat(_varint(9), _varint(UInt64(len(slots))))
    for i in range(len(slots)):
        out = _cat(out, _varint(slots[i]))
    return _cat(
        out,
        _varint(covered),
        _varint(10),
        _varint(0),
        _varint(0),
        _varint(tail_peak),
    )


def _one(slot: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    out.append(slot)
    return out^


def _runs_of(run: List[UInt8], count: Int) -> List[List[UInt8]]:
    var out = List[List[UInt8]]()
    for _ in range(count):
        out.append(run.copy())
    return out^


def _slots(count: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for _ in range(count):
        out.append(1)
    return out^


def test_a_stored_class_holds_no_list_longer_than_a_class_keeps() raises:
    var two = List[UInt64]()
    two.append(4)
    two.append(5)
    var whole = _with_runs(_runs_of(_run(two, 2, 0), 1))
    assert_true(_decodes(whole))
    assert_false(_decodes(_with_runs(_runs_of(_run(two, 3, 0), 1))))
    assert_false(_decodes(_with_runs(_runs_of(_run(_one(4), 256, 0), 1))))
    assert_false(_decodes(_with_runs(_runs_of(_run(_one(UInt64(1) << 32), 2, 0), 1))))
    assert_false(_decodes(_with_runs(_runs_of(_run(_one(4), 2, UInt64(1) << 32), 1))))
    assert_false(_decodes(_with_runs(_runs_of(_run(_slots(65), 2, 0), 1))))
    assert_true(_decodes(_with_runs(_runs_of(_run(_slots(64), 2, 0), 1))))
    assert_false(_decodes(_with_runs(_runs_of(_run(_one(4), 2, 0), 65))))
    assert_true(_decodes(_with_runs(_runs_of(_run(_one(4), 2, 0), 64))))
    # 17 scores of the CPU profile, then the rest empty.
    var scores_17 = _cat(_b(1, 0), _varint(17), _repeat(_b(3, 4, 0), 17), _rep(0, 5))
    assert_false(_decodes(scores_17))
    var scores_16 = _cat(_b(1, 0), _varint(16), _repeat(_b(3, 4, 1), 16), _rep(0, 5))
    assert_true(_decodes(scores_16))
    # 17 flags in check 4's window, then in check 3's.
    var series_17 = _cat(_b(1, 0, 0), _varint(17), _rep(1, 17), _rep(0, 4))
    assert_false(_decodes(series_17))
    var series_16 = _cat(_b(1, 0, 0), _varint(16), _rep(1, 16), _rep(0, 4))
    assert_true(_decodes(series_16))
    var held_17 = _cat(_b(1, 0, 0, 0, 0, 0), _varint(17), _rep(0, 17), _b(0))
    assert_false(_decodes(held_17))


def main() raises:
    test_a_stored_class_round_trips()
    test_a_stored_class_that_is_not_exactly_one_record_does_not_decode()
    test_a_stored_class_holds_no_list_longer_than_a_class_keeps()
    print("test_stored_class: PASS")
