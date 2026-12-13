//! The list of the jobs that have not ended ([`crate::JobStore::list_live_jobs`]): the pages a
//! walk of the table filtered to those jobs gives, read through the index without a read of
//! an ended row, the row judged and not its entry, and tokens of either list read by the other.

use std::num::NonZeroUsize;

use js_state::conformance::Backend;
use js_state::{Cond, ResumeToken, Store, Txn};

use super::{Rig, cancelled, exited, job_id, rig};
use crate::codec::{DecodeError, FORMAT, LATER_FORMAT, encode_job};
use crate::error::JobStoreError;
use crate::interfere::Read;
use crate::{JobPage, JobState, LiveFilter, keys};

fn limit(n: usize) -> NonZeroUsize {
    NonZeroUsize::new(n).expect("a limit above zero")
}

/// Every page of the live list from `after`, `limit` jobs to a page.
fn walk<S: Store>(rig: &Rig<S>, after: Option<ResumeToken>, limit: NonZeroUsize) -> Vec<JobPage> {
    let mut pages = Vec::new();
    let mut token = after;
    loop {
        let page = rig
            .jobs
            .list_live_jobs(token.as_ref(), limit, &LiveFilter::default())
            .expect("a page of live jobs");
        token = page.resume.clone();
        pages.push(page);
        if token.is_none() {
            return pages;
        }
    }
}

/// The ids of the jobs of `pages`, in order.
fn ids(pages: &[JobPage]) -> Vec<String> {
    pages
        .iter()
        .flat_map(|page| page.jobs.iter().map(|job| job.id.to_string()))
        .collect()
}

/// The keys `pages` skipped, in order.
fn skipped(pages: &[JobPage]) -> Vec<String> {
    pages.iter().flat_map(|page| page.skipped.clone()).collect()
}

/// The jobs of a walk of the whole table, one row to a page, that have not ended, and the rows
/// it skipped: what the live list must answer.
fn scanned<S: Store>(rig: &Rig<S>) -> (Vec<String>, Vec<String>) {
    let mut live = Vec::new();
    let mut skipped = Vec::new();
    let mut token: Option<ResumeToken> = None;
    loop {
        let page = rig
            .jobs
            .list_jobs(None, token.as_ref(), limit(1))
            .expect("a page of the table");
        let open = page.jobs.iter().filter(|job| !job.state.is_ended());
        live.extend(open.map(|job| job.id.to_string()));
        skipped.extend(page.skipped);
        match page.resume {
            Some(next) => token = Some(next),
            None => return (live, skipped),
        }
    }
}

/// A table of jobs in every live state with ended jobs between them and rows a later build
/// wrote (one of a live job, one of an ended job, both read through the space of rows this build
/// cannot read), in id order:
///
/// `a-queued`, `b-ended`, `c-placed`, `d-later`, `e-ended`, `f-running`, `g-ended`, `h-later`,
/// `i-queued`, `j-ended`, `k-starting`.
fn mixed<S: Store>(rig: &Rig<S>) {
    rig.queue("a-queued");
    let ended = rig.queue("b-ended");
    rig.jobs.end_job(&ended, cancelled()).expect("ends");
    rig.placed("c-placed");
    let ended = rig.running("e-ended");
    rig.jobs.end_job(&ended, exited(0)).expect("ends");
    rig.running("f-running");
    let ended = rig.queue("g-ended");
    rig.jobs.end_job(&ended, cancelled()).expect("ends");
    rig.queue("i-queued");
    let ended = rig.queue("j-ended");
    rig.jobs.end_job(&ended, cancelled()).expect("ends");
    let starting = rig.placed("k-starting");
    rig.jobs
        .transition(&starting, JobState::Placed, JobState::Starting)
        .expect("placed to starting");
    for later in ["job/d-later", "job/h-later"] {
        rig.put_raw(later, vec![LATER_FORMAT]);
    }
}

