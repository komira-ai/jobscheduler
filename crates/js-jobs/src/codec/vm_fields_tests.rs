//! A job's VM in its job row (tag 83): it reads back as written, a job without one writes no tag
//! (the bytes a build before the field wrote) and a row without it reads as a job of the host's own
//! runtime, and each malformed value is refused by its tag.

use js_types::VmImage;

use super::job_vm_tag::VM;
use crate::codec::tests::{full_job, with, without};
use crate::codec::{DecodeError, decode_job, encode_job, field_of, list, texts};
use crate::record::{JobRecord, VmJob};

const HEX: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

fn image() -> VmImage {
    VmImage::of("blackbox", HEX).expect("an image")
}

fn vm(outputs: &[&str]) -> VmJob {
    VmJob {
        image: image(),
        outputs: outputs.iter().map(|path| (*path).to_owned()).collect(),
    }
}

fn job_with(vm: Option<VmJob>) -> JobRecord {
    let mut job = full_job();
    job.spec.vm = vm;
    job
}

/// Asserts that a VM job's field is its image's text and its outputs as a list, in order, and
/// that the row reads back as the job, with no outputs and with two. Catches outputs reordered or
/// dropped, and an image written as something other than its reference.
#[test]
fn a_jobs_vm_round_trips() {
    for outputs in [&[][..], &["/out/report.xml", "/var/log/suite.log"][..]] {
        let job = job_with(Some(vm(outputs)));
        let row = encode_job(&job).expect("encodes");
        let paths: Vec<String> = outputs.iter().map(|path| (*path).to_owned()).collect();
        let expected = list([image().as_str().as_bytes(), &texts(&paths)]);
        assert_eq!(field_of(&row, VM), Some(expected));
        assert_eq!(decode_job(&row), Ok(job));
    }
}

/// Asserts that a job of the host's own runtime writes no tag 83, so its row is the bytes a
/// build before the field wrote, and that such a row reads as a job with no VM. Catches a `None`
/// written as an empty value, which a build before the field would carry and a later one refuse.
#[test]
fn no_vm_writes_no_tag_and_a_row_without_it_reads_as_none() {
    let row = encode_job(&job_with(None)).expect("encodes");
    assert_eq!(field_of(&row, VM), None);
    let asked = encode_job(&job_with(Some(vm(&["/out"])))).expect("encodes");
    assert_eq!(without(&asked, VM), row);
    assert_eq!(decode_job(&row), Ok(job_with(None)));
}

/// Asserts that a VM field with one item or three, an image that is not UTF-8 or not a guest
/// image reference (no digest, or a tag in its name), and outputs that are not a list of texts
/// are each refused by tag 83. Catches a field read past its items, and a reference that the job
/// service would refuse read back as if it had taken it.
#[test]
fn a_malformed_vm_field_is_refused_by_its_tag() {
    let row = encode_job(&job_with(None)).expect("encodes");
    let image = image();
    let image = image.as_str().as_bytes();
    let no_outputs = list([]);
    let tagged = format!("blackbox:1@sha256:{HEX}");
    let cases: [(Vec<u8>, DecodeError); 7] = [
        (list([image]), DecodeError::BadValue { tag: VM }),
        (
            list([image, &no_outputs, &no_outputs]),
            DecodeError::BadValue { tag: VM },
        ),
        (
            list([&[0xff][..], &no_outputs]),
            DecodeError::NotUtf8 { tag: VM },
        ),
        (
            list([&b"blackbox"[..], &no_outputs]),
            DecodeError::BadValue { tag: VM },
        ),
        (
            list([tagged.as_bytes(), &no_outputs]),
            DecodeError::BadValue { tag: VM },
        ),
        (
            list([image, &list([&[0xff][..]])]),
            DecodeError::NotUtf8 { tag: VM },
        ),
        (vec![0, 0, 0, 9], DecodeError::BadValue { tag: VM }),
    ];
    for (value, error) in cases {
        assert_eq!(decode_job(&with(&row, VM, &value)), Err(error), "{value:?}");
    }
}
