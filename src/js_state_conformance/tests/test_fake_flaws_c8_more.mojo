# =============================================================================
# test_fake_flaws_c8_more.mojo: clause C8, the bounded range scan, fails on a
#   fake with each scan defect (second part).
#
# The ported should_panic tests of crates/js-state/tests/fake_conformance.rs
# (a_reverse_scan_that_resumes_at_its_token_fails_c8,
#   a_scan_that_counts_expired_keys_toward_its_limit_fails_c8,
#   a_scan_with_a_token_on_its_last_page_fails_c8,
#   a_scan_that_skips_keys_committed_ahead_of_its_token_fails_c8,
#   a_scan_that_shows_stale_values_fails_c8,
#   a_scan_that_reads_each_row_on_its_own_fails_c8).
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
    c8_bounded_range_scan,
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


def _run_c8_bounded_range_scan(flaw: Flaw) -> String:
    """Runs `c8_bounded_range_scan` on the fake with `flaw`; returns the text of the Error
    it raised, empty when it passed."""
    try:
        c8_bounded_range_scan(FakeBackend(flaw))
    except e:
        return String(e)
    return String("")


def test_a_reverse_scan_that_resumes_at_its_token_fails_c8() raises:
    """A reverse scan whose token resumes at the last key of its page fails C8
    with "C8 reverse resume". Catches a key returned twice."""
    _expect(
        "SCAN_REVERSE_RESUMES_AT_TOKEN",
        _run_c8_bounded_range_scan(Flaw.SCAN_REVERSE_RESUMES_AT_TOKEN),
        "C8 reverse resume",
    )


def test_a_scan_that_counts_expired_keys_toward_its_limit_fails_c8() raises:
    """A backend that applies its limit before its expiry filter fails C8 with
    "C8 expiry": the expired key takes a row's place, so the page is short and
    has lost its token. Catches limit-before-filter."""
    _expect(
        "SCAN_COUNTS_EXPIRED",
        _run_c8_bounded_range_scan(Flaw.SCAN_COUNTS_EXPIRED),
        "C8 expiry",
    )


def test_a_scan_with_a_token_on_its_last_page_fails_c8() raises:
    """A last page that still carries a token fails C8. Catches a caller
    fetching an empty page and a UI showing a next link to nothing."""
    _expect(
        "SCAN_TOKEN_ON_LAST_PAGE",
        _run_c8_bounded_range_scan(Flaw.SCAN_TOKEN_ON_LAST_PAGE),
        "C8 resume: a page that reached the end of the range has no token",
    )


def test_a_scan_that_skips_keys_committed_ahead_of_its_token_fails_c8() raises:
    """A resumed page served from the first page's snapshot fails C8 with "C8
    concurrent keys". Catches a key committed ahead of the token after the
    first page going missing."""
    _expect(
        "SCAN_SKIPS_AHEAD",
        _run_c8_bounded_range_scan(Flaw.SCAN_SKIPS_AHEAD),
        "C8 concurrent keys",
    )


def test_a_scan_that_shows_stale_values_fails_c8() raises:
    """A resumed page that shows a key's value from the first page's time
    fails C8 with "C8 concurrent value". Catches stale values on a resumed
    page."""
    _expect(
        "SCAN_STALE_VALUES",
        _run_c8_bounded_range_scan(Flaw.SCAN_STALE_VALUES),
        "C8 concurrent value",
    )


def test_a_scan_that_reads_each_row_on_its_own_fails_c8() raises:
    """A page whose rows are read one at a time fails C8 with "C8 page
    snapshot". Catches a commit between two rows splitting the page across
    commits; the contract is one snapshot per page."""
    _expect(
        "SCAN_READS_PER_ROW",
        _run_c8_bounded_range_scan(Flaw.SCAN_READS_PER_ROW),
        "C8 page snapshot",
    )


def main() raises:
    test_a_reverse_scan_that_resumes_at_its_token_fails_c8()
    test_a_scan_that_counts_expired_keys_toward_its_limit_fails_c8()
    test_a_scan_with_a_token_on_its_last_page_fails_c8()
    test_a_scan_that_skips_keys_committed_ahead_of_its_token_fails_c8()
    test_a_scan_that_shows_stale_values_fails_c8()
    test_a_scan_that_reads_each_row_on_its_own_fails_c8()
    print("test_fake_flaws_c8_more: PASS")
