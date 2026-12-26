# =============================================================================
# test_sqlite_claim.mojo: `claim_decide` and `head` on the SQLite store: a
# decision made on the rows it read commits, declines, conflicts or is held, the
# store tells no head, and a write to the claimed row between the read and the
# commit is a conflict, not a lost update.
#
# The ported tests of crates/js-state/tests/claim_decide.rs, the SQLite parts
# (`sqlite_decides_claims_with_the_provided_implementation_and_tells_no_head`,
# `the_provided_claim_conflicts_when_the_claimed_row_changes_under_it`), which
# run `decisions_commit_decline_conflict_or_are_held` on the store.
#
# Differences from the Rust tests:
# - The fake's tests and the Postgres tests of claim_decide.rs are not here.
# - A decision is a `ClaimDecider` struct. `decide` does not raise, so a failed
#   read inside it is kept in the struct's `failure` text, which each test
#   asserts empty.
# - The racing decision holds the store through an `ArcPointer`, to write to the
#   claimed row between its read and the commit.
# =============================================================================

from std.memory import ArcPointer
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_state import ClaimDecider, Cond, Txn, TxnRead
from js_state.sqlite import Options, SqliteStore

comptime _Db = SqliteStore[ManualClock]


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _open() raises -> _Db:
    """A store in a directory of its own."""
    return _Db.open(mkdtemp() + "/state.db", ManualClock(), Options.default())


def _put(store: _Db, key: String, value: String) raises:
    """An unconditional put that must commit."""
    var outcome = store.txn(Txn().put(key, value, Cond.any()))
    assert_true(outcome.is_ok(), "an unconditional put commits: " + String(outcome))


def _holds(store: _Db, key: String, text: String) raises -> Bool:
    """Whether `key` holds a live row whose value is `text`."""
    var row = store.get(key)
    if not row:
        return False
    return row.value().value == _bytes(text)


def _absent(store: _Db, key: String) raises -> Bool:
    """Whether `key` holds no live row."""
    var row = store.get(key)
    if row:
        return False
    return True


struct _Place(ClaimDecider):
    """Moves the claimed `<key>` row to `placed` when it still reads `queued`,
    and books it under `<prefix><key>`, as a placement does; it reads the rows
    of the prefix beside it."""

    var key: String
    var prefix: String
    var seen: Int
    var failure: String

    def __init__(out self, key: String, prefix: String):
        self.key = key
        self.prefix = prefix
        self.seen = 0
        self.failure = String()

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        try:
            var row = view.get(self.key)
            if not row:
                return None
            var current = row.value().copy()
            if current.value != _bytes("queued"):
                return None
            self.seen = len(view.scan_prefix(self.prefix))
            return Optional[Txn](
                Txn()
                .put(self.key, String("placed"), Cond.version(current.version))
                .put(self.prefix + self.key, String("1"), Cond.absent())
            )
        except e:
            self.failure = String(e)
            return None


struct _Fixed(ClaimDecider):
    """Decides on a fixed transaction without reading, or on nothing, and says
    whether it was asked."""

    var txn: Optional[Txn]
    var asked: Bool

    def __init__(out self, var txn: Optional[Txn]):
        self.txn = txn^
        self.asked = False

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        self.asked = True
        return self.txn.copy()


struct _Racing(ClaimDecider):
    """Reads `q/a`, then writes it through the store, then decides to place it
    on the version it read."""

    var store: ArcPointer[_Db]
    var failure: String

    def __init__(out self, var store: ArcPointer[_Db]):
        self.store = store^
        self.failure = String()

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        try:
            var row = view.get("q/a")
            if not row:
                return None
            var version = row.value().version
            _ = self.store[].txn(
                Txn().put("q/a", String("changed elsewhere"), Cond.any())
            )
            return Optional[Txn](
                Txn()
                .put("p/a", String("1"), Cond.absent())
                .put("q/a", String("placed"), Cond.version(version))
            )
        except e:
            self.failure = String(e)
            return None


def test_sqlite_decides_claims_with_the_provided_implementation_and_tells_no_head() raises:
    """A decision commits what it decided on the rows it read, declines when it
    returns nothing, is a conflict when a precondition of what it decided fails,
    is held when a claimed key holds no row; and the store tells no head."""
    var store = _open()
    _put(store, "q/a", "queued")
    _put(store, "on/x", "1")

    var place = _Place("q/a", "on/")
    var claim = List[String]()
    claim.append("q/a")
    var committed = store.claim_decide(claim, place)
    assert_equal(place.failure, "", "the decision's reads succeeded")
    assert_true(committed.is_committed(), String(committed))
    assert_equal(place.seen, 1, "the decision read the rows under the prefix")
    assert_true(_holds(store, "q/a", "placed"), "the claimed row was placed")
    assert_true(_holds(store, "on/q/a", "1"), "the booking row was written")

    var again = _Place("q/a", "on/")
    var declined = store.claim_decide(claim, again)
    assert_true(
        declined.is_declined(),
        "a row that no longer reads queued: " + String(declined),
    )

    _put(store, "q/b", "queued")
    var two = Txn().put("z", "1", Cond.absent()).put("on/x", "2", Cond.absent())
    var fixed = _Fixed(Optional[Txn](two^))
    var claim_b = List[String]()
    claim_b.append("q/b")
    var conflict = store.claim_decide(claim_b, fixed)
    assert_true(conflict.is_conflict(), String(conflict))
    assert_equal(conflict.conflict_value().key, "on/x", "the failed operation's key")
    assert_true(_absent(store, "z"), "a conflict wrote nothing")

    var nothing = _Fixed(Optional[Txn]())
    var missing = List[String]()
    missing.append("q/none")
    var held = store.claim_decide(missing, nothing)
    assert_true(held.is_held(), String(held))
    assert_true(not nothing.asked, "a key with no row is not decided on")

    assert_true(not store.head(), "the SQLite store tells no head")


def test_the_provided_claim_conflicts_when_the_claimed_row_changes_under_it() raises:
    """A write to the claimed row between the read and the commit makes the claim
    a conflict, and the placement it decided on is not written."""
    var store = ArcPointer(_open())
    _put(store[], "q/a", "queued")
    var racing = _Racing(store.copy())
    var claim = List[String]()
    claim.append("q/a")
    var outcome = store[].claim_decide(claim, racing)
    assert_equal(racing.failure, "", "the decision's read and write succeeded")
    assert_true(outcome.is_conflict(), String(outcome))
    assert_true(_absent(store[], "p/a"), "the placement was not written")
    assert_true(
        _holds(store[], "q/a", "changed elsewhere"),
        "the other write is what the row holds",
    )


def main() raises:
    test_sqlite_decides_claims_with_the_provided_implementation_and_tells_no_head()
    test_the_provided_claim_conflicts_when_the_claimed_row_changes_under_it()
    print("test_sqlite_claim: PASS")
