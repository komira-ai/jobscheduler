//! A start's load of the job sizes the store keeps ([`super::begin`]) while the store is busy:
//! its statements ended at the `statement_timeout`, or its connection lost. The waits between the
//! loads are recorded, not slept: nothing here waits on time but the Postgres test, whose store
//! ends a statement that waits on a row lock another session holds until the start's first wait.

use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use js_jobs::{Booked, JobId};
use js_registry::Placer as _;
use js_sched_placer::engine::jobs::NoStarts;
use js_state::postgres::{PostgresConfig, PostgresStore, Timeouts, test_database};
use js_state::{ManualClock, Store, StoreError};

use super::tests::{MEASURED, capture, naming_nothing, on_host_a, ran, said, tables};
use super::{FIRST_PAUSE, LOAD_TRIES, Taught, begin};
use crate::api::rig::Lines;
use crate::job_store::{ServerIds, ServerJobs};
use crate::metrics::NoMetrics;

/// What Postgres says of a statement it ended at its `statement_timeout`, as the store reports it.
const TIMED_OUT: &str = "ERROR: canceling statement due to statement timeout (SQLSTATE 57014)";

/// What the store says of a connection that was gone.
const LOST: &str = "connection closed";

/// The waits of a start, in order: [`FIRST_PAUSE`], doubled at each wait after it.
fn doubling(waits: usize) -> Vec<Duration> {
    (0..waits).map(|at| FIRST_PAUSE * (1u32 << at)).collect()
}

/// What `id` booked.
fn booked(jobs: &ServerJobs, id: &JobId) -> Booked {
    jobs.get_allocation(id).unwrap().unwrap().booked
}

/// The job sizes a server taught from three measured runs and kept in the store of `jobs`, and
/// the job of the rig's class naming nothing that it placed with them; answers that job.
fn kept_by_a_first_server(clock: &ManualClock, jobs: &Arc<ServerJobs>) -> JobId {
    for at in 0..3 {
        ran(clock, jobs, &format!("measured-{at}"), Some(MEASURED));
    }
    let (first, open) = on_host_a();
    let taught = begin(&first, jobs, &|_| {});
    let before = naming_nothing(jobs, "before");
    let placed = first.place_jobs(jobs.as_ref(), &open, (&NoStarts, &NoMetrics));
    assert_eq!(placed.unwrap(), vec![before.clone()]);
    assert_eq!(taught.teach(), Taught::Read { classes: 3 });
    clock.advance(Duration::from_secs(60));
    before
}

/// The lines of `text` that hold `message`, without the module path.
fn all_said(text: &str, message: &str) -> Vec<String> {
    let lines = text.lines().filter(|line| line.contains(message));
    lines
        .map(|line| line.replace("js_lease_server::job_sizes: ", ""))
        .collect()
}

