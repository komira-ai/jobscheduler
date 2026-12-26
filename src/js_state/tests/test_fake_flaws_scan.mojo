# =============================================================================
# test_fake_flaws_scan.mojo: what each scan `Flaw` of the in-memory store
# returns differently from a correct store for one range request, and what a
# correct store returns for the same request, asserted by exact text.
#
# Every page is written as `key=value,key=value|token` (`end` when there is no
# resume token): `s/a=a,s/b=b|s/b` is the rows `s/a` and `s/b` and a token
# after `s/b`. The store holds `s/a` to `s/e` (each valued by its letter) and
# `t/x`, so a scan of the prefix `s/` has a key past it to reach.
#
# Differences from the Rust code: Rust has no such tests (its flaws are run
# only through the conformance suite); the names are the Rust variants'.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_state import (
    Bound,
    Cond,
    Fake,
    Flaw,
    ResumeToken,
    ScanPage,
    ScanRange,
    Txn,
)


def _text(value: List[UInt8]) -> String:
    var out = String("")
    for b in value:
        out += chr(Int(b))
    return out^


def _put(store: Fake, key: String, value: String) raises:
    """An unconditional put, which must commit."""
    var outcome = store.txn(Txn().put(key, value, Cond.any()))
    assert_true(outcome.is_ok(), "an unconditional put of " + key + " commits")


def _seeded(flaw: Flaw) raises -> Fake:
    """A store with `flaw` that holds `s/a` to `s/e` and `t/x`."""
    var store = Fake.with_flaw(ManualClock(), flaw)
    for letter in [String("a"), String("b"), String("c"), String("d"), String("e")]:
        _put(store, "s/" + letter, letter)
    _put(store, "t/x", "x")
    return store^


def _show(page: ScanPage) -> String:
    """The page as `key=value,key=value|token`."""
    var out = String("")
    for i in range(len(page.rows)):
        if i > 0:
            out += ","
        out += page.rows[i].key + "=" + _text(page.rows[i].row.value)
    out += "|"
    if page.resume:
        out += page.resume.value().key()
    else:
        out += "end"
    return out^


def _scan(flaw: Flaw, scan: ScanRange) raises -> String:
    """`scan` run on a seeded store with `flaw`."""
    var store = _seeded(flaw)
    return _show(store.scan_range(scan))


comptime _ALL = "s/a=a,s/b=b,s/c=c,s/d=d,s/e=e"


def test_a_correct_store_pages_forward_and_in_reverse_within_its_bounds() raises:
    """A correct store returns the first rows and a token for a forward page,
    the last rows for a reverse one, and honours an excluded lower bound,
    an included and an excluded upper bound, and an empty range. Catches a
    walk that misorders a page, mislocates a bound or answers a row for an
    empty range."""
    var page = ScanRange.new("s/", 2)
    assert_equal(_scan(Flaw.NONE, page), String("s/a=a,s/b=b|s/b"), "forward")
    assert_equal(
        _scan(Flaw.NONE, page.reverse()),
        String("s/e=e,s/d=d|s/d"),
        "reverse",
    )
    assert_equal(
        _scan(Flaw.NONE, page.resume(ResumeToken.after("s/b"))),
        String("s/c=c,s/d=d|s/d"),
        "resumed after s/b",
    )
    var all = ScanRange.new("s/", 10)
    assert_equal(_scan(Flaw.NONE, all), String(_ALL + "|end"), "whole prefix")
    assert_equal(
        _scan(Flaw.NONE, all.with_upper(Bound.included("s/c"))),
        String("s/a=a,s/b=b,s/c=c|end"),
        "included upper",
    )
    assert_equal(
        _scan(Flaw.NONE, all.with_upper(Bound.excluded("s/c"))),
        String("s/a=a,s/b=b|end"),
        "excluded upper",
    )
    assert_equal(
        _scan(Flaw.NONE, all.with_lower(Bound.included("s/c"))),
        String("s/c=c,s/d=d,s/e=e|end"),
        "included lower",
    )
    assert_equal(
        _scan(
            Flaw.NONE,
            all.with_lower(Bound.excluded("s/e")).with_upper(
                Bound.included("s/e")
            ),
        ),
        String("|end"),
        "an empty range",
    )
    assert_equal(
        _scan(Flaw.NONE, all.with_limit(0)),
        String("s/a=a|s/a"),
        "a limit below one reads as one",
    )


