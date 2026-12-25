//! The packaged crun unit's order on the node's tierstore, applied by real systemd: the agent's
//! start job waits while an instance of tierstore is still starting, the agent's start check then
//! finds the mount root tierstore made, and a hand-over from one instance to the other neither
//! stops nor starts the agent.
//!
//! The agent's unit is made of the dependencies of the packaged unit's `[Unit]` section that name
//! a tierstore instance, with those names changed to the instances of a template of this test's
//! own; its process is a oneshot that checks the mount root as the agent's start check does (an
//! existing directory, or exit 2) and writes what it found to a file the test reads. The
//! template stands in for tierstore's unit as one that reports a start finished once the mount is
//! served (`Type=notify`): its process makes the root only once the test writes to a FIFO of its
//! instance, and then sends `READY=1`. The test holds each instance's start on its FIFO, so the
//! order is read from systemd's job queue while the instance is starting, not raced against a
//! clock. Needs root and systemd; the crun-runtime workflow runs it.

use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::Command;

/// The unit the package installs at `/usr/lib/systemd/system/js-agent-crun.service`.
const PACKAGED_UNIT: &str = "../../packaging/js-agent/deb/js-agent-crun.service";
const UNIT_DIR: &str = "/run/systemd/system";
/// The dependencies of `[Unit]` that can name another unit.
const DEPENDENCIES: [&str; 7] = [
    "After",
    "BindsTo",
    "PartOf",
    "Requires",
    "Requisite",
    "Upholds",
    "Wants",
];

fn packaged(path: &str) -> String {
    fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join(path))
        .unwrap_or_else(|e| panic!("read {path}: {e}"))
}

/// What `systemctl args` printed, failing the test, with what it said, when it fails.
fn systemctl(args: &[&str]) -> String {
    let out = Command::new("systemctl")
        .args(args)
        .output()
        .unwrap_or_else(|e| panic!("run systemctl: {e}"));
    assert!(
        out.status.success(),
        "systemctl {args:?}: {}: {}",
        out.status,
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).into_owned()
}

/// The value systemd gives `property` of `unit`.
fn property(unit: &str, property: &str) -> String {
    systemctl(&["show", "--property", property, "--value", unit])
        .trim()
        .to_owned()
}