/// Over [`mixed`], the live list's walk at every page size from one to past the table's size
/// (and at the largest) lists the jobs that have not ended, in id order, each once, and skips
/// the two rows a later build wrote, as a walk of the whole table filtered to those jobs does;
/// a page is never larger than its limit; a page holding every live entry is the last; the
/// walk from a token of the table's list (the key of an ended row, the bare table prefix, a key
/// before the table, a key past it) resumes where the table's would; and a list filtered by a
/// label no job carries lists no job and still skips (and so names) the two rows a later build
/// wrote, whose labels it cannot read. Catches a job lost or listed twice where the two index
/// spaces meet, an ended job listed, a token that skips or repeats an entry, a next page after
/// the last entry, a token read in the wrong space, and a filter that drops a row it cannot read
/// without a word.
pub fn list_live_jobs_pages_as_the_table_filtered_to_live_jobs<B: Backend>(backend: &B) {
    let name = "list_live_jobs_pages_as_the_table_filtered_to_live_jobs";
    let rig = rig(backend);
    let empty = rig
        .jobs
        .list_live_jobs(None, limit(5), &LiveFilter::default())
        .expect("a page");
    assert_eq!(
        (empty.jobs.len(), empty.skipped.len(), empty.resume),
        (0, 0, None),
        "{name}: an empty table is not one empty page"
    );
    mixed(&rig);
    let (live, later) = scanned(&rig);
    assert_eq!(
        live,
        [
            "a-queued",
            "c-placed",
            "f-running",
            "i-queued",
            "k-starting"
        ],
        "{name}: the table does not hold the live jobs the check expects"
    );
    assert_eq!(later, ["job/d-later", "job/h-later"], "{name}");
    for size in 1..=9 {
        let pages = walk(&rig, None, limit(size));
        assert_eq!(ids(&pages), live, "{name}: page size {size}");
        assert_eq!(skipped(&pages), later, "{name}: page size {size}");
        let largest = pages
            .iter()
            .map(|page| page.jobs.len() + page.skipped.len());
        assert!(largest.max() <= Some(size), "{name}: page size {size}");
    }
    let one = rig
        .jobs
        .list_live_jobs(None, limit(7), &LiveFilter::default())
        .expect("a page");
    assert_eq!(
        (one.jobs.len(), one.resume),
        (5, None),
        "{name}: a page of every live entry is not the last"
    );
    let short = rig
        .jobs
        .list_live_jobs(None, limit(6), &LiveFilter::default())
        .expect("a page");
    assert_eq!(
        short.resume.as_ref().map(ResumeToken::key),
        Some("job/i-queued"),
        "{name}: a page one entry short does not resume after its last entry"
    );
    let all = walk(&rig, None, NonZeroUsize::MAX);
    assert_eq!((all.len(), ids(&all)), (1, live.clone()), "{name}");
    let none_labelled = LiveFilter {
        labels: [("absent".to_owned(), "x".to_owned())].into(),
        client: None,
    };
    let filtered = rig
        .jobs
        .list_live_jobs(None, limit(100), &none_labelled)
        .expect("a filtered page");
    assert_eq!(
        (filtered.jobs.len(), filtered.skipped, filtered.resume),
        (0, later.clone(), None),
        "{name}: a filter does not pass over a row whose labels it cannot read"
    );

    let from = |key: &str| ids(&walk(&rig, Some(ResumeToken::after(key)), limit(2)));
    assert_eq!(
        from("job/e-ended"),
        ["f-running", "i-queued", "k-starting"],
        "{name}: a token of an ended row"
    );
    assert_eq!(from("job/"), live, "{name}: the bare prefix");
    assert_eq!(from("alloc/x"), live, "{name}: a key before the table");
    assert!(from("node/x").is_empty(), "{name}: a key past the table");
    let page = rig.jobs.list_jobs(None, None, limit(3)).expect("a page");
    let token = page.resume.expect("more than one page of the table");
    assert_eq!(token.key(), "job/c-placed", "{name}");
    assert_eq!(
        ids(&walk(&rig, Some(token), limit(2))),
        ["f-running", "i-queued", "k-starting"],
        "{name}: a token of the table's list"
    );
}