def test_a_scan_ignores_limit_flaw_returns_every_key_of_the_range() raises:
    """With `SCAN_IGNORES_LIMIT` a page of two returns all five keys and no
    token. Catches a flaw that limits, and one that keeps a token."""
    assert_equal(
        _scan(Flaw.SCAN_IGNORES_LIMIT, ScanRange.new("s/", 2)),
        String(_ALL + "|end"),
        "every key",
    )


def test_a_scan_ignores_lower_flaw_begins_at_the_prefix() raises:
    """With `SCAN_IGNORES_LOWER` a scan after `s/b` begins at `s/a`; a correct
    store begins at `s/c`. Catches a lower bound that is honoured by the flaw
    or dropped by a correct store."""
    var scan = ScanRange.new("s/", 10).with_lower(Bound.excluded("s/b"))
    assert_equal(
        _scan(Flaw.SCAN_IGNORES_LOWER, scan), String(_ALL + "|end"), "from a"
    )
    assert_equal(
        _scan(Flaw.NONE, scan), String("s/c=c,s/d=d,s/e=e|end"), "from c"
    )


def test_a_scan_resumes_at_token_flaw_returns_the_last_key_again() raises:
    """With `SCAN_RESUMES_AT_TOKEN` a forward scan after the token `s/b`
    returns `s/b` again; a correct store starts after it. Catches an excluded
    lower bound read as included, and one read as included by a correct
    store."""
    var scan = ScanRange.new("s/", 10).with_lower(Bound.excluded("s/b"))
    assert_equal(
        _scan(Flaw.SCAN_RESUMES_AT_TOKEN, scan),
        String("s/b=b,s/c=c,s/d=d,s/e=e|end"),
        "s/b again",
    )
    assert_equal(
        _scan(Flaw.NONE, scan), String("s/c=c,s/d=d,s/e=e|end"), "after s/b"
    )


def test_a_scan_past_prefix_flaw_is_clipped_by_its_bounds_and_not_its_prefix() raises:
    """With `SCAN_PAST_PREFIX` a scan of `s/` also returns `t/x`, whether its
    lower bound is open or set; a correct store stops at the prefix. Catches a
    scan clipped to its prefix, and one that is clipped by neither the prefix
    nor the bounds."""
    var open = ScanRange.new("s/", 10)
    assert_equal(
        _scan(Flaw.SCAN_PAST_PREFIX, open),
        String(_ALL + ",t/x=x|end"),
        "open lower",
    )
    assert_equal(_scan(Flaw.NONE, open), String(_ALL + "|end"), "a correct store")
    assert_equal(
        _scan(Flaw.SCAN_PAST_PREFIX, open.with_lower(Bound.excluded("s/b"))),
        String("s/c=c,s/d=d,s/e=e,t/x=x|end"),
        "set lower",
    )


def test_a_scan_ignores_upper_flaw_runs_a_forward_scan_to_the_end_of_the_prefix() raises:
    """With `SCAN_IGNORES_UPPER` a forward scan up to `s/c` runs on to `s/e`,
    and a reverse scan keeps its bound. Catches a bound dropped in the wrong
    direction, or not at all."""
    var scan = ScanRange.new("s/", 10).with_upper(Bound.included("s/c"))
    assert_equal(
        _scan(Flaw.SCAN_IGNORES_UPPER, scan), String(_ALL + "|end"), "forward"
    )
    assert_equal(
        _scan(Flaw.SCAN_IGNORES_UPPER, scan.reverse()),
        String("s/c=c,s/b=b,s/a=a|end"),
        "reverse keeps its bound",
    )


def test_a_scan_includes_excluded_upper_flaw_returns_the_bound_of_a_forward_scan() raises:
    """With `SCAN_INCLUDES_EXCLUDED_UPPER` a forward scan below `s/c` returns
    `s/c`, and a reverse scan below it does not. Catches a bound read as
    included in the wrong direction, or in none."""
    var scan = ScanRange.new("s/", 10).with_upper(Bound.excluded("s/c"))
    assert_equal(
        _scan(Flaw.SCAN_INCLUDES_EXCLUDED_UPPER, scan),
        String("s/a=a,s/b=b,s/c=c|end"),
        "forward includes it",
    )
    assert_equal(_scan(Flaw.NONE, scan), String("s/a=a,s/b=b|end"), "correct")
    assert_equal(
        _scan(Flaw.SCAN_INCLUDES_EXCLUDED_UPPER, scan.reverse()),
        String("s/b=b,s/a=a|end"),
        "reverse excludes it",
    )


