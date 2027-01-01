//! The sidecars of `tests/fixtures/crun_ledger`, which the Mojo ledger reads and writes too
//! (`src/js_agent_crun/tests/test_ledger_fixtures.mojo`): the bytes the Rust ledger writes are
//! the bytes of the files it made, and it reads every file there as the entry it is.

use std::collections::BTreeMap;
use std::fs;
use std::path::PathBuf;

use js_testkit::dir::TestDir;

use super::ledger::{Booked, Entry, Ledger, Phase, Read, Supervisor};
use crate::cli_runtime::container_name;
use crate::lifecycle::label;

/// The literal the fixtures write in place of the root of a scratch directory.
const ROOT: &str = "@ROOT@";

// The files of the fixture directory, each with the text it holds.
const STARTING: &str = include_str!("../../tests/fixtures/crun_ledger/rust-starting.json");
const RUNNING: &str = include_str!("../../tests/fixtures/crun_ledger/rust-running.json");
const MOJO_RUNNING: &str = include_str!("../../tests/fixtures/crun_ledger/mojo-running.json");
const V1: &str = include_str!("../../tests/fixtures/crun_ledger/v1.json");
const TORN: &str = include_str!("../../tests/fixtures/crun_ledger/torn.json");

/// The lease name of `run`, made by `agent-a`.
fn name_of(run: &str) -> String {
    container_name("agent-a", run).expect("a lease name")
}

/// The labels a run carries that booked `booked` under the lease `lease` with a wall-time limit of
/// `wall_ms`: what `agree` of the adoption checks against the members.
fn labels_of(run: &str, lease: &str, booked: &Booked, wall_ms: u64) -> BTreeMap<String, String> {
    let gpus: Vec<String> = booked.gpus.iter().map(u32::to_string).collect();
    let mut labels = BTreeMap::from([
        (label::RUN.to_owned(), run.to_owned()),
        (label::LEASE.to_owned(), lease.to_owned()),
        (label::CPU_MILLIS.to_owned(), booked.cpu_millis.to_string()),
        (
            label::MEMORY_BYTES.to_owned(),
            booked.memory_bytes.to_string(),
        ),
        (label::GPUS.to_owned(), gpus.join(",")),
        (label::SLOT.to_owned(), booked.slot.to_string()),
        (label::WALL_MS.to_owned(), wall_ms.to_string()),
        (label::KEYING.to_owned(), "job".to_owned()),
    ]);
    if let Some(disk) = booked.disk_bytes {
        labels.insert(label::DISK_BYTES.to_owned(), disk.to_string());
    }
    labels
}

/// `rust-starting.json`: the sidecar of run `r2` before its lease is made.
fn starting() -> Entry {
    let labels = BTreeMap::from([(label::RUN.to_owned(), "r2".to_owned())]);
    Entry::new("agent-a", "r2", &name_of("r2"), &labels)
}

/// `rust-running.json` with `root` where the fixture says `@ROOT@`.
fn running(root: &str) -> Entry {
    let name = name_of("r1");
    let booked = Booked {
        cpu_millis: 1500,
        memory_bytes: 1 << 30,
        disk_bytes: Some(2048),
        gpus: vec![0, 1],
        slot: 2,
    };
    let labels = labels_of("r1", "lease-1", &booked, 60_000);
    let mut made = Entry::new("agent-a", "r1", &name, &labels);
    made.allocation = Some("lease-1".to_owned());
    made.booked = Some(booked);
    made.wall_ms = Some(60_000);
    made.lease_dir = Some(PathBuf::from(format!("{root}/runs/.lease-{name}")));
    made.cgroup = Some(PathBuf::from(format!(
        "{root}/cgroup/js.slice/actions/{name}"
    )));
    made.scratch = Some(PathBuf::from(format!("{root}/runs/r1")));
    made.exit_record = Some(PathBuf::from(format!(
        "{root}/runs/.lease-{name}/exit.json"
    )));
    made.image_digest = Some(format!("sha256:{}", "ab".repeat(32)));
    made.running(1_700_000_000_000, Supervisor { pid: 7, start: 99 })
}

/// `mojo-running.json` with `root` where the fixture says `@ROOT@`.
fn mojo_running(root: &str) -> Entry {
    let name = name_of("m1");
    let booked = Booked {
        cpu_millis: 2500,
        memory_bytes: 1 << 40,
        disk_bytes: None,
        gpus: Vec::new(),
        slot: 3,
    };
    let mut labels = labels_of("m1", "lease-m1", &booked, 120_000);
    labels.insert(
        "com.example/note".to_owned(),
        "a \"q\" b\\s\t\u{e9}\u{1}".to_owned(),
    );
    let mut made = Entry::new("agent-a", "m1", &name, &labels);
    made.allocation = Some("lease-m1".to_owned());
    made.booked = Some(booked);
    made.wall_ms = Some(120_000);
    made.lease_dir = Some(PathBuf::from(format!("{root}/runs/.lease-{name}")));
    made.cgroup = Some(PathBuf::from(format!(
        "{root}/cgroup/js.slice/actions/{name}"
    )));
    made.scratch = Some(PathBuf::from(format!("{root}/runs/m1")));
    made.exit_record = Some(PathBuf::from(format!(
        "{root}/runs/.lease-{name}/exit.json"
    )));
    made.image_digest = Some(format!("sha256:{}", "cd".repeat(32)));
    made.running(
        1_700_000_100_000,
        Supervisor {
            pid: 4_194_304,
            start: 1_234_567_890_123,
        },
    )
}

