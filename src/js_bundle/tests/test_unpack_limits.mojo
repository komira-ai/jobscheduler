# =============================================================================
# test_unpack_limits.mojo: the ceilings of an extraction and the constants
# they sit beside.
#
# The Rust crate has no test of `Limits` by itself (the extractor tests build
# it field by field); the first tests here pin its fields, its equality and the
# two constants (`END_BLOCKS`, `DEFAULT_MODEL_BYTES`). Step J33 adds the
# "limits" tests of crates/js-bundle/tests/unpack_hostile.rs:
#   oversize_entries_and_totals_are_refused, too_many_entries_are_refused,
#   trailing_bytes_after_the_end_marker_are_bounded_by_the_raw_ceiling,
#   a_tree_that_costs_the_walker_too_much_is_refused and
#   a_tree_model_past_its_cap_is_refused.
#
# What differs from Rust: the whole stream is in memory, so an archive over its
# raw ceiling is cut at the ceiling and the walk over the cut bytes decides
# whether the answer is the ceiling (see unpack.mojo); the answers asserted
# here are the Rust ones.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle import (
    DEFAULT_MODEL_BYTES,
    END_BLOCKS,
    EntryDefect,
    LinkDefect,
    Limits,
    StreamError,
    TreeRefusal,
    UnpackError,
)
from js_bundle._testing import Entry, Tar, b, diff_id_of, extract_with, rep, snapshot


def test_limits_hold_their_three_ceilings() raises:
    var limits = Limits(entries=10, bytes=2048, model_bytes=DEFAULT_MODEL_BYTES)
    assert_equal(limits.entries, UInt64(10))
    assert_equal(limits.bytes, UInt64(2048))
    assert_equal(limits.model_bytes, UInt64(268435456))


def test_limits_are_equal_field_by_field() raises:
    var base = Limits(entries=10, bytes=2048, model_bytes=4096)
    assert_true(base == Limits(entries=10, bytes=2048, model_bytes=4096))
    assert_false(base != Limits(entries=10, bytes=2048, model_bytes=4096))
    assert_true(base != Limits(entries=11, bytes=2048, model_bytes=4096))
    assert_true(base != Limits(entries=10, bytes=2049, model_bytes=4096))
    assert_true(base != Limits(entries=10, bytes=2048, model_bytes=4097))
    assert_false(base == Limits(entries=11, bytes=2048, model_bytes=4096))


def test_a_copy_of_limits_is_independent() raises:
    var base = Limits(entries=1, bytes=2, model_bytes=3)
    var copy = base
    copy.entries = 9
    assert_equal(base.entries, UInt64(1))
    assert_equal(copy.entries, UInt64(9))


def test_the_end_of_a_tar_is_two_blocks_of_512() raises:
    assert_equal(END_BLOCKS, UInt64(1024))


def test_an_entry_that_declares_more_than_the_layer_may_hold_is_refused_before_it_is_read() raises:
    var limits = Limits(entries=10, bytes=1 << 20, model_bytes=1 << 28)
    # a header that declares 0o77777777777 bytes in a short archive: refused at the header
    var big = Entry("big", "0")
    big.size = 0o77777777777
    var tar = Tar()
    tar.entry(big)
    var run = extract_with(tar.end(), limits)
    var err = run.err()
    assert_true(err == UnpackError.too_many_bytes(1 << 20), String(err))
    assert_equal(len(snapshot(run.root())), 0)


def test_a_total_over_the_limit_is_refused_after_the_files_that_fit() raises:
    var limits = Limits(entries=10, bytes=1 << 20, model_bytes=1 << 28)
    var chunk = List[UInt8](length=400 << 10, fill=7)
    var tar = Tar()
    tar.file_bytes("a", chunk)
    tar.file_bytes("b", chunk)
    tar.file_bytes("c", chunk)
    var run = extract_with(tar.end(), limits)
    assert_true(run.err().kind == UnpackError.TOO_MANY_BYTES)
    assert_equal(len(snapshot(run.root())), 2)


def test_more_entries_than_the_limit_are_refused_and_the_limit_itself_is_allowed() raises:
    var limits = Limits(entries=3, bytes=1 << 20, model_bytes=1 << 28)
    var three = Tar()
    three.dir("a")
    three.dir("b")
    three.dir("c")
    _ = extract_with(three.end(), limits).ok()
    var four = Tar()
    four.dir("a")
    four.dir("b")
    four.dir("c")
    four.dir("d")
    assert_true(extract_with(four.end(), limits).err() == UnpackError.too_many_entries(3))


