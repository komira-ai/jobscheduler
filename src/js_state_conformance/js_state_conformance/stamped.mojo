# =============================================================================
# stamped.mojo: `Store.txn_stamped`: one transaction built from the store's
# clock as read for it, applied as `Store.txn` applies the transaction built.
#
# The port of crates/js-state/src/conformance/stamped.rs.
#
# Differences from the Rust code: Rust's closures are the one struct `_Build`
# (a `TxnBuilder`) whose `kind` picks the transaction, and which records the
# readings it was called with; the `{over:?}` and `{mixed:?}` of an answer are
# written by `_show` as Rust's `Debug` writes an `Option<Result<Commit,
# Conflict>>`; durations are `UInt64` nanoseconds.
# =============================================================================

from clock import ManualClock

from js_state import (
    Change,
    Cond,
    Conflict,
    Event,
    Outcome,
    Revision,
    Store,
    StoreTime,
    Txn,
    TxnBuilder,
)

from ._say import debug_quoted, debug_revision, debug_u64s
from ._support import bytes_of, changes, commit_of, value
from .backend import Backend

comptime _SECOND_NS: UInt64 = 1_000_000_000

# The transactions `_Build` makes.
comptime _CREATES: Int = 0
comptime _DECLINES: Int = 1
comptime _TAKEN: Int = 2
comptime _OVER_EXPIRED: Int = 3
comptime _MIXED: Int = 4


