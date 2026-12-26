//! The rows the Mojo port of this crate's Postgres back end (the package `src/js_state`, module
//! `js_state.postgres`) reads and writes in its tests: the content of the five tables the Rust
//! store leaves after a fixed sequence of writes, held as the SQL that puts it back, in
//! `tests/golden/postgres_rows.sql`. A module of the `postgres_conformance` test target, so it
//! adds no test target of its own.
//!
//! The golden is the dump below, which the server itself writes: one statement per row, a
//! value as `decode('<hex>', 'hex')`, the tables in the order `head`, `writer_generation`,
//! `counters`, `kv` (by key), `feed` (by revision). The Mojo test runs the same dump on its own
//! server, so rows the Mojo store wrote compare equal to the golden only when they are the
//! same bytes; both sides also load the golden into a fresh schema and read it back.
//!
//! What `write_fixture` leaves, from the store's rules (each put takes a revision, a delete of
//! a present key takes one, a counter takes none, a reap takes one per expired key, a trim
//! deletes the feed rows up to its bound):
//!
//! | step | clock | revision | effect |
//! |---|---|---|---|
//! | put `a/1` = `one` | 1000 s | 1 | feed 1 Put |
//! | put `a/2` = empty | 1000 s | 2 | feed 2 Put |
//! | put `a/3` = bytes 0x00..0x0f | 1000 s | 3 | feed 3 Put |
//! | put `t/live` = `stays`, ttl 3600 s | 1000 s | 4 | expires at 4600 s; feed 4 Put |
//! | put `t/gone` = `goes`, ttl 1 s | 1000 s | 5 | expires at 1001 s; feed 5 Put |
//! | next `jobs` three times | 1000 s | none | counter `jobs` = 3 |
//! | delete `a/1` | 1000 s | 6 | feed 6 Delete |
//! | advance 2 s, reap | 1002 s | 7 | feed 7 Expire of `t/gone` |
//! | trim before 1 | 1002 s | none | feed row 1 removed |
//!
//! So the tables hold head 7, writer generation 0, the keys `a/2` (version 2), `a/3`
//! (version 3) and `t/live` (version 4, expiring at 4600 s), the counter `jobs` = 3, and the
//! feed rows 2 to 7 (floor 1).

use std::sync::Arc;
use std::time::Duration;

use js_state::postgres::{Flaw, PostgresBackend, PostgresConfig, PostgresStore};
use js_state::{
    Change, Changes, Clock, Cond, Event, ManualClock, Revision, Store, StoreError, StoreTime, Txn,
    Version, Versioned,
};
use postgres::{Client, NoTls};

/// The golden: the SQL that puts the fixture's rows back.
const GOLDEN: &str = include_str!("../golden/postgres_rows.sql");

/// The dump, one query per table, each row one statement. The Mojo test runs these texts.
const DUMP: [&str; 5] = [
    "SELECT format('UPDATE head SET rev = %s;', rev) FROM head",
    "SELECT format('UPDATE writer_generation SET generation = %s;', generation) FROM writer_generation",
    "SELECT format('INSERT INTO counters (name, value) VALUES (%L, %s);', name, value) FROM counters ORDER BY name",
    "SELECT format('INSERT INTO kv (key, value, version, expires_us) VALUES (%L, decode(%L, ''hex''), %s, %s);', \
     key, encode(value, 'hex'), version, coalesce(expires_us::text, 'NULL')) FROM kv ORDER BY key",
    "SELECT format('INSERT INTO feed (rev, key, kind, value) VALUES (%s, %L, %s, %s);', rev, key, kind, \
     CASE WHEN value IS NULL THEN 'NULL' ELSE format('decode(%L, ''hex'')', encode(value, 'hex')) END) \
     FROM feed ORDER BY rev",
];

/// The clock reading of the fixture's first writes.
const WRITE_AT: Duration = Duration::from_secs(1000);

/// The clock reading of the fixture's last write (the reap) and of every open of it.
const LAST_AT: Duration = Duration::from_secs(1002);

/// The sixteen bytes 0x00 to 0x0f.
fn sixteen() -> Vec<u8> {
    (0..16).collect()
}

/// A store on `config` with a manual clock at `at`, and the clock.
fn open_at(config: &PostgresConfig, at: Duration) -> (PostgresStore, Arc<ManualClock>) {
    let clock = Arc::new(ManualClock::default());
    clock.advance(at);
    let as_clock: Arc<dyn Clock> = clock.clone();
    let store = PostgresStore::open(config)
        .expect("the test schema opens")
        .with_clock(as_clock);
    (store, clock)
}

/// Writes the fixture through the store: the fixed sequence of the module docs.
fn write_fixture(config: &PostgresConfig) {
    let (store, clock) = open_at(config, WRITE_AT);
    let commit = |txn: Txn| {
        store
            .txn(txn)
            .expect("the store is reachable")
            .expect("the transaction commits")
    };
    commit(Txn::new().put("a/1", b"one".to_vec(), Cond::Absent));
    commit(Txn::new().put("a/2", Vec::<u8>::new(), Cond::Absent));
    commit(Txn::new().put("a/3", sixteen(), Cond::Absent));
    commit(Txn::new().put_ttl(
        "t/live",
        b"stays".to_vec(),
        Duration::from_secs(3600),
        Cond::Absent,
    ));
    commit(Txn::new().put_ttl(
        "t/gone",
        b"goes".to_vec(),
        Duration::from_secs(1),
        Cond::Absent,
    ));
    for _ in 0..3 {
        commit(Txn::new().next("jobs"));
    }
    commit(Txn::new().delete("a/1", Cond::Any));
    clock.advance(LAST_AT - WRITE_AT);
    assert_eq!(store.reap_expired().expect("reap"), 1);
    store.trim_feed(Revision(1)).expect("trim");
}

