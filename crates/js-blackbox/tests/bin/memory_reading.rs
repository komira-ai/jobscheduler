//! The driver of the memory-reading test of the released js-agent: the program the Buck2 target
//! `//crates/js-blackbox:memory_reading` (a buildrules `blackbox_test` with `vm_image`) runs as
//! the root user of a VM's guest of its own, once the blackbox runner has put the js-agent `.deb`
//! (and the `uidmap` its crun runtime needs, which the guest lacks) onto the guest's root. The
//! runner calls it with one argument, the root the packages were put onto (`/`); the test is its
//! exit status.
//!
//! The contract: the host memory the agent reports in each heartbeat (`host_nonfile_bytes` of its
//! `load`) is the memory the kernel cannot take back, `MemTotal - MemFree - (Buffers + Cached -
//! Shmem) - SReclaimable`, never below 0, so a host whose memory is reclaimable slab and page
//! cache is not read as full and its jobs are not refused for it.
//!
//! The driver installs the package as a host has it (guest/system.rs), binds the first of the
//! fixtures (`js_blackbox::FIXTURES`) over `/proc/meminfo`, the fixed path the agent reads, and
//! starts the package's own unit, pointed at a stand-in in the job service's place
//! (guest/standin.rs) that reads its heartbeats. While the agent runs it binds each next fixture
//! over the one before, so the reading changes under it. It waits until the stand-in has heard
//! `READINGS_EACH` heartbeats carrying each fixture's reading, then judges every heartbeat heard
//! (`js_blackbox::reading_problems`): each must carry its fixture's reading exactly, or, before
//! that came, the reading of the fixture before. The agent runs its jobs mode (its crun runtime
//! sends the readings); no job is started.
//!
//! It is a `[[bin]]` (Cargo.toml) and not a test target because buildrules compiles every test
//! target with libtest's harness, whose `main` would take the root for a test name filter. It is
//! not shipped, and nothing but the runner calls it: any other command line is refused.

use std::process::ExitCode;

#[cfg(target_os = "linux")]
#[path = "guest/agent.rs"]
mod agent;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the stand-in's module; this driver starts no job, so it queues no command and reads no job's end"
)]
#[path = "guest/standin.rs"]
mod standin;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the guest's module; this driver reads no cgroup and no unit's properties"
)]
#[path = "guest/system.rs"]
mod system;

/// What a run that is not the blackbox runner's says.
const NOT_THE_RUNNER: &str = "js-blackbox-memory-reading: usage: js-blackbox-memory-reading ROOT (an absolute path); the test is the Buck2 target //crates/js-blackbox:memory_reading, run with `buck2 test` on the build farm in a VM";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.as_slice() {
        [root] if root.starts_with('/') => drive(std::path::Path::new(root)),
        _ => {
            eprintln!("{NOT_THE_RUNNER}");
            ExitCode::from(2)
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn drive(_root: &std::path::Path) -> ExitCode {
    eprintln!("js-blackbox-memory-reading: the test runs in a Linux guest only");
    ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
fn drive(root: &std::path::Path) -> ExitCode {
    match reading(root) {
        Ok(lines) => {
            for line in lines {
                println!("memory-reading: {line}");
            }
            println!("memory-reading: passed");
            ExitCode::SUCCESS
        }
        Err(problems) => {
            for problem in &problems {
                eprintln!("memory-reading: FAILED: {problem}");
            }
            eprintln!(
                "memory-reading: the agent's journal:\n{}",
                system::journal(system::UNIT)
            );
            ExitCode::FAILURE
        }
    }
}

/// Where the fixtures are written before each is bound: the guest's `/run`, a tmpfs.
#[cfg(target_os = "linux")]
const FIXTURE_DIR: &str = "/run/js-blackbox/meminfo";

/// The file the agent reads the host's memory from.
#[cfg(target_os = "linux")]
const PROC_MEMINFO: &str = "/proc/meminfo";

/// How long each fixture's readings may take to come: the agent's sample window is its heartbeat,
/// so it is many heartbeats.
#[cfg(target_os = "linux")]
const READINGS_WITHIN: std::time::Duration = std::time::Duration::from_secs(120);

/// The run: the lines said on a pass, or every problem found.
#[cfg(target_os = "linux")]
fn reading(root: &std::path::Path) -> Result<Vec<String>, Vec<String>> {
    use js_blackbox::{FIXTURES, READINGS_EACH, Seen, reading_problems};
    use std::path::Path;

    let one = |why: String| vec![why];
    system::install(root).map_err(one)?;
    std::fs::create_dir_all(FIXTURE_DIR).map_err(|e| one(format!("make {FIXTURE_DIR}: {e}")))?;
    let mut files = Vec::new();
    for (at, fixture) in FIXTURES.iter().enumerate() {
        let file = Path::new(FIXTURE_DIR).join(at.to_string());
        std::fs::write(&file, fixture.meminfo.text())
            .map_err(|e| one(format!("write {}: {e}", file.display())))?;
        files.push(file);
    }
    system::bind(&files[0], Path::new(PROC_MEMINFO)).map_err(one)?;
    let standin = standin::Standin::start().map_err(one)?;
    agent::start(&standin, &[]).map_err(one)?;
    agent::hello(&standin).map_err(one)?;
    let mut said = Vec::new();
    for (at, fixture) in FIXTURES.iter().enumerate() {
        if at > 0 {
            // The mark moves first: a heartbeat that comes between the two may carry the
            // reading of the fixture before, which the judge allows until this one's has come.
            standin.mark(at);
            system::bind(&files[at], Path::new(PROC_MEMINFO)).map_err(one)?;
        }
        let want = fixture.meminfo.held_bytes();
        agent::wait(
            &format!(
                "{READINGS_EACH} heartbeats with the reading {want} of the fixture `{}`",
                fixture.name
            ),
            READINGS_WITHIN,
            &mut || {
                let heard = standin.heard();
                let mine: Vec<Option<u64>> = heard
                    .beats
                    .iter()
                    .filter(|beat| beat.bound == at)
                    .map(|beat| beat.host_nonfile_bytes)
                    .collect();
                let count = mine.iter().filter(|got| **got == Some(want)).count();
                if count >= READINGS_EACH {
                    Seen::Yes
                } else {
                    Seen::No(format!(
                        "{count} so far; this fixture's heartbeats carried {mine:?}"
                    ))
                }
            },
        )
        .map_err(|why| {
            let mut problems = reading_problems(&FIXTURES, &standin.heard().beats);
            problems.push(why);
            problems
        })?;
        said.push(format!(
            "the fixture `{}` bound: the agent reported {want} bytes",
            fixture.name
        ));
    }
    let problems = reading_problems(&FIXTURES, &standin.heard().beats);
    if !problems.is_empty() {
        return Err(problems);
    }
    let gap = FIXTURES[1].meminfo.held_bytes() - FIXTURES[0].meminfo.held_bytes();
    said.push(format!(
        "the twin with no reclaimable slab read {gap} bytes more, its slab exactly"
    ));
    said.push(format!("{} heartbeats judged", standin.heard().beats.len()));
    Ok(said)
}
