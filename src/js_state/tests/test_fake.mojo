# =============================================================================
# test_fake.mojo: the in-memory store: its two-step commit (`prepare` then
# `finish`), its ungrouped-sync flaw, deletes of absent keys, a trim bounded
# past the head, and its decisions on claimed rows and its head.
#
# The ported tests of crates/js-state/tests/fake_finish.rs
# (`finish_answers_the_conflict_of_a_precondition_lost_since_prepare`,
# `an_ungrouped_store_syncs_for_a_commit_and_not_for_a_conflict`,
# `deleting_a_key_that_is_not_there_commits_and_writes_nothing`,
# `a_trim_stops_below_a_revision_that_can_still_commit`) and the fake's parts
# of crates/js-state/tests/claim_decide.rs (`the_fake_decides_claims`,
# `the_fake_tells_its_head`). Differences from the Rust code: time is a
# `ManualClock` in nanoseconds, shared with the fake by copy; a decision is a
# struct that implements `ClaimDecider` (a Mojo closure cannot be passed as
# a trait), and one that cannot raise records a failed read in a field the test
# checks is empty; the shared handle tests of store.rs are in test_shared.mojo.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from clock import ManualClock

from js_state import (
    Claim,
    ClaimDecider,
    Cond,
    Fake,
    Flaw,
    FAKE_SYNC_COST_NS,
    Revision,
    StoreError,
    StoreTime,
    Txn,
    TxnRead,
)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _put(store: Fake, key: String, value: String) raises:
    """An unconditional put, which must commit."""
    var outcome = store.txn(Txn().put(key, value, Cond.any()))
    assert_true(outcome.is_ok(), "an unconditional put of " + key + " commits")


def _text_is(store: Fake, key: String, want: String) raises -> Bool:
    """Whether `key` holds a row whose value is the bytes of `want`."""
    var row = store.get(key)
    if not row:
        return False
    return row.value().value == _bytes(want)


def _is_absent(store: Fake, key: String) raises -> Bool:
    var got = store.get(key)
    if got:
        return False
    return True


def _keys_of(store: Fake, after: Revision) raises -> List[String]:
    var out = List[String]()
    var page = store.changes(after, 10)
    for i in range(len(page.rows)):
        out.append(page.rows[i].key)
    return out^


def _changes_refusal(store: Fake, after: Revision) -> Optional[StoreError]:
    try:
        _ = store.changes(after, 10)
    except e:
        return Optional[StoreError](e.copy())
    return None


def test_finish_answers_the_conflict_of_a_precondition_lost_since_prepare() raises:
    """A prepared put that lost its precondition to another writer answers
    with the conflict, leaves the other writer's row, and pays no sync. Catches
    `finish` writing a transaction whose precondition was broken after
    `prepare`."""
    var clock = ManualClock()
    var store = Fake.with_flaw(clock.copy(), Flaw.NONE)
    var deferred = store.prepare(Txn().put("k", "late", Cond.absent()))
    var first = store.txn(Txn().put("k", "first", Cond.any()))
    assert_true(first.is_ok(), "the first write commits")
    var synced = clock.now_ns()
    var outcome = store.finish(deferred^)
    assert_true(outcome.is_err(), "k exists now")
    assert_equal(outcome.conflict().index, 0, "the failed operation")
    assert_equal(outcome.conflict().key, String("k"), "the failed key")
    assert_true(
        _text_is(store, "k", "first"), "the lost write must not land"
    )
    assert_equal(clock.now_ns(), synced, "a conflict pays no sync")


def test_an_ungrouped_store_syncs_for_a_commit_and_not_for_a_conflict() raises:
    """An ungrouped store pays one sync for a commit and none for a conflict.
    Catches a store that syncs after a transaction that did not apply."""
    var clock = ManualClock()
    var store = Fake.with_flaw(clock.copy(), Flaw.UNGROUPED)
    var committed = store.txn(Txn().put("k", "v", Cond.absent()))
    assert_true(committed.is_ok(), "the first put commits")
    var after_commit = clock.now_ns()
    assert_true(
        StoreTime(after_commit)
        == StoreTime.ZERO.saturating_add(FAKE_SYNC_COST_NS),
        "one sync for the commit",
    )
    var refused = store.txn(Txn().put("k", "w", Cond.absent()))
    assert_true(refused.is_err(), "k exists")
    assert_equal(clock.now_ns(), after_commit, "a conflict pays no sync")


