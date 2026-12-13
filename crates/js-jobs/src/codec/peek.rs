//! A look at a job row's labels (tag 20, `job_tag::LABELS`) and client (tag 42,
//! `job_tag::CLIENT`) before the row is decoded, borrowed from the row: a listing passes over
//! the rows its filter rules out by these two fields and decodes only the rest
//! ([`crate::JobStore::list_live_jobs`]).
//!
//! The look walks the row's fields as [`super::decode_job`] does (a format byte, then each tag,
//! length and value) and copies no value. It reads a row only when the format byte is one of a
//! job row's, no field runs past the row and nothing follows the last one, the label and client
//! tags each appear at most once, and the label map's items pair up. It does not check the other
//! tags for repeats, which decoding refuses: such a row is read, and a filter that rules it out
//! passes over it undecoded ([`crate::JobStore::list_live_jobs`]).
//! Anything else (an empty row, a later build's format byte, a field cut short, a label or
//! client tag written twice, a label map of an odd number of items) is no look at all, so a
//! listing decodes the row and answers it as decoding does. A row without the label tag has no
//! labels, and one without the client tag has no client, as decoding reads them.

use super::{FORMAT, Pairs, job_tag, pairs_of, rootfs_fields};

/// The labels and client a job row holds, borrowed from it: each label's key and value, and the
/// client's name, as bytes.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Peek<'a> {
    labels: Pairs<'a>,
    client: Option<&'a [u8]>,
}

impl Peek<'_> {
    /// The value of the label `key`; `None` when the row has no such label.
    pub(crate) fn label(&self, key: &str) -> Option<&[u8]> {
        self.labels
            .iter()
            .find(|(k, _)| *k == key.as_bytes())
            .map(|(_, value)| *value)
    }

    /// The name of the client that submitted the job; `None` for a job recorded with none.
    pub(crate) fn client(&self) -> Option<&[u8]> {
        self.client
    }
}

/// The labels and client of the job row `row`, or `None` when its framing does not parse as a
/// job row's (the module docs).
pub(crate) fn peek_job(row: &[u8]) -> Option<Peek<'_>> {
    let (&format, mut rest) = row.split_first()?;
    if !(FORMAT..=rootfs_fields::FORMAT_NO_IMAGE).contains(&format) {
        return None;
    }
    let mut labels = None;
    let mut client = None;
    while let Some((tag, after)) = rest.split_first_chunk::<2>() {
        let (len, after) = after.split_first_chunk::<4>()?;
        let (value, after) = after.split_at_checked(u32::from_be_bytes(*len) as usize)?;
        let slot = match u16::from_be_bytes(*tag) {
            job_tag::LABELS => &mut labels,
            job_tag::CLIENT => &mut client,
            _ => {
                rest = after;
                continue;
            }
        };
        if slot.replace(value).is_some() {
            return None;
        }
        rest = after;
    }
    if !rest.is_empty() {
        return None;
    }
    let labels = match labels {
        Some(value) => pairs_of(job_tag::LABELS, value).ok()?,
        None => Pairs::new(),
    };
    Some(Peek { labels, client })
}

#[cfg(test)]
thread_local! {
    /// How many job rows this thread has decoded ([`super::decode_job`]): what a test of a
    /// listing counts to tell the rows it decoded from those it passed over.
    pub(crate) static DECODES: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// How many job rows this thread has decoded so far.
#[cfg(test)]
pub(crate) fn decodes() -> usize {
    DECODES.with(std::cell::Cell::get)
}

#[cfg(test)]
#[path = "peek_tests.rs"]
mod tests;
