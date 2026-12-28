# =============================================================================
# test_history_outcome.mojo: the start, the prediction and the outcome of an
# ended-allocation row: their names and stored form after the memory series, a row
# from before them, names a later build adds, and the bytes a reader refuses.
#
# The port of crates/js-usage/src/history/prediction_tests.rs
# (a_start_and_a_prediction_are_stored_after_four_absent_slots,
# a_start_and_a_prediction_each_read_back_without_the_other,
# a_start_and_a_prediction_round_trip_beside_every_earlier_field,
# a_row_from_before_the_start_and_the_prediction_reads_with_none,
# a_prediction_that_cannot_be_read_reads_as_none_and_the_row_still_reads,
# a_truncated_start_or_prediction_is_refused_at_every_length,
# a_start_or_a_prediction_with_a_bad_presence_byte_is_refused,
# a_row_with_a_prediction_reads_back_through_the_history) and of
# crates/js-usage/src/history/outcome_tests.rs
# (each_outcome_state_and_reason_has_its_own_stable_name,
# an_outcome_alone_is_stored_after_six_absent_slots,
# every_outcome_round_trips_and_a_row_without_one_is_unchanged,
# rows_from_before_and_after_the_outcome_read_both_ways,
# names_a_later_build_adds_read_as_none_and_the_row_still_reads,
# a_bad_or_truncated_outcome_is_refused,
# a_row_with_an_outcome_reads_back_through_the_history).
#
# Catches: a slot left out, a start stored after the prediction, a length that is not
# the prediction's; a prediction that forces a start to be written as present; a byte
# written for an absent field; a row refused, or read as another row, for a prediction
# or a name a later build wrote; a reader that takes a partial prediction for a whole
# one; a name changed after release; an outcome stored before the prediction slot; a
# reason written for none; the slot before the outcome dropped when a start is
# present.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    CpuBasis,
    CpuPrediction,
    CpuSeries,
    CurveMode,
    HostProjection,
    MemoryBasis,
    MemoryPrediction,
    MemorySeries,
    PREDICTION_SLOTS,
    Prediction,
    Slots,
)
from js_usage import (
    EndedHistory,
    EndedRow,
    EndedRowError,
    JobOutcome,
    OutcomeReason,
    OutcomeState,
)
from js_usage._varint import put_varint
from js_usage.history_kit import (
    alloc,
    cat,
    fails_as,
    head,
    reads_as,
    row,
    tail_of,
    text_bytes,
    u16s,
    u32s,
    u8,
    zeros,
)
from js_usage.history_row import decode, encode
from js_usage.testkit import fresh_fake


def _slots(step: UInt64) -> Slots:
    var values = List[UInt64]()
    for i in range(PREDICTION_SLOTS):
        values.append(UInt64(i) * step)
    return Slots.new(values^).value().copy()


def _prediction() -> Prediction:
    """A curve for CPU, none for memory, one host."""
    return Prediction(
        1_800_000_000_000,
        CurveMode.On,
        CpuPrediction(2_000, CpuBasis.Curve(_slots(7)), True, Optional[Slots](_slots(5))),
        MemoryPrediction(512, MemoryBasis.Unscored()),
        Optional[HostProjection](HostProjection(_slots(3), 40, 8_800)),
        Optional[HostProjection](),
    )


def _with(started_ms: Optional[UInt64], prediction: Optional[Prediction]) -> EndedRow:
    var out = row(9)
    out.started_ms = started_ms
    out.prediction = prediction.copy()
    return out^


def _varint(value: UInt64) -> List[UInt8]:
    var out = List[UInt8]()
    put_varint(out, value)
    return out^


def _stored(prediction: Prediction) -> List[UInt8]:
    """The prediction as the row stores it: a byte 1, the length as a varint, the
    bytes."""
    var bytes = prediction.encode()
    return cat(cat(u8(1), _varint(UInt64(len(bytes)))), bytes)


