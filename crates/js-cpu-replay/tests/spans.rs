//! The `spans` subcommand through the command line.

use std::path::PathBuf;

use clap::Parser as _;
use js_cpu_replay::{Cli, Error, run};

/// A scratch directory of one test, `<CARGO_TARGET_TMPDIR>/spans_<test>-<pid>`, removed with
/// everything in it when dropped.
struct Scratch(PathBuf);

impl Scratch {
    fn new(test: &str) -> Self {
        let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
            .join(format!("spans_{test}-{}", std::process::id()));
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

/// One succeeded run of class `secret` whose memory was 4 MiB then 8 MiB.
const RECORD: &str = "{\"jobId\":\"a\",\"hostId\":\"h\",\"className\":\"secret\",\
    \"endState\":\"JOB_STATE_SUCCEEDED\",\"memorySeries\":{\"granularitySecs\":1,\
    \"points\":[4,8],\"runUsec\":\"2000000\"}}\n";

/// The records a file holds are read, and `--hide-classes` names the class `class 1`.
///
/// Asserts the class row and the last slot row, named and hidden, and a read error for a missing
/// file. Catches the subcommand
/// not reading the file, or the class name reaching the output when hidden.
#[test]
fn the_records_are_read_from_the_file_and_the_class_is_hidden_on_request() {
    let scratch = Scratch::new("hidden");
    let records = scratch.put("records.jsonl", RECORD.as_bytes());
    let output = said(&["spans", records.as_str(), "--hide-classes"]).unwrap();
    assert!(!output.contains("secret"));
    assert!(output.contains("| class 1 | 1 | 1 | 0 | 0 | 0 | 0 | 0 |\n"));
    assert!(output.ends_with("| class 1 | 0 | 0 | 2 | 1 | 2 | 2 |\n"));
    let shown = said(&["spans", records.as_str()]).unwrap();
    assert!(shown.ends_with("| secret | 0 | 0 | 2 | 1 | 2 | 2 |\n"));
    let missing = scratch.put("absent.jsonl", b"");
    std::fs::remove_file(&missing).unwrap();
    assert!(matches!(
        said(&["spans", missing.as_str()]),
        Err(Error::Read { .. })
    ));
}
