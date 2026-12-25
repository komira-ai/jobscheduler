# =============================================================================
# c5_trim.mojo: C5 trim: the change feed can be trimmed from the old end, and a
# reader whose cursor the trim passed is told so instead of being given a feed
# with a hole in it.
#
# The port of crates/js-state/src/conformance/c5_trim.rs.
#
# Differences from the Rust code: the refusal of a stale read is matched on the
# `StoreError`'s kind, `after` and `floor`; the message of a failed check is
# the Rust assertion's.
# =============================================================================

from clock import ManualClock

from js_state import Cond, Revision, Store, Txn

from ._support import commit_of, changes, drain, padded
from .backend import Backend

# How many changes the clause writes first: one feed row each, at revisions 1
# to this.
comptime _WRITES: UInt64 = 10

# The first trim's bound.
comptime _FIRST: UInt64 = 4

# The second trim's bound, higher than the first.
comptime _SECOND: UInt64 = 7


def _put[S: Store](store: S, n: UInt64) raises:
    _ = commit_of(
        store, Txn().put("c5t/" + padded(n, 3), "v", Cond.any()), "put"
    )


def _revisions[S: Store](store: S, after: UInt64) raises -> List[UInt64]:
    """The revisions of every feed row after `after`."""
    var rows = drain(store, Revision(after)).rows.copy()
    var out = List[UInt64]()
    for i in range(len(rows)):
        out.append(rows[i].revision.n)
    return out^


def _trim[S: Store](store: S, before: UInt64) raises -> UInt64:
    """Trims the feed at `before`; the number of rows deleted."""
    try:
        return store.trim_feed(Revision(before))
    except e:
        raise Error("the store is reachable: " + String(e))


def _stale[
    S: Store
](store: S, after: UInt64, floor: UInt64, what: String) raises:
    var refused = False
    try:
        _ = store.changes(Revision(after), 64)
    except e:
        refused = (
            e.is_stale_cursor()
            and e.after == Revision(after)
            and e.floor == Revision(floor)
        )
    if not refused:
        raise Error(
            "C5 trim stale: "
            + what
            + ": a read after "
            + String(after)
            + " must be refused with the floor "
            + String(floor)
            + ", or it returns a feed that skips the trimmed rows"
        )


def _fresh[
    S: Store
](store: S, after: UInt64, through: UInt64, what: String) raises:
    var got = _revisions(store, after)
    var ok = UInt64(len(got)) == through - after
    if ok:
        for i in range(len(got)):
            if got[i] != after + 1 + UInt64(i):
                ok = False
    if not ok:
        raise Error(
            "C5 trim kept: "
            + what
            + ": a read after "
            + String(after)
            + " must return every row up to "
            + String(through)
            + ", in order"
        )


def c5_feed_trim[B: Backend](backend: B) raises:
    """C5 trim: `trim_feed` deletes the rows at or below its bound and no
    others, counts them, never lowers the floor, refuses a read below the
    floor, serves a read at or past it as before, and keeps the trim across a
    restart."""
    var store = backend.open(ManualClock())
    for n in range(1, Int(_WRITES) + 1):
        _put(store, UInt64(n))

    var from_start = -1
    try:
        from_start = len(store.changes(Revision.ZERO, 64).rows)
    except:
        from_start = -1
    if from_start != Int(_WRITES):
        raise Error(
            "C5 trim floor: a feed never trimmed has floor 0 and serves a"
            " read from the start"
        )

    var removed = _trim(store, _FIRST)
    if removed != _FIRST:
        raise Error(
            "C5 trim count: trim_feed("
            + String(_FIRST)
            + ") returns exactly the number of rows it deleted"
        )
    _fresh(store, _FIRST, _WRITES, "after the first trim")
    _stale(store, _FIRST - 1, _FIRST, "just below the floor")
    _stale(store, 0, _FIRST, "from the start")

    if _trim(store, _FIRST) != 0:
        raise Error(
            "C5 trim again: trimming at the floor again deletes nothing"
        )
    if _trim(store, _FIRST - 2) != 0:
        raise Error(
            "C5 trim below: trimming below the floor deletes nothing"
        )
    _stale(
        store,
        _FIRST - 2,
        _FIRST,
        "the floor does not fall with a lower trim",
    )
    _fresh(store, _FIRST, _WRITES, "after trims that did nothing")

    _put(store, _WRITES + 1)
    _fresh(store, _FIRST, _WRITES + 1, "a row written after a trim")

    store = backend.restart(store^)
    _stale(
        store,
        _FIRST - 1,
        _FIRST,
        "after a restart, the first trim is durable",
    )
    _fresh(store, _FIRST, _WRITES + 1, "after a restart")

    removed = _trim(store, _SECOND)
    if removed != _SECOND - _FIRST:
        raise Error(
            "C5 trim count: a second trim counts only the rows between the"
            " floors"
        )
    store = backend.restart(store^)
    _stale(
        store,
        _SECOND - 1,
        _SECOND,
        "after a restart, the second trim is durable",
    )
    _fresh(
        store,
        _SECOND,
        _WRITES + 1,
        "after the second trim and a restart",
    )

    # A bound past the head removes everything and stops at the head: nothing
    # beyond it exists, and the next write is read from the head.
    removed = _trim(store, _WRITES * 100)
    if removed != _WRITES + 1 - _SECOND:
        raise Error(
            "C5 trim head: a bound past the head deletes every remaining row"
            " and no more"
        )
    var at_head = changes(store, Revision(_WRITES + 1), 64)
    if len(at_head.rows) != 0 or at_head.cursor != Revision(_WRITES + 1):
        raise Error(
            "C5 trim head: the floor is the head, and a read from the head is"
            " served, empty"
        )
    _stale(store, _WRITES, _WRITES + 1, "just below a floor at the head")
    _put(store, _WRITES + 2)
    _fresh(
        store,
        _WRITES + 1,
        _WRITES + 2,
        "a write after a trim to the head",
    )