def test_a_start_and_a_prediction_are_stored_after_four_absent_slots() raises:  # (ported)
    var full = _with(Optional[UInt64](1_800_000_000_123), Optional[Prediction](_prediction()))
    var bytes = encode(full)
    var base = encode(row(9))
    assert_true(head(bytes, len(base)) == base, msg="prefix")
    var tail = cat(cat(u8(0, 0, 0, 0, 1), _varint(1_800_000_000_123)), _stored(_prediction()))
    assert_true(tail_of(bytes, len(base)) == tail, msg="tail")
    assert_true(reads_as(bytes, full), msg="back")


def test_a_start_and_a_prediction_each_read_back_without_the_other() raises:  # (ported)
    var base = len(encode(row(9)))
    var started = _with(Optional[UInt64](300), Optional[Prediction]())
    var bytes = encode(started)
    assert_true(tail_of(bytes, base) == u8(0, 0, 0, 0, 1, 0xAC, 0x02), msg="start")
    assert_true(reads_as(bytes, started), msg="start back")
    var predicted = _with(Optional[UInt64](), Optional[Prediction](_prediction()))
    bytes = encode(predicted)
    var tail = cat(u8(0, 0, 0, 0, 0), _stored(_prediction()))
    assert_true(tail_of(bytes, base) == tail, msg="prediction")
    assert_true(reads_as(bytes, predicted), msg="prediction back")


def test_a_start_and_a_prediction_round_trip_beside_every_earlier_field() raises:  # (ported)
    var cpu = CpuSeries.new(1, u16s(3, 4), 2_000_000, False)
    var memory = MemorySeries.new(2, u32s(5, 6), 2_000_000, False)
    for a in range(2):
        for b in range(2):
            for c in range(2):
                for d in range(2):
                    var without = row(9)
                    if a == 1:
                        without.cpu_series = cpu.copy()
                    if b == 1:
                        without.class_ = Optional[String]("cell//pkg:name build")
                    if c == 1:
                        without.attempt = Optional[UInt32](2)
                    if d == 1:
                        without.memory_series = memory.copy()
                    var full = without.copy()
                    full.started_ms = Optional[UInt64](4)
                    full.prediction = Optional[Prediction](_prediction())
                    var bytes = encode(full)
                    assert_true(reads_as(bytes, full), msg="round trip")
                    var tail = cat(u8(1, 4), _stored(_prediction()))
                    var before = len(bytes) - len(tail)
                    assert_true(tail_of(bytes, before) == tail, msg="tail")
                    assert_true(reads_as(head(bytes, before), without), msg="before")
                    var older = encode(without)
                    var absent = 0
                    if d == 0:
                        absent += 1
                    if c == 0 and d == 0:
                        absent += 1
                    if b == 0 and c == 0 and d == 0:
                        absent += 1
                    if a == 0 and b == 0 and c == 0 and d == 0:
                        absent += 1
                    older = cat(older, zeros(absent))
                    assert_true(head(bytes, before) == older, msg="slots")


def test_a_row_from_before_the_start_and_the_prediction_reads_with_none() raises:  # (ported)
    assert_true(
        encode(_with(Optional[UInt64](), Optional[Prediction]())) == encode(row(9)),
        msg="bytes",
    )
    for slots in range(7):
        assert_true(
            reads_as(cat(encode(row(9)), zeros(slots)), row(9)),
            msg=String(slots) + " slots",
        )


def test_a_prediction_that_cannot_be_read_reads_as_none_and_the_row_still_reads() raises:  # (ported)
    var bytes = encode(_with(Optional[UInt64](7), Optional[Prediction]()))
    var unreadable = List[List[UInt8]]()
    unreadable.append(u8(0xEE, 1, 2))
    unreadable.append(List[UInt8]())
    for i in range(len(unreadable)):
        var tail = cat(cat(u8(1), _varint(UInt64(len(unreadable[i])))), unreadable[i])
        assert_true(
            reads_as(cat(bytes, tail), _with(Optional[UInt64](7), Optional[Prediction]())),
            msg="unreadable " + String(i),
        )
    var later = cat(_prediction().encode(), u8(40, 1, 9))
    bytes = cat(bytes, cat(cat(u8(1), _varint(UInt64(len(later)))), later))
    var got = decode(bytes)
    assert_true(got.started_ms.value() == 7, msg="start")
    var want = Prediction.decode(later)
    assert_true(Bool(want) and Bool(got.prediction), msg="later tag read")
    assert_true(got.prediction.value() == want.value(), msg="later tag")


