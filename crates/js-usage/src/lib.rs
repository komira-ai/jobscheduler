//! Measured usage: what nodes and leases used, minute by minute, kept for admission to
//! learn from.
//!
//! A node reports a reading of its actions cgroup (`js_types::sched::usage::NodeLoad`) on its heartbeat (the server turns the
//! wire form into this crate's own plain input types, so this crate depends on no wire
//! crate). This crate turns readings into minute series, stores them through
//! [`js_state::Store`], prunes them, and fits a per-action cost curve from the runs of each action key.
//!
//! Every public item is documented (the workspace lint fails the build otherwise). The
//! state machines are pure: they take time as an argument, read no clock and use ordered
//! collections only. The crate is not held to the pure layer's lints because it
//! persists, but it keeps to the same conventions.
//!
//! # Profiles
//!
//! [`ProfileStore`] keeps, per action key ([`ProfileKey`]), a ring of the last
//! [`RING_RUNS`] runs that ended on their own, one state-store row per key, bounded in
//! bytes by evicting the least recently used key. [`fit()`] turns a ring into the curve
//! admission charges: per minute since the lease's start, the P90 of the cores and the
//! maximum of the working set over the runs, widened by [`DILATE_MINUTES`] minutes each
//! way; a key with fewer than [`MIN_RUNS_FOR_CURVE`] runs has none. [`ProfileCurves`]
//! holds the fitted curves in memory and is a `js_types::sched::usage::CurveSource`, so a
//! key that is cold, idle for over [`STALE_DAYS`] days or unnamed is charged flat.
//!
//! The fit lives here and not in `js-sizing` because that crate is pure and has no
//! dependencies; its P90 is the same nearest-rank definition, so a flat and a curve charge
//! agree. Values are raw: the memory margin and rounding are admission's.
//!
//! # The hub
//!
//! [`UsageHub`] is what a server keeps between heartbeats to feed a [`UsageSink`]: it files
//! the lease minutes of each host's beats, waits out a clean run's last minute, hands the
//! run to the sink under the key a [`KeySource`] named, and schedules the sink's flush and
//! prune. Its inputs are plain values ([`Beat`]); any server, whatever its wire form and
//! registry, adapts its heartbeat to them.
//!
//! # Tail counters
//!
//! [`TailSink`] is where the registry keeps the counters of the tail rule beyond its own
//! memory, and [`StoreTailSink`] keeps them in a state store under [`TAIL_PREFIX`], one
//! row per counter, each change added to what is stored. The server gives the registry
//! one over its usage store, so every counter is durable once written and survives a
//! restart; a server with no usage store (usage off, or no agent registration) gives none
//! and its counters are in memory only, starting at zero. The rows are additive: the
//! server never resets them.
//!
//! # Allocation history
//!
//! [`EndedHistory`] keeps one row per ended allocation ([`EndedRow`]) under
//! [`ENDED_PREFIX`], in time order, for the history retention window. An [`AllocationLog`]
//! takes each row from whatever ended the allocation without blocking it; the hub is the log
//! a server runs, and writes the rows through the sink.
//!
//! # The x2 export
//!
//! [`x2_export()`] writes the runs of the ended-allocation history and the node minutes of
//! their hosts as the two text files the x2 replay of `js-sched` reads (its
//! `examples/sim_x2.rs`); `examples/x2_export.rs` here runs it over a copy of a store file.
//!
//! # Time
//!
//! Three bases never mix: a node's monotonic microseconds (windows and lease minutes,
//! never compared across nodes), wall minutes since the Unix epoch (the rows of a node
//! series; the caller supplies them), and the store's own clock (expiry, not used here).

pub mod error;
pub mod input;
pub mod minute;
pub mod prune;
pub mod recorder;
pub mod store;

pub use error::{CodecError, MinuteTooLarge, UsageError};
pub use input::{ClockIn, LoadIn, MinuteIn, TAIL_MINUTE};
pub use minute::NodeMinute;
pub use prune::{NODE_RETENTION_MINUTES, PruneStats};
pub use recorder::{Counters, DropReason, Limits, Observed, Recorder};
pub use store::{NodeBuffer, NodeSeries};

