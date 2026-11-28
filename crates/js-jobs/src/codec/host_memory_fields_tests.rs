//! A host-memory end in a job row (tag 76 beside the result's reason) and in an ended attempt
//! (tag 13 beside its reason): its bytes and round trip, what a build from before the tags reads
//! of it, the row every other end writes, and a value a later build might write, which reads
//! as the stored reason and is kept.

use std::collections::BTreeSet;

use super::attempt_host_memory_tag::HOST_MEMORY;
use super::job_host_memory_tag::RESULT_HOST_MEMORY;
use crate::attempt::{Attempt, AttemptOutcome, AttemptRecord, AttemptTrail};
use crate::codec::tests::{at, full_job, full_result, job_row, with, without};
use crate::codec::{Carried, Fields, Writer, decode_job, field_of};
use crate::record::{JobRecord, JobState};
use crate::result::{JobResult, ResultReason};
use crate::suite::host;

/// The tag of a job row's result reason, and of its attempt history.
const RESULT_REASON: u16 = 31;
const ATTEMPT_HISTORY: u16 = 70;

/// [`full_job`] failed with a result whose reason is `reason`, exit status 137.
fn ended(reason: ResultReason) -> JobRecord {
    JobRecord {
        state: JobState::Failed,
        result: Some(JobResult {
            exit_code: Some(137),
            reason,
            ..full_result()
        }),
        ..full_job()
    }
}

/// [`full_job`] queued again after one attempt on `host-a` that ended for `reason`.
fn retried(reason: ResultReason) -> JobRecord {
    let attempt = Attempt {
        number: 1,
        host: host("host-a"),
        queued_at: at(1),
        placed_at: at(2),
        started_at: Some(at(3)),
        ended_at: at(4),
        end: AttemptRecord {
            outcome: AttemptOutcome::Failed,
            exit_code: Some(137),
            reason: Some(reason),
            start_failure: None,
            start_failure_detail: None,
        },
        retried: true,
        carried: Carried::default(),
    };
    let hosts = BTreeSet::from([host("host-a")]);
    JobRecord {
        state: JobState::Queued,
        result: None,
        attempt: AttemptTrail::from_parts(1, vec![attempt], 0, Some(at(4)), hosts),
        ..full_job()
    }
}

/// The value of the attempt history of `row`, with the field `tag` of its one entry set to
/// `value`, or left out for `None`.
fn history_with(row: &[u8], tag: u16, value: Option<&[u8]>) -> Vec<u8> {
    let history = field_of(row, ATTEMPT_HISTORY).expect("a history");
    let entry = &history[4..];
    let mut fields = Fields::of_job(entry).expect("an entry");
    match value {
        Some(value) => fields.0.insert(tag, value.to_vec()),
        None => fields.0.remove(&tag),
    };
    let entry = Writer(fields.0)
        .finish_as(fields.1, &Carried::default())
        .expect("encodes");
    let mut list = (entry.len() as u32).to_be_bytes().to_vec();
    list.extend(entry);
    with(row, ATTEMPT_HISTORY, &list)
}

// Catches a host-memory result written under another tag or byte, its reason written as a
// code a build before it does not know (which would hide the job from that build), and one
// written but not read back.
#[test]
fn a_host_memory_result_is_an_exit_with_tag_76_and_reads_back() {
    let row = job_row(&ended(ResultReason::HostMemory));
    assert_eq!(field_of(&row, RESULT_REASON), Some(vec![0]));
    assert_eq!(field_of(&row, RESULT_HOST_MEMORY), Some(vec![0]));
    assert_eq!(decode_job(&row), Ok(ended(ResultReason::HostMemory)));
}

// Catches a build from before the tag reading a host-memory result as anything but the plain
// exit it recorded for such a kill: the row without the tag it does not know is, byte for
// byte, the row of the same job failed with an exit. Also catches a result of another reason
// writing the tag (its row would change for every build), and a row without the tag read as
// host memory.
#[test]
fn a_build_before_the_tag_reads_a_host_memory_result_as_an_exit() {
    let row = job_row(&ended(ResultReason::HostMemory));
    let older = without(&row, RESULT_HOST_MEMORY);
    assert_eq!(older, job_row(&ended(ResultReason::Exit)));
    assert_eq!(
        decode_job(&older).map(|job| job.result.map(|result| result.reason)),
        Ok(Some(ResultReason::Exit))
    );
    for reason in [
        ResultReason::Exit,
        ResultReason::WallLimit,
        ResultReason::Memory,
        ResultReason::Cancelled,
        ResultReason::InputFailed,
    ] {
        assert_eq!(field_of(&job_row(&ended(reason)), RESULT_HOST_MEMORY), None);
    }
    assert_eq!(field_of(&job_row(&full_job()), RESULT_HOST_MEMORY), None);
}

// Catches a value a later build wrote refused (hiding the job), read as host memory, or dropped
// when the row is written again: an unknown byte, a value of another length, and the known
// byte beside a reason that is not an exit, which only a later build would write.
#[test]
fn a_host_memory_value_this_build_does_not_know_reads_as_stored_and_is_kept() {
    let cases = [
        (ResultReason::Exit, &[9u8][..]),
        (ResultReason::Exit, &[0, 0][..]),
        (ResultReason::Exit, &[][..]),
        (ResultReason::Memory, &[0][..]),
    ];
    for (reason, value) in cases {
        let later = with(&job_row(&ended(reason)), RESULT_HOST_MEMORY, value);
        let read = decode_job(&later).expect("a later build's value reads");
        let stored = read.result.as_ref().map(|result| result.reason);
        assert_eq!(stored, Some(reason), "{value:?}");
        assert_eq!(job_row(&read), later, "{value:?}: the field was not kept");
    }
}

// Catches a host-memory attempt written as a reason code a build before it does not know (its
// queued job would leave that build's queue), its tag written for another reason or not read
// back, and a build from before the tag reading the attempt as anything but a plain exit.
#[test]
fn a_host_memory_attempt_is_an_exit_with_tag_13_and_reads_back() {
    let row = job_row(&retried(ResultReason::HostMemory));
    assert_eq!(decode_job(&row), Ok(retried(ResultReason::HostMemory)));
    let exit = job_row(&retried(ResultReason::Exit));
    assert_eq!(history_with(&exit, HOST_MEMORY, Some(&[0])), row);
    let older = history_with(&row, HOST_MEMORY, None);
    assert_eq!(older, exit);
    let read = decode_job(&older).expect("reads");
    assert_eq!(
        read.attempt.history()[0].end.reason,
        Some(ResultReason::Exit)
    );
    assert_eq!(read.attempt.host_memory(), 0);
    assert_eq!(decode_job(&row).expect("reads").attempt.host_memory(), 1);
}

// Catches an attempt's unknown value read as host memory or dropped from the history a build
// writes back.
#[test]
fn an_attempt_host_memory_value_this_build_does_not_know_is_kept() {
    let exit = job_row(&retried(ResultReason::Exit));
    for value in [&[9u8][..], &[0, 0][..]] {
        let later = history_with(&exit, HOST_MEMORY, Some(value));
        let read = decode_job(&later).expect("a later build's value reads");
        let attempt = &read.attempt.history()[0];
        assert_eq!(attempt.end.reason, Some(ResultReason::Exit), "{value:?}");
        assert_eq!(job_row(&read), later, "{value:?}: the field was not kept");
    }
}