def test_a_truncated_start_or_prediction_is_refused_at_every_length() raises:  # (ported)
    var bytes = encode(_with(Optional[UInt64](1_800_000_000_123), Optional[Prediction](_prediction())))
    var start = len(encode(row(9))) + 4
    assert_true(reads_as(head(bytes, start), row(9)), msg="at the start")
    # The start's presence byte and its varint.
    var after_start = start + 1 + len(_varint(1_800_000_000_123))
    for cut in range(start + 1, len(bytes)):
        if cut == after_start:
            assert_true(
                reads_as(
                    head(bytes, cut),
                    _with(Optional[UInt64](1_800_000_000_123), Optional[Prediction]()),
                ),
                msg="after the start",
            )
            continue
        assert_true(
            fails_as(head(bytes, cut), EndedRowError.truncated()),
            msg="cut at " + String(cut),
        )


def test_a_start_or_a_prediction_with_a_bad_presence_byte_is_refused() raises:  # (ported)
    var base = encode(row(9))
    assert_true(
        fails_as(cat(base, u8(0, 0, 0, 0, 2)), EndedRowError.field("started_ms")),
        msg="start",
    )
    assert_true(
        fails_as(cat(base, u8(0, 0, 0, 0, 0, 2)), EndedRowError.field("prediction")),
        msg="prediction",
    )


def test_a_row_with_a_prediction_reads_back_through_the_history() raises:  # (ported)
    var store = fresh_fake()
    var history = EndedHistory(store)
    var held = _with(Optional[UInt64](5), Optional[Prediction](_prediction()))
    held.id = alloc("7-124")
    var plain = _with(Optional[UInt64](), Optional[Prediction]())
    assert_true(history.put(plain), msg="put without")
    assert_true(history.put(held), msg="put with")
    var got = history.range(0, UInt64.MAX, 10)
    assert_equal(got.skipped, UInt64(0))
    assert_equal(len(got.rows), 2)
    assert_true(got.rows[0] == plain)
    assert_true(got.rows[1] == held)


def _run(state: OutcomeState, reason: Optional[OutcomeReason]) -> JobOutcome:
    return JobOutcome(state=state, reason=reason)


def _ending(end: Optional[JobOutcome]) -> EndedRow:
    var out = row(9)
    out.end = end.copy()
    return out^


def _names(state: String, reason: String) -> List[UInt8]:
    """An outcome as the row stores it after its presence byte: the state's name
    and the reason's name (empty for none), each a length byte and its bytes."""
    var out = u8(state.byte_length())
    out = cat(out, text_bytes(state))
    out.append(UInt8(reason.byte_length()))
    return cat(out, text_bytes(reason))


def _after_slots(tail: List[UInt8]) -> List[UInt8]:
    """The row's bytes followed by the six absent slots before the outcome and
    `tail`."""
    return cat(cat(encode(row(9)), zeros(6)), tail)


