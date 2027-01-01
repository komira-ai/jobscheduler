//! The fake's two-step commit (`prepare` then `finish`), its ungrouped-sync flaw and its sync,
//! on the answers the conformance suite never asks for: a transaction that loses its
//! precondition between the two steps, a conflict under a store that syncs per
//! transaction, and what a restart reopens. The sync copies to the durable copy only the rows
//! and feed rows written or removed since the last sync, and the restart tests hold that to the
//! state the live copy had: every row with its version and expiry, every feed row, the floor,
//! the head and the counters, after a mix of writes, overwrites, deletes, expiries, an
//! out-of-order commit and trims.

use std::sync::Arc;
use std::time::Duration;

use js_state::fake::{FAKE_SYNC_COST, Fake, Flaw};
use js_state::{
    Change, Clock, Cond, Event, ManualClock, Revision, Store, StoreError, StoreTime, Txn, Version,
    Versioned,
};

fn fake(flaw: Flaw) -> (Arc<ManualClock>, Fake) {
    let clock = Arc::new(ManualClock::default());
    (Arc::clone(&clock), Fake::with_flaw(clock, flaw))
}

// Catches `finish` writing a prepared transaction whose precondition another writer
// broke after `prepare`: it must answer with the conflict, leave the other writer's row,
// and pay no sync for a write that did not happen.
#[test]
fn finish_answers_the_conflict_of_a_precondition_lost_since_prepare() {
    let (clock, store) = fake(Flaw::None);
    let deferred = store.prepare(Txn::new().put("k", "late", Cond::Absent));
    store
        .txn(Txn::new().put("k", "first", Cond::Any))
        .expect("store")
        .expect("commits");
    let synced = clock.now();
    let conflict = store.finish(deferred).expect_err("k exists now");
    assert_eq!((conflict.index, conflict.key.as_str()), (0, "k"));
    assert_eq!(
        store.get("k").expect("store").expect("row").value,
        b"first",
        "the lost write must not land"
    );
    assert_eq!(clock.now(), synced, "a conflict pays no sync");
}

// Catches an ungrouped store that syncs after a transaction that did not apply: only a
// commit costs store time.
#[test]
fn an_ungrouped_store_syncs_for_a_commit_and_not_for_a_conflict() {
    let (clock, store) = fake(Flaw::Ungrouped);
    store
        .txn(Txn::new().put("k", "v", Cond::Absent))
        .expect("store")
        .expect("commits");
    let after_commit = clock.now();
    assert_eq!(
        after_commit,
        StoreTime::ZERO.saturating_add(FAKE_SYNC_COST),
        "one sync for the commit"
    );
    store
        .txn(Txn::new().put("k", "w", Cond::Absent))
        .expect("store")
        .expect_err("k exists");
    assert_eq!(clock.now(), after_commit, "a conflict pays no sync");
}

// Catches a delete of a key that is not there writing a feed row or taking a revision: it
// commits, changes nothing, and the next write gets the next revision.
#[test]
fn deleting_a_key_that_is_not_there_commits_and_writes_nothing() {
    let (_clock, store) = fake(Flaw::None);
    let first = store
        .txn(Txn::new().put("k", "v", Cond::Any))
        .expect("store")
        .expect("commits");
    store
        .txn(Txn::new().delete("absent", Cond::Any))
        .expect("store")
        .expect("commits");
    let rows = store
        .changes(js_state::Revision::ZERO, 10)
        .expect("feed")
        .rows;
    assert_eq!(rows.len(), 1, "only the put is in the feed: {rows:?}");
    assert_eq!(rows[0].revision, first.revision);
}

