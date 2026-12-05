//! What a host gives the update hook, laid out as hostkeeper lays it out, and a run of one of its
//! steps as hostkeeper runs it: the package's own `js-agent update-hook <step> [<staged>] --params
//! <file>` (the staged release given to `prepare` alone), its exit status and the last line of
//! its standard output (the report), with the stand-in of systemd served while it runs.
//!
//! The layout is below the root's /var/lib, whose directories are root's: the hook holds every
//! directory above its state directory to be root's and not writable by others, and the state
//! directory to be root's alone (the driver is root in its own user namespace, namespace.rs).
//! There are two releases: the previous one, which the release link names, and the staged one.
//! Each is the package's agent (`bin/js-agent`, a link to the program the package put under the
//! root) and a unit (`units/js-agent-crun.service`): the previous release's is the package's own,
//! and a scenario writes the staged one. The runner puts one package at each path, so the
//! previous release's agent is the package's own program, and its version in the params is the
//! target's with `-previous` after it (the hook refuses a target that is the version it
//! replaces); what the hook reads of the previous agent is its `stops:` line, which is the
//! package's.

use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

use serde_json::Value;

use crate::host::{directory, put};

/// The unit the package installs for the crun runtime, which the params name.
pub const UNIT: &str = "js-agent-crun.service";

/// The params' `defer_retry_secs`: the bound a deferred step names for its next try.
pub const DEFER_RETRY_SECS: u64 = 240;

/// The params' `drain_wait_secs`: the agent's own drain wait, which an update that drains under
/// its own bound does not wait for.
pub const DRAIN_WAIT_SECS: u64 = 3600;

/// How many looks, [`LOOK`] apart, a step has to end before the driver kills it (about 15
/// minutes): a ceiling on a hung step, far above every bound the params give a step the driver
/// runs, not a pass condition.
const STEP_LOOKS: u32 = 9000;

/// The pause between two looks at a running step, in which the stand-in's requests are served.
const LOOK: Duration = Duration::from_millis(100);

/// The update as the host has it.
pub struct Update {
    /// The directory of the update's files.
    pub work: PathBuf,
    /// The hook's state directory, where its record is.
    pub state: PathBuf,
    /// The agent's state root.
    pub state_root: PathBuf,
    /// The previous release, which the link names before the cutover.
    pub previous: PathBuf,
    /// The staged release.
    pub staged: PathBuf,
    /// The release link.
    pub link: PathBuf,
    /// The params file.
    pub params: PathBuf,
    /// The host's flags file as the hook reads it.
    pub flags: PathBuf,
}

impl Update {
    /// Lays the update out below `root`'s /var/lib, in a directory of the scenario `name`'s own:
    /// both releases of `program` with the package's unit `unit_text` (a scenario writes the
    /// staged one again), the link on the previous one, the state directory and the agent's
    /// state root, and the params of an update to `target`.
    pub fn lay_out(
        root: &Path,
        program: &Path,
        unit_text: &str,
        target: &str,
        name: &str,
    ) -> Update {
        let work = root.join(format!(
            "var/lib/js-blackbox-update-{}-{name}",
            std::process::id()
        ));
        directory(&work, 0o755);
        let update = Update {
            state: work.join("state"),
            state_root: work.join("state-root"),
            previous: work.join("previous"),
            staged: work.join("staged"),
            link: work.join("current"),
            params: work.join("params.toml"),
            flags: work.join("flags"),
            work,
        };
        directory(&update.state, 0o700);
        directory(&update.state_root, 0o700);
        for release in [&update.previous, &update.staged] {
            directory(&release.join("bin"), 0o755);
            directory(&release.join("units"), 0o755);
            symlink(program, release.join("bin/js-agent"))
                .unwrap_or_else(|e| panic!("link {}/bin/js-agent: {e}", release.display()));
            put(&release.join("units").join(UNIT), unit_text, 0o644);
        }
        update.point_link(&update.previous.clone());
        put(&update.params, update.params_text(target), 0o600);
        update
    }

    fn params_text(&self, target: &str) -> String {
        let t = |p: &Path| p.display().to_string();
        format!(
            "cordon_lease_secs = 60
cordon_max_secs = 17355
drain_wait_secs = {DRAIN_WAIT_SECS}
defer_retry_secs = {DEFER_RETRY_SECS}
release_link = \"{link}\"
unit = \"{UNIT}\"
state_dir = \"{state}\"
flags_file = \"{flags}\"
state_root = \"{state_root}\"
# Required by releases whose hook read a join token; a host with its own certificate never
# has the file, and the hook of later releases ignores the key.
token_file = \"{token}\"
runtime = \"crun\"
prepare_timeout_secs = 3900
cutover_timeout_secs = 4320
verify_timeout_secs = 615
rollback_timeout_secs = 8220
cleanup_timeout_secs = 120
verify_deadline_secs = 9000
\"updater.artifact_digest\" = \"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"
\"updater.staged_release\" = \"{staged}\"
\"updater.target_version\" = \"{target}\"
\"updater.previous_release\" = \"{previous}\"
\"updater.previous_version\" = \"{target}-previous\"
",
            link = t(&self.link),
            state = t(&self.state),
            flags = t(&self.flags),
            state_root = t(&self.state_root),
            token = t(&self.work.join("token")),
            staged = t(&self.staged),
            previous = t(&self.previous),
        )
    }

