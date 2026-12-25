# =============================================================================
# test_prediction_api.mojo: what placement predicted for an attempt and the
# bytes it is kept in: a prediction reads back as written, its layout is
# fixed, a later release's field is skipped, and bytes it cannot read are no
# prediction.
#
# The ported tests of crates/js-types/tests/prediction.rs.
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


def _build(values: List[UInt64]) -> Slots:
    """The slots of `values`, which are exactly `PREDICTION_SLOTS` of them."""
    return Slots.new(values.copy()).value().copy()


def _ramp(start: UInt64, step: UInt64) -> Slots:
    """Slots of `start + slot * step`."""
    var values = List[UInt64]()
    for slot in range(PREDICTION_SLOTS):
        values.append(start + UInt64(slot) * step)
    return _build(values)


def _down(start: UInt64, step: UInt64) -> Slots:
    """Slots of `start - slot * step`."""
    var values = List[UInt64]()
    for slot in range(PREDICTION_SLOTS):
        values.append(start - UInt64(slot) * step)
    return _build(values)


def _wave(base: UInt64, modulus: UInt64, mult: UInt64) -> Slots:
    """Slots of `base + (slot % modulus) * mult`."""
    var values = List[UInt64]()
    for slot in range(PREDICTION_SLOTS):
        values.append(base + (UInt64(slot) % modulus) * mult)
    return _build(values)


def _zeros(n: Int) -> List[UInt64]:
    var values = List[UInt64]()
    for _ in range(n):
        values.append(0)
    return values^


