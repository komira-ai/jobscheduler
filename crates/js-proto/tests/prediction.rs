//! The placement prediction of a usage record (`UsageRecord.prediction`, field 26, with
//! `started_at_ms`, 27, and `class_name`, 28), held to the evolution rule of the package: they are
//! additions, so a reader of the previous release meets them as unknown fields and keeps every
//! field it knows, and the reader of this release reads a record from before them with none.

use js_proto::v1::{
    CpuPrediction, HostProjection, MemoryPrediction, PlacementPrediction, PredictionBasis,
    PredictionMode, UsageRecord,
};
use prost::Message;

/// The previous release's `UsageRecord`, to the last field it had (25), with a few of the fields
/// it knew. A fixture standing for readers already deployed; it must not follow later changes.
#[derive(Clone, PartialEq, Message)]
struct PreviousUsageRecord {
    #[prost(string, tag = "1")]
    job_id: String,
    #[prost(string, tag = "2")]
    host_id: String,
    #[prost(uint64, tag = "4")]
    run_ms: u64,
    #[prost(uint64, tag = "7")]
    ended_at_ms: u64,
    #[prost(uint32, optional, tag = "24")]
    attempt: Option<u32>,
}

/// A record with a prediction, a start and a class name.
fn record() -> UsageRecord {
    UsageRecord {
        job_id: "job-1".to_owned(),
        host_id: "host-a".to_owned(),
        run_ms: 5_500,
        ended_at_ms: 1_000_000,
        attempt: Some(2),
        prediction: Some(PlacementPrediction {
            at_ms: 990_000,
            mode: PredictionMode::On as i32,
            cpu: Some(CpuPrediction {
                flat_millis: 2_000,
                basis: PredictionBasis::Curve as i32,
                curve_millis: vec![100; 65],
                failed_checks: vec!["usable".to_owned()],
                judged_by_curve: true,
                kind_curve_millis: vec![40; 65],
            }),
            memory: Some(MemoryPrediction {
                flat_mib: 512,
                basis: PredictionBasis::Unscored as i32,
                curve_mib: vec![7; 65],
            }),
            host_cpu: Some(HostProjection {
                charged: vec![1_000; 65],
                residual: 300,
                limit: 8_000,
            }),
            host_memory: None,
        }),
        started_at_ms: Some(994_500),
        class_name: Some("build".to_owned()),
        ..UsageRecord::default()
    }
}

/// Asserts that a reader of the previous release decodes a record with a prediction, a start and
/// a class name, reading every field it knows as sent, and that this release reads what that
/// reader writes back (the new fields are unknown to it and dropped) with none of them and the
/// rest kept.
#[test]
fn a_previous_reader_meets_a_record_with_a_prediction() {
    let name = "a_previous_reader_meets_a_record_with_a_prediction";
    let bytes = record().encode_to_vec();
    let old = PreviousUsageRecord::decode(bytes.as_slice()).expect("the previous reader decodes");
    assert_eq!(
        old,
        PreviousUsageRecord {
            job_id: "job-1".to_owned(),
            host_id: "host-a".to_owned(),
            run_ms: 5_500,
            ended_at_ms: 1_000_000,
            attempt: Some(2),
        },
        "{name}: the previous reader"
    );
    let read = UsageRecord::decode(old.encode_to_vec().as_slice()).expect("this release decodes");
    assert_eq!(
        read,
        UsageRecord {
            prediction: None,
            started_at_ms: None,
            class_name: None,
            ..record()
        },
        "{name}: read back"
    );
}

/// Asserts that this release reads a record with a prediction as written, field for field, and a
/// record from before the fields (what a server of the previous release sends) as having none;
/// and pins the bytes of the three new fields on a record that holds only them: field 27 as a
/// varint (`0xd8 0x01`), field 28 as a string (`0xe2 0x01`), field 26 as a message (`0xd2 0x01`)
/// holding the time (field 1) and the mode (field 2).
#[test]
fn this_release_reads_a_prediction_as_sent() {
    let name = "this_release_reads_a_prediction_as_sent";
    let sent = record();
    let back = UsageRecord::decode(sent.encode_to_vec().as_slice()).expect("decodes");
    assert_eq!(back, sent, "{name}: with");

    let before = PreviousUsageRecord {
        job_id: "job-1".to_owned(),
        ..PreviousUsageRecord::default()
    };
    let back = UsageRecord::decode(before.encode_to_vec().as_slice()).expect("decodes");
    assert_eq!(back.prediction, None, "{name}: prediction from before");
    assert_eq!(back.started_at_ms, None, "{name}: start from before");
    assert_eq!(back.class_name, None, "{name}: class from before");

    let alone = UsageRecord {
        prediction: Some(PlacementPrediction {
            at_ms: 5,
            mode: PredictionMode::Shadow as i32,
            ..PlacementPrediction::default()
        }),
        started_at_ms: Some(3),
        class_name: Some("c".to_owned()),
        ..UsageRecord::default()
    };
    assert_eq!(
        alone.encode_to_vec(),
        [
            0xd2, 0x01, 4, 8, 5, 0x10, 1, 0xd8, 0x01, 3, 0xe2, 0x01, 1, b'c'
        ],
        "{name}: bytes"
    );
}