def test_deleting_a_key_that_is_not_there_commits_and_writes_nothing() raises:
    """A delete of an absent key commits and leaves no feed row. Catches a
    delete of nothing that writes a feed row or takes a revision."""
    var clock = ManualClock()
    var store = Fake.with_flaw(clock.copy(), Flaw.NONE)
    var first = store.txn(Txn().put("k", "v", Cond.any()))
    assert_true(first.is_ok(), "the put commits")
    var gone = store.txn(Txn().delete("absent", Cond.any()))
    assert_true(gone.is_ok(), "the delete commits")
    var rows = store.changes(Revision.ZERO, 10).rows.copy()
    assert_equal(len(rows), 1, "only the put is in the feed")
    assert_true(
        rows[0].revision == first.commit().revision,
        "the feed row is the put's",
    )


def test_a_trim_stops_below_a_revision_that_can_still_commit() raises:
    """A trim bounded past the head stops below the first revision a prepared
    transaction can still take, so that row is read after its commit from the
    floor the trim left. Catches a trim that passes a held revision."""
    var clock = ManualClock()
    var store = Fake.with_flaw(clock.copy(), Flaw.NONE)
    _put(store, "a", "v")
    _put(store, "b", "v")
    var deferred = store.prepare(Txn().put("late", "v", Cond.absent()))
    _put(store, "c", "v")
    var trimmed = store.trim_feed(Revision(UInt64.MAX))
    assert_equal(trimmed, UInt64(2), "two rows trimmed")
    var finished = store.finish(deferred^)
    assert_true(finished.is_ok(), "the prepared put commits")
    var keys = _keys_of(store, Revision(2))
    assert_equal(len(keys), 2, "two rows after the floor")
    assert_equal(keys[0], String("late"), "a row the trim must keep was lost")
    assert_equal(keys[1], String("c"), "the row after it")
    var refusal = _changes_refusal(store, Revision(1))
    assert_true(Bool(refusal), "a cursor below the floor is refused")
    assert_true(
        refusal.value() == StoreError.stale_cursor(Revision(1), Revision(2)),
        "the stale cursor names the cursor and the floor",
    )


# A decision that moves the claimed row to `placed` when it still reads `queued`
# and books it under `booked_prefix`, as a placement does, reading the rows of
# the prefix beside it.
struct _Place(ClaimDecider, Movable):
    var key: String
    var booked_prefix: String
    var seen: Int
    var failure: String
    var called: Bool

    def __init__(out self, key: String, booked_prefix: String):
        self.key = key
        self.booked_prefix = booked_prefix
        self.seen = 0
        self.failure = String("")
        self.called = False

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        self.called = True
        try:
            var row = view.get(self.key)
            if not row:
                return None
            var current = row.value().copy()
            if not (current.value == _bytes("queued")):
                return None
            self.seen = len(view.scan_prefix(self.booked_prefix))
            return Optional[Txn](
                Txn()
                .put(self.key, "placed", Cond.version(current.version))
                .put(self.booked_prefix + self.key, "1", Cond.absent())
            )
        except e:
            self.failure = String(e)
            return None


# A decision that always answers one fixed transaction, or none.
struct _Fixed(ClaimDecider, Movable):
    var txn: Optional[Txn]
    var called: Bool

    def __init__(out self, var txn: Optional[Txn]):
        self.txn = txn^
        self.called = False

    def decide[R: TxnRead](mut self, mut view: R) -> Optional[Txn]:
        self.called = True
        return self.txn.copy()


def _claim_of(key: String) -> List[String]:
    var out = List[String]()
    out.append(key)
    return out^


def _place(store: Fake, key: String, booked_prefix: String) raises -> Claim:
    var decider = _Place(key, booked_prefix)
    var claim = store.claim_decide(_claim_of(key), decider)
    assert_equal(decider.failure, String(""), "a read of the decision failed")
    return claim^


def test_a_decision_commits_what_it_decided_on_the_rows_it_read() raises:
    """A decision that reads a queued row commits its moves and sees the rows
    under its prefix. Catches a claim that does not commit a decision, or a
    view that reads another store's rows."""
    var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
    _put(store, "q/a", "queued")
    _put(store, "on/x", "1")
    var decider = _Place(String("q/a"), String("on/"))
    var claim = store.claim_decide(_claim_of("q/a"), decider)
    assert_equal(decider.failure, String(""), "the reads of the decision")
    assert_true(claim.is_committed(), "a decision on a queued row commits")
    assert_equal(decider.seen, 1, "the decision read the rows under the prefix")
    assert_true(_text_is(store, "q/a", "placed"), "the claimed row moved")
    assert_true(_text_is(store, "on/q/a", "1"), "the booking was written")


