//! A job's place in the queue (docs/design/queue-place.md): its queue lead and the earlier job
//! it reruns, held to the evolution rule of the package: both fields are additions numbered
//! after the shipped ones, the bytes they add are pinned here, a reader of the previous release
//! meets them as unknown fields, and this reader reads the previous release's bytes with them at
//! their defaults.

mod common;

use js_proto::v1::{Job, JobSpec, SubmitJobRequest};
use prost::Message;

/// The fields of the previous release's `JobSpec` this test reads: a reader that knows every
/// field it shipped with and none of the two added reads the same. A fixture standing for
/// readers already deployed; it must not follow later changes.
#[derive(Clone, PartialEq, Message)]
struct PreviousSpec {
    #[prost(string, tag = "1")]
    job_id: String,
    #[prost(int32, tag = "50")]
    priority: i32,
    #[prost(string, tag = "52")]
    history_key: String,
}

/// The bytes of a golden `.hex` file: hex pairs separated by white space, each line's text
/// from `#` on a comment.
fn golden_bytes(text: &str) -> Vec<u8> {
    text.lines()
        .map(|line| line.split('#').next().unwrap_or_default())
        .flat_map(str::split_whitespace)
        .map(|pair| u8::from_str_radix(pair, 16).expect("a hex pair"))
        .collect()
}

/// Asserts that the previous release's spec decodes with no lead and no rerun, that the lead is
/// written as field 53 (`0xa8 0x03`, a varint) and the rerun as field 54 (`0xb2 0x03`, a
/// string) after the spec's other bytes, that a spec without them writes the bytes it wrote
/// before, and that a reader of the previous release skips both and reads the rest as it did.
/// Catches a renumbered field, one written when it holds its default (so an old spec's bytes
/// would change), and a previous reader that refuses or misreads the new bytes.
#[test]
fn the_queue_lead_and_the_rerun_are_additive_on_the_wire() {
    let request = golden_bytes(include_str!("golden/submit_job_request.hex"));
    let request = SubmitJobRequest::decode(request.as_slice()).expect("the golden decodes");
    let spec = request.spec.expect("the golden has a spec");
    assert_eq!(spec, common::spec("presigned-url-text"));
    assert_eq!((spec.queue_lead_seconds, spec.rerun_of.as_str()), (0, ""));
    let old_bytes = spec.encode_to_vec();

    let lead = JobSpec {
        queue_lead_seconds: 600,
        ..spec.clone()
    };
    let mut lead_bytes = old_bytes.clone();
    lead_bytes.extend([0xa8, 0x03, 0xd8, 0x04]);
    let rerun = JobSpec {
        rerun_of: "k1-7-1".to_owned(),
        ..spec.clone()
    };
    let mut rerun_bytes = old_bytes.clone();
    rerun_bytes.extend([0xb2, 0x03, 0x06]);
    rerun_bytes.extend(b"k1-7-1");
    let old_reader = PreviousSpec::decode(old_bytes.as_slice()).expect("decodes");
    for (asked, bytes) in [(lead, lead_bytes), (rerun, rerun_bytes)] {
        assert_eq!(
            asked.encode_to_vec(),
            bytes,
            "{asked:?}: other bytes than pinned"
        );
        assert_eq!(JobSpec::decode(bytes.as_slice()), Ok(asked.clone()));
        let read = PreviousSpec::decode(bytes.as_slice()).expect("the previous reader decodes");
        assert_eq!(read, old_reader, "{asked:?}");
    }
    assert_eq!(
        (old_reader.job_id.as_str(), old_reader.priority),
        ("job-1", 7)
    );
    let empty = JobSpec {
        queue_lead_seconds: 0,
        rerun_of: String::new(),
        ..JobSpec::default()
    };
    assert!(empty.encode_to_vec().is_empty(), "a default is written");
}

/// Asserts that the golden job, written before the two fields, reads with no lead and no rerun,
/// that a job a read returns carries its spec's lead and rerun back as field 53 and 54 bytes
/// appended to the job's spec, and that it reads back as written. Catches a read that drops
/// either field of the spec it echoes, and a golden job that no longer reads as it did.
#[test]
fn a_read_job_carries_its_queue_lead_and_rerun_back() {
    let golden = golden_bytes(include_str!("golden/job.hex"));
    let old = Job::decode(golden.as_slice()).expect("the golden job decodes");
    assert_eq!(old, common::job());
    let old_spec = old.spec.clone().expect("the golden job has a spec");
    assert_eq!(
        (old_spec.queue_lead_seconds, old_spec.rerun_of.as_str()),
        (0, "")
    );

    let spec = JobSpec {
        queue_lead_seconds: 120,
        rerun_of: "k1-7-1".to_owned(),
        ..old_spec
    };
    let led = Job {
        spec: Some(spec.clone()),
        ..common::job()
    };
    let read = Job::decode(led.encode_to_vec().as_slice()).expect("the job decodes");
    assert_eq!(read, led);
    let echoed = read.spec.expect("the read job has a spec");
    assert_eq!(
        (echoed.queue_lead_seconds, echoed.rerun_of.as_str()),
        (120, "k1-7-1")
    );
    let mut spec_bytes = old.spec.expect("a spec").encode_to_vec();
    spec_bytes.extend([0xa8, 0x03, 0x78, 0xb2, 0x03, 0x06]);
    spec_bytes.extend(b"k1-7-1");
    assert_eq!(
        spec.encode_to_vec(),
        spec_bytes,
        "other spec bytes than pinned"
    );
}
