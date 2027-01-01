//! How long a transaction holds the commit head, on a real Postgres server: each hold is counted
//! in a histogram by the name its caller opened the transaction under, and a hold longer than a
//! second logs one WARN line as the transaction ends, with what it locked, wrote and read, how
//! long it held the head and how long it waited for it.
//!
//! The holds are timed by a clock the test gives the store (`with_hold_clock`): one that moves a
//! fixed step at each reading, or one the test moves inside a decision. So a hold is as long as
//! the test says, and no assertion depends on elapsed time. The tests need a server
//! (`KBF_TEST_POSTGRES_URL` names it) and fail without one.
#![cfg(feature = "postgres")]

use std::fmt::{self, Write as _};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::Duration;

use tracing::field::{Field, Visit};
use tracing::{Event, Metadata, Subscriber, span};

use js_state::postgres::{Flaw, HOLD_BOUNDS, HeadHolds, PostgresBackend, PostgresStore};
use js_state::{Claim, Clock, Cond, ManualClock, Store, StoreTime, Txn, TxnName, TxnRead, named};

fn url() -> String {
    js_testkit::database::server_url()
}

/// The log lines of this test binary, every thread's: each event as its level, its target, its
/// message and its fields (`name=value`, a text quoted).
#[derive(Clone, Default)]
struct Lines(Arc<Mutex<Vec<String>>>);

/// One event's line, as its fields are visited.
struct Line(String);

impl Visit for Line {
    fn record_debug(&mut self, field: &Field, value: &dyn fmt::Debug) {
        match field.name() {
            "message" => write!(self.0, " {value:?}"),
            name => write!(self.0, " {name}={value:?}"),
        }
        .expect("a line is written to a string");
    }
}

impl Subscriber for Lines {
    fn enabled(&self, _: &Metadata<'_>) -> bool {
        true
    }

    fn new_span(&self, _: &span::Attributes<'_>) -> span::Id {
        span::Id::from_u64(1)
    }

    fn record(&self, _: &span::Id, _: &span::Record<'_>) {}

    fn record_follows_from(&self, _: &span::Id, _: &span::Id) {}

    fn event(&self, event: &Event<'_>) {
        let meta = event.metadata();
        let mut line = Line(format!("{} {}:", meta.level(), meta.target()));
        event.record(&mut line);
        let mut lines = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        lines.push(line.0);
    }

    fn enter(&self, _: &span::Id) {}

    fn exit(&self, _: &span::Id) {}
}

/// The lines of the process, captured from the first call on: one global subscriber for every
/// test of the binary, each of which names its transactions apart.
fn lines() -> &'static Lines {
    static LINES: OnceLock<Lines> = OnceLock::new();
    LINES.get_or_init(|| {
        let lines = Lines::default();
        tracing::subscriber::set_global_default(lines.clone()).expect("the first subscriber");
        lines
    })
}

/// The lines logged so far for the transactions named `name`.
fn said(name: TxnName) -> Vec<String> {
    let field = format!(" txn=\"{}\"", name.as_str());
    let lines = lines().0.lock().unwrap_or_else(PoisonError::into_inner);
    let said = lines.iter().filter(|line| line.contains(&field));
    said.cloned().collect()
}

/// The line of a slow hold, as it is logged, with its fields.
fn slow_line(fields: &str) -> String {
    format!(
        "WARN js_state::postgres::hold: a transaction held the state store's commit head for \
         longer than a second; every other writer waited for it {fields}"
    )
}

/// A clock that moves `step` at each reading, from zero.
struct Stepping {
    step: Duration,
    readings: AtomicU64,
}

impl Stepping {
    fn by(step: Duration) -> Arc<Stepping> {
        Arc::new(Stepping {
            step,
            readings: AtomicU64::new(0),
        })
    }
}

impl Clock for Stepping {
    fn now(&self) -> StoreTime {
        let n = self.readings.fetch_add(1, Ordering::Relaxed);
        let n = u32::try_from(n).expect("few readings");
        StoreTime::from_duration(self.step * n)
    }
}

/// A store on a schema of its own, with its holds timed by `clock`, and one on the same schema
/// timed by the process's clock, which sets rows up without a slow hold of its own.
fn stores(backend: &PostgresBackend, clock: Arc<dyn Clock>) -> (PostgresStore, PostgresStore) {
    let config = backend.fresh_config();
    let timed = PostgresStore::open(&config)
        .expect("the test database opens")
        .with_hold_clock(clock);
    let plain = PostgresStore::open(&config).expect("the test database opens again");
    (timed, plain)
}

fn put(store: &dyn Store, key: &str) {
    store
        .txn(Txn::new().put(key, "v", Cond::Any))
        .expect("the store is reachable")
        .expect("an unconditional put commits");
}

/// The buckets of one hold of `held`: every bound at or above it holds one.
fn one_hold(name: TxnName, held: Duration) -> HeadHolds {
    let buckets = HOLD_BOUNDS
        .iter()
        .map(|bound| (*bound, u64::from(held <= *bound)));
    HeadHolds {
        name,
        buckets: buckets.collect(),
        count: 1,
        sum: held,
    }
}

