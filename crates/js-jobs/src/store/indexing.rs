//! The open's index work and the tick's pass over the whole tables, which together keep a
//! server's start from reading the history the windows keep.
//!
//! An open ([`JobStore::new`]) reads the store's `meta/jobs/indexes` row and runs the backfill
//! of the live spaces (`JobStore::backfill_live`): the entries and rows of live jobs and
//! allocations, and no others. When the row names this build's index layout
//! ([`keys::index_layout`]), that is all there is to do: every write of a job store of that
//! layout keeps the indexes it reads. When it does not (a store an earlier build kept, or one
//! a build of another layout opened last), the full backfill and the digest of the files'
//! contents an ended row of an old build may still hold are left to the tick: [`PASS_PAGES`]
//! pages of [`SWEEP_BATCH`] rows a tick, over the job table, then the allocation table, then
//! the index spaces, each page committed in transactions of its own rows, and the layout row
//! written once the last page is done. The first job store to open a store writes the row
//! beside the schema row when the store holds no job, allocation or index row: there is
//! nothing to pass over.
//!
//! The pass's place is kept in memory: a server that restarts before it ends starts it again
//! from the start, which reads again what was read and writes nothing that is already right.

use std::num::NonZeroUsize;

use js_state::{Cond, ResumeToken, ScanRange, Store, Txn, Versioned};

use super::JobStore;
use crate::codec::encode_job;
use crate::error::JobStoreError;
use crate::ids::IdSource;
use crate::keys;
use crate::result::{SWEEP_BATCH, digested_at_boot};

/// The most pages of the pass over the tables one tick reads.
pub(crate) const PASS_PAGES: usize = 4;

/// Where the pass over the tables stands.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) enum Pass {
    /// Nothing to do: the layout row names this build's layout, or this server's pass ended.
    #[default]
    Done,
    /// Under way: the next page is of `stage`, from its start or past `resume`.
    Running {
        /// The table, or the index spaces, the next page reads.
        stage: Stage,
        /// Past which key the next page starts.
        resume: Option<ResumeToken>,
    },
}

/// What a page of the pass reads, in the order the pass reads them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Stage {
    /// The job table: entries put where a row lacks them, files' contents digested.
    Jobs,
    /// The allocation table: entries put where a row lacks them.
    Allocations,
    /// The index spaces: entries no row calls for deleted.
    Entries,
}

impl Stage {
    /// The prefix this stage reads.
    fn prefix(self) -> &'static str {
        match self {
            Stage::Jobs => keys::JOB,
            Stage::Allocations => keys::ALLOCATION,
            Stage::Entries => keys::INDEX,
        }
    }

    /// The pass from the start of this stage.
    fn start(self) -> Pass {
        Pass::Running {
            stage: self,
            resume: None,
        }
    }

    /// The pass after the last page of this stage.
    fn after(self) -> Pass {
        match self {
            Stage::Jobs => Stage::Allocations.start(),
            Stage::Allocations => Stage::Entries.start(),
            Stage::Entries => Pass::Done,
        }
    }

    /// The scan of this stage's page: from its start, or past `resume`.
    fn page(self, resume: Option<&ResumeToken>) -> ScanRange<'_> {
        let scan = ScanRange::new(self.prefix(), SWEEP_BATCH);
        match resume {
            Some(token) => scan.resume(token),
            None => scan,
        }
    }

    /// The pass after a page of this stage that ended at `resume` (`None`: the stage's last).
    fn after_page(self, resume: Option<ResumeToken>) -> Pass {
        match resume {
            Some(token) => Pass::Running {
                stage: self,
                resume: Some(token),
            },
            None => self.after(),
        }
    }
}

/// Where the tick's pass starts on a store whose layout row is `marked`: done when the row
/// holds this build's layout, else at the start of the job table.
fn pass_for(marked: Option<&Versioned>) -> Pass {
    if marked.is_some_and(|row| row.value == keys::index_layout().as_bytes()) {
        Pass::Done
    } else {
        Stage::Jobs.start()
    }
}