struct _Build(TxnBuilder):
    """A builder that records every reading it is called with."""

    # Which transaction to build.
    var kind: Int
    # The readings `build` was called with, in order.
    var seen: List[StoreTime]

    def __init__(out self, kind: Int):
        self.kind = kind
        self.seen = List[StoreTime]()

    def build(mut self, now: StoreTime) -> Optional[Txn]:
        self.seen.append(now)
        if self.kind == _CREATES:
            var stamp = String(now.since(StoreTime.ZERO) // 1000)
            return Txn().put("st/a", stamp, Cond.absent()).put(
                "st/b", "b", Cond.any()
            )
        if self.kind == _TAKEN:
            return Txn().put("st/c", "c", Cond.absent()).put(
                "st/a", "again", Cond.absent()
            )
        if self.kind == _OVER_EXPIRED:
            return Txn().put("st/e", "new", Cond.absent())
        if self.kind == _MIXED:
            return (
                Txn()
                .check("st/b", Cond.any())
                .delete("st/b", Cond.any())
                .put("st/d", "d", Cond.absent())
            )
        return None


struct _Stamped(Movable):
    """The answer of `txn_stamped` and the readings its builder was called
    with."""

    var answer: Optional[Outcome]
    var seen: List[StoreTime]

    def __init__(out self, var answer: Optional[Outcome], var seen: List[StoreTime]):
        self.answer = answer^
        self.seen = seen^


def _stamped[S: Store](store: S, kind: Int) raises -> _Stamped:
    """`_Build(kind)` stamped on `store`."""
    var build = _Build(kind)
    try:
        var answer = store.txn_stamped(build)
        return _Stamped(answer^, build.seen.copy())
    except e:
        raise Error("the store is reachable: " + String(e))


def _show(answer: Optional[Outcome]) -> String:
    """`answer` as Rust's `{:?}` writes an `Option<Result<Commit, Conflict>>`."""
    if not answer:
        return "None"
    var outcome = answer.value().copy()
    if outcome.is_ok():
        var commit = outcome.commit()
        return (
            "Some(Ok(Commit { revision: "
            + debug_revision(commit.revision)
            + ", counters: "
            + debug_u64s(commit.counters)
            + " }))"
        )
    var conflict = outcome.conflict()
    return (
        "Some(Err(Conflict { index: "
        + String(conflict.index)
        + ", key: "
        + debug_quoted(conflict.key)
        + " }))"
    )


def _holds[S: Store](store: S, key: String, text: String) raises -> Bool:
    """Whether `key` has a live row whose value is `text`."""
    var row = value(store, key)
    if not row:
        return False
    return row.value().value == bytes_of(text)


def _feed_after[S: Store](store: S, after: Revision) raises -> List[Change]:
    """The feed of `store` after `after`."""
    return changes(store, after, 100).rows.copy()


def _is_put(row: Change, revision: Revision, key: String, text: String) -> Bool:
    return (
        row.revision == revision
        and row.key == key
        and row.event == Event.put(bytes_of(text))
    )


def a_stamped_txn_is_built_from_the_store_clock_and_applied_as_built[
    B: Backend
](backend: B) raises:
    """A transaction that creates keys is built once, from the store's clock as
    it reads before the call's commit, and its puts commit in order at
    consecutive revisions, the last the commit's; one whose build declines
    writes nothing and answers None; one whose key holds a live row answers the
    conflict of that operation and writes none of its keys; one whose key holds
    a row the clock expired puts over it; and one with other operations (a
    delete, a check) is applied as `Store.txn` applies it."""
    var clock = ManualClock()
    clock.advance_ns(5 * _SECOND_NS)
    var store = backend.open(clock)
    var at = StoreTime(clock.now_ns())
    var created = _stamped(store, _CREATES)
    if len(created.seen) != 1 or created.seen[0] != at:
        raise Error(
            "stamped clock: build is called once, with the store's clock"
        )
    if not created.answer:
        raise Error("stamped commit: a built transaction is applied")
    var outcome = created.answer.value().copy()
    if outcome.is_err():
        raise Error(
            "stamped commit: keys that hold no row are created: "
            + String(outcome.conflict())
        )
    var commit = outcome.commit()
    if not _holds(store, "st/a", "5000000"):
        raise Error(
            "stamped commit: the row holds what was built from the reading"
        )
    var feed = _feed_after(store, Revision.ZERO)
    var first = Revision(commit.revision.n - 1)
    if (
        len(feed) != 2
        or not _is_put(feed[0], first, "st/a", "5000000")
        or not _is_put(feed[1], commit.revision, "st/b", "b")
    ):
        raise Error(
            "stamped commit: the puts commit in order, the last at the"
            " commit's revision"
        )

    var declined = _stamped(store, _DECLINES)
    if Bool(declined.answer):
        raise Error("stamped decline: a declined build answers None")
    if len(_feed_after(store, commit.revision)) != 0:
        raise Error("stamped decline: a declined build writes nothing")

    var taken = _stamped(store, _TAKEN)
    var conflicted = False
    if taken.answer and taken.answer.value().is_err():
        conflicted = taken.answer.value().conflict() == Conflict(1, "st/a")
    if not conflicted:
        raise Error(
            "stamped conflict: a key that holds a live row is the conflict of"
            " its operation"
        )
    if not _holds(store, "st/a", "5000000") or value(store, "st/c"):
        raise Error(
            "stamped conflict: a transaction that conflicts writes none of its"
            " keys"
        )

    _ = commit_of(
        store,
        Txn().put_ttl("st/e", "old", _SECOND_NS, Cond.absent()),
        "the expiring row commits",
    )
    clock.advance_ns(_SECOND_NS)
    var over = _stamped(store, _OVER_EXPIRED)
    if not over.answer or not over.answer.value().is_ok():
        raise Error(
            "stamped expiry: a key whose row expired is absent, so it is"
            " created: "
            + _show(over.answer)
        )
    if not _holds(store, "st/e", "new"):
        raise Error("stamped expiry: the new row replaces the expired one")

    var mixed = _stamped(store, _MIXED)
    if not mixed.answer or not mixed.answer.value().is_ok():
        raise Error(
            "stamped other operations: a check, a delete and a put commit: "
            + _show(mixed.answer)
        )
    if value(store, "st/b") or not _holds(store, "st/d", "d"):
        raise Error(
            "stamped other operations: the delete and the put are applied"
        )
