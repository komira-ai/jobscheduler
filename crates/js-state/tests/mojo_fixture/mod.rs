//! The SQLite file the Mojo port of this crate (the package `src/js_state`) reads in its
//! tests: a state file the Rust store wrote, held as hex in `tests/golden/state_db.hex`. A
//! module of the `sqlite_store` test target, so it adds no test target of its own.
//!
//! The first test opens the golden with the Rust store and checks the content the Mojo test
//! checks; the second writes the fixture again and compares it with the golden (the content
//! of every table, `user_version`, and the header's WAL journal mode), so a change to the
//! file's layout or to the rules that fill it shows here and says what to put in the golden.
//!
//! What `write_fixture` leaves in the file, from the writer's rules (each put takes a
//! revision, a delete of a present key takes one, a counter takes none, a reap takes one
//! per expired key, a trim deletes the feed rows up to its bound or the head):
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
//! So the file holds head 7, epoch 1, the keys `a/2` (version 2), `a/3` (version 3) and
//! `t/live` (version 4), the counter `jobs` = 3, and the feed rows 2 to 7 (floor 1). A store
//! opened on it at 1002 s has epoch 2 and writes revision 8 next.

use std::fmt::Write as _;
use std::fs;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use crate::common::scratch;
use js_state::sqlite::{Options, SqliteStore};
use js_state::{
    Change, Changes, Clock, Cond, Event, ManualClock, Revision, Store, StoreError, StoreTime, Txn,
    Version, Versioned,
};
use rusqlite::Connection;

/// The golden: the file `write_fixture` makes, as lowercase hex.
const GOLDEN: &str = include_str!("../golden/state_db.hex");

/// The clock reading of the fixture's first writes.
const WRITE_AT: Duration = Duration::from_secs(1000);

/// The clock reading of the fixture's last write (the reap) and of every open of it.
const LAST_AT: Duration = Duration::from_secs(1002);

/// The sixteen bytes 0x00 to 0x0f (the length SQLite's own tools read as a UUID).
fn sixteen() -> Vec<u8> {
    (0..16).collect()
}

/// Writes the fixture to the state file `path`: the fixed sequence of the module docs.
fn write_fixture(path: &Path) {
    let clock = Arc::new(ManualClock::default());
    clock.advance(WRITE_AT);
    let as_clock: Arc<dyn Clock> = clock.clone();
    let store = SqliteStore::open(path, as_clock, Options::default()).expect("open");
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
    drop(store);
}

/// A store on `path` with a clock at `LAST_AT`.
fn open_at_last(path: &Path) -> SqliteStore {
    let clock = Arc::new(ManualClock::default());
    clock.advance(LAST_AT);
    let as_clock: Arc<dyn Clock> = clock;
    SqliteStore::open(path, as_clock, Options::default()).expect("open the fixture")
}

/// The bytes of a lowercase or uppercase hex text, whitespace ignored.
fn decode(hex: &str) -> Vec<u8> {
    let digits: Vec<u8> = hex
        .bytes()
        .filter(|byte| !byte.is_ascii_whitespace())
        .map(|byte| match byte {
            b'0'..=b'9' => byte - b'0',
            b'a'..=b'f' => byte - b'a' + 10,
            b'A'..=b'F' => byte - b'A' + 10,
            other => panic!("{:?} is not a hex digit", char::from(other)),
        })
        .collect();
    let pairs = digits.chunks_exact(2);
    assert!(pairs.remainder().is_empty(), "an odd number of hex digits");
    pairs.map(|pair| (pair[0] << 4) | pair[1]).collect()
}

/// The bytes as lowercase hex in lines of 64 characters.
fn encode(bytes: &[u8]) -> String {
    let mut text = String::new();
    for byte in bytes {
        write!(text, "{byte:02x}").expect("a string takes text");
    }
    let mut lines = String::new();
    for line in text.as_bytes().chunks(64) {
        lines.push_str(std::str::from_utf8(line).expect("hex is ASCII"));
        lines.push('\n');
    }
    lines
}

