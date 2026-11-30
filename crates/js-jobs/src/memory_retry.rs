//! Whether a job the kernel killed at its own memory limit runs again with more memory, and how
//! much more (`docs/design/job-retry-and-completion-callback.md`, section 3.3, and
//! `docs/design/memory-over-time.md`, build step 1d).
//!
//! The job service sizes the memory of a job that names none from the history of its class. An
//! attempt killed at its own limit (`ResultReason::Memory`) was booked too little: the service
//! runs the job again at once, whatever its retry policy and outside its `max_attempts`, and the
//! next attempt books at least [`after_kill`] of the one killed ([`JobRecord::retry_memory_bytes`],
//! which [`crate::JobStore::retry_for_memory`] keeps on the job). The rule has no setting:
//!
//! - **What it was killed at.** The most memory the attempt held ([`crate::Output::most_memory_bytes`])
//!   is where the kernel stopped it, not what it needed: it wanted more. The next attempt books
//!   twice the larger of that and its booking. Doubling is the step whose ladder wastes least in
//!   the worst case: a job whose need lies anywhere above its booking is placed, over the ladder,
//!   at most four times the memory-time of a run booked at its need from the start, and every
//!   other constant factor `r` does worse (`r * r / (r - 1)`, least at 2). It is also the rule by
//!   which a kill raises its class's floor (`js_sizing::kill_floor`), so a job and its class step
//!   up alike.
//! - **What the hosts have.** The placement books at most the memory of the largest host
//!   (`js_sched_placer::sizes`), so a step past it books all of that host.
//! - **The bound.** A retry follows only when the attempt held at least its booking when it was
//!   killed (a job killed below its booking hit a limit of its own, which no booking moves) and
//!   was booked at least what the kill before it asked for (else no host could book more). Each
//!   retry therefore books at least twice the one before, and none books more than the largest
//!   host: a job's retries for memory number at most one more than the doublings from its first
//!   booking to that host's memory (from 1 GiB, the least a class books, to 256 GiB: 9). This
//!   crate does not know the hosts, so the booking that reaches the largest host runs once more
//!   at the same size (its step past the host books all of it again), and that attempt, booked
//!   less than its kill asked for, ends the job `Failed` with the reason `Memory`
//!   ([`MemoryEnd`]).
//!
//! A job that names its memory, or books the whole host, is booked as its client asked: the
//! service changes no booking a client gave, and such a job ends at its first kill, as before.

use crate::record::{Booked, JobRecord, Needs};

/// The least memory the attempt after one killed at its own limit books: twice the larger of
/// what the killed attempt booked (`booked`) and the most it held (`held`, when its host
/// reported it), saturating (the module docs).
#[must_use]
pub fn after_kill(booked: u64, held: Option<u64>) -> u64 {
    booked.max(held.unwrap_or(0)).saturating_mul(2)
}

/// What follows an attempt of a job that the kernel killed at its own memory limit
/// ([`memory_retry`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MemoryRetry {
    /// Another attempt, which books at least `at_least` bytes.
    Retry {
        /// What the killed attempt booked, in bytes.
        booked: u64,
        /// The least the next attempt books, in bytes ([`after_kill`]).
        at_least: u64,
    },
    /// The job ends as it is: failed, with the reason `Memory`.
    End(MemoryEnd),
}

/// Why a job the kernel killed at its own memory limit ends rather than runs again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MemoryEnd {
    /// The job names its memory, or books the whole host: its client sized it, and the service
    /// changes no booking a client gave.
    Named,
    /// The attempt booked no memory (no host was known when it was placed), and its host reported
    /// none held: there is nothing to step up from.
    Unbooked,
    /// The attempt held less than its booking when it was killed: a limit of the job's own
    /// stopped it, which no booking moves.
    BelowBooking {
        /// What the attempt booked, in bytes.
        booked: u64,
        /// The most it held, in bytes.
        held: u64,
    },
    /// The attempt was booked less than the kill before it asked for: no host has that much
    /// memory to book, so the attempt booked all the largest host has, and was killed there.
    NoLargerHost {
        /// What the attempt booked, in bytes.
        booked: u64,
        /// What the kill before it asked for, in bytes.
        asked: u64,
    },
}

