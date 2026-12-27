//! The exit record, byte for byte: each form has a fixture file under `tests/fixtures/`, the
//! bytes the writer makes of one value, and the Mojo package `src/js_supervise` reads the same
//! files in its own tests (its `test_data`). A record on disk is read by the next agent and by
//! a supervisor of another release, so a change to the writer that moves a byte fails here
//! before it reaches a lease directory.

use std::fs;

use js_supervise::{
    ExitRecord, LogTail, RunEnd, StreamTail, exit_record_path, read_exit_record, write_record,
};
use js_testkit::dir::TestDir;

const EXITED: &[u8] = include_bytes!("fixtures/exited.json");
const EXITED_NEGATIVE: &[u8] = include_bytes!("fixtures/exited_negative.json");
const FAILED_ESCAPES: &[u8] = include_bytes!("fixtures/failed_escapes.json");
const TAILS: &[u8] = include_bytes!("fixtures/tails.json");
const FILE_CUT: &[u8] = include_bytes!("fixtures/file_cut.json");
const UNKNOWN_MEMBERS: &[u8] = include_bytes!("fixtures/unknown_members.json");
const VERSION_2: &[u8] = include_bytes!("fixtures/version_2.json");

fn dir(name: &str) -> TestDir {
    TestDir::under(
        env!("CARGO_TARGET_TMPDIR"),
        &format!("supervise-fixtures-{name}"),
    )
}

fn stream(bytes: &[u8], total: u64, file_cut: bool) -> StreamTail {
    StreamTail {
        bytes: bytes.to_vec(),
        total,
        file_cut,
    }
}

/// The record the fixture `exited.json` holds (and `unknown_members.json` reads as).
fn exited() -> ExitRecord {
    ExitRecord {
        end: RunEnd::Exited(7),
        tail: LogTail {
            stdout: stream(b"out\n", 4, false),
            stderr: stream(b"err\n", 9, true),
        },
        finished_ms: 1234,
    }
}

/// The records whose fixture is what the writer makes of them.
fn written() -> Vec<(&'static str, ExitRecord, &'static [u8])> {
    let every_byte: Vec<u8> = (0..=255).collect();
    vec![
        ("exited", exited(), EXITED),
        (
            "exited_negative",
            ExitRecord {
                end: RunEnd::Exited(-1),
                tail: LogTail::default(),
                finished_ms: 0,
            },
            EXITED_NEGATIVE,
        ),
        (
            "failed_escapes",
            ExitRecord {
                end: RunEnd::Failed(
                    "crun run: \"quoted\"\nsecond line \u{e9}\t\\ \u{1}\u{8}\u{c}\u{1f}\r\u{7f}"
                        .to_owned(),
                ),
                tail: LogTail {
                    stdout: stream(&every_byte, u64::MAX, true),
                    stderr: StreamTail::default(),
                },
                finished_ms: u64::MAX,
            },
            FAILED_ESCAPES,
        ),
        (
            "tails",
            ExitRecord {
                end: RunEnd::Exited(0),
                tail: LogTail {
                    stdout: stream(&[0xff, 0xfe, 0x00, 0x80, b'a'], 5, false),
                    stderr: StreamTail::default(),
                },
                finished_ms: 1_700_000_000_000,
            },
            TAILS,
        ),
        (
            "file_cut",
            ExitRecord {
                end: RunEnd::Exited(0),
                tail: LogTail {
                    stdout: stream(b"tail", 5_000_000_000, true),
                    stderr: stream(b"e", 1, true),
                },
                finished_ms: 42,
            },
            FILE_CUT,
        ),
    ]
}

/// Puts `bytes` in a lease directory of its own as its exit record and reads it.
fn read_file(name: &str, bytes: &[u8]) -> Result<Option<ExitRecord>, String> {
    let lease = dir(name);
    fs::write(exit_record_path(&lease), bytes).expect("fixture written");
    read_exit_record(&lease)
}

// Catches a writer whose bytes move: each fixture is what `write_record` leaves in the lease
// directory (keys in sorted order, no spaces, the tail in lowercase hex, `\u00XX` for control
// characters, other text as it is), and no staged file is left beside it.
#[test]
fn the_writer_makes_the_bytes_of_each_fixture() {
    for (name, record, file) in written() {
        let lease = dir(name);
        write_record(&lease, &record).expect("written");
        let bytes = fs::read(exit_record_path(&lease)).expect("read back");
        assert_eq!(
            String::from_utf8_lossy(&bytes),
            String::from_utf8_lossy(file),
            "{name}"
        );
        assert_eq!(bytes, file, "{name}");
        let entries: Vec<_> = fs::read_dir(&*lease)
            .expect("lease")
            .map(|entry| entry.expect("entry").file_name())
            .collect();
        assert_eq!(entries, ["exit.json"], "{name}");
    }
}

// Catches a reader that does not take back what the writer made: each fixture is read as the
// value it was made from.
#[test]
fn each_fixture_reads_as_the_record_it_was_made_from() {
    for (name, record, file) in written() {
        assert_eq!(read_file(name, file), Ok(Some(record)), "{name}");
    }
}

// Catches a reader that is strict where the form must stay open: a file with members it does
// not know, in another order and with spaces between tokens, is read as the record it holds.
#[test]
fn a_record_with_members_a_later_form_adds_is_read() {
    assert_eq!(
        read_file("unknown-members", UNKNOWN_MEMBERS),
        Ok(Some(exited()))
    );
}

// Catches a reader that takes another form version for its own: a version 2 record is refused,
// and the refusal says which version it saw and names the file.
#[test]
fn a_version_2_record_is_refused() {
    let lease = dir("version-2");
    fs::write(exit_record_path(&lease), VERSION_2).expect("fixture written");
    let why = read_exit_record(&lease).expect_err("refused");
    assert_eq!(
        why,
        format!(
            "{}: the form version is Some(2), not 1",
            exit_record_path(&lease).display()
        )
    );
}