def test_a_scan_reverses_forward_page_flaw_returns_the_first_keys_in_reverse() raises:
    """With `SCAN_REVERSES_FORWARD_PAGE` a reverse page of two returns `s/c`
    and `s/b`, the first keys turned around; a correct store returns `s/e`
    and `s/d`. Catches a reverse scan that reads from the wrong end."""
    var scan = ScanRange.new("s/", 2).reverse()
    assert_equal(
        _scan(Flaw.SCAN_REVERSES_FORWARD_PAGE, scan),
        String("s/c=c,s/b=b|s/b"),
        "the first keys, reversed",
    )
    assert_equal(
        _scan(Flaw.NONE, scan), String("s/e=e,s/d=d|s/d"), "the last keys"
    )


def test_a_scan_reverse_resumes_at_token_flaw_returns_the_last_key_again() raises:
    """With `SCAN_REVERSE_RESUMES_AT_TOKEN` a reverse scan below `s/c` returns
    `s/c` again, and a forward scan below it does not. Catches a bound read as
    included in the wrong direction, or in none."""
    var scan = ScanRange.new("s/", 10).with_upper(Bound.excluded("s/c"))
    assert_equal(
        _scan(Flaw.SCAN_REVERSE_RESUMES_AT_TOKEN, scan.reverse()),
        String("s/c=c,s/b=b,s/a=a|end"),
        "reverse includes it",
    )
    assert_equal(
        _scan(Flaw.NONE, scan.reverse()), String("s/b=b,s/a=a|end"), "correct"
    )
    assert_equal(
        _scan(Flaw.SCAN_REVERSE_RESUMES_AT_TOKEN, scan),
        String("s/a=a,s/b=b|end"),
        "forward excludes it",
    )


def test_a_scan_counts_expired_flaw_lets_an_expired_key_take_a_rows_place() raises:
    """With `SCAN_COUNTS_EXPIRED` a page of two over an expired `s/a` returns
    `s/b` and `s/c` with no token, because the expired key used one of the
    three rows read; a correct store skips it and has a token. Catches a limit
    applied before the expiry filter, and one applied after it by the flaw."""
    var line = String("")
    for flaw in [Flaw.SCAN_COUNTS_EXPIRED, Flaw.NONE]:
        var store = Fake.with_flaw(ManualClock(), flaw)
        var committed = store.txn(
            Txn()
            .put_ttl("s/a", "a", UInt64(1_000_000), Cond.any())
            .put("s/b", "b", Cond.any())
            .put("s/c", "c", Cond.any())
            .put("s/d", "d", Cond.any())
        )
        assert_true(committed.is_ok(), "the commit holds an expiring key")
        line += _show(store.scan_range(ScanRange.new("s/", 2))) + ";"
    assert_equal(line, String("s/b=b,s/c=c|end;s/b=b,s/c=c|s/c;"), "both pages")


def test_a_scan_token_on_last_page_flaw_gives_every_nonempty_page_a_token() raises:
    """With `SCAN_TOKEN_ON_LAST_PAGE` a page that reaches the end of the range
    carries a token after its last key, a page with a token keeps it, and an
    empty page has none; a correct store gives the last page no token. Catches
    a token on an empty page, and a token the last page lacks."""
    assert_equal(
        _scan(Flaw.SCAN_TOKEN_ON_LAST_PAGE, ScanRange.new("s/", 10)),
        String(_ALL + "|s/e"),
        "the last page",
    )
    assert_equal(
        _scan(Flaw.SCAN_TOKEN_ON_LAST_PAGE, ScanRange.new("s/", 2)),
        String("s/a=a,s/b=b|s/b"),
        "a page that has one",
    )
    assert_equal(
        _scan(Flaw.SCAN_TOKEN_ON_LAST_PAGE, ScanRange.new("zz/", 10)),
        String("|end"),
        "an empty page",
    )
    assert_equal(
        _scan(Flaw.NONE, ScanRange.new("s/", 10)), String(_ALL + "|end"), "none"
    )


