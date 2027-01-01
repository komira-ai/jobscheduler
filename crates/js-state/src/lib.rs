//! The farm's state store: the trait the scheduler writes every change through, an
//! in-memory fake, and the conformance suite every backend must pass.
//!
//! The contract is section 4.1 of `docs/design/architecture-v2.md`:
//!
//! - **C1** compare-and-set per key with a version ([`Cond`], [`Version`]);
//! - **C2** atomic multi-key transactions ([`Txn`]);
//! - **C3** strictly monotonic counters ([`Op::Next`]);
//! - **C4** time-to-live keys expired by the store's own [`Clock`], observable in the
//!   feed ([`Event::Expire`]);
//! - **C5** ordered prefix scans and a change feed a poller resumes from a [`Revision`]
//!   without skipping a row ([`Store::changes`]); the feed is trimmed from its old end by
//!   [`Store::trim_feed`], and a cursor below the trim is refused with
//!   [`StoreError::StaleCursor`];
//! - **C6** an acknowledgement is durable across restart;
//! - **C7** group commit ([`Store::apply_batch`], [`GROUP_COMMIT_WINDOW`]);
//! - **C8** a bounded, ordered range scan under a prefix, between two bounds, forward or
//!   in reverse, that pages with a [`ResumeToken`] ([`Store::scan_range`], [`ScanRange`]).
//!
//! **Shared writers**: frontends that share a store take no generation. [`share`] leaves
//! the row [`GENERATION`] holding [`SHARED_WRITERS`], which no generation can be read from,
//! so an older build that takes generations is refused by the store and none is started
//! beside the sharing frontends.
//!
//! **One writer, SQLite only**: [`WriterLock`] is the lock the one writer of a SQLite state
//! file holds for its life. A Postgres store has no writer lock and no writer generation: any
//! number of processes write it at once, and each commit is correct on its own.
//!
//! With the `postgres` feature, [`postgres`] is the Postgres backend.
//!
//! **Naming**: [`named()`] gives the transactions of a caller's store calls a [`TxnName`], by
//! which the Postgres backend counts and logs how long each held its commit head.
//!
//! With the `test-support` feature (and in this crate's own unit tests) `conformance`
//! states each clause as a function generic over a `conformance::Backend` factory, and
//! `fake` is the in-memory backend, with a deliberately broken variant per clause that
//! the suite must reject. A default build has neither: a crate that tests against the
//! fake enables the feature in its `[dev-dependencies]`.

// Moved unchanged from a workspace that does not set `missing_docs`: public fields,
// variants and functions are undocumented. Remove this once they are documented.
#![allow(missing_docs)]

pub mod clock;
#[cfg(any(test, feature = "test-support"))]
pub mod conformance;
#[cfg(any(test, feature = "test-support"))]
pub mod fake;
mod named;
#[cfg(feature = "postgres")]
pub mod postgres;
#[cfg(any(test, feature = "test-support"))]
pub mod recording;
mod shared;
pub mod sqlite;
mod store;
mod types;
mod writer;

use std::time::Duration;

pub use clock::{Clock, ManualClock, StoreTime, SystemClock};
pub use named::{TxnName, named};
pub use shared::{GENERATION, SHARED_WRITERS, share};
pub use store::{Claim, Store, TxnRead};
pub use types::{
    Change, Changes, Commit, CommitStats, Cond, Conflict, Direction, Event, Notice, Op,
    ResumeToken, Revision, ScanPage, ScanRange, StoreError, Txn, Version, Versioned,
};
pub use writer::{LockHolder, LockRefused, LockState, ProbeFailed, WriterLock, WriterTarget};

/// The longest a write may wait for the group it commits with (target 5 ms).
pub const GROUP_COMMIT_WINDOW: Duration = Duration::from_millis(5);

/// The write rate the store must sustain in bursts: a burst of 300 actions a second at
/// about five durable writes each.
pub const TARGET_WRITES_PER_SECOND: u64 = 1500;
