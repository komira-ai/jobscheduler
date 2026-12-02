//! The least memory a job's later attempts book after a kill for memory (tag 77 of a job row):
//! its round trip, what a job without it writes, and a value a later build might write, which
//! reads as none and is kept.

use super::job_memory_retry_tag::RETRY_MEMORY;
use crate::codec::tests::{bare_job, full_job, job_row, with, without};
use crate::codec::{decode_job, field_of};
use crate::record::JobRecord;

/// [`full_job`] run again for memory, its later attempts booking at least `bytes`.
fn retried_job(bytes: u64) -> JobRecord {
    JobRecord {
        retry_memory_bytes: Some(bytes),
        ..full_job()
    }
}

// Catches the memory written under another tag or in another byte order, and one written but not
// read back, for the least, a typical and the largest value.
#[test]
fn the_memory_is_eight_big_endian_bytes_under_tag_77_and_reads_back() {
    for bytes in [0, 3 << 30, u64::MAX] {
        let row = job_row(&retried_job(bytes));
        assert_eq!(
            field_of(&row, RETRY_MEMORY),
            Some(bytes.to_be_bytes().to_vec())
        );
        assert_eq!(decode_job(&row), Ok(retried_job(bytes)), "{bytes}");
    }
}

// Catches a job never run again for memory writing the tag, so that its row would not be the
// bytes a build before the tag wrote, and a row without the tag (a build before it) read as having
// a memory.
#[test]
fn a_job_without_the_memory_writes_the_row_it_wrote_before() {
    for job in [full_job(), bare_job()] {
        assert_eq!(field_of(&job_row(&job), RETRY_MEMORY), None);
    }
    let older = without(&job_row(&retried_job(3 << 30)), RETRY_MEMORY);
    assert_eq!(older, job_row(&full_job()));
    assert_eq!(
        decode_job(&older).map(|job| job.retry_memory_bytes),
        Ok(None)
    );
}

// Catches a value a later build wrote refused (hiding the job), read as a memory, or dropped when
// the row is written again, for values shorter and longer than eight bytes.
#[test]
fn a_value_this_build_does_not_read_is_none_and_is_written_back() {
    for value in [&[][..], &[1u8; 7][..], &[1u8; 9][..]] {
        let later = with(&job_row(&full_job()), RETRY_MEMORY, value);
        let read = decode_job(&later).expect("a later build's value reads");
        assert_eq!(read.retry_memory_bytes, None, "{value:?}");
        assert_eq!(read.state, full_job().state, "{value:?}");
        assert_eq!(job_row(&read), later, "{value:?}: the field was not kept");
    }
}
