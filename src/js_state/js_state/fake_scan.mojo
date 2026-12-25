# =============================================================================
# fake_scan.mojo: the range walk of the in-memory back end (module only).
#
# The port of the scan pieces of `fake.rs` (crates/js-state/src/fake.rs):
# `Fake::flawed`'s `included`, the `BTreeMap::range` walk over a `KeySpan`, and
# the cursor snapshot of the scan flaws. Nothing here reads a flaw: `Fake`
# (fake.mojo) decides what to ask for.
#
# Differences from the Rust code: the range is the pair of positions of a
# bisection in the sorted key list, not a `BTreeMap::range` iterator.
# =============================================================================

from .clock import StoreTime
from .fake_data import FakeData, lower_bound
from .scan import Bound, KeySpan
from .types import Entry


def included(bound: Bound) -> Bound:
    """`bound` with an excluded key read as included (an unbounded or
    included bound is unchanged)."""
    if bound.is_excluded():
        return Bound.included(bound.key())
    return bound.copy()


def reversed_entries(rows: List[Entry]) -> List[Entry]:
    """The rows in the opposite order."""
    var out = List[Entry]()
    var i = len(rows)
    while i > 0:
        i -= 1
        out.append(rows[i].copy())
    return out^


def span_positions(data: FakeData, span: KeySpan) -> Tuple[Int, Int]:
    """The positions `[lo, hi)` of `data`'s sorted rows that lie in `span`."""
    var n = len(data.row_keys)
    var lo = lower_bound(data.row_keys, span.lower_key)
    if not span.lower_included and lo < n and data.row_keys[lo] == span.lower_key:
        lo += 1
    var hi = n
    if span.upper.is_included():
        hi = lower_bound(data.row_keys, span.upper.key())
        if hi < n and data.row_keys[hi] == span.upper.key():
            hi += 1
    elif span.upper.is_excluded():
        hi = lower_bound(data.row_keys, span.upper.key())
    if hi < lo:
        hi = lo
    return (lo, hi)


def walk(
    data: FakeData,
    lo: Int,
    hi: Int,
    reverse: Bool,
    take: Int,
    take_before_filter: Bool,
    now: StoreTime,
) -> List[Entry]:
    """The rows at positions `[lo, hi)`, ascending or (with `reverse`)
    descending, of which at most `take` are read. The live ones are kept.
    Normally the expired are skipped before the count (`take` live rows);
    with `take_before_filter` the count runs over every row first, so an
    expired row in the window takes a row's place."""
    var out = List[Entry]()
    var taken = 0
    var i = hi - 1 if reverse else lo
    while True:
        if reverse and i < lo:
            break
        if not reverse and i >= hi:
            break
        if taken >= take:
            break
        var live = data.rows[i].alive(now)
        if take_before_filter:
            taken += 1
            if live:
                out.append(
                    Entry(data.row_keys[i].copy(), data.rows[i].versioned())
                )
        elif live:
            taken += 1
            out.append(
                Entry(data.row_keys[i].copy(), data.rows[i].versioned())
            )
        i += -1 if reverse else 1
    return out^