mod codec;
mod convert;
mod curves;
mod fit;
mod history;
mod hub;
mod key;
mod profile_store;
mod ring;
mod sink;
mod tail;
#[cfg(test)]
mod testkit;
mod x2_export;

pub use codec::{ROW_VERSION, RowError};
pub use curves::{KeyMap, ProfileCurves, STALE_DAYS};
pub use fit::{DILATE_MINUTES, Fit, MIN_RUNS_FOR_CURVE, fit, p90};
pub use history::{
    AllocationId, AllocationLog, BadAllocationId, Booked, DrainOutcome, ENDED_ID_PREFIX,
    ENDED_PREFIX, ENDED_ROW_VERSION, EndedHistory, EndedKey, EndedPage, EndedQuery, EndedRead,
    EndedReason, EndedRow, EndedRowError, JobOutcome, MAX_ALLOCATION_ID_LEN, NoLog, OutcomeReason,
    OutcomeState, Pruned, Used, ended_id_key, ended_key, ended_writes,
};
pub use hub::{
    AcceptedResult, Beat, BeatLoad, DroppedReadings, FLUSH_EVERY_MINUTES, Finish, Flushed,
    GRACE_BEATS, HistoryWritten, MAX_PENDING_ENDED, MAX_TRACKS, TRACK_IDLE_MINUTES, Ticked,
    UsageCounters, UsageHub,
};
pub use key::{BadKey, MAX_KEY_LEN, ProfileKey};
pub use profile_store::{KEY_PREFIX, KeyProfile, ProfileError, ProfileStore};
pub use ring::{Admitted, BUCKETS, Bucket, RING_RUNS, Ring, Run, RunMinute, RunSeries};
pub use sink::{
    KeySource, NoKeys, NoUsage, Observation, RunEnd, SinkCounters, UsageFault, UsageSink, drop_name,
};
pub use tail::{
    NoTail, StoreTailSink, TAIL_BUCKETS, TAIL_PREFIX, TAIL_ROW_VERSION, TAIL_WRITE_TRIES,
    TailDelta, TailFlush, TailRowError, TailSink, TailSinkCounters, TailSinkError, TailTotals,
};
pub use x2_export::{
    X2_KEY_PROFILE_FILE, X2_NODE_MINUTE_FILE, X2_PLATFORM, X2Counts, X2Export, X2ExportArgs,
    X2Skipped, X2WriteError, parse_x2_export_args, write_x2_export, x2_export,
};

/// Wall minutes in an hour: the unit a node series is stored in (one row per hour).
pub const MINUTES_PER_HOUR: u64 = 60;

/// The hour since the epoch that wall minute `minute` falls in.
#[must_use]
pub fn hour_of(minute: u64) -> u64 {
    minute / MINUTES_PER_HOUR
}

/// How many hour rows the wall minutes `from..=to` touch; 0 when `to` is before `from`.
#[must_use]
pub fn hours_spanned(from: u64, to: u64) -> u64 {
    if to < from {
        0
    } else {
        hour_of(to) - hour_of(from) + 1
    }
}

#[cfg(test)]
mod tests {
    use super::{hour_of, hours_spanned};

    // Catches an hour boundary off by one: minute 59 is hour 0, minute 60 is hour 1.
    #[test]
    fn an_hour_ends_at_its_sixtieth_minute() {
        assert_eq!(hour_of(0), 0);
        assert_eq!(hour_of(59), 0);
        assert_eq!(hour_of(60), 1);
        assert_eq!(hour_of(u64::MAX), u64::MAX / 60);
    }

    // Catches a span that counts the minutes and not the hours, and one that underflows
    // when the range is reversed.
    #[test]
    fn a_range_counts_the_hours_it_touches() {
        assert_eq!(hours_spanned(59, 60), 2);
        assert_eq!(hours_spanned(60, 119), 1);
        assert_eq!(hours_spanned(5, 5), 1);
        assert_eq!(hours_spanned(6, 5), 0);
    }
}
