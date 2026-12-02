//! The fields a whole-host job adds to its rows (design sections 5.4 and 6.2), with the same
//! additive rules (B8) as every other field: a row that lacks one reads as its default, and one
//! at its default is not written, so a row that has none of them has the bytes it had before.
//!
//! A job row gains the count of its failed prepares ([`job_whole_tag::FAILED_PREPARES`], a
//! `u32`, written when above zero) and the hosts those prepares keep it off
//! ([`job_whole_tag::PREPARE_BARS`], a map of host to exclusion in the encoding of a mark's
//! exclusions, written when it holds any) and the host of each start a held host refused
//! ([`job_whole_tag::HELD_REFUSALS`], a list of text in order, written when it holds any) and the
//! host of each start a host refused for capacity ([`job_whole_tag::CAPACITY_REFUSALS`], a list
//! of text in order, written when it holds any) and the host of each start whose input provider
//! did not mount a source within its agent's wait ([`job_whole_tag::INPUT_REFUSALS`], a list of
//! text in order, written when it holds any; a build before it carries it unread and writes it
//! back as it was). An allocation row gains the instant the agent must
//! have reported the host ready ([`alloc_whole_tag::PREPARE_DEADLINE`], a time) and the
//! placement's own wall limit ([`alloc_whole_tag::WALL_LIMIT_SECS`], a `u64`), each written when
//! set. An allocation row also gains which history sized the job
//! ([`alloc_whole_tag::SIZED_FROM`], one byte per [`SizedFrom`]), written when set; a byte this
//! build does not know reads as none, so a later build's value never fails an older reader. It
//! gains what placement predicted of the job and its host ([`alloc_whole_tag::PREDICTION`], the
//! bytes of [`Prediction::encode`]), written when set; bytes [`Prediction::decode`] cannot read
//! are none and the row still reads.

use std::collections::BTreeMap;

use js_state::StoreTime;
use js_types::{HostId, Prediction};

use super::mark_fields::{exclusions_of, exclusions_value};
use super::{DecodeError, Fields, Writer, host_of, texts, time, time_of, u64_of};
use crate::record::{AllocationRecord, Exclusion, JobRecord, SizedFrom};

/// The tags a whole-host job adds to a job row, after the ones of `job_tag`.
pub(crate) mod job_whole_tag {
    /// How many whole-host prepares of the job failed (u32).
    pub const FAILED_PREPARES: u16 = 45;
    /// The hosts those prepares keep the job off (map of text to a kind byte and, but for a
    /// kind of 2, a time).
    pub const PREPARE_BARS: u16 = 46;
    /// The host of each start a held host refused that sent the job back to the queue, in
    /// order (list of text).
    pub const HELD_REFUSALS: u16 = 59;
    /// The host of each start a host refused for capacity that sent the job back to the queue,
    /// in order (list of text).
    pub const CAPACITY_REFUSALS: u16 = 63;
    /// The host of each start whose input provider did not mount a source within its agent's
    /// wait that sent the job back to the queue, in order (list of text).
    pub const INPUT_REFUSALS: u16 = 82;
}

/// The tags a whole-host placement adds to an allocation row, after the ones of `alloc_tag`.
pub(crate) mod alloc_whole_tag {
    /// When the agent must have reported the host ready (time).
    pub const PREPARE_DEADLINE: u16 = 14;
    /// The placement's wall limit in seconds (u64).
    pub const WALL_LIMIT_SECS: u16 = 15;
    /// Which history sized the job (u8: 1 class, 2 fallback, 3 cold, 4 over-cap).
    pub const SIZED_FROM: u16 = 16;
    /// What placement predicted of the job and its host (the bytes of `Prediction::encode`).
    pub const PREDICTION: u16 = 17;
}

/// A `u32`.
pub(super) fn u32_of(tag: u16, value: Vec<u8>) -> Result<u32, DecodeError> {
    value
        .as_slice()
        .try_into()
        .map(u32::from_be_bytes)
        .map_err(|_| DecodeError::BadLength { tag })
}

/// Writes the whole-host fields of `job` that are not at their default.
pub(super) fn put_job(row: &mut Writer, job: &JobRecord) {
    use job_whole_tag as t;
    if job.failed_prepares > 0 {
        row.put(t::FAILED_PREPARES, job.failed_prepares.to_be_bytes());
    }
    if !job.prepare_bars.is_empty() {
        row.put(t::PREPARE_BARS, exclusions_value(&job.prepare_bars));
    }
    if !job.held_refusals.is_empty() {
        let hosts: Vec<String> = job.held_refusals.iter().map(ToString::to_string).collect();
        row.put(t::HELD_REFUSALS, texts(&hosts));
    }
    if !job.capacity_refusals.is_empty() {
        let hosts: Vec<String> = job
            .capacity_refusals
            .iter()
            .map(ToString::to_string)
            .collect();
        row.put(t::CAPACITY_REFUSALS, texts(&hosts));
    }
    if !job.input_refusals.is_empty() {
        let hosts: Vec<String> = job.input_refusals.iter().map(ToString::to_string).collect();
        row.put(t::INPUT_REFUSALS, texts(&hosts));
    }
}

