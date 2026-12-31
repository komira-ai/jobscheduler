# =============================================================================
# test_history_series.mojo: the CPU series, the class and the attempt of an
# ended-allocation row: their stored form after `used`, a row from before them, and
# the values a reader refuses.
#
# The port of crates/js-usage/src/history/series_tests.rs
# (a_series_is_stored_after_used_and_reads_back,
# a_row_from_before_the_series_reads_with_none,
# a_series_that_is_not_well_formed_is_not_written,
# a_truncated_series_is_refused_at_every_length,
# a_series_that_cannot_be_read_is_refused), of class_tests.rs
# (a_class_is_stored_after_the_series_and_reads_back_byte_for_byte,
# a_row_from_before_the_class_reads_with_none,
# a_class_that_cannot_be_read_is_refused) and of attempt_tests.rs
# (a_row_of_a_first_attempt_is_the_bytes_it_was_before_the_field,
# an_attempt_alone_is_stored_after_two_absent_slots,
# an_attempt_round_trips_with_a_series_and_a_class,
# a_row_from_before_the_attempt_reads_with_none,
# an_attempt_that_cannot_be_read_is_refused,
# a_row_with_an_attempt_reads_back_through_the_history).
#
# Catches: a field stored before `used` or in another order, a width changed, a flag
# inverted; a byte written for an absent field, which would change every row an older
# build wrote; a class stored before a field an older build reads, cut or lowered; an
# attempt truncated to 32 bits, a bad flag read as present, a cut read as a value; a
# series no agent writes read as one.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_types import CpuSeries
from js_usage import EndedHistory, EndedRow, EndedRowError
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
    u8,
    zeros,
)
from js_usage.history_row import encode
from js_usage.testkit import fresh_fake


def _series() -> CpuSeries:
    """Four points, one past a byte and one at the top of 16 bits, so the varints
    have one, two and three bytes."""
    return CpuSeries.new(2, u16s(0, 16, 300, 65535), 12_345_678, True).value().copy()


def _with_series() -> EndedRow:
    var out = row(9)
    out.cpu_series = Optional[CpuSeries](_series())
    return out^


def test_a_series_is_stored_after_used_and_reads_back() raises:  # (ported)
    var bytes = encode(_with_series())
    var base = encode(row(9))
    assert_true(head(bytes, len(base)) == base)
    assert_true(
        tail_of(bytes, len(base))
        == u8(1, 2, 0xCE, 0xC2, 0xF1, 0x05, 1, 4, 0, 16, 0xAC, 0x02, 0xFF, 0xFF, 0x03)
    )
    assert_true(reads_as(bytes, _with_series()))
    var whole = row(9)
    whole.cpu_series = CpuSeries.new(1, List[UInt16](), 0, False)
    assert_true(tail_of(encode(whole), len(base)) == u8(1, 1, 0, 0, 0))
    assert_true(reads_as(encode(whole), whole))


def test_a_row_from_before_the_series_reads_with_none() raises:  # (ported)
    var base = encode(row(9))
    assert_true(reads_as(base, row(9)))
    base.append(0)
    assert_true(reads_as(base, row(9)))


def test_a_series_that_is_not_well_formed_is_not_written() raises:  # (ported)
    var granularities = List[UInt32]()
    var counts = List[Int]()
    granularities.append(3)
    counts.append(1)
    granularities.append(UInt32(1) << 16)
    counts.append(1)
    granularities.append(0)
    counts.append(1)
    granularities.append(1)
    counts.append(129)
    for i in range(len(granularities)):
        var ill = row(9)
        var points = List[UInt16]()
        for _ in range(counts[i]):
            points.append(1)
        ill.cpu_series = Optional[CpuSeries](
            CpuSeries(
                granularity_secs=granularities[i],
                points=points^,
                run_usec=1,
                partial=False,
            )
        )
        assert_true(encode(ill) == encode(row(9)), msg="granularity " + String(granularities[i]))


def test_a_truncated_series_is_refused_at_every_length() raises:  # (ported)
    var bytes = encode(_with_series())
    var base = len(encode(row(9)))
    assert_true(reads_as(head(bytes, base), row(9)))
    for cut in range(base + 1, len(bytes)):
        assert_true(
            fails_as(head(bytes, cut), EndedRowError.truncated()),
            msg="cut at " + String(cut),
        )


def _after_used(tail: List[UInt8]) -> List[UInt8]:
    return cat(encode(row(9)), tail)


