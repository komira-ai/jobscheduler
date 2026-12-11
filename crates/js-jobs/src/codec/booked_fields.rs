//! What a job asks for and an allocation books, beyond the CPU, memory, GPUs and disk of a job
//! row: the open files a job asks for (tag 84 of a job row, a u64) and an allocation's charge of
//! its host's open-file table (tag 18 of an allocation row, a u64), with the allocation row's
//! whole booking ([`put_booked`], [`take_booked`]).
//!
//! **Additive (B8).** Each tag is written only when its number is above zero, so the row of a
//! job that asks for no open files, and of an allocation on a host with no open-file table, is
//! the bytes a build before the tags wrote; a row without a tag reads as zero. A build before
//! the tags keeps each as a field it does not know and writes it back unchanged
//! ([`super::Carried`]); it books the allocation's other axes as before and sends its host no
//! charge, which an agent of that build does not read.

use js_types::Resources;

use super::{DecodeError, Fields, Writer, alloc_tag, u64_of};
use crate::record::Booked;

/// The tag this module adds to a job row, after the VM's 83.
pub(crate) mod job_open_files_tag {
    /// The open files the job asks for (u64), when it asks for any.
    pub const OPEN_FILES: u16 = 84;
}

/// The tag this module adds to an allocation row, after the prediction's 17.
pub(crate) mod alloc_open_files_tag {
    /// The open files the allocation books of its host's open-file table (u64), when any.
    pub const OPEN_FILES: u16 = 18;
}

/// The bytes of a count above zero; none for zero.
fn above_zero(count: u64) -> Option<Vec<u8>> {
    (count > 0).then(|| count.to_be_bytes().to_vec())
}

/// Puts the open files `resources` asks for in a job row; nothing for none.
pub(super) fn put_ask(row: &mut Writer, resources: &Resources) {
    row.put_opt(
        job_open_files_tag::OPEN_FILES,
        above_zero(resources.open_files()),
    );
}

/// The open files a job row asks for: zero when the row lacks the field.
pub(super) fn take_ask(fields: &mut Fields) -> Result<u64, DecodeError> {
    let open_files = fields.opt(job_open_files_tag::OPEN_FILES, u64_of)?;
    Ok(open_files.unwrap_or(0))
}

/// Puts what an allocation books in its row.
pub(super) fn put_booked(row: &mut Writer, booked: Booked) {
    use alloc_tag as t;
    match booked {
        Booked::WholeHost => row.put(t::WHOLE_HOST, Vec::new()),
        Booked::Shape {
            cpu_millis,
            memory_bytes,
            disk_bytes,
            accelerators,
            open_files,
        } => {
            row.put(t::CPU_MILLIS, cpu_millis.to_be_bytes());
            row.put(t::MEMORY_BYTES, memory_bytes.to_be_bytes());
            row.put(t::DISK_BYTES, disk_bytes.to_be_bytes());
            row.put(t::ACCELERATORS, accelerators.to_be_bytes());
            row.put_opt(alloc_open_files_tag::OPEN_FILES, above_zero(open_files));
        }
    }
}

/// What an allocation row books: each count a row lacks reads as zero.
pub(super) fn take_booked(fields: &mut Fields) -> Result<Booked, DecodeError> {
    use alloc_tag as t;
    if fields.has(t::WHOLE_HOST)? {
        return Ok(Booked::WholeHost);
    }
    Ok(Booked::Shape {
        cpu_millis: fields.opt(t::CPU_MILLIS, u64_of)?.unwrap_or(0),
        memory_bytes: fields.opt(t::MEMORY_BYTES, u64_of)?.unwrap_or(0),
        disk_bytes: fields.opt(t::DISK_BYTES, u64_of)?.unwrap_or(0),
        accelerators: fields.opt(t::ACCELERATORS, u64_of)?.unwrap_or(0),
        open_files: fields
            .opt(alloc_open_files_tag::OPEN_FILES, u64_of)?
            .unwrap_or(0),
    })
}

#[cfg(test)]
#[path = "booked_fields_tests.rs"]
mod tests;
