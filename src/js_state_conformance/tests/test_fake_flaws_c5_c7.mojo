# =============================================================================
# test_fake_flaws_c5_c7.mojo: clauses C5 to C7 fail on a fake with the defect
#   each one catches.
#
# The ported should_panic tests of crates/js-state/tests/fake_conformance.rs
# (feed_past_an_uncommitted_revision_fails_c5,
#   a_prefix_scan_open_past_a_last_char_max_fails_c5_prefix_edges,
#   a_feed_that_forgets_its_floor_fails_c5_trim,
#   a_trim_that_deletes_past_its_bound_fails_c5_trim,
#   a_trim_that_miscounts_fails_c5_trim, ack_before_sync_fails_c6,
#   ungrouped_writes_fail_c7, a_double_sync_fails_c7_on_the_sync_count).
# Each runs one clause on a fake with one deliberate defect (js_state.Flaw) and
# requires the clause to raise an Error whose text contains the Rust expected
# string (should_panic(expected) is a substring match), so a test also pins the
# reason the clause fails. A clause that does not raise fails the test with a
# message naming the flaw.
# =============================================================================

from std.testing import assert_true

from js_state import Flaw
from js_state_conformance import (
    FakeBackend,
    c5_ordered_feed,
    c5_prefix_edges,
    c5_feed_trim,
    c6_durable_ack,
    c7_group_commit,
)


def _expect(flaw: String, got: String, expected: String) raises:
    """Requires that the clause on the flawed fake raised an Error holding
    `expected`; an empty `got` is a clause that passed."""
    assert_true(
        got.byte_length() > 0,
        String("the clause did not fail on the fake with flaw ") + flaw,
    )
    assert_true(
        expected in got,
        String("flaw ") + flaw + String(": expected ") + expected
        + String(" in ") + got,
    )


def _run_c5_ordered_feed(flaw: Flaw) -> String:
    """Runs `c5_ordered_feed` on the fake with `flaw`; returns the text of the Error
    it raised, empty when it passed."""
    try:
        c5_ordered_feed(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def _run_c5_prefix_edges(flaw: Flaw) -> String:
    """Runs `c5_prefix_edges` on the fake with `flaw`; returns the text of the Error
    it raised, empty when it passed."""
    try:
        c5_prefix_edges(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def _run_c5_feed_trim(flaw: Flaw) -> String:
    """Runs `c5_feed_trim` on the fake with `flaw`; returns the text of the Error
    it raised, empty when it passed."""
    try:
        c5_feed_trim(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def _run_c6_durable_ack(flaw: Flaw) -> String:
    """Runs `c6_durable_ack` on the fake with `flaw`; returns the text of the Error
    it raised, empty when it passed."""
    try:
        c6_durable_ack(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def _run_c7_group_commit(flaw: Flaw) -> String:
    """Runs `c7_group_commit` on the fake with `flaw`; returns the text of the Error
    it raised, empty when it passed."""
    try:
        c7_group_commit(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_feed_past_an_uncommitted_revision_fails_c5() raises:
    """A feed that advances past a revision that has not committed fails C5
    with "C5 interleaved". Catches a poller that saw the later revision first
    and never sees the earlier one."""
    _expect(
        "FEED_PAST_PENDING",
        _run_c5_ordered_feed(Flaw.FEED_PAST_PENDING),
        "C5 interleaved",
    )


def test_a_prefix_scan_open_past_a_last_char_max_fails_c5_prefix_edges() raises:
    """A prefix scan that treats a prefix ending in the largest character as
    having no upper bound fails C5 prefix edges. Catches a scan that returns
    every key past the prefix, not only those under it."""
    _expect(
        "PREFIX_SCAN_OPEN_PAST_MAX",
        _run_c5_prefix_edges(Flaw.PREFIX_SCAN_OPEN_PAST_MAX),
        "C5 prefix edges: a scan of \"q/\\u{10ffff}\" returns the keys under it",
    )


def test_a_feed_that_forgets_its_floor_fails_c5_trim() raises:
    """A feed that serves a read below its trimmed floor from the rows that
    remain fails C5 trim with "C5 trim stale". Catches a feed that skips the
    trimmed rows without telling the reader."""
    _expect(
        "TRIM_KEEPS_NO_FLOOR",
        _run_c5_feed_trim(Flaw.TRIM_KEEPS_NO_FLOOR),
        "C5 trim stale",
    )


def test_a_trim_that_deletes_past_its_bound_fails_c5_trim() raises:
    """A trim that deletes the row past its bound fails C5 trim with "C5 trim
    kept". Catches a reader at the bound losing a row."""
    _expect(
        "TRIM_PAST_CURSOR",
        _run_c5_feed_trim(Flaw.TRIM_PAST_CURSOR),
        "C5 trim kept",
    )


def test_a_trim_that_miscounts_fails_c5_trim() raises:
    """A trim that reports a different number of rows than it deleted fails C5
    trim with "C5 trim count". Catches a wrong deleted-row count."""
    _expect(
        "TRIM_MISCOUNTS",
        _run_c5_feed_trim(Flaw.TRIM_MISCOUNTS),
        "C5 trim count",
    )


def test_ack_before_sync_fails_c6() raises:
    """An acknowledgement sent before the data is durable fails C6 with "C6
    durable". Catches a write lost by a restart after it was acknowledged."""
    _expect(
        "ACK_BEFORE_SYNC",
        _run_c6_durable_ack(Flaw.ACK_BEFORE_SYNC),
        "C6 durable",
    )


def test_ungrouped_writes_fail_c7() raises:
    """Writes that pay a sync each fail C7 with "C7 latency". Catches a burst
    that misses the commit window."""
    _expect(
        "UNGROUPED",
        _run_c7_group_commit(Flaw.UNGROUPED),
        "C7 latency",
    )


def test_a_double_sync_fails_c7_on_the_sync_count() raises:
    """A batch that pays two syncs fails C7 on the sync count: 4 ms of store
    time is inside the window, so the latency bound passes and only "C7 syncs"
    fails. Catches a group that syncs twice."""
    _expect(
        "DOUBLE_SYNC",
        _run_c7_group_commit(Flaw.DOUBLE_SYNC),
        "C7 syncs",
    )


def main() raises:
    test_feed_past_an_uncommitted_revision_fails_c5()
    test_a_prefix_scan_open_past_a_last_char_max_fails_c5_prefix_edges()
    test_a_feed_that_forgets_its_floor_fails_c5_trim()
    test_a_trim_that_deletes_past_its_bound_fails_c5_trim()
    test_a_trim_that_miscounts_fails_c5_trim()
    test_ack_before_sync_fails_c6()
    test_ungrouped_writes_fail_c7()
    test_a_double_sync_fails_c7_on_the_sync_count()
    print("test_fake_flaws_c5_c7: PASS")