def test_each_outcome_state_and_reason_has_its_own_stable_name() raises:  # (ported)
    var states = OutcomeState.all()
    var state_names = List[String]()
    state_names.append("succeeded")
    state_names.append("failed")
    state_names.append("cancelled")
    state_names.append("lost")
    state_names.append("failed-to-start")
    assert_equal(len(states), len(state_names))
    for i in range(len(states)):
        assert_equal(states[i].name(), state_names[i])
        assert_equal(String(states[i]), state_names[i])
        var back = OutcomeState.from_name(states[i].name())
        assert_true(Bool(back) and back.value() == states[i])
    var reasons = OutcomeReason.all()
    var reason_names = List[String]()
    reason_names.append("exit")
    reason_names.append("wall-limit")
    reason_names.append("memory")
    reason_names.append("cancelled")
    reason_names.append("input-failed")
    reason_names.append("host-memory")
    assert_equal(len(reasons), len(reason_names))
    for i in range(len(reasons)):
        assert_equal(reasons[i].name(), reason_names[i])
        assert_equal(String(reasons[i]), reason_names[i])
        var back = OutcomeReason.from_name(reasons[i].name())
        assert_true(Bool(back) and back.value() == reasons[i])
    var unknown = List[String]()
    unknown.append("")
    unknown.append("queued")
    unknown.append("Succeeded")
    unknown.append("exited")
    for i in range(len(unknown)):
        assert_false(Bool(OutcomeState.from_name(unknown[i])), msg=unknown[i])
        assert_false(Bool(OutcomeReason.from_name(unknown[i])), msg=unknown[i])


def test_an_outcome_alone_is_stored_after_six_absent_slots() raises:  # (ported)
    var ends = List[JobOutcome]()
    ends.append(_run(OutcomeState.Succeeded, Optional[OutcomeReason](OutcomeReason.Exit)))
    ends.append(_run(OutcomeState.Failed, Optional[OutcomeReason](OutcomeReason.Exit)))
    ends.append(_run(OutcomeState.FailedToStart, Optional[OutcomeReason]()))
    var states = List[String]()
    states.append("succeeded")
    states.append("failed")
    states.append("failed-to-start")
    var reasons = List[String]()
    reasons.append("exit")
    reasons.append("exit")
    reasons.append("")
    for i in range(len(ends)):
        var one = _ending(Optional[JobOutcome](ends[i].copy()))
        var bytes = encode(one)
        assert_true(bytes == _after_slots(cat(u8(1), _names(states[i], reasons[i]))), msg=states[i])
        assert_true(reads_as(bytes, one), msg=states[i] + " back")


def test_every_outcome_round_trips_and_a_row_without_one_is_unchanged() raises:  # (ported)
    assert_true(encode(_ending(Optional[JobOutcome]())) == encode(row(9)), msg="no outcome")
    var started = _ending(Optional[JobOutcome]())
    started.started_ms = Optional[UInt64](7)
    var started_bytes = encode(started)
    var states = OutcomeState.all()
    var reasons = List[Optional[OutcomeReason]]()
    reasons.append(Optional[OutcomeReason]())
    var every = OutcomeReason.all()
    for i in range(len(every)):
        reasons.append(Optional[OutcomeReason](every[i]))
    for i in range(len(states)):
        for j in range(len(reasons)):
            var end = Optional[JobOutcome](_run(states[i], reasons[j]))
            var bare = _ending(end)
            assert_true(reads_as(encode(bare), bare), msg="round trip")
            var with_start = started.copy()
            with_start.end = end.copy()
            var bytes = encode(with_start)
            assert_true(head(bytes, len(started_bytes)) == started_bytes, msg="prefix")
            assert_equal(bytes[len(started_bytes)], UInt8(0))
            assert_true(reads_as(bytes, with_start), msg="start back")


def test_rows_from_before_and_after_the_outcome_read_both_ways() raises:  # (ported)
    for slots in range(7):
        assert_true(
            reads_as(cat(encode(row(9)), zeros(slots)), row(9)),
            msg=String(slots) + " slots",
        )
    var end = Optional[JobOutcome](_run(OutcomeState.Failed, Optional[OutcomeReason](OutcomeReason.Memory)))
    var bytes = encode(_ending(end))
    var older = _after_slots(List[UInt8]())
    assert_true(head(bytes, len(older)) == older, msg="prefix")
    assert_true(reads_as(older, row(9)), msg="an older build's fields")
    older = cat(cat(older, u8(1)), _names("failed", "memory"))
    assert_true(bytes == older, msg="the outcome follows")
    var later = cat(bytes, u8(1, 3, 9, 9, 9))
    assert_true(reads_as(later, _ending(end)), msg="a later field")


