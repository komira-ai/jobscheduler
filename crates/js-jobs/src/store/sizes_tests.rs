//! The rows of the learned job sizes (`store::sizes`): the head's stored form, the paged read and
//! the write that only the server holding the head makes.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use js_state::fake::{Fake, Flaw};
use js_state::{Cond, ManualClock, Store, StoreTime, Txn, Version};

use super::{SizesHead, SizesWrite, StoredHead};
use crate::ids::{JobId, RandomIds};
use crate::keys;
use crate::record::Booked;
use crate::store::{JobStore, MAX_PAGE};

/// A job store over the in-memory fake, with the fake.
fn opened() -> (Arc<Fake>, JobStore<Fake, RandomIds>) {
    let store = Arc::new(Fake::with_flaw(
        Arc::new(ManualClock::default()),
        Flaw::None,
    ));
    let jobs = JobStore::new(Arc::clone(&store), RandomIds).expect("opens");
    (store, jobs)
}

fn job(id: &str) -> JobId {
    JobId::parse(id).expect("a job id")
}

/// A head written at `secs` seconds that follows a share of a host and a whole host.
fn head(secs: u64) -> SizesHead {
    let shape = Booked::Shape {
        cpu_millis: 1500,
        memory_bytes: 3 << 30,
        disk_bytes: u64::MAX,
        accelerators: 1,
        open_files: 0,
    };
    SizesHead {
        writer: StoreTime::from_duration(Duration::from_secs(secs)),
        live: BTreeMap::from([(job("b-2"), Booked::WholeHost), (job("a-1"), shape)]),
    }
}

/// A head round-trips, with and without live jobs, and the same head always encodes to the same
/// bytes. Catches a head that loses a live job or its booking, so that the next server's first
/// pass would not teach a job freed since the last write, or teach it with another booking.
#[test]
fn a_sizes_head_round_trips() {
    for head in [
        head(7),
        SizesHead {
            writer: StoreTime::ZERO,
            live: BTreeMap::new(),
        },
    ] {
        let bytes = head.encode();
        assert_eq!(bytes, head.encode());
        assert_eq!(SizesHead::decode(&bytes), Some(head));
    }
}

/// A head decodes only when it is exactly the bytes a head encodes to: nothing, a record cut
/// short anywhere or followed by a byte, another version, an id that is no job id or not UTF-8,
/// a booking of a third kind, ids out of order or named twice, and a count past the jobs held
/// all decode to `None`. Catches a server that loads a damaged head, or a later build's, as its
/// own.
#[test]
fn a_sizes_head_that_is_not_exactly_one_record_does_not_decode() {
    let bytes = head(7).encode();
    assert_eq!(SizesHead::decode(&[]), None);
    for len in 0..bytes.len() {
        assert_eq!(SizesHead::decode(&bytes[..len]), None, "cut at {len}");
    }
    assert_eq!(SizesHead::decode(&[bytes.clone(), vec![0]].concat()), None);
    let mut later = bytes.clone();
    later[0] = 2;
    assert_eq!(SizesHead::decode(&later), None, "another version");
    // A head of one job, written by hand: the version, the writer, the count, the id, the
    // booking's kind.
    let one = |id: &[u8], kind: u8| {
        let mut out = vec![1];
        out.extend_from_slice(&5u64.to_le_bytes());
        out.extend_from_slice(&1u64.to_le_bytes());
        out.push(u8::try_from(id.len()).unwrap_or(0));
        out.extend_from_slice(id);
        out.push(kind);
        out
    };
    assert!(SizesHead::decode(&one(b"a-1", 1)).is_some(), "a whole host");
    assert_eq!(SizesHead::decode(&one(b"a-1", 2)), None, "a third kind");
    assert_eq!(SizesHead::decode(&one(b"a/1", 1)), None, "no job id");
    assert_eq!(SizesHead::decode(&one(&[0xff], 1)), None, "not UTF-8");
    // Two jobs, out of order, and one job twice.
    let two = |first: &[u8], second: &[u8]| {
        let mut out = vec![1];
        out.extend_from_slice(&5u64.to_le_bytes());
        out.extend_from_slice(&2u64.to_le_bytes());
        for id in [first, second] {
            out.push(u8::try_from(id.len()).unwrap_or(0));
            out.extend_from_slice(id);
            out.push(1);
        }
        out
    };
    assert!(
        SizesHead::decode(&two(b"a-1", b"b-2")).is_some(),
        "in order"
    );
    assert_eq!(
        SizesHead::decode(&two(b"b-2", b"a-1")),
        None,
        "out of order"
    );
    assert_eq!(SizesHead::decode(&two(b"a-1", b"a-1")), None, "twice");
    let mut counted = one(b"a-1", 1);
    counted[9] = 2;
    assert_eq!(
        SizesHead::decode(&counted),
        None,
        "a count past the jobs held"
    );
}

