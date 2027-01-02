//! What the passes over the queued jobs did on this thread, phase by phase ([`PassWork`]): how
//! many times each phase of a pass ran and the items of work it did (class curves read, hosts
//! offered), and the time each took. The placement replay prints it as its breakdown of a pass
//! (`crates/js-cpu-replay/tests/placement`), and the tests of the pass's work hold its counts,
//! which a fixed input makes the same on every run. Only the crate's tests and the `test-support`
//! feature keep it; nothing asserts its times, which are printed only. A pass runs on the thread
//! that called it, so the work a thread took is the work of its passes.

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::time::Instant;

thread_local! {
    /// What the passes on this thread did since it was last taken.
    static WORK: RefCell<PassWork> = RefCell::new(PassWork::default());
}

/// What the passes on this thread did since the last call, left empty.
#[must_use]
pub fn take() -> PassWork {
    WORK.with(|work| std::mem::take(&mut *work.borrow_mut()))
}

/// Now, the start of a phase of a pass that [`timed`] ends: the one clock read of the pass's work,
/// which only times it and decides nothing.
pub(crate) fn started() -> Instant {
    Instant::now()
}

/// Counts one run of `phase` on this thread, and adds the time since `since` to its time.
pub(crate) fn timed(phase: &'static str, since: Instant) {
    let nanos = u64::try_from(since.elapsed().as_nanos()).unwrap_or(u64::MAX);
    WORK.with(|work| work.borrow_mut().add(phase, 1, Some(nanos)));
}

/// Adds `n` to the count of `what` on this thread.
pub(crate) fn count(what: &'static str, n: u64) {
    WORK.with(|work| work.borrow_mut().add(what, n, None));
}

/// The work of the passes on a thread since it was last taken ([`take`]).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PassWork {
    /// How many times each phase ran, or how many items of work of each kind were done.
    pub counts: BTreeMap<&'static str, u64>,
    /// The time each phase took in all, in nanoseconds: what a breakdown prints, and no test
    /// holds; a count of items has none.
    pub nanos: BTreeMap<&'static str, u64>,
}

impl PassWork {
    /// Adds `n` to the count of `what`, and `nanos`, when it is timed, to its time.
    fn add(&mut self, what: &'static str, n: u64, nanos: Option<u64>) {
        let count = self.counts.entry(what).or_default();
        *count = count.saturating_add(n);
        if let Some(nanos) = nanos {
            let total = self.nanos.entry(what).or_default();
            *total = total.saturating_add(nanos);
        }
    }
}

#[cfg(test)]
#[path = "pass_work_tests.rs"]
mod tests;
