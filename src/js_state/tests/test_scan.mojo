# =============================================================================
# test_scan.mojo: the arithmetic of a C8 range scan: the successor of a prefix,
# the span of keys a request may return, the page cut from the rows read, and
# the request for the next page.
#
# The ported tests of crates/js-state/src/store.rs
# (`the_successor_of_a_prefix_is_the_next_string_past_everything_under_it`,
# `a_prefix_with_no_successor_leaves_the_upper_bound_to_the_request`), with the
# clipping, emptiness and paging rules of `Span::of`, `page_of` and
# `ScanRange::resume` of crates/js-state/src/{store,types}.rs each held by a
# test of their own. Differences from the Rust code: `KeySpan` is a struct of its
# lower key, whether that key is in, and the upper `Bound`; the helpers are
# module-level functions of `js_state.scan`; characters past ASCII are built
# with `chr`.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_state import (
    Bound,
    Direction,
    Entry,
    ResumeToken,
    ScanRange,
    StoreTime,
    Version,
    Versioned,
)
from js_state.scan import KeySpan, page_of, span_of, successor


def _has(span: Optional[KeySpan]) -> Bool:
    if span:
        return True
    return False


def _has_token(token: Optional[ResumeToken]) -> Bool:
    if token:
        return True
    return False


def _span(
    lower_key: String, lower_included: Bool, upper: Bound
) -> KeySpan:
    return KeySpan(lower_key, lower_included, upper.copy())


def _row(key: String) -> Entry:
    return Entry(
        key,
        Versioned(List[UInt8](), Version(1), Optional[StoreTime]()),
    )


def _keys(var keys: List[String]) -> List[String]:
    return keys^


def _rows(keys: List[String]) -> List[Entry]:
    var out = List[Entry]()
    for i in range(len(keys)):
        out.append(_row(keys[i]))
    return out^


def _successor(prefix: String) -> String:
    """The successor, or a marker no key holds when there is none."""
    var next = successor(prefix)
    if next:
        return next.value()
    return String("<none>")


def test_the_successor_of_a_prefix_is_the_next_string_past_everything_under_it() raises:
    """The successor steps the last character, hops the surrogate gap, drops
    trailing characters that cannot step, and is none for an empty prefix or
    one of only the largest character. Catches a step into the surrogate gap,
    or a kept largest character."""
    assert_equal(_successor("c8/"), String("c80"), "last character steps")
    assert_equal(
        _successor("a" + chr(0xD7FF)),
        "a" + chr(0xE000),
        "the surrogate gap is hopped",
    )
    assert_equal(
        _successor("a" + chr(0x10FFFF)),
        String("b"),
        "a trailing largest character is dropped",
    )
    assert_equal(
        _successor(chr(0x10FFFF) + chr(0x10FFFF)),
        String("<none>"),
        "only largest characters",
    )
    assert_equal(_successor(""), String("<none>"), "the empty prefix")


def test_the_successor_steps_two_and_four_byte_characters() raises:
    """The successor of a prefix ending in a 2-byte character (U+00E9) or a
    4-byte one (U+1F600) is that prefix with the character stepped by one.
    Catches a decoder or encoder that misreads a multi-byte width."""
    assert_equal(
        _successor("a" + chr(0xE9)), "a" + chr(0xEA), "two-byte character"
    )
    assert_equal(
        _successor("a" + chr(0x1F600)), "a" + chr(0x1F601), "four-byte"
    )
    assert_equal(
        _successor(chr(0x7FF)), chr(0x800), "step from two bytes to three"
    )
    assert_equal(
        _successor(chr(0xFFFF)), chr(0x10000), "step from three bytes to four"
    )


def test_a_prefix_with_no_successor_leaves_the_upper_bound_to_the_request() raises:
    """The empty prefix is every key, so only the request's own upper bound
    applies. Catches a span that invents an upper bound."""
    var all = span_of(ScanRange.new("", 1))
    assert_true(_has(all), "a span")
    assert_true(
        all.value() == _span(String(""), True, Bound.unbounded()),
        "included from the empty key, unbounded above",
    )
    var until = span_of(ScanRange.new("", 1).with_upper(Bound.excluded("m")))
    assert_true(_has(until), "a span")
    assert_true(
        until.value() == _span(String(""), True, Bound.excluded("m")),
        "the request's own bound",
    )
    var largest = chr(0x10FFFF)
    var top = span_of(ScanRange.new(largest, 1))
    assert_true(
        top.value() == _span(largest, True, Bound.unbounded()),
        "a prefix of only the largest character has no ceiling either",
    )


