//! The `predicted` subcommand through the command line.

use std::io::Write as _;
use std::path::PathBuf;

use clap::Parser as _;
use flate2::Compression;
use flate2::write::GzEncoder;
use js_cpu_replay::{Cli, Command, Error, run};

/// A scratch directory of one test, `<CARGO_TARGET_TMPDIR>/predicted_<test>-<pid>`, removed with
/// everything in it when dropped.
struct Scratch(PathBuf);

impl Scratch {
    fn new(test: &str) -> Self {
        let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
            .join(format!("predicted_{test}-{}", std::process::id()));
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

/// Runs `args`, returning what it said.
fn said(args: &[&str]) -> Result<String, Error> {
    let cli =
        Cli::try_parse_from(std::iter::once("js-cpu-replay").chain(args.iter().copied())).unwrap();
    let mut out = Vec::new();
    run(&cli, &mut out)?;
    Ok(String::from_utf8(out).unwrap())
}

/// One record of a job that ran on `h` with no prediction.
const RECORD: &str = "{\"jobId\":\"a\",\"hostId\":\"h\"}\n";

/// The options default to the 20 largest misses of each kind and the classes as recorded.
#[test]
fn the_options_default_to_twenty_rows_and_named_classes() {
    let cli = Cli::try_parse_from(["js-cpu-replay", "predicted", "records.jsonl"]).unwrap();
    let Command::Predicted {
        top, hide_classes, ..
    } = cli.command
    else {
        panic!("not the predicted command");
    };
    assert_eq!((top, hide_classes), (20, false));
}

/// The records are read from a plain file and from a compressed one alike, and the counts say
/// what was read.
#[test]
fn records_are_read_plain_or_compressed() {
    let scratch = Scratch::new("read");
    let plain = scratch.put("records.jsonl", RECORD.as_bytes());
    let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
    encoder.write_all(RECORD.as_bytes()).unwrap();
    let packed = scratch.put("records.jsonl.gz", &encoder.finish().unwrap());
    let from_plain = said(&["predicted", plain.as_str(), "--top", "1", "--hide-classes"]).unwrap();
    assert!(from_plain.starts_with(
        "1 records (0 repeating a job's attempt, left out), 0 with a prediction (0 unreadable), \
         0 with a usable CPU series, 0 with a usable memory series\n"
    ));
    assert_eq!(
        said(&["predicted", packed.as_str(), "--top", "1", "--hide-classes"]).unwrap(),
        from_plain
    );
}

/// A line that is not JSON stops the command with an error naming the line, and a missing file
/// is a read error.
#[test]
fn a_bad_line_or_a_missing_file_stops_the_command() {
    let scratch = Scratch::new("errors");
    let bad = scratch.put("bad.jsonl", format!("{RECORD}\nnope\n").as_bytes());
    let error = said(&["predicted", bad.as_str()]).unwrap_err();
    assert_eq!(error.to_string(), "the records: line 3: not a JSON object");
    let missing = scratch.put("there.jsonl", b"");
    std::fs::remove_file(&missing).unwrap();
    assert!(matches!(
        said(&["predicted", missing.as_str()]),
        Err(Error::Read { .. })
    ));
}
