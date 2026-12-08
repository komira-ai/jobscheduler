//! A VM job's own part ([`crate::JobSpec::vm`], `docs/design/vm-leases-linux.md`, section 1.1):
//! tag 83 of a job row, a list of two items, the guest image (`<name>@sha256:<hex>`, text) and
//! the guest paths copied out after the VM stops (a list of texts).
//!
//! **Additive (B8).** The tag is written only for a VM job, so the row of every other job is the
//! bytes a build before the tag wrote, and a row without it reads as a job that runs in the host's
//! own runtime. A build before the tag keeps it as a field it does not know and writes it back
//! unchanged ([`super::Carried`]); it never places the job, as its placer is never asked for a
//! VM and the job's capabilities name none.

use js_types::VmImage;

use super::{DecodeError, Fields, Writer, items_of, list, text_of, texts, texts_of};
use crate::record::VmJob;

/// The tag this field adds to a job row, after the class's 81 and the input refusals' 82.
pub(crate) mod job_vm_tag {
    /// The job's VM: its guest image and its outputs (a list of two items).
    pub const VM: u16 = 83;
}

use job_vm_tag::VM;

/// Puts `vm` in a job row; nothing for a job that runs in the host's own runtime.
pub(super) fn put_spec(row: &mut Writer, vm: Option<&VmJob>) {
    let value = vm.map(|vm| list([vm.image.as_str().as_bytes(), &texts(&vm.outputs)]));
    row.put_opt(VM, value);
}

/// The VM of a job row: none when the row lacks the field.
pub(super) fn take_spec(fields: &mut Fields) -> Result<Option<VmJob>, DecodeError> {
    fields.opt(VM, vm_of)
}

/// The VM a job row's field holds.
fn vm_of(tag: u16, value: Vec<u8>) -> Result<VmJob, DecodeError> {
    let items = items_of(tag, &value)?;
    let [image, outputs] = items.as_slice() else {
        return Err(DecodeError::BadValue { tag });
    };
    let image = text_of(tag, image.to_vec())?;
    Ok(VmJob {
        image: VmImage::parse(&image).map_err(|_| DecodeError::BadValue { tag })?,
        outputs: texts_of(tag, outputs.to_vec())?,
    })
}

#[cfg(test)]
#[path = "vm_fields_tests.rs"]
mod tests;