// Catches a trim that passes a revision a prepared transaction still holds: a trim bounded
// past the head stops below the first revision that can still commit, so the prepared row is
// read after its commit from the floor the trim left.
#[test]
fn a_trim_stops_below_a_revision_that_can_still_commit() {
    let (_clock, store) = fake(Flaw::None);
    for key in ["a", "b"] {
        store
            .txn(Txn::new().put(key, "v", Cond::Any))
            .expect("store")
            .expect("commits");
    }
    let deferred = store.prepare(Txn::new().put("late", "v", Cond::Absent));
    store
        .txn(Txn::new().put("c", "v", Cond::Any))
        .expect("store")
        .expect("commits");
    assert_eq!(store.trim_feed(js_state::Revision(u64::MAX)), Ok(2));
    store.finish(deferred).expect("commits");
    let page = store.changes(js_state::Revision(2), 10).expect("store");
    let keys: Vec<&str> = page.rows.iter().map(|row| row.key.as_str()).collect();
    assert_eq!(keys, ["late", "c"], "a row the trim must keep was lost");
    assert_eq!(
        store.changes(js_state::Revision(1), 10),
        Err(js_state::StoreError::StaleCursor {
            after: js_state::Revision(1),
            floor: js_state::Revision(2),
        })
    );
}

fn commit(store: &Fake, txn: Txn) -> u64 {
    store.txn(txn).expect("store").expect("commits").revision.0
}

/// Everything a reader sees of `store`: its live rows, its feed from the floor on, the floor
/// and its head.
#[derive(Debug, PartialEq, Eq)]
struct Seen {
    rows: Vec<(String, Versioned)>,
    feed: Vec<Change>,
    floor: u64,
    head: Option<Revision>,
}

fn seen(store: &Fake) -> Seen {
    let rows = store.scan_prefix("").expect("scan");
    let (floor, feed) = match store.changes(Revision::ZERO, usize::MAX) {
        Ok(changes) => (0, changes.rows),
        Err(StoreError::StaleCursor { floor, .. }) => (
            floor.0,
            store.changes(floor, usize::MAX).expect("feed").rows,
        ),
        Err(other) => panic!("feed: {other}"),
    };
    Seen {
        rows,
        feed,
        floor,
        head: store.head().expect("head"),
    }
}

// Catches a sync that misses a kind of change (an overwrite, a delete, an expiry, a row a
// prepared transaction wrote below newer ones, a trim) or the counters: the store reopened
// after a restart must show exactly what it showed before, and go on from it.
#[test]
fn a_restart_reopens_exactly_the_rows_feed_floor_head_and_counters_the_store_had() {
    let (clock, store) = fake(Flaw::None);
    commit(&store, Txn::new().put("a", "1", Cond::Absent).next("ids"));
    commit(&store, Txn::new().put("b", "1", Cond::Absent).next("ids"));
    // A row with an expiry, overwritten with a later one, and one overwritten with none.
    let ttl = Duration::from_secs(10);
    commit(&store, Txn::new().put_ttl("t1", "1", ttl, Cond::Absent));
    commit(&store, Txn::new().put_ttl("t2", "1", ttl, Cond::Absent));
    commit(&store, Txn::new().put_ttl("gone", "1", ttl, Cond::Absent));
    clock.advance(Duration::from_secs(5));
    commit(&store, Txn::new().put_ttl("t1", "2", ttl, Cond::Any));
    commit(&store, Txn::new().put("t2", "2", Cond::Any));
    commit(&store, Txn::new().put("a", "2", Cond::Any));
    commit(&store, Txn::new().delete("b", Cond::Any));
    // Two transactions that commit in the other order than they took their revisions.
    let first = store.prepare(Txn::new().put("p1", "1", Cond::Absent));
    let second = store.prepare(Txn::new().put("p2", "1", Cond::Absent));
    store.finish(second).expect("commits");
    store.finish(first).expect("commits");
    // `gone` (and `t1` by its first expiry) is due at the next commit, which reaps `gone`
    // alone: `t1` was written again at 5 s with a later expiry.
    clock.advance(Duration::from_secs(6));
    let last = commit(&store, Txn::new().put("c", "1", Cond::Absent).next("ids"));
    assert!(store.get("gone").expect("get").is_none());
    assert!(store.get("t1").expect("get").is_some());
    store.trim_feed(Revision(3)).expect("trim");
    let before = seen(&store);
    assert_eq!(before.floor, 3);
    assert_eq!(before.head, Some(Revision(last)));
    let keys: Vec<&str> = before.rows.iter().map(|(key, _)| key.as_str()).collect();
    assert_eq!(keys, ["a", "c", "p1", "p2", "t1", "t2"]);
    assert!(
        before
            .feed
            .iter()
            .any(|change| change.key == "gone" && change.event == Event::Expire)
    );

    let store = store.restart();
    assert_eq!(seen(&store), before);
    // The counter goes on from its synced value, and the reopened store still expires `t1`.
    let commit_ids = store
        .txn(Txn::new().next("ids"))
        .expect("store")
        .expect("commits");
    assert_eq!(commit_ids.counters, [4]);
    clock.advance(ttl);
    assert_eq!(store.reap_expired().expect("reap"), 1);
    assert!(store.get("t1").expect("get").is_none());
}