def test_trailing_bytes_after_the_end_marker_are_bounded_by_the_raw_ceiling() raises:
    var tar = Tar()
    tar.dir("a")
    tar.file("a/f", "hello")
    var body = tar.body()
    var tight = Limits(entries=10, bytes=UInt64(len(body)), model_bytes=1 << 28)
    var exact = body.copy()
    exact.extend(Span(List[UInt8](length=1024, fill=0)))
    var run_exact = extract_with(exact, tight)
    var done = run_exact.ok()
    assert_equal(done.stream_bytes, UInt64(len(exact)))
    assert_true(done.diff_id == diff_id_of(Span(exact)))

    var over = exact.copy()
    over.append(0)
    var run_over = extract_with(over, tight)
    var stream = run_over.stream_error()
    assert_true(stream == StreamError.ceiling(UInt64(len(body)) + 1024), String(stream))

    var roomy = Limits(entries=10, bytes=UInt64(len(body)) + 4096, model_bytes=1 << 28)
    var padded = exact.copy()
    padded.extend(Span(List[UInt8](length=3000, fill=0)))
    var run_padded = extract_with(padded, roomy)
    var padded_done = run_padded.ok()
    assert_equal(padded_done.stream_bytes, UInt64(len(padded)))
    assert_true(padded_done.diff_id == diff_id_of(Span(padded)))


def test_an_uncompressed_stream_over_the_ceiling_is_the_ceiling_not_a_truncation() raises:
    var tar = Tar()
    tar.dir("d")
    var raw = tar.body()
    raw.extend(Span(List[UInt8](length=100_000, fill=0)))
    var tight = Limits(entries=10, bytes=64 << 10, model_bytes=1 << 28)
    var run = extract_with(raw, tight)
    assert_true(run.stream_error() == StreamError.ceiling((64 << 10) + 1024))


def _padded(count: Int) -> String:
    var out = String(count)
    return rep("0", 3 - out.byte_length()) + out


def test_a_tree_that_costs_the_walker_too_much_is_refused() raises:
    # 300 links of 381 steps each against a budget of 64 steps a link and a fixed 65536
    var target = rep("a/../", 190) + "a"
    var limits = Limits(entries=1000, bytes=4 << 20, model_bytes=1 << 28)
    var under = Tar()
    under.dir("a")
    for i in range(100):
        under.long_link(b(target))
        under.symlink("l" + _padded(i), target)
    _ = extract_with(under.end(), limits).ok()
    var over = Tar()
    over.dir("a")
    for i in range(300):
        over.long_link(b(target))
        over.symlink("l" + _padded(i), target)
    var run = extract_with(over.end(), limits)
    var refusal = run.tree_refusal()
    assert_true(refusal.kind == TreeRefusal.LINK and refusal.link_defect == LinkDefect.OverBudget, String(refusal))


def test_a_tree_model_past_its_cap_is_refused() raises:
    var limits = Limits(entries=1000, bytes=1 << 20, model_bytes=20)
    var dirs = Tar()
    dirs.dir("aaaa")
    dirs.dir("bbbb")
    dirs.dir("cccc")
    var run = extract_with(dirs.end(), limits)
    assert_true(run.tree_refusal() == TreeRefusal.entry("aaaa", EntryDefect.ModelTooLarge))
    # short names still cost the per-entry overhead: two entries fit 400 bytes, three do not
    var small = Limits(entries=1000, bytes=1 << 20, model_bytes=400)
    var two = Tar()
    two.dir("a")
    two.dir("b")
    _ = extract_with(two.end(), small).ok()
    var three = Tar()
    three.dir("a")
    three.dir("b")
    three.dir("c")
    assert_true(extract_with(three.end(), small).tree_refusal() == TreeRefusal.entry("c", EntryDefect.ModelTooLarge))
    var with_link = Tar()
    with_link.dir("aaaa")
    with_link.symlink("l", rep("t", 90))
    assert_true(
        extract_with(with_link.end(), limits).tree_refusal() == TreeRefusal.entry("aaaa", EntryDefect.ModelTooLarge)
    )


def main() raises:
    test_limits_hold_their_three_ceilings()
    test_limits_are_equal_field_by_field()
    test_a_copy_of_limits_is_independent()
    test_the_end_of_a_tar_is_two_blocks_of_512()
    test_an_entry_that_declares_more_than_the_layer_may_hold_is_refused_before_it_is_read()
    test_a_total_over_the_limit_is_refused_after_the_files_that_fit()
    test_more_entries_than_the_limit_are_refused_and_the_limit_itself_is_allowed()
    test_trailing_bytes_after_the_end_marker_are_bounded_by_the_raw_ceiling()
    test_an_uncompressed_stream_over_the_ceiling_is_the_ceiling_not_a_truncation()
    test_a_tree_that_costs_the_walker_too_much_is_refused()
    test_a_tree_model_past_its_cap_is_refused()
    print("test_unpack_limits: PASS")