/// The `[Unit]` lines of the packaged unit's dependencies on a tierstore instance, the instance
/// names changed by `rename`: a dependency of the packaged unit on any other unit is left out.
fn tierstore_dependencies(unit: &str, rename: impl Fn(&str) -> String) -> String {
    let mut section = "";
    let mut out = String::new();
    for line in unit.lines().map(str::trim) {
        if line.starts_with('[') {
            section = line;
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        if section != "[Unit]" || !DEPENDENCIES.contains(&key) {
            continue;
        }
        let names: Vec<String> = value
            .split_whitespace()
            .filter(|name| name.starts_with("tierstore@"))
            .map(&rename)
            .collect();
        if !names.is_empty() {
            out.push_str(&format!("{key}={}\n", names.join(" ")));
        }
    }
    out
}

/// The queued job of `unit` in `systemctl list-jobs --after --before`, as its state (`waiting`
/// or `running`) and the jobs listed below it, each as its `(<unit>/<type>)`; `None` when no job
/// of `unit` is queued. The jobs below a job are those it waits for and those waiting for it; the
/// word systemctl puts before each (`waiting for job` or `blocking job`) is not read, since
/// systemd 255 prints the two the other way round from 257. A `waiting` job with no other job
/// waiting for it waits for exactly the jobs listed below it.
fn queued(jobs: &str, unit: &str) -> Option<(String, Vec<String>)> {
    let mut lines = jobs.lines();
    while let Some(line) = lines.next() {
        let words: Vec<&str> = line.split_whitespace().collect();
        if words.get(1) != Some(&unit) {
            continue;
        }
        let state = words.get(3).map_or_else(String::new, |s| (*s).to_owned());
        let mut related = Vec::new();
        for below in lines.by_ref() {
            let Some((_, rest)) = below.split_once(" job ") else {
                break;
            };
            let job = rest
                .find('(')
                .and_then(|open| {
                    rest[open..]
                        .find(')')
                        .map(|close| &rest[open..=open + close])
                })
                .unwrap_or_else(|| panic!("a job's unit and type in {below:?}"));
            related.push(job.to_owned());
        }
        return Some((state, related));
    }
    None
}

/// Starts `instance` and the agent as boot does, without waiting, and asserts that the agent's
/// start job then waits for the instance's start job, which is held on its FIFO.
fn start_both_and_see_the_agent_wait(instance: &str, agent: &str, dependencies: &str) {
    systemctl(&["start", "--no-block", instance]);
    systemctl(&["start", "--no-block", agent]);
    let jobs = systemctl(&["list-jobs", "--after", "--before", "--no-legend", "--plain"]);
    assert_eq!(
        queued(&jobs, agent),
        Some(("waiting".to_owned(), vec![format!("({instance}/start)")])),
        "the agent's start job does not wait for the starting instance {instance}; the unit's \
         tierstore dependencies are {dependencies:?}, the jobs:\n{jobs}"
    );
}

/// Writes one line into the FIFO at `path` and keeps it open: opened for reading and writing, the
/// open does not wait for a reader, and the line stays in the pipe until the instance's process
/// opens the FIFO and reads it, as long as the returned file is open.
fn release(path: &Path) -> fs::File {
    let mut fifo = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(path)
        .unwrap_or_else(|e| panic!("open {}: {e}", path.display()));
    fifo.write_all(b"go\n")
        .unwrap_or_else(|e| panic!("write {}: {e}", path.display()));
    fifo
}

/// Stops and removes the units and the test's directory, and reloads systemd.
struct Units {
    files: Vec<PathBuf>,
    names: Vec<String>,
    dir: PathBuf,
}

impl Drop for Units {
    fn drop(&mut self) {
        for name in &self.names {
            let _ = Command::new("systemctl").args(["stop", name]).status();
            let _ = Command::new("systemctl")
                .args(["reset-failed", name])
                .status();
        }
        for file in &self.files {
            let _ = fs::remove_file(file);
        }
        let _ = Command::new("systemctl").arg("daemon-reload").status();
        let _ = fs::remove_dir_all(&self.dir);
    }
}

/// Proves, in real systemd, that the packaged unit's dependencies on tierstore hold the agent's
/// start while an instance of tierstore is still starting, so the agent's start check finds the
/// mount root at its first start; that a start of the agent starts neither instance; and that a
/// hand-over, the other instance started and the first one stopped, leaves the agent running,
/// neither stopped nor started again; and that the agent waits in the same way for the other
/// instance, when that one is starting.
///
/// Catches a unit with no order on tierstore (the agent's start job is not waiting for the
/// instance's, and its check runs before the root is there), an order on one instance alone (the
/// instance of the hand-over is not waited for), a `Wants=` (the agent's start starts the idle
/// instance), and a `Requires=`, `BindsTo=` or `PartOf=` (the end of the hand-over stops the agent).
#[test]
#[ignore = "real systemd units, as root: run by the crun-runtime workflow"]
fn the_agent_starts_after_tierstore_serves_its_mount_and_outlives_a_hand_over() {
    let pid = std::process::id();
    let template = format!("js-tier-probe-{pid}@.service");
    let instance = |letter: &str| format!("js-tier-probe-{pid}@{letter}.service");
    let (tier_a, tier_b) = (instance("a"), instance("b"));
    let agent = format!("js-tier-probe-agent-{pid}.service");
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(format!("tier-order-probe-{pid}"));
    let _ = fs::remove_dir_all(&dir);
    let fs_root = dir.join("fs");
    fs::create_dir_all(&fs_root).expect("make the probe's directories");
    for letter in ["a", "b"] {
        rustix::fs::mknodat(
            rustix::fs::CWD,
            dir.join(format!("go-{letter}")),
            rustix::fs::FileType::Fifo,
            rustix::fs::Mode::from_raw_mode(0o600),
            0,
        )
        .expect("make an instance's FIFO");
    }
    let root = fs_root.join("put");
    let found = dir.join("found");
    let template_path = Path::new(UNIT_DIR).join(&template);
    let agent_path = Path::new(UNIT_DIR).join(&agent);
    let _units = Units {
        files: vec![template_path.clone(), agent_path.clone()],
        names: vec![agent.clone(), tier_a.clone(), tier_b.clone()],
        dir: dir.clone(),
    };

    // tierstore's stand-in: the mount root is made once the instance's FIFO is written, and the
    // start is finished at the READY=1 sent after it, by the main process (`systemd-notify
    // --exec`, systemd 254 or newer, sends it and then becomes the command after the `;`).
    let template_text = format!(
        "[Service]\nType=notify\nExecStart=/bin/sh -c 'read -r _ < {go}-%i && mkdir -p {root} && exec systemd-notify --ready --exec \";\" sleep infinity'\n",
        go = dir.join("go").display(),
        root = root.display(),
    );
    fs::write(&template_path, template_text).expect("write the template");

    // The agent: the packaged dependencies on tierstore, and the start check of the mount root.
    let packaged_unit = packaged(PACKAGED_UNIT);
    let dependencies = tierstore_dependencies(&packaged_unit, |name| {
        let letter = name
            .strip_prefix("tierstore@")
            .and_then(|rest| rest.strip_suffix(".service"))
            .unwrap_or_else(|| panic!("an instance of tierstore@.service: {name}"));
        instance(letter)
    });
    let agent_text = format!(
        "[Unit]\n{dependencies}[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/bin/sh -c 'if test -d {root}; then echo found >> {found}; else echo missing >> {found}; exit 2; fi'\n",
        root = root.display(),
        found = found.display(),
    );
    fs::write(&agent_path, agent_text).expect("write the agent's unit");
    systemctl(&["daemon-reload"]);

    // As at boot: tierstore's instance and the agent are both being started.
    start_both_and_see_the_agent_wait(&tier_a, &agent, &dependencies);
    assert!(
        !found.exists(),
        "the agent's start check ran while the instance was starting"
    );

    let gate_a = release(&dir.join("go-a"));
    systemctl(&["start", &agent]);
    drop(gate_a);
    assert_eq!(
        fs::read_to_string(&found).expect("the agent's start check ran"),
        "found\n",
        "the agent's start check did not find the mount root at its one start"
    );
    assert_eq!(property(&tier_a, "ActiveState"), "active");
    assert_eq!(
        property(&tier_b, "ActiveState"),
        "inactive",
        "the agent's start started the idle instance"
    );

    // A hand-over: the other instance starts and serves, and the first one ends.
    let invocation = property(&agent, "InvocationID");
    let gate_b = release(&dir.join("go-b"));
    systemctl(&["start", &tier_b]);
    drop(gate_b);
    systemctl(&["stop", &tier_a]);
    assert_eq!(property(&tier_b, "ActiveState"), "active");
    assert_eq!(
        property(&agent, "ActiveState"),
        "active",
        "the hand-over stopped the agent"
    );
    assert_eq!(
        property(&agent, "InvocationID"),
        invocation,
        "the hand-over started the agent again"
    );
    assert_eq!(
        fs::read_to_string(&found).expect("the agent's record"),
        "found\n"
    );

    // The other instance is the one that starts with the agent: the agent waits for it too, and
    // its start starts the first one, now idle, no more than it started this one.
    systemctl(&["stop", &agent, &tier_b]);
    start_both_and_see_the_agent_wait(&tier_b, &agent, &dependencies);
    let gate_b = release(&dir.join("go-b"));
    systemctl(&["start", &agent]);
    drop(gate_b);
    assert_eq!(
        fs::read_to_string(&found).expect("the agent's record"),
        "found\nfound\n"
    );
    assert_eq!(
        property(&tier_a, "ActiveState"),
        "inactive",
        "the agent's start started the idle instance"
    );
}