def test_a_series_that_cannot_be_read_is_refused() raises:  # (ported)
    var field = EndedRowError.field("cpu_series")
    var out_of_range = EndedRowError.out_of_range()
    assert_true(fails_as(_after_used(u8(1, 0x80, 0x80, 0x80, 0x80, 0x10, 0, 0, 0)), out_of_range))
    assert_true(fails_as(_after_used(u8(1, 1, 0, 0, 1, 0x80, 0x80, 0x04)), out_of_range))
    assert_true(fails_as(_after_used(u8(2)), field))
    assert_true(fails_as(_after_used(u8(1, 1, 0, 2, 0)), field))
    assert_true(fails_as(_after_used(u8(1, 3, 0, 0, 0)), field))
    assert_true(fails_as(_after_used(u8(1, 0, 0, 0, 0)), field))
    assert_true(fails_as(_after_used(u8(1, 0x80, 0x80, 0x04, 0, 0, 0)), field))
    var many = cat(u8(1, 1, 0, 0, 0x81, 0x01), zeros(129))
    assert_true(fails_as(_after_used(many), field))
    var most = cat(u8(1, 1, 0, 0, 0x80, 0x01), zeros(128))
    var expected = row(9)
    expected.cpu_series = CpuSeries.new(1, List[UInt16](length=128, fill=UInt16(0)), 0, False)
    assert_true(reads_as(_after_used(most), expected))


def _target() -> String:
    """A build target's full name with the kind of its step: 200 bytes, with
    capitals, slashes, a colon and spaces, none of which a profile key takes."""
    var name = String("Komira//")
    for _ in range(40):
        name += "src/"
    name += "json:json mojo_compile build"
    var pairs = (200 - name.byte_length()) // 2
    for _ in range(pairs):
        name += " x"
    while name.byte_length() < 200:
        name += "y"
    return name^


def _with_class(class_: String, series: Optional[CpuSeries]) -> EndedRow:
    var out = row(9)
    out.class_ = Optional[String](class_)
    out.cpu_series = series.copy()
    return out^


def test_a_class_is_stored_after_the_series_and_reads_back_byte_for_byte() raises:  # (ported)
    var class_ = _target()
    assert_equal(class_.byte_length(), 200)
    var bare = encode(row(9))
    var bytes = encode(_with_class(class_, Optional[CpuSeries]()))
    assert_true(head(bytes, len(bare)) == bare)
    assert_true(tail_of(bytes, len(bare)) == cat(u8(0, 1, 200, 1), text_bytes(class_)))
    assert_true(reads_as(bytes, _with_class(class_, Optional[CpuSeries]())))

    var series = CpuSeries.new(1, List[UInt16](), 0, False)
    var without = row(9)
    without.cpu_series = series.copy()
    var before = encode(without)
    var with_class = encode(_with_class("compile", series))
    assert_true(head(with_class, len(before)) == before)
    assert_true(tail_of(with_class, len(before)) == cat(u8(1, 7), text_bytes("compile")))
    assert_true(reads_as(with_class, _with_class("compile", series)))


def test_a_row_from_before_the_class_reads_with_none() raises:  # (ported)
    var bare = encode(row(9))
    assert_true(reads_as(bare, row(9)))
    assert_true(reads_as(cat(bare, u8(0, 0)), row(9)))


def test_a_class_that_cannot_be_read_is_refused() raises:  # (ported)
    var bytes = encode(_with_class("compile", Optional[CpuSeries]()))
    var bare = len(encode(row(9)))
    for cut in range(bare + 2, len(bytes)):
        assert_true(
            fails_as(head(bytes, cut), EndedRowError.truncated()),
            msg="cut at " + String(cut),
        )
    assert_true(fails_as(_after_used(u8(0, 2)), EndedRowError.field("class")))
    assert_true(fails_as(_after_used(u8(0, 1, 2, 0xFF, 0xFE)), EndedRowError.field("class")))


def _on(attempt: Optional[UInt32]) -> EndedRow:
    var out = row(9)
    out.attempt = attempt
    return out^


def _two_points() -> Optional[CpuSeries]:
    return CpuSeries.new(1, u16s(3, 4), 2_000_000, False)


def test_a_row_of_a_first_attempt_is_the_bytes_it_was_before_the_field() raises:  # (ported)
    var bare = encode(_on(Optional[UInt32]()))
    assert_true(bare == encode(row(9)))
    var with_series = _on(Optional[UInt32]())
    with_series.cpu_series = _two_points()
    var bytes = encode(with_series)
    assert_true(head(bytes, len(bare)) == bare)
    assert_true(tail_of(bytes, len(bare)) == u8(1, 1, 0x80, 0x89, 0x7A, 0, 2, 3, 4))
    assert_true(reads_as(bytes, with_series))
    var with_class = _on(Optional[UInt32]())
    with_class.class_ = Optional[String]("c")
    bytes = encode(with_class)
    assert_true(tail_of(bytes, len(bare)) == u8(0, 1, 1, 0x63))
    assert_true(reads_as(bytes, with_class))
    var both = _on(Optional[UInt32]())
    both.cpu_series = _two_points()
    both.class_ = Optional[String]("c")
    bytes = encode(both)
    assert_true(tail_of(bytes, len(bytes) - 3) == u8(1, 1, 0x63))
    assert_true(reads_as(bytes, both))


