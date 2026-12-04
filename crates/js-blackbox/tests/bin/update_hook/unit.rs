//! The stand-in of systemd: a `systemctl` at the path the hook runs it by (`/usr/bin/systemctl`,
//! a copy of the driver's own program, which acts as the stand-in when it is run by that name),
//! and the driver's side of it, which keeps the unit's state and does what a stop and a start
//! do to the agent.
//!
//! The farm's job has no systemd. The hook runs `systemctl` with a cleared environment, so the
//! stand-in finds its state at a fixed path in the job's own root ([`STATE`]):
//!
//! - `version`: what `systemctl --version` prints;
//! - `active`: `active` or `inactive`, what `systemctl show -p ActiveState,SubState -- <unit>`
//!   prints the unit as;
//! - `requests`: one line for each call that asks for a change (`stop`, `start`, `kill`), which
//!   the stand-in only writes down; the driver ([`Unit::serve`]) does it, as systemd would, and
//!   then sets `active`. A `start` then waits, as `systemctl start` does, until the unit is
//!   active (at most [`START_LOOKS`] looks, within the hook's own limit on a call).
//!
//! A call the stand-in does not know is written down as `unknown: ...` and exits 1, so a
//! scenario that holds the list of calls sees it.

use std::fs::{self, OpenOptions};
use std::io::Write as _;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use crate::agent::Agent;
use crate::host::{directory, put};

/// Where the stand-in keeps its state (see the module's documentation).
pub const STATE: &str = "/var/lib/js-blackbox-systemctl";

/// Where the hook runs `systemctl` from.
const SYSTEMCTL: &str = "/usr/bin/systemctl";

/// How many looks, [`START_LOOK`] apart, a `start` makes for the unit to be active before it
/// fails as `systemctl start` of a unit that did not come up does: a ceiling, not a pass
/// condition (the driver serves a request within one of its own looks).
const START_LOOKS: u32 = 80;

/// The pause between two looks of a `start`.
const START_LOOK: std::time::Duration = std::time::Duration::from_millis(100);

/// What the stand-in says it is: the systemd of the farm's Ubuntu 24.04, which starts a service's
/// first process outside the unit's own cgroup (older than 258), so an update whose agents hand
/// their runs over may stop and start the unit with the runs left in it.
pub const VERSION: &str = "systemd 255 (255.4-1ubuntu8)\n+PAM +AUDIT +SELINUX +APPARMOR\n";

/// The stand-in: answers the command line `args` (the program's name left out).
pub fn stand_in(args: &[String]) -> ExitCode {
    let state = Path::new(STATE);
    let words: Vec<&str> = args.iter().map(String::as_str).collect();
    match words.as_slice() {
        ["--version"] => print(&fs::read_to_string(state.join("version")).unwrap_or_default()),
        ["show", "-p", "ActiveState,SubState", "--", _] => {
            let active = fs::read_to_string(state.join("active")).unwrap_or_default();
            match active.trim() {
                "active" => print("ActiveState=active\nSubState=running\n"),
                _ => print("ActiveState=inactive\nSubState=dead\n"),
            }
        }
        ["show", "--property=TasksCurrent", "--value", _] => print("0\n"),
        ["start", ..] => match note(state, &args.join(" ")) {
            Ok(()) => started(state),
            Err(e) => unwritten(&e),
        },
        ["stop" | "kill", ..] => match note(state, &args.join(" ")) {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => unwritten(&e),
        },
        _ => {
            let _ = note(state, &format!("unknown: {}", args.join(" ")));
            ExitCode::FAILURE
        }
    }
}

fn print(text: &str) -> ExitCode {
    print!("{text}");
    ExitCode::SUCCESS
}

/// Waits, as `systemctl start` does, until the driver has started the unit.
fn started(state: &Path) -> ExitCode {
    for _ in 0..START_LOOKS {
        let active = fs::read_to_string(state.join("active")).unwrap_or_default();
        if active.trim() == "active" {
            return ExitCode::SUCCESS;
        }
        std::thread::sleep(START_LOOK);
    }
    eprintln!("systemctl (the black-box stand-in): the unit was not started");
    ExitCode::FAILURE
}

