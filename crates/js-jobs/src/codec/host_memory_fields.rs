//! How a host-memory end is stored (`docs/design/memory-over-time.md`, build step 1a): a result
//! or an ended attempt whose reason is [`ResultReason::HostMemory`] keeps the reason a build
//! before it knows, an exit (`0`, what that build made of such a kill: a plain failure), and
//! adds one tag of its own beside it holding one byte, 0 for host memory: tag 76 of a job row
//! ([`job_host_memory_tag::RESULT_HOST_MEMORY`], beside the result's reason, tag 31) and tag
//! 13 of an ended attempt ([`attempt_host_memory_tag::HOST_MEMORY`], beside its reason, tag 9).
//!
//! **Additive (B8).** A row without the tag, which is every row of every other end and every
//! row a build before it wrote, has the bytes it had and reads as it did. A build before the
//! tag reads such a job as failed with an exit, keeps the tag as a field it does not know and
//! writes it back unchanged, so the job stays readable to it: a job queued again after a
//! host-memory end is still placed by it, which a new reason code (a value it does not know)
//! would have stopped, since such a row is a later build's and left out of its queue. A value
//! this build does not know, or a tag beside a reason that is not an exit, is neither an error
//! nor dropped: the reason reads as stored, and the field stays among the fields the record
//! carries for the build that wrote it.

use super::Fields;
use crate::result::ResultReason;

/// The tag this module adds to a job row, after the lost cause's 75.
pub(crate) mod job_host_memory_tag {
    /// That the result's reason, stored as an exit, is host memory (one byte: 0).
    pub const RESULT_HOST_MEMORY: u16 = 76;
}

/// The tag this module adds to an ended attempt, after its `retried` flag's 12.
pub(crate) mod attempt_host_memory_tag {
    /// That the attempt's reason, stored as an exit, is host memory (one byte: 0).
    pub const HOST_MEMORY: u16 = 13;
}

/// The byte of the tag for host memory.
const HOST_MEMORY: u8 = 0;

/// The value of the tag a row writes beside `reason`: one byte for host memory, none for any
/// other reason.
pub(super) fn value(reason: ResultReason) -> Option<Vec<u8>> {
    (reason == ResultReason::HostMemory).then(|| vec![HOST_MEMORY])
}

/// `reason`, read from a row, refined by the value its `tag` holds in `fields`: host memory
/// for a stored exit beside the byte this build knows, which is then taken from the fields;
/// `reason` as stored otherwise, any value of the tag left among the fields to be carried.
pub(super) fn refined(fields: &mut Fields, tag: u16, reason: ResultReason) -> ResultReason {
    let known = fields
        .0
        .get(&tag)
        .is_some_and(|value| *value == [HOST_MEMORY]);
    if !(known && reason == ResultReason::Exit) {
        return reason;
    }
    fields.0.remove(&tag);
    ResultReason::HostMemory
}

#[cfg(test)]
#[path = "host_memory_fields_tests.rs"]
mod tests;
