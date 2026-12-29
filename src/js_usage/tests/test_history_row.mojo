# =============================================================================
# test_history_row.mojo: the allocation id, the stored names and the stored form of
# an ended-allocation row.
#
# The port of the row tests of crates/js-usage/src/history/tests.rs:
# an_allocation_id_is_one_to_63_bytes_of_the_job_id_alphabet,
# a_lease_names_its_allocation_by_its_decimal_text,
# every_reason_and_drain_outcome_has_its_own_stable_name,
# a_row_round_trips_with_every_field_present_and_absent,
# the_bytes_of_a_row_are_pinned,
# bytes_after_the_known_fields_are_a_later_builds_fields_and_are_ignored,
# a_row_of_another_version_is_refused, a_truncated_row_is_refused_at_every_length,
# a_field_this_build_does_not_read_is_refused_by_name and
# numbers_out_of_range_are_refused.
#
# Catches: an id that could break a key accepted; a stored name changed or shared
# by two values; a field lost, swapped or misread on the way through; a changed byte
# layout (a stored row must stay readable across releases); a reader that refuses a
# row a later build wrote with a field added at the end; a row of another version
# read as this one; a short value decoding to a partial row; a value a field cannot
# hold read as some value; a varint wrapping silently.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import CpuSeries, LeaseId, MemorySeries
from js_usage import (
    AllocationId,
    BadAllocationId,
    Booked,
    DrainOutcome,
    EndedReason,
    EndedRow,
    EndedRowError,
    MAX_ALLOCATION_ID_LEN,
)
from js_usage.history_kit import (
    bare,
    cat,
    fails_as,
    head,
    pinned,
    pinned_bytes,
    reads_as,
    row,
    splice,
    text_bytes,
    u16s,
    u32s,
    u8,
    zeros,
)
from js_usage.history_row import decode, encode