def _u8(values: List[Int]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def _filled(value: Int, n: Int) -> List[Int]:
    var out = List[Int]()
    for _ in range(n):
        out.append(value)
    return out^


def _full() -> Prediction:
    """A prediction with every field set: a job its kind's curve booked, on a
    host with both tables."""
    return Prediction(
        1_764_000_000_123,
        CurveMode.On,
        CpuPrediction(
            4_250,
            CpuBasis.Curve(_ramp(250, 300)),
            True,
            Optional[Slots](_ramp(250, 300)),
        ),
        MemoryPrediction(16_384, MemoryBasis.Curve(_wave(2_048, 7, 512))),
        Optional[HostProjection](
            HostProjection(_down(90_000, 1_000), 3_500, 96_800)
        ),
        Optional[HostProjection](
            HostProjection(_ramp(200_000, 1), 12, 257_024)
        ),
    )


def _flat(var cpu: CpuBasis, var memory: MemoryBasis) -> Prediction:
    """A prediction of a flat job on a host with no table."""
    return Prediction(
        7,
        CurveMode.Shadow,
        CpuPrediction(22_000, cpu^, False, Optional[Slots]()),
        MemoryPrediction(4_096, memory^),
        Optional[HostProjection](),
        Optional[HostProjection](),
    )


def _reads_back(bytes: List[UInt8], expected: Prediction) -> Bool:
    var got = Prediction.decode(bytes)
    if not got:
        return False
    return got.value() == expected


def _is_none(bytes: List[UInt8]) -> Bool:
    return not Bool(Prediction.decode(bytes))


def _checks(bits: Int) -> CurveChecks:
    return CurveChecks(
        (bits & 1) != 0, (bits & 2) != 0, (bits & 4) != 0, (bits & 8) != 0
    )


def test_a_prediction_reads_back_as_written() raises:
    """Every kind of prediction reads back as it was written: each CPU basis
    (curve, named, no profile, gated with each set of failed checks), each
    memory basis, both modes, the flag set and not, a kind curve that booked,
    one that would have and none, and a host with and without each table."""
    var cases = List[Prediction]()
    cases.append(_full())
    for bits in range(16):
        cases.append(_flat(CpuBasis.Gated(_checks(bits)), MemoryBasis.Unscored()))
    cases.append(_flat(CpuBasis.Named(), MemoryBasis.Named()))
    cases.append(_flat(CpuBasis.NoProfile(), MemoryBasis.NoProfile()))
    cases.append(_flat(CpuBasis.Named(), MemoryBasis.HeldOut()))
    var cpu_only = _full()
    cpu_only.host_memory = Optional[HostProjection]()
    cases.append(cpu_only^)
    var memory_only = _full()
    memory_only.host_cpu = Optional[HostProjection]()
    memory_only.cpu.booked_by_curve = False
    cases.append(memory_only^)
    var class_curve = _full()
    class_curve.cpu.kind_curve = Optional[Slots]()
    cases.append(class_curve^)
    var kind_in_shadow = _flat(CpuBasis.NoProfile(), MemoryBasis.NoProfile())
    kind_in_shadow.cpu.kind_curve = Optional[Slots](_down(900, 1))
    cases.append(kind_in_shadow^)
    for i in range(len(cases)):
        assert_true(
            _reads_back(cases[i].encode(), cases[i]),
            "case " + String(i) + " does not read back",
        )


def test_slots_of_any_value_read_back_exactly() raises:
    """A slot of any value, the largest and a fall from it to 0 among them,
    reads back exactly. Catches a difference between slots that overflows."""
    var prediction = _full()
    var values = List[UInt64]()
    for slot in range(PREDICTION_SLOTS):
        var third = slot % 3
        if third == 0:
            values.append(UInt64.MAX)
        elif third == 1:
            values.append(0)
        else:
            values.append(UInt64.MAX // 3)
    prediction.cpu.basis = CpuBasis.Curve(_build(values))
    prediction.at_ms = UInt64.MAX
    assert_true(_reads_back(prediction.encode(), prediction))


def test_a_flat_prediction_has_a_fixed_layout() raises:
    """The bytes of a flat prediction, field by field: the format byte, then
    each field as its tag, its length and its value, in tag order. Pins the
    layout a later release reads."""
    var prediction = _flat(
        CpuBasis.Gated(CurveChecks(True, False, True, False)),
        MemoryBasis.Unscored(),
    )
    var expected = _u8(
        [
            1,  # format
            1, 1, 7,  # at_ms
            2, 1, 1,  # mode: shadow
            3, 3, 0xF0, 0xAB, 0x01,  # CPU flat: 22,000
            4, 2, 4, 0b0101,  # CPU basis: gated, scored and calibrated held
            6, 1, 0,  # CPU flags: not booked by curve
            7, 2, 0x80, 0x20,  # memory flat: 4,096 MiB
            8, 1, 4,  # memory basis: unscored
        ]
    )
    assert_true(prediction.encode() == expected, "the layout is fixed")


def test_a_curve_that_moves_little_takes_a_byte_a_slot() raises:
    """A slot that is the one before moved by 1 takes one byte: a curve's slots
    cost a byte each where it moves little."""
    var prediction = _flat(CpuBasis.NoProfile(), MemoryBasis.NoProfile())
    var before = len(prediction.encode())
    prediction.cpu.basis = CpuBasis.Curve(_wave(40, 2, 1))
    # The field's tag and its length (one byte for 65), and a byte a slot.
    assert_equal(len(prediction.encode()), before + 2 + PREDICTION_SLOTS)


def test_a_field_of_a_later_release_is_skipped() raises:
    """A field a later release adds, under a tag this one does not know, is
    skipped: the prediction around it reads as written."""
    var prediction = _full()
    var tags: List[Int] = [13, 99, 255]
    for i in range(3):
        var bytes = prediction.encode()
        bytes.extend(Span(_u8([tags[i], 3, 9, 9, 9])))
        assert_true(_reads_back(bytes, prediction), "tag " + String(tags[i]))


def _find3(bytes: List[UInt8], a: UInt8, b: UInt8, c: UInt8) -> Int:
    """The offset of the first `a, b, c` in `bytes`, -1 when there is none."""
    for i in range(len(bytes) - 2):
        if bytes[i] == a and bytes[i + 1] == b and bytes[i + 2] == c:
            return i
    return -1


def test_a_kind_curve_is_a_field_of_its_own_after_the_cpu_flags() raises:
    """The bytes of a kind curve: a field of its own, tag 12, after the CPU
    flags and before the memory fields, its slots written as a basis curve's
    are. A prediction with no kind curve has no such field, so that it is byte
    for byte what a release before the field wrote."""
    var prediction = _flat(CpuBasis.NoProfile(), MemoryBasis.NoProfile())
    var before = prediction.encode()
    prediction.cpu.kind_curve = Optional[Slots](_wave(40, 2, 1))
    var bytes = prediction.encode()
    var flags = _find3(before, 6, 1, 0) + 3
    var expected = List[UInt8]()
    for i in range(flags):
        expected.append(before[i])
    expected.extend(Span(_u8([12, PREDICTION_SLOTS, 80])))
    for slot in range(1, PREDICTION_SLOTS):
        expected.append(UInt8(2) if slot % 2 == 1 else UInt8(1))
    for i in range(flags, len(before)):
        expected.append(before[i])
    assert_true(bytes == expected, "the kind curve follows the CPU flags")
    for i in range(len(before) - 1):
        assert_false(before[i] == 12 and before[i + 1] == UInt8(PREDICTION_SLOTS))


def test_a_kind_curve_it_cannot_read_is_none_and_the_rest_reads() raises:
    """A kind curve this release cannot read (too few slots, bytes after its
    last slot, or none) reads as no kind curve, and the rest of the prediction
    reads as written: the field is a report's, and losing it loses no booking.
    Catches a decode that drops the whole prediction for it, and one that reads
    a curve with bytes left over."""
    var expected = _full()
    expected.cpu.kind_curve = Optional[Slots]()
    var good = expected.encode()
    var lengths = [PREDICTION_SLOTS - 1, PREDICTION_SLOTS + 1, 0]
    for i in range(3):
        var bytes = good.copy()
        bytes.append(12)
        bytes.append(UInt8(lengths[i]))
        for _ in range(lengths[i]):
            bytes.append(0)
        assert_true(_reads_back(bytes, expected), "length " + String(lengths[i]))


def test_flag_bits_it_does_not_know_are_ignored() raises:
    """A flags byte with bits this release does not know reads as its first bit
    says."""
    for booked in [False, True]:
        var prediction = _full()
        prediction.cpu.booked_by_curve = booked
        var bytes = prediction.encode()
        var at = -1
        for i in range(len(bytes) - 2):
            if bytes[i] == 6 and bytes[i + 1] == 1:
                at = i
                break
        assert_true(at >= 0, "the flags field is there")
        bytes[at + 2] |= 0b1111_1110
        assert_true(_reads_back(bytes, prediction), "booked " + String(booked))


def _without(flat: List[UInt8], tag: Int) -> List[UInt8]:
    """The format byte and every field of `flat` but the one of `tag`."""
    var out = List[UInt8]()
    out.append(1)
    var at = 1
    while at < len(flat):
        var field = flat[at]
        var n = Int(flat[at + 1])
        if Int(field) != tag:
            for k in range(2 + n):
                out.append(flat[at + k])
        at += 2 + n
    return out^


def _replace(flat: List[UInt8], tag: Int, value: List[Int]) -> List[UInt8]:
    """`flat` with the field of `tag` set to `value`."""
    var out = _without(flat, tag)
    out.append(UInt8(tag))
    out.append(UInt8(len(value)))
    out.extend(Span(_u8(value)))
    return out^


def _cpu_curve(flat: List[UInt8], n: Int) -> List[UInt8]:
    """`flat` with a CPU basis of curve and a curve field of `n` zero bytes."""
    var bytes = _replace(flat, 4, [1])
    bytes.append(5)
    bytes.append(UInt8(n))
    for _ in range(n):
        bytes.append(0)
    return bytes^


def test_bytes_it_cannot_read_are_no_prediction() raises:
    """Bytes this release cannot read are no prediction: no bytes, a later
    format byte, a field cut short, a length past the end, a varint over 64
    bits, a mode, basis or flag byte it does not know, a curve or host of too
    few slots or with no limit, a host field with bytes after its limit, and
    each field it needs missing."""
    var good = _full().encode()
    var later = good.copy()
    later[0] = 2
    # A field's length as a varint of ten bytes whose last carries more than
    # bit 63, and of eleven bytes.
    var over_63 = _u8([1, 1])
    over_63.extend(Span(_u8(_filled(0xFF, 9))))
    over_63.append(0x7F)
    var over_70 = _u8([1, 1])
    over_70.extend(Span(_u8(_filled(0xFF, 9))))
    over_70.extend(Span(_u8([0x81, 0])))
    var cut = List[UInt8]()
    for i in range(len(good) - 1):
        cut.append(good[i])
    var long = _u8([1, 1])
    long.extend(Span(_u8(_filled(0x80, 3))))
    var flat = _flat(CpuBasis.Named(), MemoryBasis.Named()).encode()
    var bad = List[List[UInt8]]()
    bad.append(List[UInt8]())
    bad.append(later^)
    bad.append(over_63^)
    bad.append(over_70^)
    bad.append(cut^)
    bad.append(long^)
    bad.append(_u8([1, 1, 5, 7]))
    bad.append(_replace(flat, 2, [3]))
    bad.append(_replace(flat, 2, [1, 1]))
    bad.append(_replace(flat, 4, [5]))
    bad.append(_replace(flat, 4, [1]))
    bad.append(_replace(flat, 4, [4]))
    bad.append(_replace(flat, 6, [0, 0]))
    bad.append(_replace(flat, 8, [6]))
    bad.append(_replace(flat, 8, [1]))
    bad.append(_replace(flat, 1, [0x80]))
    bad.append(_replace(flat, 1, [1, 2]))
    bad.append(_replace(flat, 10, _filled(0, 64)))
    bad.append(_replace(flat, 11, _filled(0, 66)))
    bad.append(_replace(flat, 11, _filled(0, 68)))
    bad.append(_cpu_curve(flat, 64))
    var needed: List[Int] = [1, 2, 3, 4, 6, 7, 8]
    for i in range(len(needed)):
        bad.append(_without(flat, needed[i]))
    for i in range(len(bad)):
        assert_true(_is_none(bad[i]), "case " + String(i) + " reads")
    # A curve of exactly 65 slots, and a host of 65 slots and two varints, read.
    assert_true(Bool(Prediction.decode(_cpu_curve(flat, 65))))
    assert_true(Bool(Prediction.decode(_replace(flat, 10, _filled(0, 67)))))


def test_slots_hold_sixty_five_values_and_a_host_adds_its_parts() raises:
    """Slots are exactly 65 values, a slot past the last reads the last, and a
    host's projection at a slot adds its charges, its residual and a booking."""
    assert_false(Bool(Slots.new(_zeros(64))))
    assert_false(Bool(Slots.new(_zeros(66))))
    var curve = _ramp(0, 1)
    assert_equal(curve.get(3), 3)
    assert_equal(curve.get(64), 64)
    assert_equal(curve.get(500), 64)
    assert_equal(len(curve.as_slice()), PREDICTION_SLOTS)
    var host = HostProjection(_ramp(0, 10), 5, 100)
    assert_equal(host.with_(2, 7), 32)
    var every = List[UInt64]()
    for _ in range(PREDICTION_SLOTS):
        every.append(UInt64.MAX)
    var full_host = HostProjection(_build(every), 1, 0)
    assert_equal(full_host.with_(0, 1), UInt64.MAX)


def test_a_job_is_predicted_its_curve_else_its_flat_number() raises:
    """A job is predicted its curve's value at a slot when it has one, else its
    flat number at every slot, for CPU and for memory."""
    var curved = _full()
    assert_equal(curved.cpu_at(2), 850)
    assert_equal(curved.memory_at(8), 2_560)
    var cpus = [
        CpuBasis.Named(),
        CpuBasis.NoProfile(),
        CpuBasis.Named(),
        CpuBasis.Gated(CurveChecks(False, True, True, True)),
    ]
    var memories = [
        MemoryBasis.Named(),
        MemoryBasis.NoProfile(),
        MemoryBasis.HeldOut(),
        MemoryBasis.Unscored(),
    ]
    for i in range(4):
        var prediction = _flat(cpus[i].copy(), memories[i].copy())
        assert_equal(prediction.cpu_at(5), 22_000)
        assert_equal(prediction.memory_at(64), 4_096)


def _names_are(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def test_failed_checks_and_modes_are_named() raises:
    """The names of the failed checks, in order, and the names of the modes."""
    var none = CurveChecks(True, True, True, True)
    assert_equal(len(none.failed()), 0)
    var every = CurveChecks(False, False, False, False)
    _names_are(
        every.failed(),
        [String("scored"), String("shaped"), String("calibrated"), String("usable")],
    )
    var some = CurveChecks(True, False, True, False)
    _names_are(some.failed(), [String("shaped"), String("usable")])
    assert_equal(String(CurveMode.Shadow.as_str()), "shadow")
    assert_equal(String(CurveMode.On.as_str()), "on")


def main() raises:
    test_a_prediction_reads_back_as_written()
    test_slots_of_any_value_read_back_exactly()
    test_a_flat_prediction_has_a_fixed_layout()
    test_a_curve_that_moves_little_takes_a_byte_a_slot()
    test_a_field_of_a_later_release_is_skipped()
    test_a_kind_curve_is_a_field_of_its_own_after_the_cpu_flags()
    test_a_kind_curve_it_cannot_read_is_none_and_the_rest_reads()
    test_flag_bits_it_does_not_know_are_ignored()
    test_bytes_it_cannot_read_are_no_prediction()
    test_slots_hold_sixty_five_values_and_a_host_adds_its_parts()
    test_a_job_is_predicted_its_curve_else_its_flat_number()
    test_failed_checks_and_modes_are_named()
    print("test_prediction_api: PASS")
