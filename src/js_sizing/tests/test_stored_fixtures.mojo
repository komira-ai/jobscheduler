# =============================================================================
# test_stored_fixtures.mojo: the stored records, byte for byte, against the
# fixture files the Rust crate `js-sizing` holds under
# crates/js-sizing/tests/fixtures/ (BUCK `test_data` stages them here).
#
# The Rust tests of crates/js-sizing/src/tests/fixtures.rs build the same
# values, by the same calls, and check the same bytes; each is ported here:
# a_lived_summary_encodes_to_the_bytes_of_its_version_3_record,
# a_version_2_summary_record_decodes_with_no_cpu_peak,
# a_version_1_summary_record_decodes_with_no_run_over_a_minute,
# stored_keys_encode_to_the_bytes_of_their_fixtures,
# a_lived_class_encodes_to_the_bytes_of_its_fixture,
# lived_memory_checks_encode_to_the_bytes_of_their_fixture,
# lived_tail_spans_encode_to_the_bytes_of_their_fixture and
# lived_run_curves_encode_to_the_bytes_of_their_fixture.
#
# A test with no Rust counterpart in that file:
# a_varint_not_in_its_shortest_form_decodes_to_none (the Rust tests of
# stored.rs cover it for every record; here it is held beside the fixtures).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    CPU_UNIT,
    Cfg,
    Day,
    GIB,
    HALF_LIFE_MS,
    HeldOut,
    Instance,
    Key,
    MEMORY_UNIT,
    MIB,
    Outcome,
    PlatformClass,
    Profile,
    Run,
    RunCurves,
    RunSeries,
    SeriesWindow,
    Shape,
    StoredClass,
    StoredMemoryChecks,
    StoredRunCurves,
    StoredTailSpans,
    Summaries,
    Summary,
    TailSpans,
    Unit,
    checksum,
    decode_summary,
    encode_summary,
)


comptime _DIR: String = "src/js_sizing/tests/fixtures/"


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


def _b(*values: UInt8) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _cat(*parts: List[UInt8]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(parts)):
        for k in range(len(parts[i])):
            out.append(parts[i][k])
    return out^


def _varint(value: UInt64) -> List[UInt8]:
    var out = List[UInt8]()
    var rest = value
    while rest >= 0x80:
        out.append(UInt8(rest & 0x7F) | 0x80)
        rest >>= 7
    out.append(UInt8(rest))
    return out^


def _text(text: String) -> List[UInt8]:
    var out = _varint(UInt64(text.byte_length()))
    for byte in text.as_bytes():
        out.append(byte)
    return out^


def _le64(value: UInt64) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(8):
        out.append(UInt8((value >> UInt64(8 * i)) & 0xFF))
    return out^


def _checked(var body: List[UInt8]) -> List[UInt8]:
    """`body` followed by its little-endian checksum."""
    var sum = checksum(body, len(body))
    body.extend(_le64(sum))
    return body^


def _older(v3: List[UInt8], version: UInt8, body: Int) -> List[UInt8]:
    """`v3` (a version 3 record) cut down to the older version `version`: its
    first `body` bytes after the version byte, then the checksum of the shorter
    record."""
    var out = _b(version)
    for i in range(1, body):
        out.append(v3[i])
    return _checked(out^)


def _zeroed(v3: List[UInt8], upto: Int) -> List[UInt8]:
    """The record `v3` has when its bytes from `upto` to its checksum are
    zeroed, which is what a decoded older record encodes back to."""
    var out = List[UInt8]()
    for i in range(len(v3) - 8):
        if i < upto:
            out.append(v3[i])
        else:
            out.append(0)
    return _checked(out^)


def _lived_key() -> Key:
    """A key's name for a summary: instance `main`, 64-bit Linux, cgroup basis,
    shape 7, cfg 5."""
    return Key(Instance("main"), PlatformClass("linux-x86_64"), Basis.Cgroup, Shape(7), Cfg(5))


