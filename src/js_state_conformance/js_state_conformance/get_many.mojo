# =============================================================================
# get_many.mojo: `Store.get_many`: the live rows of a set of keys, each once,
# in key order, as `Store.get` answers each.
#
# The port of crates/js-state/src/conformance/get_many.rs.
#
# Differences from the Rust code: durations are `UInt64` nanoseconds; a store
# error raises `Error("the store is reachable: ...")`.
# =============================================================================

from clock import ManualClock

from js_state import Cond, Entry, Store, Txn, Versioned

from ._support import commit_of, same_row, same_strs, value
from .backend import Backend

comptime _SECOND_NS: UInt64 = 1_000_000_000


def _get_many[S: Store](store: S, keys: List[String]) raises -> List[Entry]:
    """The rows `Store.get_many` answers for `keys`."""
    try:
        return store.get_many(keys.copy())
    except e:
        raise Error("the store is reachable: " + String(e))


def _keys(rows: List[Entry]) -> List[String]:
    var keys = List[String]()
    for i in range(len(rows)):
        keys.append(rows[i].key)
    return keys^


def get_many_reads_each_live_key_once_in_key_order[
    B: Backend
](backend: B) raises:
    """Seeds `gm/a`, `gm/b` (with a time to live of one second) and `gm/c`,
    then asks for `gm/c`, `gm/a`, a key with no row, `gm/b` and `gm/a` again:
    the answer is each live key once, in key order, with the value, version and
    expiry `Store.get` gives. Once the clock passes `gm/b`'s expiry it is left
    out, reaped or not, and an empty list reads nothing."""
    var clock = ManualClock()
    var store = backend.open(clock)
    _ = commit_of(
        store,
        Txn()
        .put("gm/a", "1", Cond.absent())
        .put_ttl("gm/b", "2", _SECOND_NS, Cond.absent())
        .put("gm/c", "3", Cond.absent()),
        "the seed commits",
    )
    var wanted = List[String]()
    wanted.append("gm/c")
    wanted.append("gm/a")
    wanted.append("gm/none")
    wanted.append("gm/b")
    wanted.append("gm/a")
    var rows = _get_many(store, wanted)
    var want = List[String]()
    want.append("gm/a")
    want.append("gm/b")
    want.append("gm/c")
    if not same_strs(_keys(rows), want):
        raise Error(
            "get_many keys: each live key once, in key order, and no key"
            " without a row"
        )
    for i in range(len(rows)):
        if not same_row(
            Optional[Versioned](rows[i].row.copy()), value(store, rows[i].key)
        ):
            raise Error(
                "get_many rows: a row is what get answers for its key"
            )
    clock.advance_ns(_SECOND_NS)
    var later = _get_many(store, wanted)
    var want_later = List[String]()
    want_later.append("gm/a")
    want_later.append("gm/c")
    if not same_strs(_keys(later), want_later):
        raise Error(
            "get_many expiry: a key whose expiry the clock reached is left"
            " out, reaped or not"
        )
    if len(_get_many(store, List[String]())) != 0:
        raise Error("get_many empty: no key, no row")
