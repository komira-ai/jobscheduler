//! Where a job entered the queue (tags 78, 79 and 80 of a job row): their round trip, what a
//! job without them writes, and values a later build might write, which read as none and are
//! kept.

use std::time::Duration;

use js_state::StoreTime;

use super::job_queue_place_tag::{QUEUE_FROM, QUEUE_LEAD, RERUN_TAKEN};
use crate::codec::tests::{at, bare_job, full_job, job_row, with, without};
use crate::codec::{decode_job, field_of};
use crate::record::JobRecord;

/// [`full_job`] queued from `from` with a lead of `lead` seconds.
fn placed_job(from: Option<StoreTime>, lead: u32) -> JobRecord {
    JobRecord {
        queue_from: from,
        queue_lead_secs: lead,
        ..full_job()
    }
}

// Catches either value written under another tag, in another byte order or another layout of a
// time, and one written but not read back: for the earliest time, one with nanoseconds and the
// latest, and for the least lead above none, the cap and the largest the field holds.
#[test]
fn the_queue_time_and_the_lead_are_tags_78_and_79_and_read_back() {
    let late = StoreTime::from_duration(Duration::new(u64::MAX, 999_999_999));
    let odd = StoreTime::from_duration(Duration::new(3, 7));
    for (from, lead) in [(StoreTime::ZERO, 1), (odd, 600), (late, u32::MAX)] {
        let job = placed_job(Some(from), lead);
        let row = job_row(&job);
        let since = from.as_duration();
        let mut time = since.as_secs().to_be_bytes().to_vec();
        time.extend_from_slice(&since.subsec_nanos().to_be_bytes());
        assert_eq!(field_of(&row, QUEUE_FROM), Some(time), "{from:?}");
        assert_eq!(
            field_of(&row, QUEUE_LEAD),
            Some(lead.to_be_bytes().to_vec()),
            "{lead}"
        );
        assert_eq!(decode_job(&row), Ok(job), "{from:?} {lead}");
    }
}

// Catches a job queued at its submit with no lead writing either tag, so that its row would not
// be the bytes a build before the tags wrote, and a row without them (a build before them) read
// as having a place; and each tag written or read in place of the other, alone.
#[test]
fn a_job_without_a_place_writes_the_row_it_wrote_before() {
    for job in [full_job(), bare_job()] {
        let row = job_row(&job);
        assert_eq!(field_of(&row, QUEUE_FROM), None);
        assert_eq!(field_of(&row, QUEUE_LEAD), None);
    }
    let both = job_row(&placed_job(Some(at(1)), 600));
    let older = without(&without(&both, QUEUE_FROM), QUEUE_LEAD);
    assert_eq!(older, job_row(&full_job()));
    let read = decode_job(&older).expect("an older row reads");
    assert_eq!((read.queue_from, read.queue_lead_secs), (None, 0));
    let only_from = decode_job(&without(&both, QUEUE_LEAD)).expect("reads");
    assert_eq!(
        (only_from.queue_from, only_from.queue_lead_secs),
        (Some(at(1)), 0)
    );
    let only_lead = decode_job(&without(&both, QUEUE_FROM)).expect("reads");
    assert_eq!(
        (only_lead.queue_from, only_lead.queue_lead_secs),
        (None, 600)
    );
}

// Catches a value a later build wrote refused (hiding the job), read as a place, or dropped when
// the row is written again: a time that is too short, too long or whose nanoseconds are a whole
// second, and a lead shorter or longer than four bytes.
#[test]
fn a_value_this_build_does_not_read_is_none_and_is_written_back() {
    let whole_second = [0u8, 0, 0, 0, 0, 0, 0, 1, 0x3b, 0x9a, 0xca, 0x00];
    let times: [&[u8]; 4] = [&[], &[1u8; 11], &[1u8; 13], &whole_second];
    for value in times {
        let later = with(&job_row(&full_job()), QUEUE_FROM, value);
        let read = decode_job(&later).expect("a later build's time reads");
        assert_eq!(read.queue_from, None, "{value:?}");
        assert_eq!(read.state, full_job().state, "{value:?}");
        assert_eq!(job_row(&read), later, "{value:?}: the field was not kept");
    }
    let leads: [&[u8]; 3] = [&[], &[1u8; 3], &[1u8; 5]];
    for value in leads {
        let later = with(&job_row(&full_job()), QUEUE_LEAD, value);
        let read = decode_job(&later).expect("a later build's lead reads");
        assert_eq!(read.queue_lead_secs, 0, "{value:?}");
        assert_eq!(job_row(&read), later, "{value:?}: the field was not kept");
    }
}

// Catches the taken mark written under another tag or with a value, written for a job whose
// place no rerun took (its row would then differ from the bytes a build before the tag wrote),
// not read back, or read from a value a later build might write (which must be kept, and read
// as not taken, as a build before the tag reads it).
#[test]
fn a_taken_place_is_tag_80_empty_and_a_later_value_is_kept() {
    let taken = JobRecord {
        rerun_taken: true,
        ..full_job()
    };
    let row = job_row(&taken);
    assert_eq!(field_of(&row, RERUN_TAKEN), Some(Vec::new()));
    assert_eq!(decode_job(&row), Ok(taken));
    for job in [full_job(), bare_job()] {
        assert_eq!(field_of(&job_row(&job), RERUN_TAKEN), None);
    }
    let older = decode_job(&without(&row, RERUN_TAKEN)).expect("an older row reads");
    assert!(!older.rerun_taken, "a row without the tag reads as taken");
    let later = with(&job_row(&full_job()), RERUN_TAKEN, &[1]);
    let read = decode_job(&later).expect("a later build's mark reads");
    assert!(
        !read.rerun_taken,
        "a value this build does not read is taken"
    );
    assert_eq!(job_row(&read), later, "the field was not kept");
}
