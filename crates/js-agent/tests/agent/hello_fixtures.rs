//! The hellos of fixture hosts, shared with the Mojo agent: each host and its command line in
//! `tests/fixtures/hello/<name>.host.json`, the hello (or the refusal) and the warnings the
//! agent makes of them in `<name>.expect.txt`.

use std::path::Path;

use clap::Parser;
use js_agent::Cli;
use js_agent::flags_file::FileFacts;
use serde_json::Value;

use crate::support::{FakeCommands, FakeFiles, no_metal, platform};

/// The names of the fixtures; the directory holds `<name>.host.json` and `<name>.expect.txt`
/// for each, and a README.
const FIXTURES: [&str; 6] = [
    "linux_detected_key",
    "linux_facts_foreign_owner",
    "linux_gpus_raised",
    "linux_limited",
    "linux_machine_id",
    "linux_two_a100",
];

/// The host file and the expectation of fixture `$name`.
macro_rules! fixture {
    ($name:literal) => {
        (
            include_str!(concat!("../fixtures/hello/", $name, ".host.json")),
            include_str!(concat!("../fixtures/hello/", $name, ".expect.txt")),
        )
    };
}

fn text<'a>(host: &'a Value, key: &str) -> &'a str {
    host[key]
        .as_str()
        .unwrap_or_else(|| panic!("{key} is not a string"))
}

/// What the agent makes of the host described by `host_json`, written as the expectation
/// files are: the hello (or `refused: <text>`), then a `warning: <text>` line for each warning.
fn made(host_json: &str) -> String {
    let host: Value = serde_json::from_str(host_json).unwrap();
    let os = text(&host["platform"], "os");
    let arch = text(&host["platform"], "arch");
    let mut commands = FakeCommands::default();
    for (line, answer) in host["commands"].as_object().unwrap() {
        commands = match answer.get("ok") {
            Some(ok) => commands.with(line, Ok(ok.as_str().unwrap())),
            None => commands.with(line, Err(answer["err"].as_str().unwrap())),
        };
    }
    let mut files = FakeFiles::default();
    for (path, content) in host["files"].as_object().unwrap() {
        files = files.with(path, content.as_str().unwrap());
    }
    for (path, facts) in host["facts"].as_object().unwrap() {
        files = files.with_facts(
            path,
            FileFacts {
                regular: facts["regular"].as_bool().unwrap(),
                mode: u32::try_from(facts["mode"].as_u64().unwrap()).unwrap(),
                uid: u32::try_from(facts["uid"].as_u64().unwrap()).unwrap(),
                bytes: text(facts, "text").as_bytes().to_vec(),
            },
        );
    }
    let words = host["args"]
        .as_array()
        .unwrap()
        .iter()
        .map(|word| word.as_str().unwrap());
    let cli = Cli::try_parse_from(std::iter::once("js-agent").chain(words)).unwrap();
    let site = js_agent::xcode::Site {
        applications: Path::new(js_agent::xcode::APPLICATIONS),
        owner: 0,
    };
    let offered = js_agent::offer(
        &cli,
        &platform(os, arch),
        &commands,
        &files,
        no_metal,
        site,
        text(&host, "agent_version"),
        None,
    );
    match offered {
        Err(why) => format!("refused: {why}\n"),
        Ok(prepared) => {
            let mut out = serde_json::to_string(&prepared.hello).unwrap();
            out.push('\n');
            for warning in prepared.warnings {
                out.push_str(&format!("warning: {warning}\n"));
            }
            out
        }
    }
}

/// A Linux host with two A100s offers its CPUs, memory and both devices, with the accelerator
/// derived from them and no capability but `os` and `arch`.
/// It catches a hello that drops a device, mis-derives the accelerator, or reports a
/// capability the host does not have.
#[test]
fn a_host_with_two_a100s_offers_what_it_has() {
    let (host, expect) = fixture!("linux_two_a100");
    assert_eq!(made(host), expect);
}

/// A host that limits itself reports the lowest limit of its cgroup path (a CPU quota at one
/// level, a memory limit at another, `max` elsewhere), the CPUs it may run on, its swap and
/// zswap, the disk of its scratch root less the low-water mark, the id of a root-owned facts
/// file, its labels and capabilities, and a failed GPU probe as a warning; `--cpu-millis`
/// lowers the CPUs again.
/// It catches a limit read from the wrong level, a flag that does not lower, a disk figure
/// that forgets the low-water mark, and a GPU failure that stops the hello.
#[test]
fn a_limited_host_reports_its_lowest_limits_and_the_flags() {
    let (host, expect) = fixture!("linux_limited");
    assert_eq!(made(host), expect);
}

/// Without a host id flag the id is `h-` and the first 16 bytes of the SHA-256 of a salt and
/// the machine id; a cgroup v1 host warns that its limits are not read; a host whose
/// `nvidia-smi` prints nothing has no GPU.
/// It catches an id that is the machine id itself, a missing warning, and a GPU invented from
/// an empty listing.
#[test]
fn a_host_without_an_id_flag_registers_under_the_hash_of_its_machine_id() {
    let (host, expect) = fixture!("linux_machine_id");
    assert_eq!(made(host), expect);
}

/// A flag that raises the GPU count above the detected one is refused by name.
/// It catches a flag that is taken as given when it is more than the host has.
#[test]
fn a_gpu_flag_above_the_detected_count_is_refused() {
    let (host, expect) = fixture!("linux_gpus_raised");
    assert_eq!(made(host), expect);
}

/// A capability the agent detects (`os`) cannot be set by a flag.
/// It catches an operator's flag that overwrites a detected capability.
#[test]
fn a_flag_that_sets_a_detected_capability_is_refused() {
    let (host, expect) = fixture!("linux_detected_key");
    assert_eq!(made(host), expect);
}

/// A facts file owned by a user who is neither root nor the agent's user is refused by name
/// and path, naming the owner's uid (4242, which is not the user a test runs as).
/// It catches a host that registers under an id a stranger wrote.
#[test]
fn a_facts_file_owned_by_another_user_is_refused() {
    let (host, expect) = fixture!("linux_facts_foreign_owner");
    assert_eq!(made(host), expect);
}

/// The fixture directory holds the host file and the expectation of each listed fixture and a
/// README, and nothing else.
/// It catches a fixture added to the directory and left out of the list (and so out of both
/// tests), and a listed name whose file is gone.
#[test]
fn the_fixture_directory_holds_the_listed_files() {
    let path = format!("{}/tests/fixtures/hello", env!("CARGO_MANIFEST_DIR"));
    let mut found: Vec<String> = std::fs::read_dir(&path)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect();
    found.sort();
    let mut listed: Vec<String> = FIXTURES
        .iter()
        .flat_map(|name| [format!("{name}.expect.txt"), format!("{name}.host.json")])
        .chain(["README.md".to_owned()])
        .collect();
    listed.sort();
    assert_eq!(found, listed);
}