def test_a_request_without_bounds_spans_the_prefix() raises:
    """With no bounds the span runs from the prefix, included, to its
    successor, excluded. Catches an upper edge that includes the successor."""
    var span = span_of(ScanRange.new("c8/", 5))
    assert_true(_has(span), "a span")
    assert_true(
        span.value() == _span(String("c8/"), True, Bound.excluded("c80")),
        "the prefix to its successor",
    )


def test_a_lower_bound_inside_the_prefix_moves_the_edge_in() raises:
    """An included or excluded lower bound past the prefix becomes the edge.
    Catches a bound that is ignored or whose inclusion is flipped."""
    var included = span_of(
        ScanRange.new("c8/", 5).with_lower(Bound.included("c8/b"))
    )
    assert_true(
        included.value() == _span(String("c8/b"), True, Bound.excluded("c80")),
        "included lower",
    )
    var excluded = span_of(
        ScanRange.new("c8/", 5).with_lower(Bound.excluded("c8/b"))
    )
    assert_true(
        excluded.value() == _span(String("c8/b"), False, Bound.excluded("c80")),
        "excluded lower",
    )


def test_a_lower_bound_before_the_prefix_is_clipped_to_it() raises:
    """A lower bound below the prefix changes nothing, and an excluded bound at
    the prefix itself excludes it. Catches an edge that reaches below the
    prefix, and a tie that keeps the included edge."""
    var below = span_of(ScanRange.new("c8/", 5).with_lower(Bound.included("a")))
    assert_true(
        below.value() == _span(String("c8/"), True, Bound.excluded("c80")),
        "included below",
    )
    var below_excluded = span_of(
        ScanRange.new("c8/", 5).with_lower(Bound.excluded("a"))
    )
    assert_true(
        below_excluded.value()
        == _span(String("c8/"), True, Bound.excluded("c80")),
        "excluded below",
    )
    var at = span_of(ScanRange.new("c8/", 5).with_lower(Bound.included("c8/")))
    assert_true(
        at.value() == _span(String("c8/"), True, Bound.excluded("c80")),
        "included at the prefix",
    )
    var tie = span_of(ScanRange.new("c8/", 5).with_lower(Bound.excluded("c8/")))
    assert_true(
        tie.value() == _span(String("c8/"), False, Bound.excluded("c80")),
        "excluded at the prefix leaves the prefix itself out",
    )


def test_an_upper_bound_inside_the_prefix_moves_the_edge_in() raises:
    """An included or excluded upper bound under the ceiling becomes the edge.
    Catches a bound that is ignored or whose inclusion is flipped."""
    var included = span_of(
        ScanRange.new("c8/", 5).with_upper(Bound.included("c8/z"))
    )
    assert_true(
        included.value() == _span(String("c8/"), True, Bound.included("c8/z")),
        "included upper",
    )
    var excluded = span_of(
        ScanRange.new("c8/", 5).with_upper(Bound.excluded("c8/z"))
    )
    assert_true(
        excluded.value() == _span(String("c8/"), True, Bound.excluded("c8/z")),
        "excluded upper",
    )


def test_an_upper_bound_past_the_prefix_is_clipped_to_its_successor() raises:
    """An upper bound at or past the successor leaves the successor, excluded.
    Catches a scan that runs out of its prefix, and a tie that includes the
    successor."""
    var past = span_of(ScanRange.new("c8/", 5).with_upper(Bound.included("c9")))
    assert_true(
        past.value() == _span(String("c8/"), True, Bound.excluded("c80")),
        "included past",
    )
    var past_excluded = span_of(
        ScanRange.new("c8/", 5).with_upper(Bound.excluded("c9"))
    )
    assert_true(
        past_excluded.value()
        == _span(String("c8/"), True, Bound.excluded("c80")),
        "excluded past",
    )
    var at = span_of(ScanRange.new("c8/", 5).with_upper(Bound.included("c80")))
    assert_true(
        at.value() == _span(String("c8/"), True, Bound.excluded("c80")),
        "included at the successor",
    )
    var tie = span_of(ScanRange.new("c8/", 5).with_upper(Bound.excluded("c80")))
    assert_true(
        tie.value() == _span(String("c8/"), True, Bound.excluded("c80")),
        "excluded at the successor",
    )