// Catches an expiry index that keeps the entry of a row's old expiry after the row is
// overwritten: the row is reaped at its new expiry, once, and not at its old one; a row
// written again with the same expiry is reaped once at it; a row written again with no
// expiry is never reaped.
#[test]
fn a_row_written_again_expires_by_its_last_expiry_alone() {
    let (clock, store) = fake(Flaw::None);
    let ttl = Duration::from_secs(10);
    commit(&store, Txn::new().put_ttl("later", "1", ttl, Cond::Absent));
    // Written twice in one transaction: the same store time, so the same expiry.
    commit(
        &store,
        Txn::new()
            .put_ttl("same", "1", ttl, Cond::Absent)
            .put_ttl("same", "2", ttl, Cond::Any),
    );
    commit(&store, Txn::new().put_ttl("kept", "1", ttl, Cond::Absent));
    commit(&store, Txn::new().put("kept", "2", Cond::Any));
    clock.advance(Duration::from_secs(5));
    let written = commit(&store, Txn::new().put_ttl("later", "2", ttl, Cond::Any));
    clock.advance(Duration::from_secs(5));
    assert_eq!(
        store.reap_expired().expect("reap"),
        1,
        "`same` alone is due"
    );
    assert!(store.get("same").expect("get").is_none());
    let later = store.get("later").expect("get").expect("not due yet");
    assert_eq!(later.version, Version(written));
    clock.advance(Duration::from_secs(5));
    assert_eq!(
        store.reap_expired().expect("reap"),
        1,
        "`later` at its new expiry"
    );
    assert_eq!(
        store.reap_expired().expect("reap"),
        0,
        "nothing is reaped twice"
    );
    clock.advance(Duration::from_secs(3600));
    assert_eq!(store.reap_expired().expect("reap"), 0);
    assert_eq!(store.get("kept").expect("get").expect("kept").value, b"2");
}

// Catches a sync that copies the rows a trim deletes and not the one the trim flaw deletes
// past its bound: the reopened feed lacks it as the live one did.
#[test]
fn a_feed_row_a_trim_removes_past_its_bound_is_gone_after_a_restart() {
    let (_clock, store) = fake(Flaw::TrimPastCursor);
    for key in ["a", "b", "c"] {
        commit(&store, Txn::new().put(key, "1", Cond::Absent));
    }
    store.trim_feed(Revision(1)).expect("trim");
    let before = seen(&store);
    let revisions: Vec<u64> = before.feed.iter().map(|change| change.revision.0).collect();
    assert_eq!(revisions, [3], "the flaw deletes revision 2 too");
    assert_eq!(seen(&store.restart()), before);
}

// Catches a feed read that takes the rows after the head as a range starting past its end:
// a read after the head is empty and its cursor stays where it was.
#[test]
fn a_read_of_the_feed_after_its_head_is_empty() {
    let (_clock, store) = fake(Flaw::None);
    let head = commit(&store, Txn::new().put("a", "1", Cond::Absent));
    for after in [head, head + 1, u64::MAX] {
        let changes = store.changes(Revision(after), 10).expect("feed");
        assert_eq!(changes.rows, []);
        assert_eq!(changes.cursor, Revision(after));
    }
}
