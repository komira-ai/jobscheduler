//! `golden/mojo_bytes.hex`, the bytes both encoders of the job service's messages write: prost,
//! which the Rust crates use, and komira's proto_codec, which the Mojo package src/js_proto uses
//! (its test `test_request_bytes.mojo` holds proto_codec to the same file). A request of each line
//! encodes to the line's bytes here, and the line of a message proto_codec writes with its
//! implicit defaults decodes to the message prost writes without them.

use std::collections::BTreeMap;

use js_proto::provider::v1::Source;
use js_proto::v1::{CancelJobRequest, CordonHostRequest, GetJobRequest, GetLogsRequest, LogStream};
use prost::Message;

/// The golden: each line's bytes by its name.
fn golden() -> BTreeMap<&'static str, Vec<u8>> {
    include_str!("golden/mojo_bytes.hex")
        .lines()
        .map(|line| line.split('#').next().unwrap_or_default())
        .filter(|line| !line.trim().is_empty())
        .map(|line| {
            let (name, hex) = line.split_once(':').expect("a `Name: bytes` line");
            let bytes = hex
                .split_whitespace()
                .map(|pair| {
                    assert_eq!(pair.len(), 2, "{pair:?} is not one byte in hex");
                    u8::from_str_radix(pair, 16).expect("a hex pair")
                })
                .collect();
            (name.trim(), bytes)
        })
        .collect()
}

/// The line `name` of the golden.
fn line(golden: &BTreeMap<&'static str, Vec<u8>>, name: &str) -> Vec<u8> {
    golden
        .get(name)
        .unwrap_or_else(|| panic!("{name} is golden"))
        .clone()
}

/// Asserts that prost encodes each request of the golden to its line, byte for byte, and that
/// the golden holds no other line. The Mojo test holds komira's encoder to the same lines, so
/// the two encoders agree on these requests. It catches a line that is not what a Rust client
/// sends, which would let the Mojo test pass on bytes no Rust peer writes.
#[test]
fn prost_writes_the_requests_of_the_golden() {
    let golden = golden();
    assert_eq!(
        line(&golden, "GetJobRequest"),
        GetJobRequest {
            job_id: "job-1".to_owned(),
        }
        .encode_to_vec()
    );
    assert_eq!(
        line(&golden, "CancelJobRequest"),
        CancelJobRequest {
            job_id: "job-1".to_owned(),
        }
        .encode_to_vec()
    );
    assert_eq!(
        line(&golden, "CordonHostRequest"),
        CordonHostRequest {
            host_id: "host-1".to_owned(),
            cordon_secs: Some(600),
        }
        .encode_to_vec()
    );
    assert_eq!(
        line(&golden, "GetLogsRequest"),
        GetLogsRequest {
            job_id: "job-1".to_owned(),
            stream: LogStream::Stderr as i32,
            from_offset: Some(4096),
            max_bytes: Some(65536),
            follow: Some(true),
            attempt: Some(2),
        }
        .encode_to_vec()
    );
    let names: Vec<&str> = golden.keys().copied().collect();
    assert_eq!(
        names,
        [
            "CancelJobRequest",
            "CordonHostRequest",
            "GetJobRequest",
            "GetLogsRequest",
            "SourceDefaultsWritten"
        ]
    );
}

/// Asserts that the bytes proto_codec writes for a `Source` whose attempt and principal class
/// are at their defaults (each written as 0, which prost leaves out) decode here to that source,
/// and that prost writes the same source without them. It catches a reader that takes a field
/// written at its default for a different value, which would make a Mojo agent's sources
/// differ from a Rust agent's.
#[test]
fn prost_reads_the_defaults_proto_codec_writes() {
    let source = Source {
        agent: "host-1".to_owned(),
        run: "js.job-1".to_owned(),
        index: 2,
        attempt: 0,
        principal_class: 0,
    };
    let written = line(&golden(), "SourceDefaultsWritten");
    assert_eq!(
        Source::decode(written.as_slice()).map_err(|error| error.to_string()),
        Ok(source.clone())
    );
    let mut prost = source.encode_to_vec();
    prost.extend_from_slice(&[0x20, 0x00, 0x28, 0x00]);
    assert_eq!(prost, written);
}