def test_an_attempt_alone_is_stored_after_two_absent_slots() raises:  # (ported)
    var base = encode(row(9))
    var attempts = List[UInt32]()
    attempts.append(2)
    attempts.append(UInt32.MAX)
    var varints = List[List[UInt8]]()
    varints.append(u8(2))
    varints.append(u8(0xFF, 0xFF, 0xFF, 0xFF, 0x0F))
    for i in range(len(attempts)):
        var one = _on(Optional[UInt32](attempts[i]))
        var bytes = encode(one)
        assert_true(head(bytes, len(base)) == base)
        assert_true(tail_of(bytes, len(base)) == cat(u8(0, 0, 1), varints[i]))
        assert_true(reads_as(bytes, one))


def test_an_attempt_round_trips_with_a_series_and_a_class() raises:  # (ported)
    var attempts = List[UInt32]()
    attempts.append(2)
    attempts.append(UInt32.MAX)
    for i in range(len(attempts)):
        for variant in range(3):
            var one = _on(Optional[UInt32](attempts[i]))
            if variant == 0 or variant == 2:
                one.cpu_series = _two_points()
            if variant == 1:
                one.class_ = Optional[String]("a b/c:d")
            if variant == 2:
                one.class_ = Optional[String]("class")
            assert_true(reads_as(encode(one), one))


def test_a_row_from_before_the_attempt_reads_with_none() raises:  # (ported)
    assert_true(reads_as(encode(row(9)), _on(Optional[UInt32]())))
    var with_series = _on(Optional[UInt32]())
    with_series.cpu_series = _two_points()
    assert_true(reads_as(encode(with_series), with_series))
    var with_class = _on(Optional[UInt32]())
    with_class.class_ = Optional[String]("c")
    assert_true(reads_as(encode(with_class), with_class))
    assert_true(reads_as(cat(encode(row(9)), u8(0, 0)), _on(Optional[UInt32]())))


def _attempt_tail(rest: List[UInt8]) -> List[UInt8]:
    return cat(cat(encode(row(9)), u8(0, 0)), rest)


def test_an_attempt_that_cannot_be_read_is_refused() raises:  # (ported)
    assert_true(
        fails_as(
            _attempt_tail(u8(1, 0x80, 0x80, 0x80, 0x80, 0x10)),
            EndedRowError.out_of_range(),
        )
    )
    assert_true(
        reads_as(
            _attempt_tail(u8(1, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F)),
            _on(Optional[UInt32](UInt32.MAX)),
        )
    )
    assert_true(fails_as(_attempt_tail(u8(2, 2)), EndedRowError.field("attempt")))
    assert_true(reads_as(_attempt_tail(u8(0)), _on(Optional[UInt32]())))
    assert_true(fails_as(_attempt_tail(u8(1, 0x80)), EndedRowError.truncated()))
    assert_true(fails_as(_attempt_tail(u8(1)), EndedRowError.truncated()))


def test_a_row_with_an_attempt_reads_back_through_the_history() raises:  # (ported)
    var store = fresh_fake()
    var history = EndedHistory(store)
    var later = _on(Optional[UInt32](3))
    later.id = alloc("7-124")
    assert_true(history.put(_on(Optional[UInt32]())))
    assert_true(history.put(later))
    var got = history.range(0, UInt64.MAX, 10)
    assert_equal(got.skipped, UInt64(0))
    assert_equal(len(got.rows), 2)
    assert_true(got.rows[0] == _on(Optional[UInt32]()))
    assert_true(got.rows[1] == later)


def main() raises:
    test_a_series_is_stored_after_used_and_reads_back()
    test_a_row_from_before_the_series_reads_with_none()
    test_a_series_that_is_not_well_formed_is_not_written()
    test_a_truncated_series_is_refused_at_every_length()
    test_a_series_that_cannot_be_read_is_refused()
    test_a_class_is_stored_after_the_series_and_reads_back_byte_for_byte()
    test_a_row_from_before_the_class_reads_with_none()
    test_a_class_that_cannot_be_read_is_refused()
    test_a_row_of_a_first_attempt_is_the_bytes_it_was_before_the_field()
    test_an_attempt_alone_is_stored_after_two_absent_slots()
    test_an_attempt_round_trips_with_a_series_and_a_class()
    test_a_row_from_before_the_attempt_reads_with_none()
    test_an_attempt_that_cannot_be_read_is_refused()
    test_a_row_with_an_attempt_reads_back_through_the_history()
    print("test_history_series: PASS")
