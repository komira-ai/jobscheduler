//! The `booked.open_files` of a job start on the wire: the job's charge of its host's open-file
//! table, absent from a server that books none (and from one before the field). The field is
//! additive: a start without it reads and encodes as it did, the release before it reads a
//! start with it as every field it knew, and a charge outside its range is refused by name.

mod common;

use common::{expect, job_start};
use js_agent_wire::limits::{MAX_OPEN_FILES, MIN_OPEN_FILES};
use js_agent_wire::{JobStartSpec, Rule, refusal};
use serde::Deserialize;
use serde_json::json;

/// The `booked` of a job start as the release before `open_files` read it, kept as it was: it
/// stands for the agents already deployed and must not follow later changes to
/// `BookedResources`. Fields it does not know are skipped, as they were.
#[derive(Debug, Deserialize, PartialEq)]
struct PreviousBooked {
    cpu_millis: u64,
    memory_bytes: u64,
    #[serde(default)]
    disk_bytes: Option<u64>,
    #[serde(default)]
    gpu_indices: Vec<u32>,
}

/// A valid start whose allocation booked `open_files`.
fn charged(open_files: Option<u64>) -> JobStartSpec {
    let mut start = job_start();
    start.booked.open_files = open_files;
    start
}

/// Asserts that a start charged 16384 open files encodes `"open_files":16384` in its `booked`,
/// reads back to itself and validates, and that the release before the field reads that
/// `booked` as every number it knew. Catches a field renamed on the wire, and one the deployed
/// agents cannot skip.
#[test]
fn a_charged_start_encodes_its_open_files_and_the_release_before_reads_the_rest() {
    let start = charged(Some(16_384));
    let body = serde_json::to_value(&start).unwrap();
    assert_eq!(body["booked"]["open_files"], json!(16_384));
    let back: JobStartSpec = serde_json::from_value(body.clone()).unwrap();
    assert_eq!(back, start);
    assert_eq!(back.validate(), Ok(()));
    let previous: PreviousBooked = serde_json::from_value(body["booked"].clone()).unwrap();
    assert_eq!(
        previous,
        PreviousBooked {
            cpu_millis: start.booked.cpu_millis,
            memory_bytes: start.booked.memory_bytes,
            disk_bytes: start.booked.disk_bytes,
            gpu_indices: start.booked.gpu_indices.clone(),
        }
    );
}

/// Asserts that a start with no charge has no `open_files` key at all, and that a `booked` of a
/// server before the field (no key) reads as `None` and validates. Catches a charge written as
/// `null`, and one this release demands of an older server.
#[test]
fn a_start_without_a_charge_leaves_the_key_out_and_an_old_body_reads_as_none() {
    let start = charged(None);
    let body = serde_json::to_value(&start).unwrap();
    assert!(body["booked"].get("open_files").is_none(), "{body}");
    let mut old = body.clone();
    old["booked"].as_object_mut().unwrap().remove("open_files");
    let read: JobStartSpec = serde_json::from_value(old).unwrap();
    assert_eq!(read.booked.open_files, None);
    assert_eq!(read.validate(), Ok(()));
    assert_eq!(read, start);
}

/// Asserts the range of a charge: one below the fewest, zero, one above the most and the
/// largest number are refused with `invalid-job` naming `booked.open_files`; the fewest and the
/// most are accepted. Catches a charge that would start a job unable to open its own program's
/// files, and one so large a sum of charges overflows.
#[test]
fn a_charge_outside_its_range_is_refused_naming_the_field() {
    for bad in [0, MIN_OPEN_FILES - 1, MAX_OPEN_FILES + 1, u64::MAX] {
        let err = charged(Some(bad)).validate().unwrap_err();
        expect(
            err,
            "booked.open_files",
            Rule::OutOfRange,
            refusal::INVALID_JOB,
        );
    }
    for good in [MIN_OPEN_FILES, 16_384, MAX_OPEN_FILES] {
        assert_eq!(charged(Some(good)).validate(), Ok(()), "{good}");
    }
    assert_eq!((MIN_OPEN_FILES, MAX_OPEN_FILES), (256, 1 << 30));
}