    /// Writes the staged release's unit.
    pub fn stage_unit(&self, text: &str) {
        put(&self.staged.join("units").join(UNIT), text, 0o644);
    }

    /// Writes the host's flags file as the hook reads it.
    pub fn write_flags(&self, text: &str) {
        put(&self.flags, text, 0o600);
    }

    /// Points the release link at `release`, as hostkeeper does before the cutover (the staged
    /// release) and before the rollback (the previous one).
    pub fn point_link(&self, release: &Path) {
        let _ = fs::remove_file(&self.link);
        symlink(release, &self.link)
            .unwrap_or_else(|e| panic!("link {}: {e}", self.link.display()));
    }

    /// The hook's record, `None` when there is none.
    ///
    /// # Errors
    ///
    /// When there is a record that is not JSON.
    pub fn record(&self) -> Result<Option<Value>, String> {
        let path = self.state.join("record.json");
        match fs::read_to_string(&path) {
            Ok(text) => serde_json::from_str(&text)
                .map(Some)
                .map_err(|e| format!("the record {}: {e}: {text}", path.display())),
            Err(_) => Ok(None),
        }
    }
}

/// A boolean of the record at `pointer` (`/cordon/placed`): a key the record leaves out is
/// false, as the hook writes it.
pub fn flag(record: &Value, pointer: &str) -> bool {
    record
        .pointer(pointer)
        .and_then(Value::as_bool)
        .unwrap_or(false)
}

/// How a step ended.
#[derive(Debug)]
pub struct Ran {
    /// The exit status; -1 when it was killed at the driver's ceiling or by a signal.
    pub code: i32,
    /// The last line of its standard output.
    pub line: String,
    /// That line read as JSON (`Null` when it is not).
    pub report: Value,
}

impl Ran {
    /// The report's string field `key`, empty when it has none.
    pub fn text(&self, key: &str) -> &str {
        self.report
            .get(key)
            .and_then(Value::as_str)
            .unwrap_or_default()
    }

    /// Holds that the step exited `code` with the reason `reason` (`None`: no reason).
    ///
    /// # Errors
    ///
    /// What it did instead.
    pub fn ended(&self, step: &str, code: i32, reason: Option<&str>) -> Result<(), String> {
        let said = self.report.get("reason").and_then(Value::as_str);
        match self.code == code && said == reason {
            true => Ok(()),
            false => Err(format!(
                "{step}: wanted exit {code} with reason {reason:?}; got exit {} with reason {said:?}: {}",
                self.code, self.line
            )),
        }
    }
}

/// Runs the hook's `step` of the update with the program `hook`, calling `look` while it runs
/// (every [`LOOK`]), which serves the stand-in's requests and may watch what the step does.
/// Its output is printed on the test's.
pub fn run(hook: &Path, update: &Update, step: &str, look: &mut dyn FnMut()) -> Ran {
    let out = update.work.join(format!("{step}.out"));
    let err = update.work.join(format!("{step}.err"));
    let file =
        |p: &Path| fs::File::create(p).unwrap_or_else(|e| panic!("create {}: {e}", p.display()));
    let mut command = Command::new(hook);
    command.arg("update-hook").arg(step);
    // The staged release is `prepare`'s argument alone; the hook refuses it to any other step.
    if step == "prepare" {
        command.arg(&update.staged);
    }
    let mut child = command
        .arg("--params")
        .arg(&update.params)
        .stdin(Stdio::null())
        .stdout(file(&out))
        .stderr(file(&err))
        .spawn()
        .unwrap_or_else(|e| panic!("start {} update-hook {step}: {e}", hook.display()));
    let mut code = None;
    for _ in 0..STEP_LOOKS {
        look();
        match child.try_wait() {
            Ok(Some(status)) => {
                code = Some(status.code().unwrap_or(-1));
                break;
            }
            Ok(None) => std::thread::sleep(LOOK),
            Err(e) => panic!("the state of update-hook {step}: {e}"),
        }
    }
    let code = code.unwrap_or_else(|| {
        let _ = child.kill();
        let _ = child.wait();
        println!(
            "driver: update-hook {step} had not ended at the driver's ceiling, and was killed"
        );
        -1
    });
    // The step's last requests, made just before it ended.
    look();
    let stdout = fs::read_to_string(&out).unwrap_or_default();
    let stderr = fs::read_to_string(&err).unwrap_or_default();
    print!("{stdout}");
    eprint!("{stderr}");
    let line = stdout
        .trim_end()
        .lines()
        .next_back()
        .unwrap_or_default()
        .to_owned();
    let report = serde_json::from_str(&line).unwrap_or(Value::Null);
    println!("driver: update-hook {step} exited {code}");
    Ran { code, line, report }
}