def _repeat(byte: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += byte
    return out^


def _is_bad(text: String) -> Bool:
    try:
        _ = AllocationId.parse(text)
    except e:
        return e == BadAllocationId.Bad
    return False


def _with_end(end: UInt64) -> EndedRow:
    var out = pinned()
    out.actual_end = end
    return out^


def test_an_allocation_id_is_one_to_63_bytes_of_the_job_id_alphabet() raises:  # (ported)
    assert_equal(AllocationId.parse("a.b_c-9").as_str(), "a.b_c-9")
    _ = AllocationId.parse(_repeat("x", MAX_ALLOCATION_ID_LEN))
    var bad = List[String]()
    bad.append("")
    bad.append("a/b")
    bad.append("A")
    bad.append("a b")
    bad.append("é")
    for i in range(len(bad)):
        assert_true(_is_bad(bad[i]), msg="not an id: " + bad[i])
    assert_true(_is_bad(_repeat("x", MAX_ALLOCATION_ID_LEN + 1)))
    assert_equal(
        String(BadAllocationId.Bad),
        "an allocation id is 1 to 63 bytes of [a-z0-9._-]",
    )
    assert_true(BadAllocationId.Bad == BadAllocationId.Bad)
    assert_false(BadAllocationId.Bad != BadAllocationId.Bad)


def test_allocation_ids_order_and_compare_by_their_text() raises:
    var a = AllocationId.parse("a")
    var b = AllocationId.parse("b")
    assert_true(a < b)
    assert_true(a <= b)
    assert_true(b > a)
    assert_true(b >= a)
    assert_true(a != b)
    assert_equal(String(a), "a")


def test_a_lease_names_its_allocation_by_its_decimal_text() raises:  # (ported)
    var id = AllocationId.of_lease(LeaseId.new(3, 17))
    assert_equal(String(id), "3-17")
    var largest = AllocationId.of_lease(LeaseId.new(UInt64.MAX, UInt64.MAX))
    assert_true(AllocationId.parse(largest.as_str()) == largest)


def test_every_reason_and_drain_outcome_has_its_own_stable_name() raises:  # (ported)
    var reasons = EndedReason.all()
    var want = List[String]()
    want.append("released")
    want.append("expired")
    want.append("lost")
    want.append("cancelled-while-waiting")
    want.append("failed-to-start")
    want.append("stopped-at-wall-limit")
    assert_equal(len(reasons), len(want))
    for i in range(len(reasons)):
        assert_equal(reasons[i].name(), want[i])
        assert_equal(String(reasons[i]), want[i])
        var back = EndedReason.from_name(reasons[i].name())
        assert_true(Bool(back) and back.value() == reasons[i])
    var drains = DrainOutcome.all()
    var drain_names = List[String]()
    drain_names.append("none")
    drain_names.append("no-mark")
    drain_names.append("mark-held")
    drain_names.append("mark-dropped")
    drain_names.append("unknown")
    assert_equal(len(drains), len(drain_names))
    for i in range(len(drains)):
        assert_equal(drains[i].name(), drain_names[i])
        var back = DrainOutcome.from_name(drains[i].name())
        assert_true(Bool(back) and back.value() == drains[i])
    assert_false(Bool(EndedReason.from_name("evicted")))
    assert_false(Bool(DrainOutcome.from_name("Released")))


def test_a_row_round_trips_with_every_field_present_and_absent() raises:  # (ported)
    var full = row(1_000_000)
    assert_true(reads_as(encode(full), full))
    var shared = row(1_000_000)
    shared.booked = Optional[Booked](
        Booked(whole_host=False, cpu_milli=1, memory_bytes=2)
    )
    assert_true(reads_as(encode(shared), shared))
    var nothing = bare(5, "0")
    assert_true(reads_as(encode(nothing), nothing))
    var errors = List[Int64]()
    errors.append(Int64.MIN)
    errors.append(-1)
    errors.append(0)
    errors.append(1)
    errors.append(Int64.MAX)
    for i in range(len(errors)):
        var signed = row(1_000_000)
        signed.error_ms = Optional[Int64](errors[i])
        assert_true(reads_as(encode(signed), signed), msg="error " + String(errors[i]))


def test_the_bytes_of_a_row_are_pinned() raises:  # (ported)
    assert_true(encode(pinned()) == pinned_bytes())
    assert_true(reads_as(pinned_bytes(), pinned()))


def test_bytes_after_the_known_fields_are_a_later_builds_fields_and_are_ignored() raises:  # (ported)
    var cpu = List[Optional[CpuSeries]]()
    cpu.append(Optional[CpuSeries]())
    cpu.append(CpuSeries.new(4, u16s(8, 16, 24), 9_000_000, False))
    var classes = List[Optional[String]]()
    classes.append(Optional[String]())
    classes.append(Optional[String]("cell//pkg:name build"))
    var memories = List[Optional[MemorySeries]]()
    memories.append(Optional[MemorySeries]())
    memories.append(MemorySeries.new(4, u32s(512, 70_000), 9_000_000, False))
    for a in range(len(cpu)):
        for b in range(len(classes)):
            for c in range(len(memories)):
                var known = row(9)
                known.cpu_series = cpu[a].copy()
                known.class_ = classes[b].copy()
                known.memory_series = memories[c].copy()
                var later = encode(known)
                # A byte 0 stands for each absent field, so what follows them is
                # the later build's; a row with a memory series has every slot
                # before it written.
                if not known.memory_series:
                    if not known.cpu_series and not known.class_:
                        later.append(0)
                    if not known.class_:
                        later.append(0)
                    # The attempt and the memory series, absent on these rows.
                    later = cat(later, u8(0, 0))
                # The attempt's start, the prediction and the outcome, absent on
                # every one of these rows.
                later = cat(later, u8(0, 0, 0))
                later = cat(later, u8(1, 0x81, 0x01, 7))
                assert_true(reads_as(later, known))


def test_a_row_of_another_version_is_refused() raises:  # (ported)
    var newer = encode(row(9))
    newer[0] = 2
    assert_true(fails_as(newer, EndedRowError.version(2)))
    assert_true(fails_as(u8(0), EndedRowError.version(0)))
    assert_equal(
        String(EndedRowError.version(2)),
        "ended-allocation row version 2 is not read by this build",
    )


def test_a_truncated_row_is_refused_at_every_length() raises:  # (ported)
    var both = List[List[UInt8]]()
    both.append(encode(row(UInt64(1) << 40)))
    both.append(pinned_bytes())
    for k in range(len(both)):
        for cut in range(len(both[k])):
            assert_true(
                fails_as(head(both[k], cut), EndedRowError.truncated()),
                msg="cut at " + String(cut),
            )
    assert_equal(
        String(EndedRowError.truncated()), "ended-allocation row is truncated"
    )


def test_a_field_this_build_does_not_read_is_refused_by_name() raises:  # (ported)
    var b = pinned_bytes()
    assert_true(fails_as(splice(b, 2, 3, text_bytes("A")), EndedRowError.field("id")))
    assert_true(fails_as(splice(b, 2, 3, u8(0xFF)), EndedRowError.field("id")))
    assert_true(fails_as(splice(b, 5, 6, u8(2)), EndedRowError.field("profile")))
    assert_true(
        fails_as(splice(b, 5, 6, u8(1, 1, 0x41)), EndedRowError.field("profile"))
    )
    assert_true(
        fails_as(splice(b, 6, 7, u8(1, 1, 0x41)), EndedRowError.field("host"))
    )
    assert_true(
        fails_as(splice(b, 7, 8, u8(1, 2, 0, 0)), EndedRowError.field("booked"))
    )
    assert_true(
        fails_as(splice(b, 13, 14, text_bytes("x")), EndedRowError.field("ended_reason"))
    )
    assert_true(
        fails_as(splice(b, 37, 38, text_bytes("x")), EndedRowError.field("drain_outcome"))
    )
    assert_true(
        fails_as(splice(b, 37, 38, u8(0xFF)), EndedRowError.field("drain_outcome"))
    )
    assert_equal(
        String(EndedRowError.field("host")),
        "ended-allocation row holds a bad host",
    )


def test_numbers_out_of_range_are_refused() raises:  # (ported)
    var b = pinned_bytes()
    var top = u8(0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01)
    var largest = splice(b, 47, 49, top)
    assert_true(
        reads_as(largest, _with_end(UInt64.MAX)), msg="the largest end"
    )
    var wraps = u8(0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02)
    var endless = u8(0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x81)
    var out_of_range = EndedRowError.out_of_range()
    assert_true(fails_as(splice(b, 47, 49, wraps), out_of_range))
    assert_true(fails_as(splice(b, 47, 49, endless), out_of_range))
    var past_u32 = u8(1, 0x80, 0x80, 0x80, 0x80, 0x10)
    assert_true(fails_as(splice(b, 44, 46, past_u32), out_of_range))
    assert_equal(
        String(out_of_range), "ended-allocation row holds a number out of range"
    )


def test_a_row_with_zero_bytes_after_used_reads_as_a_row_from_before() raises:
    """Zero bytes standing for every later slot read as the row without them."""
    var base = encode(row(9))
    assert_true(reads_as(cat(base, zeros(7)), row(9)))
    assert_true(decode(base).id == row(9).id)


def main() raises:
    test_an_allocation_id_is_one_to_63_bytes_of_the_job_id_alphabet()
    test_allocation_ids_order_and_compare_by_their_text()
    test_a_lease_names_its_allocation_by_its_decimal_text()
    test_every_reason_and_drain_outcome_has_its_own_stable_name()
    test_a_row_round_trips_with_every_field_present_and_absent()
    test_the_bytes_of_a_row_are_pinned()
    test_bytes_after_the_known_fields_are_a_later_builds_fields_and_are_ignored()
    test_a_row_of_another_version_is_refused()
    test_a_truncated_row_is_refused_at_every_length()
    test_a_field_this_build_does_not_read_is_refused_by_name()
    test_numbers_out_of_range_are_refused()
    test_a_row_with_zero_bytes_after_used_reads_as_a_row_from_before()
    print("test_history_row: PASS")
