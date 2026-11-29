//! Where a job entered the queue ([`crate::JobRecord::queue_from`] and
//! [`crate::JobRecord::queue_lead_secs`]): tag 78 of a job row, the time the queue orders it by
//! as any time of a row is written, and tag 79, its queue lead in whole seconds as a big-endian
//! `u32`; and tag 80, present (with an empty value) when a rerun has taken the job's place
//! ([`crate::JobRecord::rerun_taken`]).
//!
//! Each tag is written only for a job that has one (a time earlier than its submit, a lead above
//! 0, a place taken), so the row of every other job is the bytes a build before the tags wrote,
//! and a row without them reads as queued from its submit with no lead and its place not taken.
//! A build before the tags keeps them as fields it does not know and writes them back unchanged;
//! it orders the job by its submit, as it ordered every job.
//!
//! **Additive (B8).** A value this build does not read (a time that is not twelve bytes or whose
//! nanoseconds are a second or more, a lead that is not four bytes, a taken mark that is not
//! empty) is neither an error nor dropped: the job reads without it, and the field stays among
//! the fields the record carries, so the next write of the row keeps it for the build that wrote
//! it. A time or a lead read as none only leaves the job at its submit, so it hides nothing and
//! refuses nothing; a taken mark read as none lets the job hand its place over once more, as a
//! build before the tag does.

use js_state::StoreTime;

use super::{Fields, Writer, time, time_of};
use crate::record::JobRecord;

/// The tags this field adds to a job row.
pub(crate) mod job_queue_place_tag {
    /// The time the queue orders the job by, when earlier than its submit (a time).
    pub const QUEUE_FROM: u16 = 78;
    /// The job's queue lead in whole seconds, when above 0 (a big-endian `u32`).
    pub const QUEUE_LEAD: u16 = 79;
    /// Present, with an empty value, when a rerun has taken the job's place.
    pub const RERUN_TAKEN: u16 = 80;
}

use job_queue_place_tag::{QUEUE_FROM, QUEUE_LEAD, RERUN_TAKEN};

/// Puts where `job` entered the queue in `row`: its queue time when it has one, its lead when
/// above 0, and the taken mark when a rerun has taken its place.
pub(super) fn put_job(row: &mut Writer, job: &JobRecord) {
    row.put_opt(QUEUE_FROM, job.queue_from.map(time));
    let lead_secs = job.queue_lead_secs;
    row.put_opt(
        QUEUE_LEAD,
        (lead_secs > 0).then(|| lead_secs.to_be_bytes().to_vec()),
    );
    row.put_opt(RERUN_TAKEN, job.rerun_taken.then(Vec::new));
}

/// Where the job of `fields` entered the queue (its queue time, its lead, whether its place was
/// taken): each value the row holds that this build reads is taken from the fields; any other
/// value is left among them to be carried.
pub(super) fn take_job(fields: &mut Fields) -> (Option<StoreTime>, u32, bool) {
    let from = fields
        .0
        .get(&QUEUE_FROM)
        .and_then(|value| time_of(QUEUE_FROM, value.clone()).ok());
    if from.is_some() {
        fields.0.remove(&QUEUE_FROM);
    }
    let lead = fields
        .0
        .get(&QUEUE_LEAD)
        .and_then(|value| <[u8; 4]>::try_from(value.as_slice()).ok())
        .map(u32::from_be_bytes);
    if lead.is_some() {
        fields.0.remove(&QUEUE_LEAD);
    }
    let taken = fields.0.get(&RERUN_TAKEN).is_some_and(Vec::is_empty);
    if taken {
        fields.0.remove(&RERUN_TAKEN);
    }
    (from, lead.unwrap_or(0), taken)
}

#[cfg(test)]
#[path = "queue_place_fields_tests.rs"]
mod tests;
