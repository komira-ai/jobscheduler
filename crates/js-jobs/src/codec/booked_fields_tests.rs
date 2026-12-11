//! The open files of a job row (tag 84) and of an allocation row (tag 18): each reads back as
//! written, a zero writes no tag (the bytes a build before the field wrote), a row without the tag
//! reads as zero, and a value that is not eight bytes is refused by its tag.

use super::alloc_open_files_tag::OPEN_FILES as BOOKED;
use super::job_open_files_tag::OPEN_FILES as ASKED;
use crate::codec::tests::{allocation, full_job, with, without};
use crate::codec::{
    DecodeError, decode_allocation, decode_job, encode_allocation, encode_job, field_of,
};
use crate::record::{AllocationRecord, Booked, JobRecord, Needs};

/// The full job, asking for `open_files` open files.
fn asking(open_files: u64) -> JobRecord {
    let mut job = full_job();
    let Needs::Shape(resources) = &job.spec.needs else {
        panic!("the full job books a share");
    };
    job.spec.needs = Needs::Shape(resources.clone().with_open_files(open_files));
    job
}

/// An allocation of a share charged `open_files` open files.
fn charged(open_files: u64) -> AllocationRecord {
    allocation(Booked::Shape {
        cpu_millis: 1,
        memory_bytes: 2,
        disk_bytes: 3,
        accelerators: 4,
        open_files,
    })
}

/// Asserts that a job's ask of 16384 open files is tag 84, eight bytes big-endian, and reads back
/// as the job; that an allocation's charge of 16384 is tag 18 the same way; and that both read
/// back. Catches an ask or a charge lost on the way through the store, which would book a job its
/// host's default after a restart of the server.
#[test]
fn an_ask_and_a_charge_round_trip() {
    let job = asking(16_384);
    let row = encode_job(&job).expect("encodes");
    assert_eq!(
        field_of(&row, ASKED),
        Some(16_384u64.to_be_bytes().to_vec())
    );
    assert_eq!(decode_job(&row), Ok(job));
    let booked = charged(16_384);
    let row = encode_allocation(&booked).expect("encodes");
    assert_eq!(
        field_of(&row, BOOKED),
        Some(16_384u64.to_be_bytes().to_vec())
    );
    assert_eq!(decode_allocation(&row), Ok(booked));
}

/// Asserts that a job that asks for no open files and an allocation charged none write no tag,
/// so their rows are the bytes a build before the fields wrote, and that a row without the tag
/// reads as zero. Catches a zero written as a value, which a build before the field would carry
/// and a reader would take for an ask.
#[test]
fn zero_writes_no_tag_and_a_row_without_it_reads_as_zero() {
    let row = encode_job(&asking(0)).expect("encodes");
    assert_eq!(field_of(&row, ASKED), None);
    let asked = encode_job(&asking(4_096)).expect("encodes");
    assert_eq!(without(&asked, ASKED), row);
    assert_eq!(decode_job(&row), Ok(asking(0)));
    let row = encode_allocation(&charged(0)).expect("encodes");
    assert_eq!(field_of(&row, BOOKED), None);
    let booked = encode_allocation(&charged(4_096)).expect("encodes");
    assert_eq!(decode_allocation(&without(&booked, BOOKED)), Ok(charged(0)));
    assert_eq!(decode_allocation(&row), Ok(charged(0)));
}

/// Asserts that an allocation of the whole host writes no charge and reads back as the whole
/// host. Catches a whole host written or read as a share.
#[test]
fn a_whole_host_books_no_open_files() {
    let whole = allocation(Booked::WholeHost);
    let row = encode_allocation(&whole).expect("encodes");
    assert_eq!(field_of(&row, BOOKED), None);
    assert_eq!(decode_allocation(&row), Ok(whole));
}

/// Asserts that an ask or a charge of other than eight bytes is refused by its tag. Catches a
/// value read past its end, or read short as a smaller number.
#[test]
fn an_ask_or_a_charge_not_eight_bytes_is_refused_by_its_tag() {
    let job = encode_job(&asking(0)).expect("encodes");
    let booked = encode_allocation(&charged(0)).expect("encodes");
    for bad in [&[][..], &[1, 2, 3][..], &[0; 9][..]] {
        let row = with(&job, ASKED, bad);
        assert_eq!(decode_job(&row), Err(DecodeError::BadLength { tag: ASKED }));
        let row = with(&booked, BOOKED, bad);
        let read = decode_allocation(&row);
        assert_eq!(read, Err(DecodeError::BadLength { tag: BOOKED }));
    }
}