/// What follows the attempt of `job`, booked as `booked`, that the kernel killed at its own memory
/// limit holding at most `held` bytes (when its host reported it): the module docs' rule. The
/// gates every retry has (the job is placed, starting or running, and no cancel was asked for)
/// are the caller's.
#[must_use]
pub fn memory_retry(job: &JobRecord, booked: Booked, held: Option<u64>) -> MemoryRetry {
    let named = match &job.spec.needs {
        Needs::Shape(resources) => resources.memory_bytes() != 0,
        Needs::WholeHost => true,
    };
    let memory = match booked {
        Booked::Shape { memory_bytes, .. } if !named => memory_bytes,
        _ => return MemoryRetry::End(MemoryEnd::Named),
    };
    if let Some(held) = held.filter(|held| *held < memory) {
        return MemoryRetry::End(MemoryEnd::BelowBooking {
            booked: memory,
            held,
        });
    }
    if let Some(asked) = job.retry_memory_bytes.filter(|asked| memory < *asked) {
        return MemoryRetry::End(MemoryEnd::NoLargerHost {
            booked: memory,
            asked,
        });
    }
    let at_least = after_kill(memory, held);
    if at_least <= memory {
        // Nothing booked and nothing held, or a booking no step can pass.
        return MemoryRetry::End(match memory {
            0 => MemoryEnd::Unbooked,
            _ => MemoryEnd::NoLargerHost {
                booked: memory,
                asked: at_least,
            },
        });
    }
    MemoryRetry::Retry {
        booked: memory,
        at_least,
    }
}

/// What follows an attempt of a job that the kernel ended for its host's memory
/// ([`host_memory_retry`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostMemoryRetry {
    /// Another attempt, at once and on another host, which books at least `at_least` bytes
    /// ([`crate::JobStore::retry_for_host_memory`]); `None`: the booking its client gave, or none
    /// to step up from ([`crate::JobStore::retry_txn`]).
    Retry {
        /// The least the next attempt books, in bytes.
        at_least: Option<u64>,
    },
    /// The job ends failed with the reason `Memory`: the attempt alone held at least all it could
    /// be booked, so the job's own memory filled the host, and no host books it more
    /// ([`MemoryEnd::Named`] or [`MemoryEnd::NoLargerHost`]).
    End(MemoryEnd),
}

/// What follows the attempt of `job`, booked as `booked`, that the kernel ended for its host's
/// memory holding at most `held` bytes (when its host reported it)
/// (`docs/design/memory-over-time.md`, build step 1a). The kill was the host's, so the job is run
/// again whatever its retry policy and however often its attempts were ended so, and the attempt
/// never ends it for its host's memory once the caller's gates let it run again:
///
/// - **A job whose memory the service sizes** books at least [`after_kill`] of the attempt's
///   booking and what it held next time, and never less than an earlier retry asked for. The host
///   it was ended on had less room than its booking said; a larger booking needs more room where
///   it goes next. The placement holds that at the largest host's bookable memory
///   (`js_sched_placer::sizes`), as for a kill at the job's own limit.
/// - **A job that names its memory or books the whole host** runs again as its client asked.
///
/// The one end: an attempt that held at least all it was booked when its booking could not grow
/// (its client named it, [`MemoryEnd::Named`], or it was booked less than an earlier retry asked
/// for, which only the largest host's memory holds back, [`MemoryEnd::NoLargerHost`]). The job's
/// own memory then filled a host on which nothing else was booked past its share, and every next
/// attempt would do the same: the job ends failed for memory, as a kill at its own limit with no
/// larger host does. An attempt that held less than its booking (or whose host reported nothing
/// held) was another's victim and always runs again. The gates every retry has (the job is
/// placed, starting or running, and no cancel was asked for) are the caller's.
#[must_use]
pub fn host_memory_retry(job: &JobRecord, booked: Booked, held: Option<u64>) -> HostMemoryRetry {
    let named = match &job.spec.needs {
        Needs::Shape(resources) => resources.memory_bytes() != 0,
        Needs::WholeHost => true,
    };
    let Booked::Shape { memory_bytes, .. } = booked else {
        return HostMemoryRetry::Retry { at_least: None };
    };
    let filled = held.is_some_and(|held| held >= memory_bytes) & (memory_bytes != 0);
    if named {
        return match filled {
            true => HostMemoryRetry::End(MemoryEnd::Named),
            false => HostMemoryRetry::Retry { at_least: None },
        };
    }
    let asked = job.retry_memory_bytes.unwrap_or(0);
    if filled & (memory_bytes < asked) {
        return HostMemoryRetry::End(MemoryEnd::NoLargerHost {
            booked: memory_bytes,
            asked,
        });
    }
    let at_least = after_kill(memory_bytes, held).max(asked);
    HostMemoryRetry::Retry {
        at_least: (at_least != 0).then_some(at_least),
    }
}

#[cfg(test)]
#[path = "memory_retry_tests.rs"]
mod tests;
