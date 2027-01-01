//! How long each transaction holds the commit head (`LOCK TABLE head`, [`super::tx`]): from the
//! moment its lock is granted to the end of its commit (or rollback). Every writer queues on that
//! one lock, so a transaction slow while it holds it makes every other writer wait, and a pool of
//! a few connections is full within a second. The store counts each hold in a histogram by the
//! name its caller gave the transaction ([`crate::named()`]), read with
//! [`PostgresStore::head_holds`], and a hold longer than [`SLOW_HOLD`] logs one WARN line as its
//! transaction ends, naming the transaction, what it locked, wrote and read, how long it held the
//! head and how long it waited for it first. A transaction that takes no head (one that wrote
//! nothing and took the head neither first nor at its tail) is counted nowhere.
//!
//! The times are read from the store's hold clock: a monotonic clock of the process unless a test
//! gives one ([`PostgresStore::with_hold_clock`]). It is read as the lock is asked for, as it is
//! granted, and as the transaction ends; a decided claim, which takes the head when it opens and
//! again (already holding it) at its tail, is timed from the first.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use super::PostgresStore;
use crate::clock::{Clock, StoreTime};
use crate::named::TxnName;

/// The longest a transaction holds the commit head before its end logs a WARN line. A healthy
/// tail holds it for a few statements and the commit's flush, a few milliseconds. While one
/// transaction holds it every other writer queues behind it, each on a connection of the pool
/// (eight by default, [`super::PostgresConfig::DEFAULT_MAX_CONNECTIONS`]); at the job server's
/// write rate a hold of a second is enough to take them all, and the callers that find none
/// free fail with "state store busy" after their checkout wait. A hold past a second is chosen
/// as the one worth naming, and there are few enough of them that each can be logged. The log
/// line's words ("longer than a second"), the help of `js_store_head_hold_seconds` and its row
/// in `docs/design/configuration.md` say this value, and change with it.
pub const SLOW_HOLD: Duration = Duration::from_secs(1);

/// The upper bounds, inclusive, of the buckets [`PostgresStore::head_holds`] counts holds in:
/// from 5 ms, a healthy tail, to 10 s, the pool's default checkout wait ([`super::Timeouts`]).
pub const HOLD_BOUNDS: [Duration; 11] = [
    Duration::from_millis(5),
    Duration::from_millis(10),
    Duration::from_millis(25),
    Duration::from_millis(50),
    Duration::from_millis(100),
    Duration::from_millis(250),
    Duration::from_millis(500),
    Duration::from_millis(1_000),
    Duration::from_millis(2_500),
    Duration::from_millis(5_000),
    Duration::from_millis(10_000),
];

/// The holds of the commit head by the transactions of one name, since the store was opened.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HeadHolds {
    /// The name the transactions were opened under ([`crate::named()`]).
    pub name: TxnName,
    /// For each bound of [`HOLD_BOUNDS`], in order, the bound and how many holds were at or
    /// below it.
    pub buckets: Vec<(Duration, u64)>,
    /// How many holds there were.
    pub count: u64,
    /// How long they held the head, added up.
    pub sum: Duration,
}

/// The process's monotonic clock, its origin when the store was opened.
struct Steady(Instant);

impl Clock for Steady {
    fn now(&self) -> StoreTime {
        StoreTime::from_duration(self.0.elapsed())
    }
}

/// The holds of one name: how many fell in each bucket (the last above every bound) and their sum.
#[derive(Default)]
struct Tally {
    counts: [u64; HOLD_BOUNDS.len() + 1],
    sum: Duration,
}

/// When a transaction asked for the commit head and when it was granted, by the hold clock.
#[derive(Clone, Copy, Debug)]
pub(super) struct Held {
    pub asked: StoreTime,
    pub got: StoreTime,
}

/// What a transaction did, for the line of a slow hold.
pub(super) struct Done {
    /// The keys it locked or wrote.
    pub keys: usize,
    /// The puts it wrote.
    pub writes: usize,
    /// The deletes and expiries it wrote.
    pub deletes: usize,
    /// The rows its statements returned.
    pub rows: u64,
}

/// The store's hold clock and its histograms.
pub(super) struct Holds {
    clock: Arc<dyn Clock>,
    tallies: Mutex<BTreeMap<TxnName, Tally>>,
}

impl Default for Holds {
    /// Nothing counted yet, timed by the process's monotonic clock.
    fn default() -> Holds {
        Holds {
            clock: Arc::new(Steady(Instant::now())),
            tallies: Mutex::default(),
        }
    }
}

impl Holds {
    /// The hold clock now.
    pub(super) fn now(&self) -> StoreTime {
        self.clock.now()
    }

    /// The transaction `name` that held the head as `held` says ends now, having done what
    /// `done` says (asked only for a slow hold): counts its hold and, past [`SLOW_HOLD`], logs it.
    pub(super) fn ended(&self, name: TxnName, held: Held, done: impl FnOnce() -> Done) {
        let hold = self.clock.now().since(held.got);
        let slot = HOLD_BOUNDS.iter().position(|bound| hold <= *bound);
        {
            let mut tallies = self.tallies.lock().unwrap_or_else(PoisonError::into_inner);
            let tally = tallies.entry(name).or_default();
            tally.counts[slot.unwrap_or(HOLD_BOUNDS.len())] += 1;
            tally.sum = tally.sum.saturating_add(hold);
        }
        if hold > SLOW_HOLD {
            let done = done();
            tracing::warn!(
                txn = name.as_str(),
                keys = done.keys,
                writes = done.writes,
                deletes = done.deletes,
                rows = done.rows,
                held_ms = millis(hold),
                waited_ms = millis(held.got.since(held.asked)),
                "a transaction held the state store's commit head for longer than a second; \
                 every other writer waited for it"
            );
        }
    }

    /// Each name's holds, in name order.
    fn read(&self) -> Vec<HeadHolds> {
        let tallies = self.tallies.lock().unwrap_or_else(PoisonError::into_inner);
        let read = tallies.iter().map(|(name, tally)| {
            let mut seen = 0;
            let buckets = HOLD_BOUNDS.iter().zip(&tally.counts).map(|(bound, count)| {
                seen += count;
                (*bound, seen)
            });
            HeadHolds {
                name: *name,
                buckets: buckets.collect(),
                count: tally.counts.iter().sum(),
                sum: tally.sum,
            }
        });
        read.collect()
    }
}

/// `d` in whole milliseconds, saturating.
fn millis(d: Duration) -> u64 {
    u64::try_from(d.as_millis()).unwrap_or(u64::MAX)
}

impl PostgresStore {
    /// Times the holds of the commit head by `clock` instead of the process's monotonic clock.
    /// For tests: a clock the test moves makes a hold as long as it says.
    #[doc(hidden)]
    #[must_use]
    pub fn with_hold_clock(mut self, clock: Arc<dyn Clock>) -> PostgresStore {
        self.holds.clock = clock;
        self
    }

    /// How long the transactions of each name held the commit head, since the store was opened:
    /// one entry for each name a transaction that took the head was opened under, in name order.
    #[must_use]
    pub fn head_holds(&self) -> Vec<HeadHolds> {
        self.holds.read()
    }
}