/// A store no server wrote sizes to has no head and no rows; a first write commits only while
/// there is still no head, puts its rows and its head, and answers the version the store holds
/// for the head, which the head's read gives back. Catches a first write that would overwrite
/// the head another server wrote meanwhile, or a version that the writer's next write would not
/// commit against.
#[test]
fn a_first_write_of_the_sizes_puts_its_rows_and_its_head_while_there_is_none() {
    let (_store, jobs) = opened();
    assert_eq!(jobs.sizes_head().expect("reads"), None);
    assert!(jobs.sizes_rows(None).expect("reads").rows.is_empty());
    let write = SizesWrite {
        rows: vec![
            ("s01".to_owned(), Some(vec![1, 2])),
            ("c01".to_owned(), Some(vec![3])),
            ("s02".to_owned(), None),
        ],
        head: head(7),
        after: None,
    };
    let version = jobs.write_sizes(&write).expect("writes").expect("commits");
    assert_eq!(
        jobs.sizes_head().expect("reads"),
        Some(StoredHead {
            head: Some(head(7)),
            version,
        })
    );
    let page = jobs.sizes_rows(None).expect("reads");
    assert_eq!(
        page.rows,
        vec![("c01".to_owned(), vec![3]), ("s01".to_owned(), vec![1, 2])]
    );
    assert_eq!(page.resume, None);
    let again = jobs.write_sizes(&write).expect("writes");
    assert_eq!(
        again.map_err(|conflict| conflict.key),
        Err(keys::SIZES_HEAD.to_owned())
    );
}

/// A write at the head's version puts and deletes its rows and answers the head's new version;
/// a write at an older version, a server's after another took the head over, writes nothing:
/// neither its rows nor its head. Catches two servers that both write their sizes, which would
/// leave rows of one beside the live jobs of the other.
#[test]
fn a_write_of_the_sizes_at_a_version_the_head_has_left_writes_nothing() {
    let (_store, jobs) = opened();
    let first = SizesWrite {
        rows: vec![("s01".to_owned(), Some(vec![1]))],
        head: head(7),
        after: None,
    };
    let old = jobs.write_sizes(&first).expect("writes").expect("commits");
    let takeover = SizesWrite {
        rows: vec![("s01".to_owned(), None), ("s03".to_owned(), Some(vec![9]))],
        head: head(8),
        after: Some(old),
    };
    let new = jobs
        .write_sizes(&takeover)
        .expect("writes")
        .expect("commits");
    assert_ne!(new, old);
    let stale = SizesWrite {
        rows: vec![("s04".to_owned(), Some(vec![4]))],
        head: head(7),
        after: Some(old),
    };
    assert!(jobs.write_sizes(&stale).expect("writes").is_err());
    let stored = jobs.sizes_head().expect("reads").expect("a head");
    assert_eq!(stored.head, Some(head(8)));
    assert_eq!(stored.version, new);
    let rows = jobs.sizes_rows(None).expect("reads").rows;
    assert_eq!(rows, vec![("s03".to_owned(), vec![9])]);
}

/// The rows are read a page of at most [`MAX_PAGE`] at a time, in name order, the next page from
/// where the last ended, so a server reads every row however many there are, without holding
/// them all at once. Catches a read that stops at the first page.
#[test]
fn the_rows_of_the_sizes_are_read_a_page_at_a_time() {
    let (_store, jobs) = opened();
    let rows: Vec<(String, Option<Vec<u8>>)> = (0..MAX_PAGE.get() + 1)
        .map(|n| (format!("s{n:05}"), Some(vec![1])))
        .collect();
    let write = SizesWrite {
        rows,
        head: head(1),
        after: None,
    };
    jobs.write_sizes(&write).expect("writes").expect("commits");
    let first = jobs.sizes_rows(None).expect("reads");
    assert_eq!(first.rows.len(), MAX_PAGE.get());
    assert_eq!(first.rows[0].0, "s00000");
    let token = first.resume.expect("a second page");
    let second = jobs.sizes_rows(Some(&token)).expect("reads");
    assert_eq!(
        second.rows,
        vec![(format!("s{:05}", MAX_PAGE.get()), vec![1])]
    );
    assert_eq!(second.resume, None);
}

/// A head row this build cannot read is told as one, with its version, so a server loads none of
/// its rows and takes it over at that version. Catches a server that fails its start on a later
/// build's head, or overwrites it without taking it over.
#[test]
fn a_head_this_build_cannot_read_is_told_with_its_version() {
    let (store, jobs) = opened();
    let txn = Txn::new().put(keys::SIZES_HEAD, vec![9, 9], Cond::Absent);
    store.txn(txn).expect("writes").expect("commits");
    let stored = jobs.sizes_head().expect("reads").expect("a head");
    assert_eq!(stored.head, None);
    let takeover = SizesWrite {
        rows: Vec::new(),
        head: head(2),
        after: Some(stored.version),
    };
    let version: Version = jobs
        .write_sizes(&takeover)
        .expect("writes")
        .expect("commits");
    assert_eq!(
        jobs.sizes_head().expect("reads").expect("a head").version,
        version
    );
}

/// A write of the sizes alone leaves the job store's reading of its tables as it was, so the next
/// pass uses the tables it read again; a write of a job table moves it. Catches sizes written after
/// every pass making every next pass read the tables again.
#[test]
fn a_write_of_the_sizes_is_not_a_write_of_the_job_tables() {
    let (store, jobs) = opened();
    let before = jobs.written().expect("reads");
    let write = SizesWrite {
        rows: vec![("s01".to_owned(), Some(vec![1]))],
        head: head(1),
        after: None,
    };
    jobs.write_sizes(&write).expect("writes").expect("commits");
    assert_eq!(jobs.written().expect("reads"), before);
    let txn = Txn::new().put(keys::job(&job("a-1")), vec![0], Cond::Any);
    store.txn(txn).expect("writes").expect("commits");
    assert_ne!(jobs.written().expect("reads"), before);
}