/// Asserts that a start whose store refuses its first loads of the kept job sizes (busy at the
/// first, its connection lost at the second, busy at the third and fourth) loads them at its
/// last try, [`LOAD_TRIES`]: it waits 1, 2, 4 and 8 s between the tries, logs each refusal with
/// the store's error, the try and the wait, logs the one line that says the sizes were loaded
/// (and that it writes them from now on), teaches nothing from the ended jobs, and its first pass
/// books a job of the class exactly as the server before it booked the last one. Catches a start
/// that teaches the sizes from the ended jobs, or starts with none, after one busy statement
/// (what a restart did while the store ended statements at their timeout), a start that does not
/// read again after a lost connection, and one that stops reading a try before its bound.
#[test]
fn a_start_reads_the_kept_sizes_again_while_the_store_is_busy_and_loads_them() {
    let lines = Lines::default();
    let _guard = capture(&lines);
    let (clock, store, jobs, _) = tables();
    let before = kept_by_a_first_server(&clock, &jobs);
    let rows = jobs.sizes_rows(None).unwrap().rows.len();
    let (second, open) = on_host_a();
    store.fail_with(StoreError::Unavailable(TIMED_OUT.to_owned()));
    store.fail_read_after(0);
    let refused = LOAD_TRIES - 1;
    let paused = Mutex::new(Vec::new());
    lines.take();
    let sizes = begin(&second, &jobs, &|wait| {
        let mut paused = paused.lock().unwrap_or_else(PoisonError::into_inner);
        paused.push(wait);
        let error = match paused.len() {
            1 => StoreError::Disconnected(LOST.to_owned()),
            _ => StoreError::Unavailable(TIMED_OUT.to_owned()),
        };
        store.fail_with(error);
        if paused.len() < refused {
            store.fail_read_after(0);
        }
    });
    assert_eq!(*paused.lock().unwrap(), doubling(refused));
    let text = lines.take();
    assert_eq!(
        all_said(&text, "read again"),
        vec![
            format!(
                " WARN the job sizes kept in the store were not read: the store is busy, they are \
                 read again error=state store busy: {TIMED_OUT} tries=1 wait_secs=1"
            ),
            format!(
                " WARN the job sizes kept in the store were not read: the store is busy, they are \
                 read again error=state store connection lost: {LOST} tries=2 wait_secs=2"
            ),
            format!(
                " WARN the job sizes kept in the store were not read: the store is busy, they are \
                 read again error=state store busy: {TIMED_OUT} tries=3 wait_secs=4"
            ),
            format!(
                " WARN the job sizes kept in the store were not read: the store is busy, they are \
                 read again error=state store busy: {TIMED_OUT} tries=4 wait_secs=8"
            ),
        ]
    );
    assert_eq!(
        said(&text, "were loaded"),
        format!(
            " INFO the job sizes were loaded from the store: the first pass sizes every job as \
             the last server did summaries={rows} classes=0 unread=0 live=1 writes=true"
        )
    );
    assert_eq!(
        all_said(&text, "taught from the ended jobs"),
        Vec::<String>::new()
    );
    assert_eq!(
        sizes.teach(),
        Taught::Nothing,
        "nothing taught from the ended jobs"
    );
    let after = naming_nothing(&jobs, "after");
    let placed = second.place_jobs(jobs.as_ref(), &open, (&NoStarts, &NoMetrics));
    assert_eq!(placed.unwrap(), vec![after.clone()]);
    assert_eq!(booked(&jobs, &after), booked(&jobs, &before));
}

/// Asserts that a load the store ends after its take-over of the head committed (the head read,
/// the take-over written, the first page of rows refused as busy) is read again whole after one
/// wait of 1 s, takes the head over again from its own write, loads every row and writes from now
/// on, and its first pass books as the server before it. Catches a second try that finds its own
/// take-over and gives the sizes up as another server's, or writes no more.
#[test]
fn a_load_refused_after_its_take_over_is_read_again_and_writes() {
    let lines = Lines::default();
    let _guard = capture(&lines);
    let (clock, store, jobs, _) = tables();
    let before = kept_by_a_first_server(&clock, &jobs);
    let rows = jobs.sizes_rows(None).unwrap().rows.len();
    let (second, open) = on_host_a();
    store.fail_with(StoreError::Unavailable(TIMED_OUT.to_owned()));
    // The head's read passes; the rows' first page, read after the take-over, is refused.
    store.fail_read_after(1);
    let paused = Mutex::new(Vec::new());
    lines.take();
    let sizes = begin(&second, &jobs, &|wait| {
        paused
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(wait);
    });
    assert_eq!(*paused.lock().unwrap(), doubling(1));
    assert_eq!(
        said(&lines.take(), "were loaded"),
        format!(
            " INFO the job sizes were loaded from the store: the first pass sizes every job as \
             the last server did summaries={rows} classes=0 unread=0 live=1 writes=true"
        )
    );
    assert_eq!(sizes.teach(), Taught::Nothing);
    let after = naming_nothing(&jobs, "after");
    let placed = second.place_jobs(jobs.as_ref(), &open, (&NoStarts, &NoMetrics));
    assert_eq!(placed.unwrap(), vec![after.clone()]);
    assert_eq!(booked(&jobs, &after), booked(&jobs, &before));
}

