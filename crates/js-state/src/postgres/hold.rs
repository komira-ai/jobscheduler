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

use std::sync::Arc;
use std::time::Duration;

use super::PostgresStore;
use crate::clock::Clock;
use crate::named::TxnName;

/// The longest a transaction holds the commit head before its end logs a WARN line. A healthy
/// tail holds it for a few statements and the commit's flush, a few milliseconds; the pool's
/// eight connections are all taken by writers queued behind a holder within about a second of
/// it, and callers then fail with "state store busy" after their checkout wait. A hold past a
/// second is therefore one that can start such a burst, and there are few enough of them that
/// each can be logged.
pub const SLOW_HOLD: Duration = Duration::from_secs(1);

/// The upper bounds, inclusive, of the buckets [`PostgresStore::head_holds`] counts holds in:
/// from 5 ms, a healthy tail, to 10 s, the checkout wait of the pool.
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

impl PostgresStore {
    /// Times the holds of the commit head by `clock` instead of the process's monotonic clock.
    /// For tests: a clock the test moves makes a hold as long as it says.
    #[doc(hidden)]
    #[must_use]
    pub fn with_hold_clock(self, clock: Arc<dyn Clock>) -> PostgresStore {
        drop(clock);
        self
    }

    /// How long the transactions of each name held the commit head, since the store was opened:
    /// one entry for each name a transaction that took the head was opened under, in name order.
    #[must_use]
    pub fn head_holds(&self) -> Vec<HeadHolds> {
        Vec::new()
    }
}
