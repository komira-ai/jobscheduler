//! A job's priority class (tag 81 of a job row): its round trip, what a job of the default class
//! writes, and values a later build might write, which read as the default and are kept.

use super::job_class_tag::CLASS;
use crate::class::JobClass;
use crate::codec::tests::{bare_job, full_job, job_row, with, without};
use crate::codec::{decode_job, field_of};
use crate::record::JobRecord;

/// [`full_job`] of `class`.
fn classed(class: JobClass) -> JobRecord {
    JobRecord {
        class,
        ..full_job()
    }
}

// Catches a class written under another tag or as another byte, and one written but not read
// back.
#[test]
fn a_class_is_one_byte_under_tag_81_and_reads_back() {
    for (class, code) in [
        (JobClass::PrCheck, 1u8),
        (JobClass::Release, 2),
        (JobClass::Target, 3),
        (JobClass::MergeQueue, 4),
    ] {
        let row = job_row(&classed(class));
        assert_eq!(field_of(&row, CLASS), Some(vec![code]), "{class:?}");
        assert_eq!(decode_job(&row), Ok(classed(class)), "{class:?}");
    }
}

// Catches a job of the default class writing the tag, so that its row would not be the bytes a
// build before the tag wrote, and a row without the tag (a build before it) read as of a class.
#[test]
fn a_job_of_the_default_class_writes_the_row_it_wrote_before() {
    for job in [full_job(), bare_job()] {
        assert_eq!(job.class, JobClass::Default);
        assert_eq!(field_of(&job_row(&job), CLASS), None);
    }
    let older = without(&job_row(&classed(JobClass::Release)), CLASS);
    assert_eq!(older, job_row(&full_job()));
    let read = decode_job(&older).expect("an older row reads");
    assert_eq!(read.class, JobClass::Default);
}

// Catches a target job written as another byte or under another tag, read back as another
// class, and a row of one that is not the row of the default class once the tag is gone.
#[test]
fn a_target_row_is_byte_3_and_without_it_is_the_row_of_the_default_class() {
    let row = job_row(&classed(JobClass::Target));
    assert_eq!(field_of(&row, CLASS), Some(vec![3]));
    assert_eq!(decode_job(&row), Ok(classed(JobClass::Target)));
    assert_eq!(without(&row, CLASS), job_row(&full_job()));
}

// Catches a merge-queue job written as another byte or under another tag, read back as another
// class, and a row of one that is not the row of the default class once the tag is gone (what a
// build from before the class keeps and orders by its submit).
#[test]
fn a_merge_queue_row_is_byte_4_and_without_it_is_the_row_of_the_default_class() {
    let row = job_row(&classed(JobClass::MergeQueue));
    assert_eq!(field_of(&row, CLASS), Some(vec![4]));
    assert_eq!(decode_job(&row), Ok(classed(JobClass::MergeQueue)));
    assert_eq!(without(&row, CLASS), job_row(&full_job()));
}

// Catches a value a later build wrote refused (hiding the job), read as a class, or dropped when
// the row is written again: no byte, a byte no class has, the default's own byte, and two bytes.
#[test]
fn a_value_this_build_does_not_read_is_the_default_and_is_written_back() {
    let values: [&[u8]; 5] = [&[], &[5], &[u8::MAX], &[0], &[1, 2]];
    for value in values {
        let later = with(&job_row(&full_job()), CLASS, value);
        let read = decode_job(&later).expect("a later build's class reads");
        assert_eq!(read.class, JobClass::Default, "{value:?}");
        assert_eq!(job_row(&read), later, "{value:?}: the field was not kept");
    }
}