def test_a_decision_that_returns_nothing_is_declined() raises:
    """A decision on a row that no longer reads queued answers declined and
    writes nothing. Catches a claim that commits a declined decision."""
    var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
    _put(store, "q/a", "queued")
    var first = _place(store, "q/a", "on/")
    assert_true(first.is_committed(), "the first placement commits")
    var head = store.head().value()
    var second = _place(store, "q/a", "on/")
    assert_true(second.is_declined(), "a row that no longer reads queued")
    assert_false(second.is_committed(), "a declined claim commits nothing")
    assert_true(store.head().value() == head, "a declined claim moves no head")


def test_a_decision_whose_precondition_fails_is_a_conflict_and_writes_nothing() raises:
    """A decided transaction whose precondition fails answers the conflict of
    the failing operation and writes none of its other puts. Catches a claim
    that reports a failed precondition as a commit."""
    var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
    _put(store, "q/b", "queued")
    _put(store, "on/x", "1")
    var decided = Txn().put("z", "1", Cond.absent()).put(
        "on/x", "2", Cond.absent()
    )
    var decider = _Fixed(Optional[Txn](decided^))
    var claim = store.claim_decide(_claim_of("q/b"), decider)
    assert_true(claim.is_conflict(), "the second put fails")
    assert_equal(claim.conflict_value().key, String("on/x"), "the failed key")
    assert_equal(claim.conflict_value().index, 1, "the failed operation")
    assert_true(_is_absent(store, "z"), "a conflict wrote nothing")
    assert_true(_text_is(store, "on/x", "1"), "the row kept its value")


def test_a_claim_on_a_key_with_no_row_is_held_and_decides_nothing() raises:
    """A claimed key that holds no live row answers held without calling the
    decision. Catches a claim that decides on a key that is not there."""
    var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
    var decider = _Fixed(Optional[Txn]())
    var claim = store.claim_decide(_claim_of("q/none"), decider)
    assert_true(claim.is_held(), "no row, so held")
    assert_false(decider.called, "a key with no row is not decided on")


def test_a_decisions_scan_lists_the_live_rows_under_its_prefix() raises:
    """Inside a decision a scan of a prefix lists every live row under it,
    the claimed row included. Catches a view that answers from a stale copy or
    leaves out the claimed row."""
    var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
    _put(store, "q/a", "queued")
    _put(store, "q/b", "queued")
    _put(store, "other", "queued")
    var decider = _Place(String("q/b"), String("q/"))
    var claim = store.claim_decide(_claim_of("q/b"), decider)
    assert_equal(decider.failure, String(""), "the reads of the decision")
    assert_true(claim.is_committed(), "q/b is placed")
    assert_equal(decider.seen, 2, "q/a and q/b, and nothing outside q/")
    assert_true(_text_is(store, "q/b", "placed"), "q/b moved")


def test_the_fake_tells_its_head_and_it_moves_with_every_commit() raises:
    """The head moves with every commit and with nothing else. Catches a head
    that moves on a read, or one that misses a commit."""
    var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
    var before_row = store.head()
    assert_true(Bool(before_row), "this store tells its head")
    var before = before_row.value()
    assert_true(store.head().value() == before, "a read moves nothing")
    _put(store, "k", "v")
    var after = store.head().value()
    assert_true(after > before, "the head passed the commit")
    _put(store, "k", "w")
    assert_true(store.head().value() > after, "a second commit moves it again")
    var latest = store.head().value()
    var refused = store.txn(Txn().put("k", "x", Cond.absent()))
    assert_true(refused.is_err(), "k exists")
    assert_true(store.head().value() == latest, "a conflict moves nothing")


def main() raises:
    test_finish_answers_the_conflict_of_a_precondition_lost_since_prepare()
    test_an_ungrouped_store_syncs_for_a_commit_and_not_for_a_conflict()
    test_deleting_a_key_that_is_not_there_commits_and_writes_nothing()
    test_a_trim_stops_below_a_revision_that_can_still_commit()
    test_a_decision_commits_what_it_decided_on_the_rows_it_read()
    test_a_decision_that_returns_nothing_is_declined()
    test_a_decision_whose_precondition_fails_is_a_conflict_and_writes_nothing()
    test_a_claim_on_a_key_with_no_row_is_held_and_decides_nothing()
    test_a_decisions_scan_lists_the_live_rows_under_its_prefix()
    test_the_fake_tells_its_head_and_it_moves_with_every_commit()
    print("test_fake: PASS")
