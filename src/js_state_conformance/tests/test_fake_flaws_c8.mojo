# =============================================================================
# test_fake_flaws_c8.mojo: clause C8, the bounded range scan, fails on a fake
#   with each scan defect (first part).
#
# The ported should_panic tests of crates/js-state/tests/fake_conformance.rs
# (a_scan_that_ignores_its_limit_fails_c8,
#   a_scan_that_ignores_its_lower_bound_fails_c8,
#   a_scan_that_resumes_at_its_token_fails_c8,
#   a_scan_past_its_prefix_fails_c8,
#   a_scan_that_ignores_its_upper_bound_fails_c8,
#   a_scan_that_includes_an_excluded_upper_key_fails_c8,
#   a_reverse_scan_of_the_forward_page_fails_c8).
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


def test_a_scan_that_ignores_its_limit_fails_c8() raises:
    """A range scan that returns every key of its range fails C8 with "C8
    limit". Catches a scan past its limit."""
    _expect(
        "SCAN_IGNORES_LIMIT",
        _run_c8_bounded_range_scan(Flaw.SCAN_IGNORES_LIMIT),
        "C8 limit",
    )


def test_a_scan_that_ignores_its_lower_bound_fails_c8() raises:
    """A range scan that begins at the prefix whatever lower bound it is given
    fails C8 with "C8 lower". Catches a scan that ignores its lower bound."""
    _expect(
        "SCAN_IGNORES_LOWER",
        _run_c8_bounded_range_scan(Flaw.SCAN_IGNORES_LOWER),
        "C8 lower",
    )


def test_a_scan_that_resumes_at_its_token_fails_c8() raises:
    """A resume token that resumes at the last key of its page instead of
    after it fails C8 with "C8 resume". Catches a key returned twice."""
    _expect(
        "SCAN_RESUMES_AT_TOKEN",
        _run_c8_bounded_range_scan(Flaw.SCAN_RESUMES_AT_TOKEN),
        "C8 resume",
    )


def test_a_scan_past_its_prefix_fails_c8() raises:
    """A range scan that runs past the last key under its prefix fails C8 with
    "C8 prefix". Catches a scan that leaves its prefix."""
    _expect(
        "SCAN_PAST_PREFIX",
        _run_c8_bounded_range_scan(Flaw.SCAN_PAST_PREFIX),
        "C8 prefix",
    )


def test_a_scan_that_ignores_its_upper_bound_fails_c8() raises:
    """A forward scan that runs on past its upper bound fails C8 at the
    included upper key. Catches a scan that ignores its upper bound."""
    _expect(
        "SCAN_IGNORES_UPPER",
        _run_c8_bounded_range_scan(Flaw.SCAN_IGNORES_UPPER),
        "C8 upper: an included upper key is the last row",
    )


def test_a_scan_that_includes_an_excluded_upper_key_fails_c8() raises:
    """A forward scan that returns the key of an excluded upper bound fails
    C8. Catches an exclusive bound treated as inclusive."""
    _expect(
        "SCAN_INCLUDES_EXCLUDED_UPPER",
        _run_c8_bounded_range_scan(Flaw.SCAN_INCLUDES_EXCLUDED_UPPER),
        "C8 upper: an excluded upper key is not returned",
    )


def test_a_reverse_scan_of_the_forward_page_fails_c8() raises:
    """A reverse scan built as the forward page reversed fails C8: it holds
    the first keys of the range, not the last (ORDER BY key LIMIT n, then
    reversing the rows)."""
    _expect(
        "SCAN_REVERSES_FORWARD_PAGE",
        _run_c8_bounded_range_scan(Flaw.SCAN_REVERSES_FORWARD_PAGE),
        "C8 reverse: a reverse page holds the last keys",
    )


def main() raises:
    test_a_scan_that_ignores_its_limit_fails_c8()
    test_a_scan_that_ignores_its_lower_bound_fails_c8()
    test_a_scan_that_resumes_at_its_token_fails_c8()
    test_a_scan_past_its_prefix_fails_c8()
    test_a_scan_that_ignores_its_upper_bound_fails_c8()
    test_a_scan_that_includes_an_excluded_upper_key_fails_c8()
    test_a_reverse_scan_of_the_forward_page_fails_c8()
    print("test_fake_flaws_c8: PASS")
