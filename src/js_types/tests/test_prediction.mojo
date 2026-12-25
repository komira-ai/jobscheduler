# =============================================================================
# test_prediction.mojo: the bytes of a prediction, field by field, for what
# the round-trip tests of test_prediction_api.mojo leave unsaid: the width of
# a number, the tag and value of each basis and mode, a slot written as the
# zigzag of its step, a host table's place, and a memory curve's length.
#
# crates/js-types/src/prediction.rs has no tests of its own; these show the
# bytes `Prediction.encode` writes and `Prediction.decode` reads.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_types import (
    CpuBasis,
    CpuPrediction,
    CurveChecks,
    CurveMode,
    HostProjection,
    MemoryBasis,
    MemoryPrediction,
    PREDICTION_SLOTS,
    Prediction,
    Slots,
)


def _u8(values: List[Int]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _zeros(n: Int) -> List[Int]:
    var out = List[Int]()
    for _ in range(n):
        out.append(0)
    return out^


def _cat(a: List[Int], b: List[Int]) -> List[Int]:
    var out = a.copy()
    out.extend(Span(b))
    return out^


def _slots(first: UInt64, rest: UInt64) -> Slots:
    """Slots of `first` and then `rest` in every other."""
    var values = List[UInt64]()
    values.append(first)
    for _ in range(1, PREDICTION_SLOTS):
        values.append(rest)
    return Slots.new(values^).value().copy()


def _prediction(
    at_ms: UInt64,
    mode: CurveMode,
    var cpu: CpuBasis,
    booked: Bool,
    var memory: MemoryBasis,
) -> Prediction:
    return Prediction(
        at_ms,
        mode,
        CpuPrediction(22_000, cpu^, booked, Optional[Slots]()),
        MemoryPrediction(4_096, memory^),
        Optional[HostProjection](),
        Optional[HostProjection](),
    )


def _bytes_are(p: Prediction, want: List[Int], what: String) raises:
    assert_true(p.encode() == _u8(want), what)


# The fields every prediction below carries after its time, mode and CPU
# basis: the flat CPU number and, after the flags, the flat memory.
def _cpu_flat() -> List[Int]:
    return [3, 3, 0xF0, 0xAB, 0x01]


def _memory_flat() -> List[Int]:
    return [7, 2, 0x80, 0x20]


def test_a_number_is_written_in_seven_bit_groups() raises:
    """A time under 128 takes one byte, 128 two, 16384 three, and the largest
    ten, each as seven bits at a time, low group first; each reads back."""
    var times: List[UInt64] = [UInt64(0), 127, 128, 16_384, UInt64.MAX]
    var fields: List[List[Int]] = [
        [1, 1, 0],
        [1, 1, 127],
        [1, 2, 0x80, 0x01],
        [1, 3, 0x80, 0x80, 0x01],
        [1, 10, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01],
    ]
    for i in range(len(times)):
        var p = _prediction(
            times[i],
            CurveMode.Shadow,
            CpuBasis.NoProfile(),
            False,
            MemoryBasis.NoProfile(),
        )
        var bytes = p.encode()
        var want = _u8(fields[i])
        for k in range(len(want)):
            assert_equal(bytes[1 + k], want[k], "time " + String(times[i]))
        var got = Prediction.decode(bytes)
        assert_true(Bool(got))
        assert_equal(got.value().at_ms, times[i])


def test_each_basis_and_mode_is_one_byte_of_its_own() raises:
    """The mode and each CPU and memory basis are one byte: shadow 1, on 2;
    CPU named 2, no profile 3; memory named 2, no profile 3, unscored 4, held
    out 5; and the flags byte is 1 when the job was booked by its curve."""
    var head: List[Int] = [1, 1, 1, 7]
    var shadow: List[Int] = [2, 1, 1]
    var on: List[Int] = [2, 1, 2]
    var tail = _cat(_cpu_flat(), [4, 1, 2])
    _bytes_are(
        _prediction(
            7, CurveMode.Shadow, CpuBasis.Named(), False, MemoryBasis.Named()
        ),
        _cat(
            _cat(head, shadow),
            _cat(
                _cat(tail, [6, 1, 0]), _cat(_memory_flat(), [8, 1, 2])
            ),
        ),
        "named and named",
    )
    _bytes_are(
        _prediction(
            7,
            CurveMode.On,
            CpuBasis.NoProfile(),
            True,
            MemoryBasis.HeldOut(),
        ),
        _cat(
            _cat(head, on),
            _cat(
                _cat(_cpu_flat(), [4, 1, 3]),
                _cat(_cat([6, 1, 1], _memory_flat()), [8, 1, 5]),
            ),
        ),
        "no profile and held out, on, booked by curve",
    )
    _bytes_are(
        _prediction(
            7,
            CurveMode.Shadow,
            CpuBasis.Gated(CurveChecks(True, True, True, True)),
            False,
            MemoryBasis.NoProfile(),
        ),
        _cat(
            _cat(head, shadow),
            _cat(
                _cat(_cpu_flat(), [4, 2, 4, 15]),
                _cat(_cat([6, 1, 0], _memory_flat()), [8, 1, 3]),
            ),
        ),
        "gated with all four checks held, memory no profile",
    )


def test_a_slot_is_the_zigzag_of_its_step_from_the_slot_before() raises:
    """A curve's first slot is written as the zigzag of its distance from 0 and
    each later one of its distance from the one before: a step of +1 is 2, of
    0 is 0, of -1 is 1, and 64 (a zigzag of 128) takes two bytes."""
    var stepped = List[UInt64]()
    stepped.append(1)
    stepped.append(0)
    for _ in range(2, PREDICTION_SLOTS):
        stepped.append(0)
    var small = _prediction(
        7,
        CurveMode.Shadow,
        CpuBasis.Curve(Slots.new(stepped^).value().copy()),
        False,
        MemoryBasis.Named(),
    )
    var curve = _cat([2, 1], _zeros(63))
    _bytes_are(
        small,
        _cat(
            _cat([1, 1, 1, 7, 2, 1, 1], _cpu_flat()),
            _cat(
                _cat([4, 1, 1, 5, 65], curve),
                _cat(_cat([6, 1, 0], _memory_flat()), [8, 1, 2]),
            ),
        ),
        "a curve of 1, 0, 0, ...",
    )
    var wide = _prediction(
        7,
        CurveMode.Shadow,
        CpuBasis.Curve(_slots(64, 64)),
        False,
        MemoryBasis.Named(),
    )
    _bytes_are(
        wide,
        _cat(
            _cat([1, 1, 1, 7, 2, 1, 1], _cpu_flat()),
            _cat(
                _cat([4, 1, 1, 5, 66, 0x80, 0x01], _zeros(64)),
                _cat(_cat([6, 1, 0], _memory_flat()), [8, 1, 2]),
            ),
        ),
        "a curve of 64, 64, 64, ...",
    )


def test_a_host_table_is_its_slots_then_its_residual_then_its_limit() raises:
    """A host's CPU table is the field of tag 10 and its memory table of tag
    11, after the memory basis, each its 65 slots, its residual and its limit
    as numbers."""
    var p = _prediction(
        7,
        CurveMode.Shadow,
        CpuBasis.Named(),
        False,
        MemoryBasis.Named(),
    )
    p.host_cpu = Optional[HostProjection](
        HostProjection(_slots(0, 0), 5, 100)
    )
    p.host_memory = Optional[HostProjection](
        HostProjection(_slots(0, 0), 300, 1)
    )
    var base = _cat(
        _cat([1, 1, 1, 7, 2, 1, 1], _cat(_cpu_flat(), [4, 1, 2])),
        _cat(_cat([6, 1, 0], _memory_flat()), [8, 1, 2]),
    )
    var cpu = _cat(_cat([10, 67], _zeros(65)), [5, 100])
    var memory = _cat(_cat([11, 68], _zeros(65)), [0xAC, 0x02, 1])
    _bytes_are(p, _cat(base, _cat(cpu, memory)), "both host tables")
    var got = Prediction.decode(p.encode())
    assert_true(Bool(got))
    assert_true(got.value() == p)
    assert_equal(got.value().host_memory.value().residual, 300)
    assert_equal(got.value().host_cpu.value().limit, 100)


def test_a_memory_curve_is_read_at_exactly_65_slots() raises:
    """A memory basis of curve needs its curve field: one of 64 slots is no
    prediction, one of 65 reads, and the curve is the memory's own."""
    var good = _prediction(
        7,
        CurveMode.Shadow,
        CpuBasis.Named(),
        False,
        MemoryBasis.Curve(_slots(3, 3)),
    ).encode()
    var got = Prediction.decode(good)
    assert_true(Bool(got))
    assert_equal(got.value().memory_at(0), 3)
    assert_equal(got.value().memory_at(64), 3)
    assert_equal(got.value().cpu_at(0), 22_000)
    # The memory curve is the last field: cut it to 64 slots and fix its length.
    var short = List[UInt8]()
    var at = len(good) - 2 - 65  # tag 9, length 65, then the 65 slot bytes
    assert_equal(good[at], 9)
    for i in range(at):
        short.append(good[i])
    short.append(9)
    short.append(64)
    for i in range(at + 2, at + 2 + 64):
        short.append(good[i])
    assert_false(Bool(Prediction.decode(short)), "64 slots is no curve")


def test_each_basis_answers_its_own_test_and_is_written_as_its_name() raises:
    """Each basis of CPU and memory answers its own `is_` test and no other,
    compares by its variant and what it carries, and is written as its
    variant; a mode is written as its variant and named as the flag spells."""
    var cpus = [
        CpuBasis.Curve(_slots(1, 2)),
        CpuBasis.Named(),
        CpuBasis.NoProfile(),
        CpuBasis.Gated(CurveChecks(True, False, True, False)),
    ]
    var cpu_names: List[String] = ["Curve", "Named", "NoProfile", "Gated"]
    for i in range(4):
        assert_equal(String(cpus[i]), String(cpu_names[i]))
        assert_equal(cpus[i].is_curve(), i == 0)
        assert_equal(cpus[i].is_named(), i == 1)
        assert_equal(cpus[i].is_no_profile(), i == 2)
        assert_equal(cpus[i].is_gated(), i == 3)
        for k in range(4):
            assert_equal(cpus[i] == cpus[k], i == k)
    assert_false(CpuBasis.Curve(_slots(1, 2)) == CpuBasis.Curve(_slots(1, 3)))
    assert_false(
        CpuBasis.Gated(CurveChecks(True, False, True, False))
        == CpuBasis.Gated(CurveChecks(True, True, True, False))
    )
    var memories = [
        MemoryBasis.Curve(_slots(1, 2)),
        MemoryBasis.Named(),
        MemoryBasis.NoProfile(),
        MemoryBasis.Unscored(),
        MemoryBasis.HeldOut(),
    ]
    var memory_names: List[String] = ["Curve", "Named", "NoProfile", "Unscored", "HeldOut"]
    for i in range(5):
        assert_equal(String(memories[i]), String(memory_names[i]))
        assert_equal(memories[i].is_curve(), i == 0)
        assert_equal(memories[i].is_named(), i == 1)
        assert_equal(memories[i].is_no_profile(), i == 2)
        assert_equal(memories[i].is_unscored(), i == 3)
        assert_equal(memories[i].is_held_out(), i == 4)
        for k in range(5):
            assert_equal(memories[i] == memories[k], i == k)
    assert_false(
        MemoryBasis.Curve(_slots(1, 2)) == MemoryBasis.Curve(_slots(1, 3))
    )
    assert_equal(String(CurveMode.Shadow), "Shadow")
    assert_equal(String(CurveMode.On), "On")
    assert_true(CurveMode.Shadow == CurveMode.Shadow)
    assert_false(CurveMode.Shadow == CurveMode.On)


def test_a_prediction_equals_its_copy_until_a_field_differs() raises:
    """A prediction is equal to its copy and differs when its time, mode,
    CPU, memory, kind curve or either host table differs."""
    var p = _prediction(
        7, CurveMode.Shadow, CpuBasis.Named(), False, MemoryBasis.Named()
    )
    p.host_cpu = Optional[HostProjection](HostProjection(_slots(0, 0), 5, 100))
    assert_true(p == p.copy())
    var other = p.copy()
    other.at_ms = 8
    assert_false(p == other)
    other = p.copy()
    other.mode = CurveMode.On
    assert_false(p == other)
    other = p.copy()
    other.cpu.flat_millis = 1
    assert_false(p == other)
    other = p.copy()
    other.cpu.booked_by_curve = True
    assert_false(p == other)
    other = p.copy()
    other.cpu.kind_curve = Optional[Slots](_slots(1, 1))
    assert_false(p == other)
    var with_kind = other.copy()
    assert_true(with_kind == other)
    with_kind.cpu.kind_curve = Optional[Slots](_slots(1, 2))
    assert_false(with_kind == other)
    other = p.copy()
    other.memory.flat_mib = 1
    assert_false(p == other)
    other = p.copy()
    other.host_cpu = Optional[HostProjection]()
    assert_false(p == other)
    other = p.copy()
    other.host_cpu = Optional[HostProjection](HostProjection(_slots(0, 0), 6, 100))
    assert_false(p == other)
    other = p.copy()
    other.host_cpu = Optional[HostProjection](HostProjection(_slots(0, 0), 5, 101))
    assert_false(p == other)
    other = p.copy()
    other.host_memory = Optional[HostProjection](
        HostProjection(_slots(0, 0), 5, 100)
    )
    assert_false(p == other)


def test_a_projection_adds_up_to_the_largest_number_and_no_more() raises:
    """A host's projection at a slot saturates at the largest number when the
    charges, the residual and the booking together pass it, whichever sum
    passes it first."""
    var host = HostProjection(_slots(UInt64.MAX, UInt64.MAX), 1, 0)
    assert_equal(host.with_(0, 0), UInt64.MAX)
    assert_equal(host.with_(3, 5), UInt64.MAX)
    var low = HostProjection(_slots(1, 1), UInt64.MAX - 1, 0)
    assert_equal(low.with_(0, 0), UInt64.MAX)
    assert_equal(low.with_(0, 1), UInt64.MAX)
    assert_equal(HostProjection(_slots(1, 1), 2, 0).with_(0, 3), 6)


def main() raises:
    test_a_number_is_written_in_seven_bit_groups()
    test_each_basis_and_mode_is_one_byte_of_its_own()
    test_a_slot_is_the_zigzag_of_its_step_from_the_slot_before()
    test_a_host_table_is_its_slots_then_its_residual_then_its_limit()
    test_a_memory_curve_is_read_at_exactly_65_slots()
    test_each_basis_answers_its_own_test_and_is_written_as_its_name()
    test_a_prediction_equals_its_copy_until_a_field_differs()
    test_a_projection_adds_up_to_the_largest_number_and_no_more()
    print("test_prediction: PASS")
