//! A job's priority class ([`crate::JobRecord::class`]): tag 81 of a job row, one byte
//! ([`crate::JobClass`]'s code: 1 a pull-request check, 2 release, 3 a build target, 4 merge-queue
//! work).
//!
//! The tag is written only for a job of a class above the default, so the row of every other job
//! is the bytes a build before the tag wrote, and a row without it reads as of the default class.
//! A build before the tag keeps it as a field it does not know and writes it back unchanged; it
//! orders the job by its submit, as it ordered every job. (Tags 78 to 80 are not written by any
//! build of `main`; a row holding one reads, and the field is carried as any unknown one is.)
//!
//! **Additive (B8).** A value that is not one byte of a class this build knows is neither an error
//! nor dropped: the job reads as of the default class, and the field stays among the fields the
//! record carries, so the next write of the row keeps it for the build that wrote it. A class only
//! moves a job forward, so reading none hides nothing and refuses nothing. So a build from before
//! the build-target class (code 3) reads a row of that class as one of the default class, and
//! writes the byte back unchanged; and so does a build from before the merge-queue class (code 4)
//! with a row of that class, which it orders by its submit.

use super::{Fields, Writer};
use crate::class::JobClass;

/// The tag this field adds to a job row.
pub(crate) mod job_class_tag {
    /// The job's priority class, when above the default (one byte).
    pub const CLASS: u16 = 81;
}

use job_class_tag::CLASS;

/// Puts the job's class in `row` when it is above the default.
pub(super) fn put_job(row: &mut Writer, class: JobClass) {
    row.put_opt(
        CLASS,
        (class != JobClass::Default).then(|| vec![class.code()]),
    );
}

/// The class of the job of `fields`: the class of the row's byte when it is one this build writes
/// (a class above the default), which is then taken from the fields; else the default, and any
/// other value (the default's own byte included, which no build writes) is left among them to be
/// carried.
pub(super) fn take_job(fields: &mut Fields) -> JobClass {
    let class = fields
        .0
        .get(&CLASS)
        .and_then(|value| <[u8; 1]>::try_from(value.as_slice()).ok())
        .and_then(|[code]| JobClass::of_code(code))
        .filter(|class| *class != JobClass::Default);
    if class.is_some() {
        fields.0.remove(&CLASS);
    }
    class.unwrap_or_default()
}

#[cfg(test)]
#[path = "class_fields_tests.rs"]
mod tests;