def test_a_span_no_key_can_lie_in_is_none() raises:
    """Bounds that cross, meet with an excluded edge, or lie past the prefix
    leave no span. Catches an empty range answered as a span."""
    assert_false(
        _has(
            span_of(
                ScanRange.new("c8/", 5)
                .with_lower(Bound.included("c8/z"))
                .with_upper(Bound.excluded("c8/z"))
            )
        ),
        "included lower meets excluded upper",
    )
    assert_false(
        _has(
            span_of(
                ScanRange.new("c8/", 5)
                .with_lower(Bound.excluded("c8/z"))
                .with_upper(Bound.included("c8/z"))
            )
        ),
        "excluded lower meets included upper",
    )
    assert_false(
        _has(
            span_of(
                ScanRange.new("c8/", 5)
                .with_lower(Bound.included("c8/z"))
                .with_upper(Bound.included("c8/a"))
            )
        ),
        "the bounds cross",
    )
    assert_false(
        _has(span_of(ScanRange.new("c8/", 5).with_lower(Bound.included("d")))),
        "the lower bound is past the prefix",
    )
    assert_false(
        _has(
            span_of(
                ScanRange.new("", 5)
                .with_lower(Bound.included("b"))
                .with_upper(Bound.included("a"))
            )
        ),
        "crossing bounds under a prefix with no successor",
    )


def test_a_span_of_one_key_is_a_span() raises:
    """An included lower bound meeting an included upper bound at one key keeps
    that key. Catches an off-by-one that empties it."""
    var span = span_of(
        ScanRange.new("c8/", 5)
        .with_lower(Bound.included("c8/z"))
        .with_upper(Bound.included("c8/z"))
    )
    assert_true(_has(span), "a span")
    assert_true(
        span.value() == _span(String("c8/z"), True, Bound.included("c8/z")),
        "the one key",
    )


def test_a_page_with_more_rows_than_its_limit_is_cut_and_gets_a_token() raises:
    """With more than `limit` rows read, the page holds the first `limit` and a
    token after its last key. Catches a page that keeps the extra row, or a
    token past the wrong key."""
    var page = page_of(_rows(_keys(["a", "b", "c"])), 2)
    assert_equal(len(page.rows), 2, "two rows")
    assert_equal(page.rows[0].key, String("a"), "first")
    assert_equal(page.rows[1].key, String("b"), "second")
    assert_true(_has_token(page.resume), "a token")
    assert_equal(page.resume.value().key(), String("b"), "after the last row")


def test_a_page_with_no_more_rows_has_no_token() raises:
    """Rows up to the limit leave no token, and no rows leave an empty page.
    Catches a token on the last page, which would loop a reader."""
    var exact = page_of(_rows(_keys(["a", "b"])), 2)
    assert_equal(len(exact.rows), 2, "both rows")
    assert_false(_has_token(exact.resume), "no token at the limit")
    var fewer = page_of(_rows(_keys(["a"])), 2)
    assert_equal(len(fewer.rows), 1, "one row")
    assert_false(_has_token(fewer.resume), "no token below the limit")
    var none = page_of(List[Entry](), 2)
    assert_equal(len(none.rows), 0, "no rows")
    assert_false(_has_token(none.resume), "no token on an empty page")


def test_a_page_of_one_row_names_that_row_in_its_token() raises:
    """A limit of one over two rows gives the first and a token after it.
    Catches a page that reads the token off the extra row."""
    var page = page_of(_rows(_keys(["a", "b"])), 1)
    assert_equal(len(page.rows), 1, "one row")
    assert_equal(page.rows[0].key, String("a"), "the first")
    assert_equal(page.resume.value().key(), String("a"), "the token's key")


def test_a_new_request_is_forward_and_unbounded() raises:
    """`new` scans forward with both bounds open and the given limit. Catches a
    default that is reverse or bounded."""
    var scan = ScanRange.new("p/", 7)
    assert_equal(scan.prefix, String("p/"), "prefix")
    assert_true(scan.lower.is_unbounded(), "lower")
    assert_true(scan.upper.is_unbounded(), "upper")
    assert_true(scan.direction.is_forward(), "forward")
    assert_equal(scan.limit, 7, "limit")