/// Asserts that a start whose store is busy at every one of its [`LOAD_TRIES`] loads stops there:
/// it waits 1, 2, 4 and 8 s and no more, logs a refusal for each wait and then the one line that
/// says the sizes are taught from the ended jobs, with the last error, and teaches the three
/// measured runs the store holds, as a start whose load failed otherwise does. Catches a start
/// that waits for a busy store without end (a server that never listens while the store stays
/// busy), and one that gives up the ended jobs too.
#[test]
fn a_start_whose_store_stays_busy_stops_at_its_bound_and_teaches_from_the_ended_jobs() {
    let lines = Lines::default();
    let _guard = capture(&lines);
    let (clock, store, jobs, _) = tables();
    kept_by_a_first_server(&clock, &jobs);
    let (second, _) = on_host_a();
    store.fail_with(StoreError::Unavailable(TIMED_OUT.to_owned()));
    store.fail_read_after(0);
    let paused = Mutex::new(Vec::new());
    lines.take();
    let sizes = begin(&second, &jobs, &|wait| {
        paused
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(wait);
        store.fail_read_after(0);
    });
    let waits = LOAD_TRIES - 1;
    assert_eq!(*paused.lock().unwrap(), doubling(waits));
    let text = lines.take();
    assert_eq!(all_said(&text, "read again").len(), waits);
    assert_eq!(
        said(&text, "taught from the ended jobs"),
        format!(
            " WARN the job sizes kept in the store were not read: they are taught from the \
             ended jobs error=state store busy: {TIMED_OUT}"
        )
    );
    assert_eq!(sizes.teach(), Taught::Read { classes: 3 });
}

/// Asserts, over a real Postgres store, that a start whose take-over of the stored head waits on
/// the head's row lock, which another session holds, past the store's `statement_timeout` (one
/// second here, 30 s in a service) is refused as busy with Postgres's own error, waits 1 s (the
/// other session lets the row go then), and loads the sizes the server before it kept at its next
/// try: its first pass books a job of the class exactly as that server booked the last one, and it
/// teaches nothing from the ended jobs. Catches a start that loses the kept sizes to a statement
/// the store ended at its timeout, as a restart did beside a busy store.
#[test]
fn a_start_over_postgres_whose_take_over_times_out_loads_the_sizes_at_its_next_try() {
    let database = test_database();
    let config = PostgresConfig::parse(&database.url()).expect("the test URL parses");
    let clock = Arc::new(ManualClock::default());
    let jobs_on = |config: &PostgresConfig| -> Arc<ServerJobs> {
        let store = PostgresStore::open(config).expect("the store opens");
        let store: Arc<dyn Store> = Arc::new(store.with_clock(clock.clone()));
        Arc::new(ServerJobs::new(Arc::new(store), ServerIds::random()).expect("the tables open"))
    };
    let jobs = jobs_on(&config);
    let before = kept_by_a_first_server(&clock, &jobs);
    let mut timeouts = Timeouts::default();
    timeouts.statement = Some(Duration::from_secs(1));
    let starting = jobs_on(&config.clone().with_timeouts(timeouts));

    let mut other = postgres::Client::connect(&database.url(), postgres::NoTls)
        .expect("the other session connects");
    let mut holding = other.transaction().expect("a transaction");
    let held = holding
        .execute(
            &format!(
                "SELECT 1 FROM {}.kv WHERE key = 'sizes/head' FOR UPDATE",
                PostgresConfig::DEFAULT_SCHEMA
            ),
            &[],
        )
        .expect("the head's row is locked");
    assert_eq!(held, 1, "the first server kept a head");
    let holding = Mutex::new(Some(holding));

    let lines = Lines::default();
    let _guard = capture(&lines);
    let (second, open) = on_host_a();
    let paused = Mutex::new(Vec::new());
    let sizes = begin(&second, &starting, &|wait| {
        paused
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(wait);
        let let_go = holding
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(holding) = let_go {
            holding
                .rollback()
                .expect("the other session lets the row go");
        }
    });
    let text = lines.take();
    let refused = all_said(&text, "read again");
    let first = refused.first().map_or("", String::as_str);
    assert!(
        first.contains("error=state store busy: ")
            & first.contains("canceling statement due to statement timeout")
            & first.ends_with(" tries=1 wait_secs=1"),
        "{text}"
    );
    assert_eq!(paused.lock().unwrap()[0], FIRST_PAUSE);
    assert_eq!(all_said(&text, "were loaded").len(), 1, "{text}");
    assert_eq!(
        sizes.teach(),
        Taught::Nothing,
        "nothing taught from the ended jobs"
    );
    let after = naming_nothing(&starting, "after");
    let placed = second.place_jobs(starting.as_ref(), &open, (&NoStarts, &NoMetrics));
    assert_eq!(placed.unwrap(), vec![after.clone()]);
    assert_eq!(booked(&starting, &after), booked(&starting, &before));
}