/// `v1.json`: the sidecar of run `r1` as a version 1 agent wrote it, with none of the members of
/// version 2.
fn version_1() -> Entry {
    let labels = BTreeMap::from([(label::RUN.to_owned(), "r1".to_owned())]);
    let mut made = Entry::new("agent-a", "r1", &name_of("r1"), &labels);
    made.version = 1;
    made.state = None;
    made
}

/// The text the Rust ledger writes for `entry`.
fn written(entry: &Entry) -> String {
    String::from_utf8(serde_json::to_vec(entry).expect("json")).expect("text")
}

/// The fixtures made by the Rust ledger are written as the files hold them, byte for byte: the
/// members in the order of the struct, the labels in key order, `gpus` written, a member that is
/// none left out; and `torn.json` is the first half of a sidecar.
/// Catches a change of the writer's form that a Mojo agent started next would not read, or a
/// fixture edited by hand to say something the writer does not.
#[test]
fn the_rust_writer_makes_the_bytes_of_each_fixture() {
    assert_eq!(written(&starting()), STARTING);
    assert_eq!(written(&running(ROOT)), RUNNING);
    assert_eq!(written(&version_1()), V1);
    let labels = BTreeMap::new();
    let whole = written(&Entry::new("agent-a", "t1", &name_of("t1"), &labels));
    assert_eq!(TORN, &whole[..whole.len() / 2]);
}

/// The Mojo fixture is the entry it says: the Rust reader parses it, and writes it again as the
/// same bytes (the escapes of a label, a disk that is none, `gpus` that is empty, the 40-bit and
/// 64-bit numbers).
/// Catches a Mojo writer whose bytes a Rust agent reads as another entry or refuses.
#[test]
fn the_rust_reader_parses_the_mojo_fixture_and_writes_it_again_as_it_is() {
    let parsed: Entry = serde_json::from_str(MOJO_RUNNING).expect("parse");
    assert_eq!(parsed, mojo_running(ROOT));
    assert_eq!(written(&parsed), MOJO_RUNNING);
}

/// Every fixture is read by the ledger as what it is, with the scratch root put in place of the
/// placeholder: this agent's sidecar of its form, and the torn one as the sidecar of its lease in
/// the state starting.
/// Catches a reader that refuses a form the other agent writes (a version 1 file, a member that
/// is none, a label with escapes) or reads a member wrongly.
#[test]
fn the_rust_ledger_reads_every_fixture_as_its_entry() {
    let dir = TestDir::under(std::env::temp_dir(), "ledger-fixtures");
    let root = dir.path().to_str().expect("text").to_owned();
    let ledger = Ledger::open(&dir, "agent-a").expect("open the ledger");
    let put = |entry: &Entry, text: &str| {
        let file = ledger.dir().join(format!("{}.json", entry.name));
        fs::write(file, text.replace(ROOT, &root)).expect("write");
    };
    let cases = [
        (starting(), STARTING),
        (running(&root), RUNNING),
        (mojo_running(&root), MOJO_RUNNING),
        (version_1(), V1),
    ];
    for (entry, text) in &cases {
        put(entry, text);
        assert_eq!(
            ledger.read(&entry.name),
            Some(Read::Mine(entry.clone())),
            "{}",
            entry.name
        );
    }
    let torn = Entry::new("agent-a", "t1", &name_of("t1"), &BTreeMap::new());
    put(&torn, TORN);
    assert_eq!(ledger.read(&torn.name), Some(Read::Torn(torn.clone())));
    assert_eq!(torn.state, Some(Phase::Starting));
}

/// The fixture directory holds the files this module reads and a README, and nothing else.
/// Catches a fixture added and left out of both languages' tests.
#[test]
fn the_fixture_directory_holds_the_listed_files() {
    let path = format!("{}/tests/fixtures/crun_ledger", env!("CARGO_MANIFEST_DIR"));
    let mut found: Vec<String> = fs::read_dir(&path)
        .expect("list")
        .map(|entry| {
            entry
                .expect("entry")
                .file_name()
                .into_string()
                .expect("text")
        })
        .collect();
    found.sort();
    let listed = [
        "README.md",
        "mojo-running.json",
        "rust-running.json",
        "rust-starting.json",
        "torn.json",
        "v1.json",
    ];
    assert_eq!(found, listed);
}
