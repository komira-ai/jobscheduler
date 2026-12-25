# =============================================================================
# c8_range.mojo: C8's range checks: the limit and lower bound, the reverse and
# the upper-bound scans, the scan across concurrent commits, and the empty
# prefix. `c8_bounded_range_scan` seeds the keys and runs them in turn.
#
# The port of crates/js-state/src/conformance/c8_range.rs.
#
# Differences from the Rust code: a Rust struct update (`ScanRange { lower,
# ..c8_scan(limit) }`) is a `with_lower` / `with_upper` / `with_limit` call or a
# field set on a fresh scan; the `{before:?}` of a bound is the bound's text.
# =============================================================================

from js_state import (
    Bound,
    Cond,
    Direction,
    Entry,
    ScanPage,
    ScanRange,
    Store,
    Txn,
)

from ._support import (
    assert_pages,
    bytes_of,
    c8_keys,
    c8_scan,
    commit_of,
    keys_of,
    must_value,
    page,
    same_strs,
    scan_entries,
)


def _strs(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _strs(a: String, b: String) -> List[String]:
    var out = _strs(a)
    out.append(b)
    return out^


def _strs(a: String, b: String, c: String) -> List[String]:
    var out = _strs(a, b)
    out.append(c)
    return out^


def _from(lower: Bound, limit: Int) -> ScanRange:
    """A forward scan of C8's prefix from `lower`."""
    return c8_scan(limit).with_lower(lower)


def _until(upper: Bound, limit: Int) -> ScanRange:
    """A forward scan of C8's prefix up to `upper`."""
    return c8_scan(limit).with_upper(upper)


def _token_is(scanned: ScanPage, key: String) -> Bool:
    """Whether `scanned` has a token that names `key`."""
    if not scanned.resume:
        return False
    return scanned.resume.value().key() == key


def _same_entries(got: List[Entry], want: List[Entry]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


def _expect(ok: Bool, what: String) raises:
    if not ok:
        raise Error(what)


def c8_forward[S: Store](store: S) raises:
    """C8 forward: the limit, the lower bound, the prefix and the token."""
    var first = page(store, c8_scan(2))
    _expect(
        same_strs(keys_of(first), _strs("c8/", "c8/a")),
        (
            "C8 limit: a scan with limit 2 must return the first 2 keys of the"
            " prefix in key order"
        ),
    )
    _expect(
        _token_is(first, "c8/a"),
        "C8 resume: a full page with keys after it names its last key",
    )
    _expect(
        first.rows[1].row == must_value(store, "c8/a", "c8/a exists"),
        "C8 limit: a row carries the key's value, version and expiry",
    )
    _expect(
        same_strs(
            keys_of(page(store, _from(Bound.included("c8/c"), 2))),
            _strs("c8/c", "c8/d"),
        ),
        "C8 lower: an included lower key is the first row",
    )
    _expect(
        same_strs(
            keys_of(page(store, _from(Bound.included("c8/bz"), 1))),
            _strs("c8/c"),
        ),
        "C8 lower: a lower key that is not stored begins at the next key",
    )
    # `c8/bb` expired between `c8/b` and `c8/c`: the page is still full, and
    # since a live key follows it, it still names its token.
    var around = page(store, _from(Bound.included("c8/b"), 2))
    _expect(
        same_strs(keys_of(around), _strs("c8/b", "c8/c"))
        and _token_is(around, "c8/c"),
        (
            "C8 expiry: an expired key neither appears in a page, nor shortens"
            " it, nor costs it its token"
        ),
    )
    # The prefix: a lower bound past it finds nothing. `c8~` is stored past
    # the prefix; nothing is stored at or after `c9`, so that scan runs off the
    # end of the store.
    var beyonds = _strs("c8~", "c9")
    for i in range(len(beyonds)):
        var beyond = beyonds[i]
        var past = page(store, _from(Bound.included(beyond), 4))
        _expect(
            len(past.rows) == 0,
            (
                "C8 prefix: a lower bound past the prefix ("
                + beyond
                + ") gives an empty page"
            ),
        )
        _expect(
            not past.resume,
            (
                "C8 prefix: a lower bound past the prefix ("
                + beyond
                + ") gives a final page"
            ),
        )
    var whole = page(store, c8_scan(len(c8_keys())))
    var listed = scan_entries(store, "c8/")
    _expect(
        _same_entries(whole.rows, listed),
        (
            "C8 limit: a page as large as the prefix holds every live key, in"
            " scan_prefix's order"
        ),
    )
    _expect(
        not whole.resume,
        "C8 resume: a page that reached the end of the range has no token",
    )

    _expect(Bool(first.resume), "a token")
    _expect(
        same_strs(
            keys_of(page(store, c8_scan(2).resume(first.resume.value()))),
            _strs("c8/b", "c8/c"),
        ),
        "C8 resume: the token must resume exactly after the last key of the page",
    )
    _expect(
        same_strs(
            keys_of(page(store, _from(Bound.excluded("c8/c"), 1))),
            _strs("c8/d"),
        ),
        "C8 lower: an excluded lower key is not returned",
    )
    var befores = List[Bound]()
    befores.append(Bound.included("c8"))
    befores.append(Bound.excluded("c8.z"))
    for i in range(len(befores)):
        _expect(
            same_strs(
                keys_of(page(store, _from(befores[i], 1))), _strs("c8/")
            ),
            (
                "C8 lower: a lower bound before the prefix begins at the"
                " prefix ("
                + String(befores[i])
                + ")"
            ),
        )
    _expect(
        same_strs(
            keys_of(page(store, _from(Bound.excluded("c8/d"), 4))),
            _strs("c8/" + String(chr(0xE9))),
        ),
        "C8 prefix: the page ends with the prefix's last key in byte order",
    )
    assert_pages(store, c8_scan(1), c8_keys(), "C8 prefix")


def _assert_empty[
    S: Store
](store: S, lower: Bound, upper: Bound) raises:
    """Both directions of a scan between `lower` and `upper` give an empty,
    final page."""
    for d in range(2):
        var scan = c8_scan(8)
        scan.lower = lower.copy()
        scan.upper = upper.copy()
        if d == 0:
            scan.direction = Direction.forward()
        else:
            scan.direction = Direction.reverse()
        var none = page(store, scan)
        _expect(
            len(none.rows) == 0 and not none.resume,
            (
                "C8 range: bounds "
                + String(lower)
                + ".."
                + String(upper)
                + " hold no key, so the page is empty and final"
            ),
        )


def c8_upper[S: Store](store: S) raises:
    """C8 upper: a forward scan stops at its upper bound, clipped to the
    prefix, and bounds that cross give an empty page."""
    var included = page(store, _until(Bound.included("c8/b"), 8))
    _expect(
        same_strs(keys_of(included), _strs("c8/", "c8/a", "c8/b")),
        "C8 upper: an included upper key is the last row",
    )
    _expect(
        not included.resume,
        "C8 upper: a page that reached the upper bound has no token",
    )
    _expect(
        same_strs(
            keys_of(page(store, _until(Bound.excluded("c8/b"), 8))),
            _strs("c8/", "c8/a"),
        ),
        "C8 upper: an excluded upper key is not returned",
    )
    assert_pages(
        store,
        _until(Bound.included("c8/b"), 1),
        _strs("c8/", "c8/a", "c8/b"),
        "C8 upper",
    )
    _expect(
        same_strs(
            keys_of(page(store, _until(Bound.included("c9"), 8))), c8_keys()
        ),
        "C8 upper: an upper bound past the prefix stops at the prefix",
    )
    # Bounds that leave no key: before the prefix, crossed, and one key
    # excluded.
    _assert_empty(store, Bound.unbounded(), Bound.included("c8.z"))
    _assert_empty(store, Bound.included("c8/d"), Bound.included("c8/b"))
    _assert_empty(store, Bound.excluded("c8/b"), Bound.excluded("c8/b"))
    _assert_empty(store, Bound.included("c8/b"), Bound.excluded("c8/b"))
    _assert_empty(store, Bound.excluded("c8/b"), Bound.included("c8/b"))
    var one = c8_scan(8)
    one.lower = Bound.included("c8/b")
    one.upper = Bound.included("c8/b")
    _expect(
        same_strs(keys_of(page(store, one)), _strs("c8/b")),
        "C8 range: equal included bounds hold their key",
    )


def c8_reverse[S: Store](store: S) raises:
    """C8 reverse: descending order from the upper bound, a token that resumes
    below the last key, and the lower bound and prefix as in a forward scan."""
    var e_acute = "c8/" + String(chr(0xE9))
    var first = page(store, c8_scan(2).reverse())
    _expect(
        same_strs(keys_of(first), _strs(e_acute, "c8/d")),
        "C8 reverse: a reverse page holds the last keys of the range, descending",
    )
    _expect(
        Bool(first.resume), "C8 reverse: a full page has a token"
    )
    _expect(
        same_strs(
            keys_of(
                page(store, c8_scan(2).reverse().resume(first.resume.value()))
            ),
            _strs("c8/c", "c8/b"),
        ),
        (
            "C8 reverse resume: the token resumes just below the last key, and"
            " an expired key does not shorten the page"
        ),
    )
    var at_or_before = c8_scan(1).reverse().with_upper(Bound.included("c8/bz"))
    _expect(
        same_strs(keys_of(page(store, at_or_before)), _strs("c8/b")),
        (
            "C8 reverse: limit 1 under an included upper bound is the last"
            " live key at or before it"
        ),
    )
    var down_to = c8_scan(8).reverse().with_lower(Bound.included("c8/c"))
    var stopped = page(store, down_to)
    _expect(
        same_strs(keys_of(stopped), _strs(e_acute, "c8/d", "c8/c")),
        "C8 reverse: a reverse scan stops at its lower bound",
    )
    _expect(
        not stopped.resume,
        "C8 reverse: a page that reached the lower bound has no token",
    )
    var keys = c8_keys()
    var descending = List[String]()
    for i in range(len(keys)):
        descending.append(keys[len(keys) - 1 - i])
    assert_pages(
        store, c8_scan(1).reverse(), descending, "C8 reverse paging"
    )


def c8_concurrent[S: Store](store: S) raises:
    """C8 concurrent: commits between pages, behind the token, ahead of it, and
    a delete and an update ahead of it."""
    var first = page(store, c8_scan(3))
    _expect(
        same_strs(keys_of(first), _strs("c8/", "c8/a", "c8/b")),
        "C8 limit: page of 3",
    )
    _ = commit_of(
        store,
        Txn()
        .put("c8/aa", "behind", Cond.absent())
        .put("c8/bz", "ahead", Cond.absent())
        .put("c8/c", "updated", Cond.any())
        .delete("c8/d", Cond.any()),
        "the concurrent commit applies",
    )
    _expect(Bool(first.resume), "a token")
    var rest = page(store, c8_scan(8).resume(first.resume.value()))
    _expect(
        same_strs(
            keys_of(rest), _strs("c8/bz", "c8/c", "c8/" + String(chr(0xE9)))
        ),
        (
            "C8 concurrent keys: the next page holds keys committed ahead of"
            " the token, not behind it, and not a deleted key"
        ),
    )
    _expect(
        rest.rows[1].row.value == bytes_of("updated"),
        "C8 concurrent value: a page shows the value committed before it was read",
    )


def c8_empty_prefix[S: Store](store: S) raises:
    """C8 empty prefix: every key is under it and no string follows them all,
    so the span has no upper bound and a scan runs to the end of the store, or
    from it in reverse."""
    var everything = ScanRange.new("", 8)
    var tail = everything.with_lower(
        Bound.excluded("c8/" + String(chr(0xE9)))
    )
    _expect(
        same_strs(keys_of(page(store, tail)), _strs("c80", "c8~")),
        (
            "C8 empty prefix: a forward scan runs from its lower bound to the"
            " last key in the store"
        ),
    )
    var last = everything.reverse().with_limit(1)
    _expect(
        same_strs(keys_of(page(store, last)), _strs("c8~")),
        "C8 empty prefix: a reverse scan begins at the last key in the store",
    )