/// A session on the schema of `config`, through the test server's URL.
fn session(config: &PostgresConfig) -> Client {
    let mut client = Client::connect(&super::url(), NoTls).expect("connect to the test server");
    client
        .batch_execute(&format!("SET search_path TO {}", config.schema()))
        .expect("set the search path");
    client
}

/// What the tables of `config`'s schema hold, as the SQL that puts it back.
fn dump(config: &PostgresConfig) -> String {
    let mut client = session(config);
    let mut text = String::new();
    for query in DUMP {
        for row in client.query(query, &[]).expect("run the dump") {
            text.push_str(row.get::<_, &str>(0));
            text.push('\n');
        }
    }
    text
}

/// The bytes of a value that is live with `version` and no expiry.
fn live(value: Vec<u8>, version: u64) -> Versioned {
    Versioned {
        value,
        version: Version(version),
        expires_at: None,
    }
}

/// One feed row.
fn change(revision: u64, key: &str, event: Event) -> Change {
    Change {
        revision: Revision(revision),
        key: key.to_owned(),
        event,
    }
}

/// Everything the fixture holds, read through `store` (opened at `LAST_AT`).
fn assert_fixture_content(store: &PostgresStore) {
    assert_eq!(store.get("a/1").expect("get"), None, "deleted");
    assert_eq!(
        store.get("a/2").expect("get"),
        Some(live(Vec::new(), 2)),
        "an empty value"
    );
    assert_eq!(
        store.get("a/3").expect("get"),
        Some(live(sixteen(), 3)),
        "sixteen bytes"
    );
    assert_eq!(
        store.get("t/live").expect("get"),
        Some(Versioned {
            value: b"stays".to_vec(),
            version: Version(4),
            expires_at: Some(StoreTime::from_duration(Duration::from_secs(4600))),
        })
    );
    assert_eq!(
        store.get("t/gone").expect("get"),
        None,
        "expired and reaped"
    );

    let keys = |prefix: &str| -> Vec<String> {
        store
            .scan_prefix(prefix)
            .expect("scan")
            .into_iter()
            .map(|(key, _)| key)
            .collect()
    };
    assert_eq!(keys("a/"), ["a/2", "a/3"]);
    assert_eq!(keys(""), ["a/2", "a/3", "t/live"]);
    assert_eq!(store.head().expect("head"), Some(Revision(7)));

    assert_eq!(
        store.changes(Revision(1), 100).expect("changes"),
        Changes {
            rows: vec![
                change(2, "a/2", Event::Put(Vec::new())),
                change(3, "a/3", Event::Put(sixteen())),
                change(4, "t/live", Event::Put(b"stays".to_vec())),
                change(5, "t/gone", Event::Put(b"goes".to_vec())),
                change(6, "a/1", Event::Delete),
                change(7, "t/gone", Event::Expire),
            ],
            cursor: Revision(7),
        }
    );
    assert_eq!(
        store.changes(Revision(0), 100),
        Err(StoreError::StaleCursor {
            after: Revision(0),
            floor: Revision(1),
        })
    );

    let counted = store
        .txn(Txn::new().next("jobs"))
        .expect("the store is reachable")
        .expect("commits");
    assert_eq!(counted.counters, [4], "the counter continues after 3");
    assert_eq!(counted.revision, Revision(7), "a counter takes no revision");
    let written = store
        .txn(Txn::new().put("a/4", b"four".to_vec(), Cond::Absent))
        .expect("the store is reachable")
        .expect("commits");
    assert_eq!(written.revision, Revision(8), "the next revision after 7");
    assert_eq!(
        store.get("a/4").expect("get"),
        Some(live(b"four".to_vec(), 8))
    );
}

// Catches a golden the Rust store no longer reads as the content the Mojo port is held to:
// the Mojo test loads the same rows and asserts the same keys, versions, expiry, feed rows,
// head and counter.
#[test]
fn the_golden_rows_load_and_hold_the_fixture() {
    let backend = PostgresBackend::new(&super::url(), Flaw::None);
    let config = backend.fresh_config();
    session(&config)
        .batch_execute(&format!("DELETE FROM kv; {GOLDEN}"))
        .expect("load the golden rows");
    assert_eq!(dump(&config), GOLDEN, "the loaded rows dump as the golden");
    let (store, _clock) = open_at(&config, LAST_AT);
    assert_fixture_content(&store);
}

// Catches a change of the rows the store writes (their encoding, or the rules of revisions,
// expiry, reaping and trimming) that leaves the golden behind: the Mojo port reads the golden
// and writes rows that must dump as it, so it must be replaced in the same change.
#[test]
fn the_golden_rows_are_what_the_store_writes() {
    let backend = PostgresBackend::new(&super::url(), Flaw::None);
    let config = backend.fresh_config();
    write_fixture(&config);
    let got = dump(&config);
    assert!(
        got == GOLDEN,
        "tests/golden/postgres_rows.sql is not what the store writes.\n\
         golden:\n{GOLDEN}\nwritten (replace the golden with this):\n{got}"
    );
}
