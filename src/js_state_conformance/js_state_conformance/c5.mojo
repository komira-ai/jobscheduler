# =============================================================================
# c5.mojo: clause C5, the ordered feed: prefix scans are ordered; the feed
# resumes from a revision and never skips a row that can still commit.
#
# The port of `c5_ordered_feed` (crates/js-state/src/conformance.rs).
#
# Differences from the Rust code: the closure given to `commit_out_of_order` is
# the `Between` struct `_Poll`, which holds the store and the poller's cursor
# and the rows seen so far.
# =============================================================================

from std.memory import Pointer

from clock import ManualClock

from js_state import Change, Cond, Event, Revision, Store, Txn

from ._say import debug_list
from ._support import (
    bytes_of,
    changes,
    commit_of,
    drain,
    same_changes,
    same_strs,
    scan_keys,
)
from .backend import Backend, Between


struct _Poll[S: Store, so: Origin[mut=False]](Between):
    """The poller of C5's interleaved commits: each run reads the feed after
    its cursor and keeps what it read."""

    var store: Pointer[Self.S, Self.so]
    var seen: List[Change]
    var cursor: Revision

    def __init__(
        out self, store: Pointer[Self.S, Self.so], cursor: Revision
    ):
        self.store = store
        self.seen = List[Change]()
        self.cursor = cursor

    def run(mut self) raises:
        ref store = self.store[]
        var got = drain(store, self.cursor)
        for i in range(len(got.rows)):
            self.seen.append(got.rows[i].copy())
        self.cursor = got.cursor


def _interleaved[
    B: Backend
](backend: B, store: B.S, end: Revision) raises -> List[Change]:
    """Every feed row a poller sees from `end` on while two commits land out of
    order, polling once between them and once after."""
    var poll = _Poll(Pointer(to=store), end)
    var conflict = backend.commit_out_of_order(
        store,
        Txn().put("c5/first", "1", Cond.any()),
        Txn().put("c5/second", "2", Cond.any()),
        poll,
    )
    if conflict:
        raise Error(
            "the interleaved transactions apply: " + String(conflict.value())
        )
    var rest = drain(store, poll.cursor)
    var seen = poll.seen.copy()
    for i in range(len(rest.rows)):
        seen.append(rest.rows[i].copy())
    return seen^


def c5_ordered_feed[B: Backend](backend: B) raises:
    """C5: prefix scans are ordered; the feed resumes from a revision and never
    skips a row that can still commit."""
    var store = backend.open(ManualClock())

    var puts = List[String]()
    puts.append("c5/b")
    puts.append("c5/a")
    puts.append("c5/c")
    puts.append("other/x")
    for i in range(len(puts)):
        _ = commit_of(store, Txn().put(puts[i], puts[i], Cond.any()), "put")
    var keys = scan_keys(store, "c5/")
    var want_keys = List[String]()
    want_keys.append("c5/a")
    want_keys.append("c5/b")
    want_keys.append("c5/c")
    if not same_strs(keys, want_keys):
        raise Error("C5 scan: keys come back in key order, only under the prefix")
    _ = commit_of(store, Txn().delete("c5/b", Cond.any()), "delete")

    var drained = drain(store, Revision.ZERO)
    var feed = drained.rows.copy()
    var end = drained.cursor
    if len(feed) != 5:
        raise Error("C5 feed: one row per put and delete")
    for i in range(len(feed) - 1):
        if not (feed[i].revision < feed[i + 1].revision):
            raise Error(
                "C5 feed: rows are in strictly ascending revision order"
            )
    if feed[4].event != Event.delete():
        raise Error("C5 feed: a delete is a Delete row")
    if feed[0].event != Event.put(bytes_of("c5/b")):
        raise Error("C5 feed: a put row carries the value")

    # Paging by limit and resuming from the cursor reproduces the feed.
    var paged = List[Change]()
    var cursor = Revision.ZERO
    while True:
        var page = changes(store, cursor, 2)
        if len(page.rows) > 2:
            raise Error("C5 feed: a page holds at most the limit")
        cursor = page.cursor
        if len(page.rows) == 0:
            break
        for i in range(len(page.rows)):
            paged.append(page.rows[i].copy())
    if not same_changes(paged, feed):
        raise Error(
            "C5 resume: paging with cursors must neither skip nor repeat a row"
        )
    if cursor != end:
        raise Error("C5 resume: the end cursors agree")

    # Two commits whose revisions are taken in one order and commit in the
    # other.
    var seen = _interleaved(backend, store, end)
    var seen_keys = List[String]()
    for i in range(len(seen)):
        seen_keys.append(seen[i].key)
    var saw_first = False
    var saw_second = False
    for i in range(len(seen_keys)):
        if seen_keys[i] == "c5/first":
            saw_first = True
        if seen_keys[i] == "c5/second":
            saw_second = True
    if not saw_first:
        raise Error(
            "C5 interleaved: a poller that saw the later revision first"
            " skipped the earlier one, saw "
            + debug_list(seen_keys)
        )
    if not saw_second:
        raise Error(
            "C5 interleaved: the later revision was never seen, saw "
            + debug_list(seen_keys)
        )
    for i in range(len(seen) - 1):
        if not (seen[i].revision < seen[i + 1].revision):
            raise Error(
                "C5 interleaved: rows reach the poller in revision order, each"
                " once"
            )