def test_names_a_later_build_adds_read_as_none_and_the_row_still_reads() raises:  # (ported)
    assert_true(
        reads_as(_after_slots(cat(u8(1), _names("paused", "exit"))), row(9)),
        msg="state",
    )
    var failed = Optional[JobOutcome](_run(OutcomeState.Failed, Optional[OutcomeReason]()))
    assert_true(
        reads_as(_after_slots(cat(u8(1), _names("failed", "preempted"))), _ending(failed)),
        msg="reason",
    )


def test_a_bad_or_truncated_outcome_is_refused() raises:  # (ported)
    assert_true(
        fails_as(_after_slots(u8(2)), EndedRowError.field("end")), msg="presence"
    )
    var end = Optional[JobOutcome](_run(OutcomeState.Succeeded, Optional[OutcomeReason](OutcomeReason.Exit)))
    var bytes = encode(_ending(end))
    var start = len(_after_slots(List[UInt8]())) + 1
    for cut in range(start, len(bytes)):
        assert_true(
            fails_as(head(bytes, cut), EndedRowError.truncated()),
            msg="cut at " + String(cut),
        )
    assert_true(
        fails_as(_after_slots(u8(1, 1, 0xFF, 0)), EndedRowError.field("end")),
        msg="not UTF-8",
    )


def test_a_row_with_an_outcome_reads_back_through_the_history() raises:  # (ported)
    var store = fresh_fake()
    var history = EndedHistory(store)
    var end = Optional[JobOutcome](_run(OutcomeState.Succeeded, Optional[OutcomeReason](OutcomeReason.Exit)))
    var with_end = _ending(end)
    with_end.id = alloc("7-124")
    assert_true(history.put(_ending(Optional[JobOutcome]())), msg="put without")
    assert_true(history.put(with_end), msg="put with")
    var got = history.range(0, UInt64.MAX, 10)
    assert_equal(got.skipped, UInt64(0))
    assert_equal(len(got.rows), 2)
    assert_true(got.rows[0] == _ending(Optional[JobOutcome]()))
    assert_true(got.rows[1] == with_end)


def test_a_job_outcome_writes_its_state_and_reason() raises:
    var one = _run(OutcomeState.Lost, Optional[OutcomeReason](OutcomeReason.WallLimit))
    assert_equal(String(one), "JobOutcome { state: lost, reason: wall-limit }")
    var none = _run(OutcomeState.Lost, Optional[OutcomeReason]())
    assert_equal(String(none), "JobOutcome { state: lost, reason: None }")
    assert_true(one != none)


def main() raises:
    test_a_start_and_a_prediction_are_stored_after_four_absent_slots()
    test_a_start_and_a_prediction_each_read_back_without_the_other()
    test_a_start_and_a_prediction_round_trip_beside_every_earlier_field()
    test_a_row_from_before_the_start_and_the_prediction_reads_with_none()
    test_a_prediction_that_cannot_be_read_reads_as_none_and_the_row_still_reads()
    test_a_truncated_start_or_prediction_is_refused_at_every_length()
    test_a_start_or_a_prediction_with_a_bad_presence_byte_is_refused()
    test_a_row_with_a_prediction_reads_back_through_the_history()
    test_each_outcome_state_and_reason_has_its_own_stable_name()
    test_an_outcome_alone_is_stored_after_six_absent_slots()
    test_every_outcome_round_trips_and_a_row_without_one_is_unchanged()
    test_rows_from_before_and_after_the_outcome_read_both_ways()
    test_names_a_later_build_adds_read_as_none_and_the_row_still_reads()
    test_a_bad_or_truncated_outcome_is_refused()
    test_a_row_with_an_outcome_reads_back_through_the_history()
    test_a_job_outcome_writes_its_state_and_reason()
    print("test_history_outcome: PASS")
