//! The job's runtime and its VM (`JobSpec.runtime`, `JobSpec.vm`), held to the evolution rule of
//! the package: both are optional fields with numbers of their own, a reader from before them
//! skips them, and this reader reads the previous release's bytes with them absent, as a
//! container job.

mod common;

use js_proto::FILE_DESCRIPTOR_SET;
use js_proto::v1::{Job, JobSpec, Runtime, SubmitJobRequest, VmSpec};
use prost::Message;
use prost_types::FileDescriptorSet;

/// The bytes of a golden `.hex` file: hex pairs separated by white space, each line's text
/// from `#` on a comment.
fn golden_bytes(text: &str) -> Vec<u8> {
    text.lines()
        .map(|line| line.split('#').next().unwrap_or_default())
        .flat_map(str::split_whitespace)
        .map(|pair| u8::from_str_radix(pair, 16).expect("a hex pair"))
        .collect()
}

/// The previous release's `JobSpec`, the fields this test reads: a fixture standing for readers
/// already deployed; it must not follow later changes.
#[derive(Clone, PartialEq, Message)]
struct PreviousSpec {
    #[prost(string, tag = "1")]
    job_id: String,
    #[prost(string, tag = "2")]
    image: String,
    #[prost(string, tag = "3")]
    command: String,
}

/// Asserts that the spec of the previous release's golden bytes, which hold neither field,
/// decodes with runtime unspecified and no VM, so it means a container, and encodes back to
/// the same bytes. Catches a new field that is required, one that is written when absent, and
/// a default runtime that is not the unspecified zero.
#[test]
fn a_spec_of_the_previous_release_has_no_runtime_and_no_vm() {
    let request = golden_bytes(include_str!("golden/submit_job_request.hex"));
    let request = SubmitJobRequest::decode(request.as_slice()).expect("the golden decodes");
    let spec = request.spec.expect("the golden has a spec");
    assert_eq!(spec.runtime, Runtime::Unspecified as i32);
    assert_eq!(spec.vm, None);
    assert_eq!(spec, common::spec("presigned-url-text"));

    let old_bytes = spec.encode_to_vec();
    let again = JobSpec::decode(old_bytes.as_slice()).expect("the bytes decode");
    assert_eq!(again.encode_to_vec(), old_bytes);
}

/// Asserts that a job the previous release wrote (golden/job.hex) reads here with a spec of
/// runtime unspecified and no VM, and is otherwise the job it wrote, so a read of a job stored
/// before the fields shows a container job. Catches a read that fills in a runtime or a VM the
/// stored job never had.
#[test]
fn a_job_of_the_previous_release_reads_with_no_runtime_and_no_vm() {
    let old_bytes = golden_bytes(include_str!("golden/job.hex"));
    let read = Job::decode(old_bytes.as_slice()).expect("this reader decodes the old bytes");
    let spec = read.spec.as_ref().expect("the golden job has a spec");
    assert_eq!(spec.runtime, Runtime::Unspecified as i32);
    assert_eq!(spec.vm, None);
    assert_eq!(read, common::job());
}

/// Asserts that the two fields are written under their numbers: the runtime as a varint under
/// field 72 (tag bytes 0xc0 0x04, value 2) and the VM as a message under field 73 (tag bytes
/// 0xca 0x04) holding the image under field 1 and each output under field 2, and that the
/// bytes decode back as written. Catches a renumbered or retyped field, and outputs that are
/// packed or merged.
#[test]
fn the_runtime_and_the_vm_are_written_under_their_numbers() {
    let asked = JobSpec {
        runtime: Runtime::Vm as i32,
        vm: Some(VmSpec {
            image: "a@sha256:00".to_owned(),
            outputs: vec!["/o".to_owned(), "/p".to_owned()],
        }),
        ..JobSpec::default()
    };
    let bytes = asked.encode_to_vec();
    let mut expected = vec![0xc0, 0x04, 0x02, 0xca, 0x04, 0x15, 0x0a, 0x0b];
    expected.extend_from_slice(b"a@sha256:00");
    expected.extend_from_slice(&[0x12, 0x02]);
    expected.extend_from_slice(b"/o");
    expected.extend_from_slice(&[0x12, 0x02]);
    expected.extend_from_slice(b"/p");
    assert_eq!(bytes, expected);
    assert_eq!(JobSpec::decode(bytes.as_slice()), Ok(asked));
}

/// Asserts that a reader from before the fields decodes a spec of runtime vm with every field
/// it knows exactly as sent, both new fields skipped as unknown, never a decode error. Catches
/// a new field that a reader already deployed cannot decode, or one that disturbs the fields
/// beside it.
#[test]
fn a_previous_reader_skips_the_runtime_and_the_vm() {
    let spec = JobSpec {
        job_id: "job-1".to_owned(),
        image: "img@sha256:00".to_owned(),
        command: "/bin/run".to_owned(),
        runtime: Runtime::Vm as i32,
        vm: Some(VmSpec {
            image: "a@sha256:00".to_owned(),
            outputs: vec!["/o".to_owned()],
        }),
        ..JobSpec::default()
    };
    let bytes = spec.encode_to_vec();
    let previous = PreviousSpec::decode(bytes.as_slice()).expect("the previous reader decodes");
    assert_eq!(
        previous,
        PreviousSpec {
            job_id: "job-1".to_owned(),
            image: "img@sha256:00".to_owned(),
            command: "/bin/run".to_owned(),
        }
    );
}

/// Asserts that the field golden holds each added row once, `Runtime` numbers its values from
/// an unspecified zero in order, and `VmSpec` numbers its fields from 1 in order. Catches a
/// field the golden does not ship, and a value inserted before another.
#[test]
fn the_vm_fields_are_in_the_golden_and_numbered_in_order() {
    const ADDED_ROWS: [&str; 7] = [
        "Runtime.RUNTIME_UNSPECIFIED = 0",
        "Runtime.RUNTIME_CONTAINER = 1",
        "Runtime.RUNTIME_VM = 2",
        "VmSpec.image = 1 : string",
        "VmSpec.outputs = 2 : repeated string",
        "JobSpec.runtime = 72 : Runtime",
        "JobSpec.vm = 73 : VmSpec",
    ];
    let golden = include_str!("golden/fields.txt");
    for row in ADDED_ROWS {
        let held = golden.lines().filter(|line| *line == row).count();
        assert_eq!(held, 1, "{row}");
    }
    let set = FileDescriptorSet::decode(FILE_DESCRIPTOR_SET).expect("the descriptor set decodes");
    let files = set.file.iter();
    let vm = files
        .clone()
        .flat_map(|file| file.message_type.iter())
        .find(|message| message.name() == "VmSpec")
        .expect("VmSpec is in the schema");
    let numbers: Vec<i32> = vm.field.iter().map(|field| field.number()).collect();
    assert_eq!(numbers, [1, 2]);
    let runtime = files
        .flat_map(|file| file.enum_type.iter())
        .find(|each| each.name() == "Runtime")
        .expect("Runtime is in the schema");
    let values: Vec<i32> = runtime.value.iter().map(|value| value.number()).collect();
    assert_eq!(values, [0, 1, 2]);
}
