//! The job pass's prune of the usage history in the job store's database: the `usage/ended/`
//! row, and its `usage/ended-id/` entry, that each free of a job's allocation writes there in the
//! commit that frees ([`crate::job_alloc`]), deleted once it ended more than
//! `--history-retention-days` ago (`docs/usage-store.md`, "Retention").
//!
//! The rows are written whatever the usage side's setting, with `--usage-off` too, and with
//! the usage sink in a file of its own, and `GetUsage` lists them from the job store's database
//! ([`crate::job_api::fleet::StoreHistory`]) either way. The usage sink's daily prune deletes
//! the rows of its own store, which is the job store's database only when the server runs
//! over a state store (`--store`), so it is not their deleter: this is, for every server that
//! holds the job tables. It runs in the job pass ([`crate::agents::Agents::job_pass`]), under
//! that pass's claim of its period, so one server of those sharing the database prunes in a
//! period, and it deletes at most [`HISTORY_PAGES`] pages of [`HISTORY_PAGE`] rows a pass,
//! each page one store batch: a backlog is spread over the ticks that follow, and no
//! transaction holds more than a page.

use std::num::NonZeroUsize;
use std::sync::Arc;

use js_state::{Store, StoreTime};
use js_usage::{EndedHistory, UsageError};

/// The most pages of the history one pass deletes.
pub(crate) const HISTORY_PAGES: usize = 8;

/// The most rows (each with its index entry) of one page, one store batch.
pub(crate) const HISTORY_PAGE: NonZeroUsize = NonZeroUsize::MIN.saturating_add(255);

/// Milliseconds in a day.
const MILLIS_PER_DAY: u64 = 86_400_000;

/// The usage history of the job store's database, kept for its window.
pub(crate) struct HistoryTrim {
    store: Arc<dyn Store>,
    keep_ms: u64,
}

impl HistoryTrim {
    /// The usage history of `store`, each row kept for `days` days after its end.
    pub(crate) fn new(store: Arc<dyn Store>, days: u64) -> Self {
        Self {
            store,
            keep_ms: days.saturating_mul(MILLIS_PER_DAY),
        }
    }

    /// Deletes the oldest rows that ended more than the window before `now`, the store's time,
    /// each with its index entry, a page at a time ([`EndedHistory::prune_page`]), until a page
    /// is not full or [`HISTORY_PAGES`] pages have run; how many rows it deleted. A row that
    /// ended exactly the window before `now` is kept.
    ///
    /// # Errors
    /// [`UsageError::Store`] when a page's scan or batch fails; the pages before it stay
    /// deleted.
    pub(crate) fn pass(&self, now: StoreTime) -> Result<u64, UsageError> {
        let now_ms = u64::try_from(now.as_duration().as_millis()).unwrap_or(u64::MAX);
        let history = EndedHistory::new(&*self.store);
        let mut deleted = 0;
        for _ in 0..HISTORY_PAGES {
            let page = history.prune_page(now_ms, self.keep_ms, HISTORY_PAGE)?;
            deleted += page.deleted;
            if !page.more {
                break;
            }
        }
        Ok(deleted)
    }

    /// One [`HistoryTrim::pass`] at `now`, and a line saying how many rows it deleted when
    /// it deleted some, or a warning with the store's error when it failed: the next pass
    /// deletes what this one left.
    pub(crate) fn trim(&self, now: StoreTime) {
        match self.pass(now) {
            Ok(0) => {}
            Ok(pruned) => tracing::info!(pruned, "usage history past its retention deleted"),
            Err(error) => {
                tracing::warn!(%error, "deleting usage history past its retention failed");
            }
        }
    }
}

#[cfg(test)]
#[path = "history_trim_tests.rs"]
mod tests;
