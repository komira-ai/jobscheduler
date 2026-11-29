//! The least memory a job's later attempts book after a kill at its own memory limit
//! ([`crate::JobRecord::retry_memory_bytes`]): tag 77 of a job row, the bytes as a big-endian
//! `u64`.
//!
//! The tag is written only for a job a kill at its own limit sent back to the queue, so the row
//! of every other job is the bytes a build before the tag wrote, and a row without it reads with
//! no such memory. A build before the tag keeps it as a field it does not know and writes it
//! back unchanged; it sizes the job from its class alone, which the kill also raised.
//!
//! **Additive (B8).** A value that is not eight bytes is neither an error nor dropped: the job
//! reads with no such memory, and the field stays among the fields the record carries, so the
//! next write of the row keeps it for the build that wrote it. The memory only raises a booking,
//! so reading none hides nothing and refuses nothing.

use super::{Fields, Writer};

/// The tag this field adds to a job row.
pub(crate) mod job_memory_retry_tag {
    /// The least memory a later attempt books, in bytes (a big-endian `u64`).
    pub const RETRY_MEMORY: u16 = 77;
}

use job_memory_retry_tag::RETRY_MEMORY;

/// Puts the least memory a later attempt of the job books, when a kill set one, in `row`.
pub(super) fn put_job(row: &mut Writer, bytes: Option<u64>) {
    row.put_opt(
        RETRY_MEMORY,
        bytes.map(|bytes| bytes.to_be_bytes().to_vec()),
    );
}

/// The least memory a later attempt of the job of `fields` books, when the row holds a value
/// this build reads, which is then taken from the fields; any other value is left among them to
/// be carried.
pub(super) fn take_job(fields: &mut Fields) -> Option<u64> {
    let bytes = fields
        .0
        .get(&RETRY_MEMORY)
        .and_then(|value| <[u8; 8]>::try_from(value.as_slice()).ok())
        .map(u64::from_be_bytes);
    if bytes.is_some() {
        fields.0.remove(&RETRY_MEMORY);
    }
    bytes
}

#[cfg(test)]
#[path = "memory_retry_fields_tests.rs"]
mod tests;