def _resumed_after_changes(flaw: Flaw) raises -> String:
    """The page after `s/b`, resumed once `s/bb` has been committed and `s/c`
    rewritten since the first page of the scan was read."""
    var store = _seeded(flaw)
    var first = store.scan_range(ScanRange.new("s/", 2))
    assert_equal(_show(first), String("s/a=a,s/b=b|s/b"), "the first page")
    _put(store, "s/bb", "new")
    _put(store, "s/c", "C")
    var resumed = ScanRange.new("s/", 10).with_lower(Bound.excluded("s/b"))
    return _show(store.scan_range(resumed))


def test_a_scan_skips_ahead_flaw_leaves_out_a_key_committed_since_the_first_page() raises:
    """With `SCAN_SKIPS_AHEAD` the page after `s/b` leaves out `s/bb`, which
    was committed after the first page, and shows the rewritten `s/c`; a
    correct store shows both. Catches a resumed page that is read live."""
    assert_equal(
        _resumed_after_changes(Flaw.SCAN_SKIPS_AHEAD),
        String("s/c=C,s/d=d,s/e=e|end"),
        "s/bb skipped",
    )
    assert_equal(
        _resumed_after_changes(Flaw.NONE),
        String("s/bb=new,s/c=C,s/d=d,s/e=e|end"),
        "a correct store reads live",
    )


def test_a_scan_stale_values_flaw_shows_the_values_of_the_first_page() raises:
    """With `SCAN_STALE_VALUES` the page after `s/b` shows `s/c` as it was at
    the first page and `s/bb`, which that page did not hold, as committed.
    Catches a resumed page that shows rewritten values, or drops a new key."""
    assert_equal(
        _resumed_after_changes(Flaw.SCAN_STALE_VALUES),
        String("s/bb=new,s/c=c,s/d=d,s/e=e|end"),
        "s/c as first read",
    )


def test_a_scan_snapshot_flaw_serves_a_resume_from_an_included_bound_live() raises:
    """With `SCAN_SKIPS_AHEAD` a scan that starts at an included lower bound
    is not a resume, so it is read live and does not use the first page's
    snapshot. Catches a snapshot applied to every bounded scan."""
    var store = _seeded(Flaw.SCAN_SKIPS_AHEAD)
    _ = store.scan_range(ScanRange.new("s/", 2))
    _put(store, "s/bb", "new")
    var from_bb = ScanRange.new("s/", 10).with_lower(Bound.included("s/bb"))
    assert_equal(
        _show(store.scan_range(from_bb)),
        String("s/bb=new,s/c=c,s/d=d,s/e=e|end"),
        "read live",
    )


def main() raises:
    test_a_correct_store_pages_forward_and_in_reverse_within_its_bounds()
    test_a_scan_ignores_limit_flaw_returns_every_key_of_the_range()
    test_a_scan_ignores_lower_flaw_begins_at_the_prefix()
    test_a_scan_resumes_at_token_flaw_returns_the_last_key_again()
    test_a_scan_past_prefix_flaw_is_clipped_by_its_bounds_and_not_its_prefix()
    test_a_scan_ignores_upper_flaw_runs_a_forward_scan_to_the_end_of_the_prefix()
    test_a_scan_includes_excluded_upper_flaw_returns_the_bound_of_a_forward_scan()
    test_a_scan_reverses_forward_page_flaw_returns_the_first_keys_in_reverse()
    test_a_scan_reverse_resumes_at_token_flaw_returns_the_last_key_again()
    test_a_scan_counts_expired_flaw_lets_an_expired_key_take_a_rows_place()
    test_a_scan_token_on_last_page_flaw_gives_every_nonempty_page_a_token()
    test_a_scan_skips_ahead_flaw_leaves_out_a_key_committed_since_the_first_page()
    test_a_scan_stale_values_flaw_shows_the_values_of_the_first_page()
    test_a_scan_snapshot_flaw_serves_a_resume_from_an_included_bound_live()
    print("test_fake_flaws_scan: PASS")
