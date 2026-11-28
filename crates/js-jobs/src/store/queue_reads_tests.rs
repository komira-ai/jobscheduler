//! What a read of the queue asks the store for: the queued space a page at a time, and the job
//! rows its entries point at [`SWEEP_BATCH`] keys to a read, counted on a recording store over
//! the in-memory fake; and what a read of the jobs that have not ended asks for.

use std::sync::Arc;

use js_state::fake::{Fake, Flaw};
use js_state::recording::{Read, RecordingStore};
use js_state::{ManualClock, Store};

use crate::result::SWEEP_BATCH;
use crate::suite::full_spec;
use crate::{JobEnd, JobId, JobState, JobStore, NewJob, Output, RandomIds, StartFailure, keys};

/// Asserts that reading a queue of 1,200 jobs, as every pass that reads the tables does, reads
/// the queued space in three pages of [`SWEEP_BATCH`] entries (and the space of rows this build
/// cannot read in one), and the 1,200 job rows in three batched reads of 500, 500 and 200 keys,
/// with no read of a single row. Before, each row was a get of its own: 1,200 round trips on
/// Postgres. It catches a read of the rows one by one, and batches that lose or repeat a row.
#[test]
fn a_queue_of_1200_jobs_is_read_in_three_pages_and_three_batched_reads() {
    let fake: Arc<dyn Store> = Arc::new(Fake::with_flaw(
        Arc::new(ManualClock::default()),
        Flaw::None,
    ));
    let recording = Arc::new(RecordingStore::new(fake));
    let jobs = JobStore::new(Arc::clone(&recording), RandomIds).expect("the job store opens");
    let ids: Vec<JobId> = (0..1200)
        .map(|n| JobId::parse(&format!("q-{n:04}")).expect("an id"))
        .collect();
    for id in &ids {
        let new = NewJob {
            id: Some(id.clone()),
            spec: full_spec(),
            priority: 0,
            client: None,
        };
        jobs.insert_queued(new).expect("queued");
    }
    recording.clear();
    let queued = jobs.queued().expect("the queue reads");
    let read: Vec<&JobId> = queued.iter().map(|job| &job.id).collect();
    assert_eq!(
        read,
        ids.iter().collect::<Vec<_>>(),
        "a job lost or repeated"
    );

    let reads = recording.reads();
    let pages = |prefix: &str| {
        let of = |read: &&Read| matches!(read, Read::ScanRange(scanned) if scanned == prefix);
        reads.iter().filter(of).count()
    };
    let batches: Vec<usize> = reads
        .iter()
        .filter_map(|read| match read {
            Read::GetMany(keys) => Some(keys.len()),
            _ => None,
        })
        .collect();
    let gets = reads
        .iter()
        .filter(|read| matches!(read, Read::Get(_)))
        .count();
    assert_eq!(gets, 0, "rows read one by one");
    assert_eq!(batches, [SWEEP_BATCH.get(), SWEEP_BATCH.get(), 200]);
    assert_eq!((pages(keys::QUEUED), pages(keys::UNREAD_JOB)), (3, 1));
    assert_eq!(reads.len(), 3 + 1 + 3, "{reads:?}");
}

/// Asserts that the read of the jobs that have not ended returns one job of each such state
/// (queued, placed, starting, running), in job id order, leaves out the jobs that ended (one
/// succeeded, one cancelled, one that failed to start), and reads no row of them: it reads the
/// `active` space and the space of rows this build cannot read, then the four rows in one
/// batched read. It catches a read that scans the whole job table, whose cost grows with the
/// history the store keeps, and one that lists an ended job.
#[test]
fn the_unended_jobs_are_read_through_their_entries_and_no_ended_row_is_read() {
    let fake: Arc<dyn Store> = Arc::new(Fake::with_flaw(
        Arc::new(ManualClock::default()),
        Flaw::None,
    ));
    let recording = Arc::new(RecordingStore::new(fake));
    let jobs = JobStore::new(Arc::clone(&recording), RandomIds).expect("the job store opens");
    let queue = |name: &str| {
        let new = NewJob {
            id: Some(JobId::parse(name).expect("an id")),
            spec: full_spec(),
            priority: 0,
            client: None,
        };
        jobs.insert_queued(new).expect("queued").record.id
    };
    let place = |name: &str| {
        let id = queue(name);
        let host = crate::suite::host("host-a");
        jobs.place(&id, host, crate::suite::share())
            .expect("placed");
        id
    };
    let to = |id: &JobId, from: JobState, next: JobState| {
        jobs.transition(id, from, next).expect("moved");
    };
    let queued = queue("a-queued");
    let placed = place("b-placed");
    let starting = place("c-starting");
    to(&starting, JobState::Placed, JobState::Starting);
    let running = place("d-running");
    to(&running, JobState::Placed, JobState::Starting);
    to(&running, JobState::Starting, JobState::Running);
    let ended = place("e-ended");
    to(&ended, JobState::Placed, JobState::Starting);
    to(&ended, JobState::Starting, JobState::Running);
    let exited = JobEnd::Exited {
        exit_code: 0,
        output: Output::default(),
    };
    jobs.end_job(&ended, exited).expect("ended");
    let cancelled = queue("f-cancelled");
    jobs.request_cancel(&cancelled).expect("cancelled");
    let refused = queue("g-refused");
    let failure = JobEnd::FailedToStart(StartFailure::NoCapacity);
    jobs.end_job(&refused, failure).expect("ended");
    recording.clear();
    let read = jobs.unended().expect("the jobs read");
    let states: Vec<(&JobId, JobState)> = read.iter().map(|job| (&job.id, job.state)).collect();
    assert_eq!(
        states,
        [
            (&queued, JobState::Queued),
            (&placed, JobState::Placed),
            (&starting, JobState::Starting),
            (&running, JobState::Running),
        ]
    );
    let reads = recording.reads();
    let expected = [
        Read::ScanRange(keys::ACTIVE.to_owned()),
        Read::ScanRange(keys::UNREAD_JOB.to_owned()),
        Read::GetMany(
            [&queued, &placed, &starting, &running]
                .map(keys::job)
                .to_vec(),
        ),
    ];
    assert_eq!(reads, expected);
}