/// Over 120 ended jobs and three live ones, a page of the live list reads one page of the
/// active space and one of the space of rows this build cannot read, and gets the three live
/// rows by key: no scan of the job table and no get of an ended row. Catches a live list that
/// scans the table, whose cost would grow with the ended jobs kept.
pub fn list_live_jobs_reads_no_ended_row<B: Backend>(backend: &B) {
    let name = "list_live_jobs_reads_no_ended_row";
    let rig = rig(backend);
    for n in 0..120 {
        let id = rig.queue(&format!("e-{n:03}"));
        rig.jobs.end_job(&id, cancelled()).expect("ends");
    }
    rig.queue("l-1");
    rig.placed("l-2");
    rig.running("l-3");
    let _ = rig.store.take_reads();
    let page = rig
        .jobs
        .list_live_jobs(None, limit(100), &LiveFilter::default())
        .expect("a page");
    let listed: Vec<String> = page.jobs.iter().map(|job| job.id.to_string()).collect();
    assert_eq!(listed, ["l-1", "l-2", "l-3"], "{name}");
    assert_eq!(
        rig.store.take_reads(),
        [
            Read::Scan(keys::ACTIVE.to_owned()),
            Read::Scan(keys::UNREAD_JOB.to_owned()),
            Read::Get("job/l-1".to_owned()),
            Read::Get("job/l-2".to_owned()),
            Read::Get("job/l-3".to_owned()),
        ],
        "{name}: the live list read more than the live jobs"
    );
}

/// An entry is followed to its row and the row judged: a row deleted past the job store, its
/// entry left, is passed over; a row that ended past the job store, its active entry left, is
/// left out; a row under an active entry that does not parse fails the read as corrupt, naming
/// its key. Catches a list that trusts the entry, listing a job gone or ended, or that reads a
/// broken row as no job.
pub fn list_live_jobs_judges_the_row_not_the_entry<B: Backend>(backend: &B) {
    let name = "list_live_jobs_judges_the_row_not_the_entry";
    let rig = rig(backend);
    let gone = rig.queue("r-gone");
    let ended = rig.running("r-ended");
    rig.queue("r-kept");
    let record = rig.jobs.get_job(&ended).expect("reads").expect("kept");
    let ended_now = crate::JobRecord {
        state: JobState::Cancelled,
        ..record
    };
    let past = Txn::new().delete(keys::job(&gone), Cond::Any).put(
        keys::job(&ended),
        encode_job(&ended_now).expect("encodes"),
        Cond::Any,
    );
    let inner = rig.store.inner();
    inner.txn(past).expect("reachable").expect("commits");
    let page = rig
        .jobs
        .list_live_jobs(None, limit(10), &LiveFilter::default())
        .expect("a page");
    let listed: Vec<String> = page.jobs.iter().map(|job| job.id.to_string()).collect();
    assert_eq!(listed, ["r-kept"], "{name}: an entry trusted over its row");
    let entries = rig.jobs.index_entries().expect("reads");
    assert!(
        entries.contains(&keys::active(&job_id("r-gone"))),
        "{name}: the check's entry is gone"
    );

    let broken = Txn::new().put(keys::job(&gone), vec![FORMAT, 0], Cond::Any);
    inner.txn(broken).expect("reachable").expect("commits");
    assert_eq!(
        rig.jobs
            .list_live_jobs(None, limit(10), &LiveFilter::default())
            .map(drop),
        Err(JobStoreError::Corrupt {
            key: "job/r-gone".to_owned(),
            why: DecodeError::Truncated,
        }),
        "{name}: a broken row read as no job"
    );
}