/// The commit of the first job store to open `store` (one with no schema row): the schema row
/// at `schema` on its absence, and, when the store has no job, allocation or index row to pass
/// over (one key of each is read), this build's layout row beside it.
pub(super) fn first_open(store: &dyn Store, schema: u32) -> Result<Txn, JobStoreError> {
    let mark = Txn::new().put(keys::SCHEMA, schema.to_be_bytes().to_vec(), Cond::Absent);
    for prefix in [keys::JOB, keys::ALLOCATION, keys::INDEX] {
        let page = store.scan_range(ScanRange::new(prefix, NonZeroUsize::MIN))?;
        if !page.rows.is_empty() {
            return Ok(mark);
        }
    }
    Ok(mark.put(keys::INDEXED, keys::index_layout().into_bytes(), Cond::Any))
}

impl<S: Store, I: IdSource> JobStore<S, I> {
    /// The open's index work (module docs): the backfill of the live spaces, and where the
    /// tick's pass over the tables starts.
    pub(super) fn open_indexes(&self) -> Result<(), JobStoreError> {
        let pass = pass_for(self.store.get(keys::INDEXED)?.as_ref());
        self.backfill_live()?;
        self.sweeps().pass = pass;
        Ok(())
    }

    /// The tick's share of the pass over the tables: up to [`PASS_PAGES`] pages, its place
    /// kept after each, and the layout row written when the last page is done.
    pub(super) fn index_pass(&self) -> Result<(), JobStoreError> {
        let mut pass = self.sweeps().pass.clone();
        for _ in 0..PASS_PAGES {
            let Pass::Running { stage, resume } = pass else {
                break;
            };
            pass = self.pass_page(stage, resume.as_ref())?;
            self.sweeps().pass.clone_from(&pass);
        }
        Ok(())
    }

    /// One page of `stage` from its start or past `resume`, its rows mended and committed, and
    /// where the pass goes on from.
    fn pass_page(&self, stage: Stage, resume: Option<&ResumeToken>) -> Result<Pass, JobStoreError> {
        let page = self.store.scan_range(stage.page(resume))?;
        match stage {
            Stage::Jobs => {
                self.digest_rows(&page.rows)?;
                self.mend_rows(&page.rows)?;
            }
            Stage::Allocations => self.mend_rows(&page.rows)?,
            Stage::Entries => self.mend_entries(page.rows.into_iter().map(|(k, _)| k).collect())?,
        }
        let next = stage.after_page(page.resume);
        if next == Pass::Done {
            let mark = Txn::new().put(keys::INDEXED, keys::index_layout().into_bytes(), Cond::Any);
            // An unconditional put has no precondition to lose.
            let _ = self.write(mark)?;
        }
        Ok(next)
    }

    /// Replaces by their digests the files' contents each ended job of `rows` still holds
    /// ([`digest_puts`]), each row in a transaction of its own.
    fn digest_rows(&self, rows: &[(String, Versioned)]) -> Result<(), JobStoreError> {
        let txns = digest_puts(rows)?;
        self.write_each(txns)?;
        Ok(())
    }
}

/// The puts that replace by their digests the files' contents each ended job of `rows` still
/// holds (a row an old build ended), each at the version read: a row another writer changed
/// in between is left to that writer, which writes no contents of an ended job. A row this
/// build cannot read is left as it is. Not generic over the store, so each of its arms is one
/// piece of code whichever store the job store runs over.
fn digest_puts(rows: &[(String, Versioned)]) -> Result<Vec<Txn>, JobStoreError> {
    let mut txns = Vec::new();
    for (key, row) in rows {
        let Ok(job) = super::job_at(key, &row.value) else {
            continue;
        };
        if let Some(digested) = digested_at_boot(&job) {
            let put = Txn::new().put(
                key.as_str(),
                encode_job(&digested)?,
                Cond::Version(row.version),
            );
            txns.push(put);
        }
    }
    Ok(txns)
}