/// What the file holds, as text: the schema version, then every row of each table in key
/// order, each value SQL-quoted (a blob as `X'hex'`, a missing value as `NULL`).
fn dump(path: &Path) -> String {
    let conn = Connection::open(path).expect("open the file to dump");
    let version: i64 = conn
        .query_row("PRAGMA user_version", [], |row| row.get(0))
        .expect("user_version");
    let mut text = format!("user_version {version}\n");
    let tables = [
        (
            "kv",
            "SELECT quote(key) || ' ' || quote(value) || ' ' || quote(version) || ' ' || \
             quote(expires_at) FROM kv ORDER BY key",
        ),
        (
            "counter",
            "SELECT quote(name) || ' ' || quote(value) FROM counter ORDER BY name",
        ),
        (
            "feed",
            "SELECT quote(revision) || ' ' || quote(key) || ' ' || quote(kind) || ' ' || \
             quote(value) FROM feed ORDER BY revision",
        ),
        (
            "meta",
            "SELECT quote(name) || ' ' || quote(value) FROM meta ORDER BY name",
        ),
    ];
    for (table, sql) in tables {
        text.push_str(&format!("{table}\n"));
        // A file without the table (an empty golden, or another layout) dumps as such, so
        // the comparison below fails with the hex that replaces it.
        let Ok(mut statement) = conn.prepare(sql) else {
            text.push_str("  (no such table)\n");
            continue;
        };
        let rows = statement
            .query_map([], |row| row.get::<_, String>(0))
            .expect("run the dump");
        for row in rows {
            text.push_str(&format!("  {}\n", row.expect("a row")));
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
fn assert_fixture_content(store: &SqliteStore) {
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
    assert_eq!(keys("t/"), ["t/live"]);
    assert_eq!(keys(""), ["a/2", "a/3", "t/live"]);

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
    assert_eq!(
        store.epoch(),
        2,
        "the fixture's epoch 1, bumped by the open"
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
    assert_eq!(
        store.changes(Revision(7), 100).expect("changes"),
        Changes {
            rows: vec![change(8, "a/4", Event::Put(b"four".to_vec()))],
            cursor: Revision(8),
        }
    );
}

// Catches a golden that the Rust store no longer reads as the content the Mojo port is
// held to: the Mojo test asserts the same keys, versions, expiry, feed rows and counter.
#[test]
fn the_golden_opens_and_holds_the_fixture() {
    let dir = scratch("mojo-fixture-golden");
    let db = dir.join("state.db");
    fs::write(&db, decode(GOLDEN)).expect("write the golden");
    let store = open_at_last(&db);
    assert_fixture_content(&store);
}

// Catches a change of the file the store writes (its layout, or the rules of revisions,
// reaping and trimming) that leaves the golden behind: the Mojo port reads the golden, so
// it must be replaced in the same change.
#[test]
fn the_golden_is_the_file_the_store_writes() {
    let dir = scratch("mojo-fixture-fresh");
    let fresh = dir.join("fresh.db");
    write_fixture(&fresh);
    let golden = dir.join("golden.db");
    fs::write(&golden, decode(GOLDEN)).expect("write the golden");
    let golden_bytes = decode(GOLDEN);
    // The header's file format write and read versions (bytes 18 and 19): 2 is WAL, the mode
    // the store keeps a file in, and the one the Mojo test checks the golden for.
    let wal = |bytes: &[u8]| bytes.get(18..20) == Some(&[2, 2][..]);
    let (want, got) = (dump(&golden), dump(&fresh));
    if want != got || !wal(&golden_bytes) {
        // The dump of the golden is of the file as the store left it; a golden that is
        // empty or from another layout differs, and the hex below replaces it.
        let bytes = fs::read(&fresh).expect("read the fresh file");
        panic!(
            "tests/golden/state_db.hex is not the file the store writes.\n\
             golden:\n{want}\nfresh:\n{got}\n\
             Replace tests/golden/state_db.hex with the hex that follows:\n{}",
            encode(&bytes)
        );
    }
}