// Catches a slow tail that logs nothing, logs more than once, or logs wrong counts or times,
// and a hold that is not counted in the histogram under its caller's name and its bucket: a
// batch that reserves two keys and deletes a third, whose lock is granted a step after it is
// asked for and which ends a step later (1.1 s each), logs one line as it commits, and is
// counted once, above the 1 s bucket and within the 2.5 s one.
#[test]
fn a_batch_that_holds_the_head_past_a_second_logs_one_line_and_is_counted_in_its_bucket() {
    lines();
    const NAME: TxnName = TxnName::new("slow-batch");
    let step = Duration::from_millis(1_100);
    let backend = PostgresBackend::new(&url(), Flaw::None);
    let (store, plain) = stores(&backend, Stepping::by(step));
    put(&plain, "gone");
    let txn = Txn::new()
        .put("a", "1", Cond::Absent)
        .put("b", "2", Cond::Any)
        .delete("gone", Cond::Any);
    let committed = named(NAME, || store.txn(txn)).expect("the store is reachable");
    assert!(committed.is_ok(), "{committed:?}");
    // Three keys; two puts and a delete; the reservation returns the two keys it reserved and
    // the load the three rows, placeholders included.
    let fields = "txn=\"slow-batch\" keys=3 writes=2 deletes=1 rows=5 held_ms=1100 waited_ms=1100";
    assert_eq!(said(NAME), [slow_line(fields)]);
    assert_eq!(store.head_holds(), [one_hold(NAME, step)]);
}

// Catches a decided claim timed from its tail rather than from its open (it takes the head
// first and holds it through its decision), and a second lock at its tail that starts the
// hold again: the decision takes 1.5 s by the test's clock, and the line and the histogram
// say the whole of it, with no wait.
#[test]
fn a_decided_claim_is_timed_from_the_head_it_takes_as_it_opens() {
    lines();
    const NAME: TxnName = TxnName::new("slow-claim");
    let decision = Duration::from_millis(1_500);
    let clock = Arc::new(ManualClock::default());
    let backend = PostgresBackend::new(&url(), Flaw::None);
    let (store, plain) = stores(&backend, clock.clone());
    put(&plain, "q/x");
    let claim = ["q/x".to_owned()];
    let outcome = named(NAME, || {
        store.claim_decide(&claim, &mut |read: &mut dyn TxnRead| {
            clock.advance(decision);
            let row = read.get("q/x").expect("reads")?;
            Some(Txn::new().put("q/x", "done", Cond::Version(row.version)))
        })
    });
    assert!(matches!(outcome, Ok(Claim::Committed(_))), "{outcome:?}");
    // The claimed key; one put; the claimed row and the decision's read of it.
    let fields = "txn=\"slow-claim\" keys=1 writes=1 deletes=0 rows=2 held_ms=1500 waited_ms=0";
    assert_eq!(said(NAME), [slow_line(fields)]);
    assert_eq!(store.head_holds(), [one_hold(NAME, decision)]);
}

// Catches a transaction that held the head and ended without a commit being missed: a decided
// claim that declines after 1.2 s holds the head all that time, and its rollback logs it.
#[test]
fn a_declined_claim_that_held_the_head_past_a_second_is_logged_as_it_rolls_back() {
    lines();
    const NAME: TxnName = TxnName::new("slow-decline");
    let decision = Duration::from_millis(1_200);
    let clock = Arc::new(ManualClock::default());
    let backend = PostgresBackend::new(&url(), Flaw::None);
    let (store, plain) = stores(&backend, clock.clone());
    put(&plain, "q/y");
    let claim = ["q/y".to_owned()];
    let outcome = named(NAME, || {
        store.claim_decide(&claim, &mut |_: &mut dyn TxnRead| {
            clock.advance(decision);
            None
        })
    });
    assert!(matches!(outcome, Ok(Claim::Declined)), "{outcome:?}");
    let fields = "txn=\"slow-decline\" keys=1 writes=0 deletes=0 rows=1 held_ms=1200 waited_ms=0";
    assert_eq!(said(NAME), [slow_line(fields)]);
    assert_eq!(store.head_holds(), [one_hold(NAME, decision)]);
}

// Catches a threshold crossed at the second itself rather than past it, a hold under it that
// logs, a transaction that takes no head counted anyway, and a transaction opened under no name
// that is not counted as unnamed: a hold of exactly 1 s logs nothing and is counted in the 1 s
// bucket, a transaction that writes nothing takes no head and is counted nowhere, and one
// opened outside `named` is counted under `unnamed`.
#[test]
fn a_hold_of_a_second_or_less_logs_nothing_and_a_transaction_without_the_head_is_not_counted() {
    lines();
    const NAME: TxnName = TxnName::new("exact-second");
    const QUIET: TxnName = TxnName::new("quiet-check");
    let step = Duration::from_secs(1);
    let backend = PostgresBackend::new(&url(), Flaw::None);
    let (store, _plain) = stores(&backend, Stepping::by(step));
    let committed = named(NAME, || store.txn(Txn::new().put("c", "1", Cond::Any)));
    assert!(matches!(committed, Ok(Ok(_))), "{committed:?}");
    let checked = named(QUIET, || {
        store.txn(Txn::new().check("absent", Cond::Absent))
    });
    assert!(matches!(checked, Ok(Ok(_))), "{checked:?}");
    put(&store, "d");
    assert_eq!(said(NAME), Vec::<String>::new());
    assert_eq!(said(QUIET), Vec::<String>::new());
    assert_eq!(
        store.head_holds(),
        [one_hold(NAME, step), one_hold(TxnName::UNNAMED, step)]
    );
}
