//! The FUSE device alone (`Constraints.fuse_device`), held to the evolution rule of the
//! package: it was added as an optional field with a number of its own, which a reader from
//! before it skips.

use js_proto::v1::{Constraints, ExecMode, JobSpec};
use prost::Message;

/// The previous release's `Constraints`, fields 1 to 8: a fixture standing for readers already
/// deployed; it must not follow later changes.
#[derive(Clone, PartialEq, Message)]
struct PreviousConstraints {
    #[prost(string, tag = "1")]
    os: String,
    #[prost(string, tag = "2")]
    arch: String,
    #[prost(enumeration = "ExecMode", tag = "3")]
    exec: i32,
    #[prost(string, tag = "4")]
    isa_level: String,
    #[prost(int32, tag = "6")]
    isolation: i32,
    #[prost(string, tag = "7")]
    os_version: String,
    #[prost(string, tag = "8")]
    xcode: String,
}

/// The previous release's `JobSpec` envelope, with the fields the constraints travel with.
#[derive(Clone, PartialEq, Message)]
struct PreviousJobSpec {
    #[prost(string, tag = "1")]
    job_id: String,
    #[prost(string, tag = "2")]
    image: String,
    #[prost(message, optional, tag = "11")]
    constraints: Option<PreviousConstraints>,
}

/// Asserts that the bytes of a `Constraints` written before the field existed decode with
/// `fuse_device` false and encode back to the same bytes, and that a `Constraints` that asks
/// for the device survives an encode and a decode and is written under field number 9 as a
/// varint (tag byte 0x48, value 1). Catches a field that is renumbered or retyped, and one
/// whose absence a reader refuses.
#[test]
fn a_constraints_without_fuse_device_decodes_false_and_the_field_round_trips() {
    let old = [
        0x0a, 0x05, b'l', b'i', b'n', b'u', b'x', // os = 1
        0x18, 0x01, // exec = 3 (container)
    ];
    let decoded = Constraints::decode(old.as_slice()).expect("the previous bytes decode");
    assert_eq!(decoded.os, "linux");
    assert!(!decoded.fuse_device);
    assert_eq!(decoded.encode_to_vec(), old);

    let asked = Constraints {
        fuse_device: true,
        ..Constraints::default()
    };
    let bytes = asked.encode_to_vec();
    assert_eq!(bytes, [0x48, 0x01]);
    assert_eq!(Constraints::decode(bytes.as_slice()), Ok(asked));
}

/// Asserts that a reader from before the field decodes a new job that asks for the device with
/// every field it knows exactly as sent, the new field skipped as unknown, never a decode
/// error. Catches a new field that a reader already deployed cannot decode, or one that
/// disturbs the fields beside it.
#[test]
fn a_previous_reader_skips_fuse_device() {
    let spec = JobSpec {
        job_id: "job-1".to_owned(),
        image: "img@sha256:00".to_owned(),
        constraints: Some(Constraints {
            os: "linux".to_owned(),
            arch: "x86_64".to_owned(),
            exec: ExecMode::Container as i32,
            isa_level: "x86-64-v3".to_owned(),
            xcode: String::new(),
            fuse_device: true,
            ..Constraints::default()
        }),
        ..JobSpec::default()
    };
    let bytes = spec.encode_to_vec();
    let previous = PreviousJobSpec::decode(bytes.as_slice()).expect("the previous reader decodes");
    assert_eq!(
        previous,
        PreviousJobSpec {
            job_id: "job-1".to_owned(),
            image: "img@sha256:00".to_owned(),
            constraints: Some(PreviousConstraints {
                os: "linux".to_owned(),
                arch: "x86_64".to_owned(),
                exec: ExecMode::Container as i32,
                isa_level: "x86-64-v3".to_owned(),
                isolation: 0,
                os_version: String::new(),
                xcode: String::new(),
            }),
        }
    );
}