def test_reverse_changes_only_the_direction() raises:
    """`reverse` flips the direction and keeps the rest. Catches a reverse that
    drops the bounds or the limit."""
    var scan = (
        ScanRange.new("p/", 7)
        .with_lower(Bound.included("p/a"))
        .with_upper(Bound.excluded("p/z"))
        .reverse()
    )
    assert_true(scan.direction.is_reverse(), "reverse")
    assert_false(scan.direction.is_forward(), "not forward")
    assert_equal(scan.prefix, String("p/"), "prefix")
    assert_true(scan.lower == Bound.included("p/a"), "lower kept")
    assert_true(scan.upper == Bound.excluded("p/z"), "upper kept")
    assert_equal(scan.limit, 7, "limit kept")


def test_resuming_a_forward_scan_moves_the_lower_bound_past_the_token() raises:
    """A forward resume sets the lower bound to excluded at the token's key and
    keeps the upper bound. Catches a resume that re-reads the last row."""
    var token = ResumeToken.after("p/m")
    var scan = (
        ScanRange.new("p/", 3)
        .with_lower(Bound.included("p/a"))
        .with_upper(Bound.included("p/y"))
        .resume(token)
    )
    assert_true(scan.lower == Bound.excluded("p/m"), "lower past the token")
    assert_true(scan.upper == Bound.included("p/y"), "upper kept")
    assert_true(scan.direction.is_forward(), "still forward")
    assert_equal(scan.limit, 3, "limit kept")


def test_resuming_a_reverse_scan_moves_the_upper_bound_past_the_token() raises:
    """A reverse resume sets the upper bound to excluded at the token's key and
    keeps the lower bound. Catches a reverse scan resumed on the wrong side."""
    var token = ResumeToken.after("p/m")
    var scan = (
        ScanRange.new("p/", 3)
        .with_lower(Bound.included("p/a"))
        .reverse()
        .resume(token)
    )
    assert_true(scan.upper == Bound.excluded("p/m"), "upper past the token")
    assert_true(scan.lower == Bound.included("p/a"), "lower kept")
    assert_true(scan.direction.is_reverse(), "still reverse")


def test_bounds_and_directions_say_what_they_are() raises:
    """Each bound is one kind with its key, and writes as Rust's Debug does.
    Catches a bound that answers for two kinds."""
    assert_true(Bound.unbounded().is_unbounded(), "unbounded")
    assert_false(Bound.unbounded().is_included(), "unbounded is not included")
    assert_equal(Bound.unbounded().key(), String(""), "no key")
    assert_true(Bound.included("k").is_included(), "included")
    assert_false(Bound.included("k").is_excluded(), "not excluded")
    assert_true(Bound.excluded("k").is_excluded(), "excluded")
    assert_false(Bound.excluded("k").is_unbounded(), "not unbounded")
    assert_equal(Bound.excluded("k").key(), String("k"), "the key")
    assert_equal(String(Bound.unbounded()), String("Unbounded"), "text")
    assert_equal(
        String(Bound.included("c8/b")), String('Included("c8/b")'), "text"
    )
    assert_equal(
        String(Bound.excluded("c8/b")), String('Excluded("c8/b")'), "text"
    )
    assert_true(Direction.forward() != Direction.reverse(), "two directions")
    assert_true(ResumeToken.after("a") < ResumeToken.after("b"), "token order")


def main() raises:
    test_the_successor_of_a_prefix_is_the_next_string_past_everything_under_it()
    test_the_successor_steps_two_and_four_byte_characters()
    test_a_prefix_with_no_successor_leaves_the_upper_bound_to_the_request()
    test_a_request_without_bounds_spans_the_prefix()
    test_a_lower_bound_inside_the_prefix_moves_the_edge_in()
    test_a_lower_bound_before_the_prefix_is_clipped_to_it()
    test_an_upper_bound_inside_the_prefix_moves_the_edge_in()
    test_an_upper_bound_past_the_prefix_is_clipped_to_its_successor()
    test_a_span_no_key_can_lie_in_is_none()
    test_a_span_of_one_key_is_a_span()
    test_a_page_with_more_rows_than_its_limit_is_cut_and_gets_a_token()
    test_a_page_with_no_more_rows_has_no_token()
    test_a_page_of_one_row_names_that_row_in_its_token()
    test_a_new_request_is_forward_and_unbounded()
    test_reverse_changes_only_the_direction()
    test_resuming_a_forward_scan_moves_the_lower_bound_past_the_token()
    test_resuming_a_reverse_scan_moves_the_upper_bound_past_the_token()
    test_bounds_and_directions_say_what_they_are()
    print("test_scan: PASS")