def _lived_summary() raises -> Summary:
    """A summary that lived 300 runs over 15 days: successes of 2 to 90 s with
    peaks that wrap every ring, CPU means and peaks (some held, some
    pressured), one run that reached its booking, one that swapped, and two
    own-limit kills 130 runs apart (the second at the floor the first set) that
    raise the floor and set raise-only days."""
    var key = _lived_key()
    var bounds = Bounds.default()
    var summaries = Summaries()
    for i in range(300):
        var n = UInt64(i)
        var secs = 2 + n % 9
        if n % 4 == 0:
            secs = 70 + n % 40
        var mean = 250 + n * 53 % 1700
        var peak = Optional[UInt32]()
        if n % 7 != 0:
            peak = UInt32(mean + n * 29 % 900)
        var pressure = UInt16(50)
        if n % 11 == 0:
            pressure = 900
        var swap = UInt64(0)
        if n % 50 == 0:
            swap = 100 * MIB
        var hits = UInt64(0)
        if n % 41 == 0:
            hits = 1
        var run = Run(
            Outcome.Success,
            secs * 1000000,
            (200 + n * 37 % 1500) * MIB,
            4 * GIB,
            None,
            hits,
            swap,
            secs * mean * 1000,
            peak,
            pressure,
            n % 13 == 0,
        )
        if n == 120:
            run = Run(
                Outcome.OwnLimitKill, 2000000, 6 * GIB + GIB // 2 + n * MIB, 4 * GIB, 16 * GIB, 0, 0, 0, None, None, False
            )
        elif n == 250:
            run = Run(
                Outcome.OwnLimitKill, 2000000, 17 * GIB + n * MIB, 16 * GIB, 32 * GIB, 0, 0, 0, None, None, False
            )
        var day = Day(UInt32(100 + i // 20))
        _ = summaries.observe(key, run, day, bounds)
    var held = summaries.get(key)
    assert_true(Bool(held))
    return held.value().copy()


def test_a_lived_summary_encodes_to_the_bytes_of_its_version_3_record() raises:
    var summary = _lived_summary()
    assert_equal(summary.samples(), 300)
    assert_true(summary.cpu_n > 50)
    assert_true(summary.oom_floor() > 0)
    assert_true(summary.floor_anchor > 0)
    assert_true(Bool(summary.last_kill_n))
    assert_true(summary.raise_only_until.value > 0)
    for sample in summary.ring:
        assert_true(sample > 0)
    for cpu in summary.cpu_ring:
        assert_true(cpu > 0)
    var peaks = 0
    for peak in summary.cpu_peak_ring:
        if peak > 0:
            peaks += 1
    assert_true(peaks > 0)
    var minutes = 0
    for minute in summary.minute_ring:
        if minute > 0:
            minutes += 1
    assert_true(minutes > 0)
    var held = 0
    for chunk in summary.chunk_held:
        if chunk > 0:
            held += 1
    assert_true(held > 0)
    var file = _read("summary_v3.bin")
    assert_equal(len(file), 846)
    var bytes = encode_summary(summary)
    assert_true(_same(bytes, file))
    var decoded = decode_summary(file)
    assert_true(Bool(decoded))
    assert_true(decoded.value() == summary)
    assert_true(_same(encode_summary(decoded.value()), file))


def test_a_version_2_summary_record_decodes_with_no_cpu_peak() raises:
    var summary = _lived_summary()
    var v3 = encode_summary(summary)
    var file = _read("summary_v2.bin")
    assert_equal(len(file), 718)
    assert_true(_same(_older(v3, 2, 710), file))
    var decoded = decode_summary(file)
    assert_true(Bool(decoded))
    assert_false(decoded.value() == summary)
    assert_equal(decoded.value().samples(), summary.samples())
    assert_equal(decoded.value().oom_floor(), summary.oom_floor())
    assert_true(_same(encode_summary(decoded.value()), _zeroed(v3, 710)))


def test_a_version_1_summary_record_decodes_with_no_run_over_a_minute() raises:
    var summary = _lived_summary()
    var v3 = encode_summary(summary)
    var file = _read("summary_v1.bin")
    assert_equal(len(file), 686)
    assert_true(_same(_older(v3, 1, 678), file))
    var decoded = decode_summary(file)
    assert_true(Bool(decoded))
    assert_false(decoded.value() == summary)
    assert_equal(decoded.value().samples(), summary.samples())
    assert_equal(decoded.value().oom_floor(), summary.oom_floor())
    assert_true(_same(encode_summary(decoded.value()), _zeroed(v3, 678)))
    # A version 1 record is no version 2 record: the same bytes under another
    # version byte do not decode.
    var wrong = file.copy()
    wrong[0] = 2
    assert_false(Bool(decode_summary(wrong)))


def _key_with_cfg() -> Key:
    """The key of the fixture with a configuration: a non-ASCII instance, the
    Mac footprint (the flag set), a shape and a configuration hash that each
    need several bytes of a varint."""
    return Key(Instance("kbf-é"), PlatformClass("macos-arm64"), Basis.MacFootprint, Shape(300), Cfg(0x123456789ABC))


def _key_without_cfg() -> Key:
    """The key of the fixture with no configuration: the cgroup basis (the flag
    unset) and a shape past a varint's first byte."""
    return Key(
        Instance("main"), PlatformClass("linux-x86_64"), Basis.Cgroup, Shape(18446744073709551615), Optional[Cfg]()
    )


def test_stored_keys_encode_to_the_bytes_of_their_fixtures() raises:
    var with_file = _read("key_cfg.bin")
    var without_file = _read("key_no_cfg.bin")
    assert_true(_same(_key_with_cfg().encode(), with_file))
    assert_true(_same(_key_without_cfg().encode(), without_file))
    var with_cfg = Key.decode(with_file)
    assert_true(Bool(with_cfg))
    assert_true(with_cfg.value() == _key_with_cfg())
    assert_true(_same(with_cfg.value().encode(), with_file))
    var without = Key.decode(without_file)
    assert_true(Bool(without))
    assert_true(without.value() == _key_without_cfg())
    assert_true(_same(without.value().encode(), without_file))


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
    tail, scores, both windows with a set and an unset flag, and an end time
    that needs all ten bytes of a varint."""
    var series = SeriesWindow()
    var held_out = HeldOut()
    for n in range(20):
        series.push(n % 3 != 0)
        held_out.push(n % 4 == 0)
    return StoredClass(
        _learned(CPU_UNIT, 80, 150), series^, _learned(MEMORY_UNIT, 12, 40), held_out^, 18446744073709551615
    )


def test_a_lived_class_encodes_to_the_bytes_of_its_fixture() raises:
    var file = _read("class.bin")
    var class_ = _lived_class()
    assert_true(_same(class_.encode(), file))
    var decoded = StoredClass.decode(file)
    assert_true(Bool(decoded))
    assert_true(decoded.value() == class_)
    assert_true(_same(decoded.value().encode(), file))


def _lived_memory_checks() -> StoredMemoryChecks:
    """Windows that wrapped past 16 runs, with a mix of set and unset flags in
    each."""
    var checks = StoredMemoryChecks()
    for n in range(20):
        checks.series.push(n % 3 != 0)
        checks.scored.push(n % 2 == 0, n % 5 == 0)
    return checks^


def test_lived_memory_checks_encode_to_the_bytes_of_their_fixture() raises:
    var file = _read("memory_checks.bin")
    var checks = _lived_memory_checks()
    assert_true(_same(checks.encode(), file))
    var decoded = StoredMemoryChecks.decode(file)
    assert_true(Bool(decoded))
    assert_true(decoded.value() == checks)
    assert_true(_same(decoded.value().encode(), file))


def _lasting(points: List[UInt32], every: UInt32) -> RunSeries:
    """`points` as a series of `every` seconds whose run lasts exactly its
    points."""
    return RunSeries(every, points.copy(), UInt64(len(points)) * UInt64(every) * 1000000)


def _lived_tail_spans() -> StoredTailSpans:
    """The spans of four memory runs ending a minute apart: a compile that
    peaks early, a flat one, a ramp and a short one, in MiB that need one and
    two varint bytes."""
    var early = List[UInt32]()
    for _ in range(200):
        early.append(1024)
    for _ in range(100):
        early.append(10240)
    for _ in range(400):
        early.append(2048)
    var flat = List[UInt32]()
    for _ in range(140):
        flat.append(512)
    var ramp = List[UInt32]()
    for n in range(600):
        ramp.append(UInt32(100 + n * 3))
    var short = List[UInt32]()
    for _ in range(129):
        short.append(70)
    var runs = List[List[UInt32]]()
    runs.append(early^)
    runs.append(flat^)
    runs.append(ramp^)
    runs.append(short^)
    var every = List[UInt32]()
    every.append(1)
    every.append(1)
    every.append(2)
    every.append(1)
    var spans = TailSpans()
    for at in range(4):
        spans.learn(_lasting(runs[at], every[at]), 10 * HALF_LIFE_MS + UInt64(at) * 60000)
    return StoredTailSpans(spans^)


def test_lived_tail_spans_encode_to_the_bytes_of_their_fixture() raises:
    var file = _read("tail_spans.bin")
    var stored = _lived_tail_spans()
    assert_true(_same(stored.encode(), file))
    var decoded = StoredTailSpans.decode(file)
    assert_true(Bool(decoded))
    assert_true(decoded.value() == stored)
    assert_true(_same(decoded.value().encode(), file))


def _rep32(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _lived_run_curves() raises -> StoredRunCurves:
    """Series of runs of both resources: one of 20 points at 1 s, one of 75 at
    16 s ended at the largest time, one of 128 points, one with a partial last
    point, in each resource."""
    var cpu = RunCurves()
    var memory = RunCurves()
    var long = List[UInt32]()
    for n in range(75):
        long.append(UInt32(n * 7 % 300))
    var wide = List[UInt32]()
    for n in range(128):
        wide.append(4000000 + UInt32(n))
    var short = List[UInt32]()
    short.append(3)
    short.append(1)
    short.append(4)
    var points = List[List[UInt32]]()
    points.append(_rep32(9, 20))
    points.append(long^)
    points.append(wide^)
    points.append(short^)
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
    return StoredRunCurves(cpu^, memory^)


def test_lived_run_curves_encode_to_the_bytes_of_their_fixture() raises:
    var file = _read("run_curves.bin")
    var stored = _lived_run_curves()
    assert_true(_same(stored.encode(), file))
    var decoded = StoredRunCurves.decode(file)
    assert_true(Bool(decoded))
    assert_true(decoded.value() == stored)
    assert_true(_same(decoded.value().encode(), file))


def _key_record(shape: List[UInt8], cfg_flag: UInt8, cfg_hash: List[UInt8]) -> List[UInt8]:
    """A stored key of instance `main` on `linux-x86_64`, the cgroup basis, with
    its shape and configuration hash written as given."""
    return _cat(
        _b(1), _text("main"), _text("linux-x86_64"), _b(0), shape, _b(cfg_flag), cfg_hash
    )


def _class_record(ended: List[UInt8]) -> List[UInt8]:
    """The empty stored class with its end time written as given."""
    return _cat(_b(1, 0, 0, 0, 0, 0, 0), ended)


def test_a_varint_not_in_its_shortest_form_decodes_to_none() raises:
    # A key's shape 7: one byte decodes, the same value as two bytes does not.
    var short_shape = Key.decode(_key_record(_b(7), 0, _b(0)))
    assert_true(Bool(short_shape))
    assert_equal(short_shape.value().shape().value, 7)
    assert_false(Bool(Key.decode(_key_record(_b(0x87, 0x00), 0, _b(0)))))
    # A key's configuration hash 3, the same way.
    assert_true(Bool(Key.decode(_key_record(_b(7), 1, _b(3)))))
    assert_false(Bool(Key.decode(_key_record(_b(7), 1, _b(0x83, 0x00)))))
    # The length of a text written in two bytes.
    var long_length = _cat(_b(1, 0x84, 0x00), _b(109, 97, 105, 110), _text("linux-x86_64"), _b(0, 7, 0, 0))
    assert_false(Bool(Key.decode(long_length)))
    # A stored class's end time 5 in one byte decodes; as two bytes it does not.
    var short_end = StoredClass.decode(_class_record(_b(5)))
    assert_true(Bool(short_end))
    assert_equal(short_end.value().last_ended_ms, 5)
    assert_false(Bool(StoredClass.decode(_class_record(_b(0x85, 0x00)))))
    assert_true(Bool(StoredClass.decode(_class_record(_b(0)))))
    assert_false(Bool(StoredClass.decode(_class_record(_b(0x80, 0x00)))))
    # The fixture records have every varint in its shortest form, so they decode.
    assert_true(Bool(Key.decode(_read("key_cfg.bin"))))
    assert_true(Bool(StoredClass.decode(_read("class.bin"))))


def main() raises:
    test_a_lived_summary_encodes_to_the_bytes_of_its_version_3_record()
    test_a_version_2_summary_record_decodes_with_no_cpu_peak()
    test_a_version_1_summary_record_decodes_with_no_run_over_a_minute()
    test_stored_keys_encode_to_the_bytes_of_their_fixtures()
    test_a_lived_class_encodes_to_the_bytes_of_its_fixture()
    test_lived_memory_checks_encode_to_the_bytes_of_their_fixture()
    test_lived_tail_spans_encode_to_the_bytes_of_their_fixture()
    test_lived_run_curves_encode_to_the_bytes_of_their_fixture()
    test_a_varint_not_in_its_shortest_form_decodes_to_none()
    print("test_stored_fixtures: PASS")
