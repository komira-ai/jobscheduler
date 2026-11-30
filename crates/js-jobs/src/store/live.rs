//! The list of the jobs that have not ended ([`JobStore::list_live_jobs`]), read through the
//! active space and the space of rows this build cannot read, so its cost grows with the live
//! jobs, not with the ended ones the table keeps until their retention ends.

use std::num::NonZeroUsize;

use js_state::{ResumeToken, Store};

use super::index::Span;
use super::{JobPage, JobStore, MAX_PAGE, same_key};
use crate::codec::{DecodeError, decode_job};
use crate::error::JobStoreError;
use crate::ids::IdSource;
use crate::keys;

/// Where a read of an index space begins for a list that resumes after the job table's key
/// `after`: the entries of the jobs whose rows sort after it. The entries of a space sort as
/// the ids do, and so as the rows' keys do.
#[derive(Debug, PartialEq, Eq)]
enum Place {
    /// From the space's first entry: no key, or a key before every row of the table.
    Start,
    /// After the space's entry of the job `after` names.
    After(String),
    /// Nowhere: a key past every row of the table.
    End,
}

impl Place {
    /// The place in the spaces of a list that resumes after the job table's key `after`.
    fn of(after: Option<&ResumeToken>) -> Place {
        let Some(token) = after else {
            return Place::Start;
        };
        match token.key().strip_prefix(keys::JOB) {
            Some(id) => Place::After(id.to_owned()),
            None if token.key() < keys::JOB => Place::Start,
            None => Place::End,
        }
    }
}

impl<S: Store, I: IdSource> JobStore<S, I> {
    /// A page of the jobs that have not ended (queued, placed, starting or running), in id
    /// order, at most `limit` (and at most [`MAX_PAGE`]), from the start or after `after`, a key
    /// of the job table as the pages of [`JobStore::list_jobs`] and of this call name: a token
    /// of either resumes the other. It reads a page of `limit` entries of the active space and
    /// of the space of job rows this build cannot read, from where `after` falls in them, and
    /// the rows of the first `limit` of those entries in id order, in batched reads by key. Each
    /// row is judged, not its entry: a row gone since is passed over, one that has ended since
    /// is left out, and one a later build wrote is left out, logged and named in
    /// [`JobPage::skipped`], as [`JobStore::list_jobs`] does. So a page can hold fewer jobs
    /// than the limit, or none, and still have a next page; it resumes after the last entry it
    /// took. The ended rows of the table are never read.
    ///
    /// # Errors
    /// [`JobStoreError::Corrupt`] when a row does not parse; [`JobStoreError::Store`].
    pub fn list_live_jobs(
        &self,
        after: Option<&ResumeToken>,
        limit: NonZeroUsize,
    ) -> Result<JobPage, JobStoreError> {
        let limit = limit.min(MAX_PAGE);
        let from = Place::of(after);
        let mut rows = Vec::new();
        let mut more = false;
        for space in [keys::ACTIVE, keys::UNREAD_JOB] {
            let resume = match &from {
                Place::Start => None,
                Place::After(id) => Some(ResumeToken::after(format!("{space}{id}"))),
                Place::End => break,
            };
            let (entries, next) = self.entry_page(&Span::all(space), resume.as_ref(), limit)?;
            more |= next.is_some();
            rows.extend(entries.iter().filter_map(|entry| keys::indexed_row(entry)));
        }
        rows.sort();
        rows.dedup();
        more |= rows.len() > limit.get();
        rows.truncate(limit.get());
        let resume = rows.last().filter(|_| more).map(ResumeToken::after);
        let mut jobs = Vec::new();
        let mut skipped = Vec::new();
        for (key, row) in self.rows_at(&rows)? {
            match decode_job(&row.value).and_then(|job| same_key(&key, keys::job(&job.id), job)) {
                Ok(job) => jobs.extend((!job.state.is_ended()).then_some(job)),
                Err(DecodeError::Newer) => {
                    tracing::warn!(%key, "a job row a later build wrote is left out of the list");
                    skipped.push(key);
                }
                Err(why) => return Err(JobStoreError::Corrupt { key, why }),
            }
        }
        Ok(JobPage {
            jobs,
            skipped,
            resume,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn token(key: &str) -> ResumeToken {
        ResumeToken::after(key)
    }

    /// Asserts where a list resumes in the index spaces for each kind of key: none and a key
    /// before the table from the first entry, a row's key after that row's entry (the bare
    /// prefix after no id), and a key past the table nowhere. Catches a key outside the table
    /// read as a row's, which would list jobs before the token or none after it.
    #[test]
    fn a_token_falls_in_the_spaces_where_it_falls_in_the_table() {
        assert_eq!(Place::of(None), Place::Start);
        assert_eq!(Place::of(Some(&token("alloc/a"))), Place::Start);
        assert_eq!(Place::of(Some(&token("job"))), Place::Start);
        assert_eq!(
            Place::of(Some(&token("job/a-1"))),
            Place::After("a-1".to_owned())
        );
        assert_eq!(Place::of(Some(&token("job/"))), Place::After(String::new()));
        assert_eq!(Place::of(Some(&token("job0"))), Place::End);
        assert_eq!(Place::of(Some(&token("node/a"))), Place::End);
    }
}