/// Writes `line` down at the end of the requests.
fn note(state: &Path, line: &str) -> std::io::Result<()> {
    OpenOptions::new()
        .append(true)
        .create(true)
        .open(state.join("requests"))
        .and_then(|mut file| writeln!(file, "{line}"))
}

/// A request that could not be written down fails.
fn unwritten(e: &std::io::Error) -> ExitCode {
    eprintln!("systemctl (the black-box stand-in): {e}");
    ExitCode::FAILURE
}

/// The unit as the driver keeps it: the requests it has served, and what each stop found.
pub struct Unit {
    state: PathBuf,
    /// The agent's state root, where the hook writes the drain bound file before a stop.
    state_root: PathBuf,
    /// How many request lines are served.
    served: usize,
    /// Every request, in order.
    pub requests: Vec<String>,
    /// For each stop, the drain bound file's text at the stop, `None` when there was none.
    pub stops: Vec<Option<String>>,
}

impl Unit {
    /// Puts the stand-in at [`SYSTEMCTL`] (a copy of `program`, the driver's own), with its
    /// state at [`STATE`], the unit active: the agent runs. `state_root` is the agent's.
    ///
    /// # Panics
    ///
    /// When the stand-in or its state cannot be written.
    pub fn install(program: &Path, state_root: &Path) -> Unit {
        fs::copy(program, SYSTEMCTL)
            .unwrap_or_else(|e| panic!("copy {} to {SYSTEMCTL}: {e}", program.display()));
        fs::set_permissions(SYSTEMCTL, fs::Permissions::from_mode(0o755))
            .unwrap_or_else(|e| panic!("chmod {SYSTEMCTL}: {e}"));
        let state = PathBuf::from(STATE);
        directory(&state, 0o755);
        put(&state.join("version"), VERSION, 0o644);
        put(&state.join("requests"), "", 0o644);
        let unit = Unit {
            state,
            state_root: state_root.to_owned(),
            served: 0,
            requests: Vec::new(),
            stops: Vec::new(),
        };
        unit.set_active(true);
        unit
    }

    fn set_active(&self, active: bool) {
        let word = if active { "active\n" } else { "inactive\n" };
        put(&self.state.join("active"), word, 0o644);
    }

    /// Does what the requests written since the last call ask, in order: a stop stops `agent`
    /// (SIGTERM and the wait for its exit, as the unit's `KillMode=process` stop does) after
    /// noting the drain bound file the hook wrote for it, and a start starts the agent of the
    /// release `link` names, with the same arguments. Says each on the test's output.
    pub fn serve(&mut self, agent: &mut Agent, link: &Path) {
        let text = fs::read_to_string(self.state.join("requests")).unwrap_or_default();
        let fresh: Vec<String> = text.lines().skip(self.served).map(str::to_owned).collect();
        for request in fresh {
            self.served += 1;
            let verb = request.split_whitespace().next().unwrap_or_default();
            match verb {
                "stop" => {
                    let bound = fs::read_to_string(self.state_root.join("drain-bound")).ok();
                    let how = agent.stop();
                    println!(
                        "driver: systemctl {request}: the drain bound file read {bound:?}; the agent stopped: {how}"
                    );
                    self.stops.push(bound);
                    self.set_active(false);
                }
                // A start of a running unit does nothing, as systemd's does not.
                "start" if agent.exited().is_none() => {
                    println!("driver: systemctl {request}: the unit runs already");
                }
                "start" => {
                    agent.restart_with(&link.join("bin/js-agent"));
                    println!(
                        "driver: systemctl {request}: the agent of {} started",
                        link.display()
                    );
                    self.set_active(true);
                }
                _ => println!("driver: systemctl {request}: nothing done"),
            }
            self.requests.push(request);
        }
    }

    /// The requests served so far whose verb is `verb`.
    pub fn asked(&self, verb: &str) -> usize {
        self.requests
            .iter()
            .filter(|r| r.split_whitespace().next() == Some(verb))
            .count()
    }
}
