//! The `pressure` subcommand through the command line.

use std::io::Write as _;
use std::path::PathBuf;

use clap::Parser as _;
use flate2::Compression;
use flate2::write::GzEncoder;
use js_cpu_replay::{Cli, Command, Error, run};

/// A scratch directory of one test, `<CARGO_TARGET_TMPDIR>/pressure_<test>-<pid>`, removed with
/// everything in it when dropped.
struct Scratch(PathBuf);

impl Scratch {
    fn new(test: &str) -> Self {
        let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
            .join(format!("pressure_{test}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    /// Writes `bytes` to `name` and returns its path as text.
    fn put(&self, name: &str, bytes: &[u8]) -> String {
        let path = self.0.join(name);
        std::fs::write(&path, bytes).unwrap();
        path.to_str().unwrap().to_owned()
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Runs `args`, returning what it said and how it ended.
fn said(args: &[&str]) -> (String, Result<(), Error>) {
    let cli =
        Cli::try_parse_from(std::iter::once("js-cpu-replay").chain(args.iter().copied())).unwrap();
    let mut out = Vec::new();
    let ended = run(&cli, &mut out);
    (String::from_utf8(out).unwrap(), ended)
}

/// A series of one host, `node-a`, with a sample a minute: 20 at 30% of CPU pressure and then
/// one at `last`.
fn series(last: &str) -> String {
    let mut text = String::from("time_utc\thost\tcpu_psi_some_avg10\tcpu_psi_some_avg60\n");
    for minute in 0..=20 {
        let value = if minute == 20 { last } else { "30" };
        text.push_str(&format!(
            "2026-11-30T03:{minute:02}:00Z\tnode-a\t1\t{value}\n"
        ));
    }
    text
}

/// The options default to ten classes a host and no records.
#[test]
fn the_options_default_to_ten_classes_and_no_records() {
    let cli = Cli::try_parse_from(["js-cpu-replay", "pressure", "samples.tsv"]).unwrap();
    let Command::Pressure { records, top, .. } = cli.command else {
        panic!("not the pressure command");
    };
    assert_eq!((records, top), (None, 10));
}

/// A recorded series with one sample at 85% of CPU pressure fails the bound: the report says
/// FAIL and the command ends with the error that names the hosts.
#[test]
fn a_series_with_one_sample_at_85_percent_fails() {
    let scratch = Scratch::new("eighty_five");
    let samples = scratch.put("samples.tsv", series("85").as_bytes());
    let (report, ended) = said(&["pressure", &samples]);
    assert!(
        report.contains(
            "| node-a | cpu some avg60 | 21 | 0 | 30.00% | 85.00% | 1 | 1.00 | - | - | FAIL |"
        ),
        "{report}"
    );
    assert!(
        report.ends_with("\nHost load: FAIL, 1 of 1 hosts.\n"),
        "{report}"
    );
    let error = ended.unwrap_err();
    assert!(
        matches!(
            error,
            Error::Unmet {
                failed: 1,
                hosts: 1
            }
        ),
        "{error:?}"
    );
    assert_eq!(
        error.to_string(),
        "the host-load bound is not met on 1 of 1 hosts"
    );
}

/// The same series with that sample at 80% passes, read compressed, with the records' section.
#[test]
fn a_series_at_most_80_percent_passes() {
    let scratch = Scratch::new("eighty");
    let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
    encoder.write_all(series("80").as_bytes()).unwrap();
    let samples = scratch.put("samples.tsv.gz", &encoder.finish().unwrap());
    let records = scratch.put("usage.jsonl", b"{\"jobId\":\"a\",\"hostId\":\"node-a\"}\n");
    let (report, ended) = said(&["pressure", &samples, "--records", &records, "--top", "3"]);
    ended.unwrap();
    assert!(
        report.contains("\nHost load: PASS, 1 of 1 hosts.\n"),
        "{report}"
    );
    assert!(
        report.ends_with("\nNo host failed with a sample over the percentile.\n"),
        "{report}"
    );
}

/// A series with no row is judged on no host, which is not a pass.
#[test]
fn a_series_with_no_row_is_not_a_pass() {
    let scratch = Scratch::new("no_row");
    let samples = scratch.put("samples.tsv", b"time_utc\thost\n");
    let (report, ended) = said(&["pressure", &samples]);
    assert!(
        report.ends_with("\nHost load: FAIL, no host has a row.\n"),
        "{report}"
    );
    let error = ended.unwrap_err();
    assert!(matches!(error, Error::Unjudged), "{error:?}");
    assert_eq!(
        error.to_string(),
        "the host-load bound is judged on no host: the series has no row"
    );
}

/// A series or records that do not read, or are missing, stop the command before any report.
#[test]
fn a_series_or_records_that_do_not_read_stop_the_command() {
    let scratch = Scratch::new("unread");
    let samples = scratch.put("samples.tsv", series("85").as_bytes());
    let bad = scratch.put("bad.tsv", b"host\n");
    let (report, ended) = said(&["pressure", &bad]);
    assert_eq!(report, "");
    let error = ended.unwrap_err();
    assert!(matches!(error, Error::Pressure(_)), "{error:?}");
    assert_eq!(
        error.to_string(),
        "the samples' header names no `time_utc` column"
    );
    let records = scratch.put("usage.jsonl", b"nope\n");
    let (report, ended) = said(&["pressure", &samples, "--records", &records]);
    assert_eq!(report, "");
    assert_eq!(
        ended.unwrap_err().to_string(),
        "records line 1: not a JSON object"
    );
    let missing = format!("{samples}.missing");
    let (_, ended) = said(&["pressure", &samples, "--records", &missing]);
    assert!(matches!(ended.unwrap_err(), Error::Read { .. }));
}