/// What [`take_job`] reads of a job row.
#[derive(Debug)]
pub(super) struct WholeOfJob {
    /// The failed-prepare count.
    pub failed_prepares: u32,
    /// The hosts the failed prepares and the held refusals keep the job off.
    pub prepare_bars: BTreeMap<HostId, Exclusion>,
    /// The host of each start a held host refused.
    pub held_refusals: Vec<HostId>,
    /// The host of each start a host refused for capacity.
    pub capacity_refusals: Vec<HostId>,
    /// The host of each start whose input provider did not mount a source in time.
    pub input_refusals: Vec<HostId>,
}

/// The failed-prepare count, the prepare bars, the held, the capacity and the input refusals of
/// a job row: zero and none when it has none of them.
pub(super) fn take_job(fields: &mut Fields) -> Result<WholeOfJob, DecodeError> {
    use job_whole_tag as t;
    Ok(WholeOfJob {
        failed_prepares: fields.opt(t::FAILED_PREPARES, u32_of)?.unwrap_or(0),
        prepare_bars: fields
            .opt(t::PREPARE_BARS, exclusions_of)?
            .unwrap_or_default(),
        held_refusals: fields.opt(t::HELD_REFUSALS, hosts_of)?.unwrap_or_default(),
        capacity_refusals: fields
            .opt(t::CAPACITY_REFUSALS, hosts_of)?
            .unwrap_or_default(),
        input_refusals: fields.opt(t::INPUT_REFUSALS, hosts_of)?.unwrap_or_default(),
    })
}

/// A list of hosts, each a host id: a list that does not parse, or an item that is no host id,
/// is refused with the tag.
fn hosts_of(tag: u16, value: Vec<u8>) -> Result<Vec<HostId>, DecodeError> {
    let items = super::items_of(tag, &value)?;
    items
        .into_iter()
        .map(|item| host_of(tag, item.to_vec()))
        .collect()
}

/// Writes the whole-host fields of `allocation` that are set.
pub(super) fn put_allocation(row: &mut Writer, allocation: &AllocationRecord) {
    use alloc_whole_tag as t;
    row.put_opt(t::PREPARE_DEADLINE, allocation.prepare_deadline.map(time));
    row.put_opt(
        t::WALL_LIMIT_SECS,
        allocation
            .wall_limit_secs
            .map(|secs| secs.to_be_bytes().to_vec()),
    );
    row.put_opt(
        t::SIZED_FROM,
        allocation.sized_from.map(|from| vec![sized_code(from)]),
    );
    row.put_opt(
        t::PREDICTION,
        allocation.prediction.as_ref().map(Prediction::encode),
    );
}

/// The byte of `from`.
fn sized_code(from: SizedFrom) -> u8 {
    match from {
        SizedFrom::Class => 1,
        SizedFrom::Fallback => 2,
        SizedFrom::Cold => 3,
        SizedFrom::OverCap => 4,
    }
}

/// The history a sized-from value names; a value of another length or a byte this build does
/// not know is none, never an error.
fn sized_of(_tag: u16, value: Vec<u8>) -> Result<Option<SizedFrom>, DecodeError> {
    Ok(match value.as_slice() {
        [1] => Some(SizedFrom::Class),
        [2] => Some(SizedFrom::Fallback),
        [3] => Some(SizedFrom::Cold),
        [4] => Some(SizedFrom::OverCap),
        _ => None,
    })
}

/// The prediction a value holds; bytes [`Prediction::decode`] cannot read are none, never an
/// error.
fn prediction_of(_tag: u16, value: Vec<u8>) -> Result<Option<Prediction>, DecodeError> {
    Ok(Prediction::decode(&value))
}

/// What [`take_alloc`] reads of an allocation row: its prepare deadline, its wall limit, the
/// history that sized it and what placement predicted.
pub(super) type WholeOfAllocation = (
    Option<StoreTime>,
    Option<u64>,
    Option<SizedFrom>,
    Option<Prediction>,
);

/// The prepare deadline, the wall limit, the sizing history and the prediction of an allocation
/// row: none when it has none of them.
pub(super) fn take_alloc(fields: &mut Fields) -> Result<WholeOfAllocation, DecodeError> {
    use alloc_whole_tag as t;
    Ok((
        fields.opt(t::PREPARE_DEADLINE, time_of)?,
        fields.opt(t::WALL_LIMIT_SECS, u64_of)?,
        fields.opt(t::SIZED_FROM, sized_of)?.flatten(),
        fields.opt(t::PREDICTION, prediction_of)?.flatten(),
    ))
}

#[cfg(test)]
#[path = "whole_fields_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "held_fields_tests.rs"]
mod held_tests;

#[cfg(test)]
#[path = "sizing_fields_tests.rs"]
mod sizing_tests;

#[cfg(test)]
#[path = "prediction_fields_tests.rs"]
mod prediction_tests;
