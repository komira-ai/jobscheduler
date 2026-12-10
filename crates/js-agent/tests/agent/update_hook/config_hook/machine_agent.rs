//! The config hook on a machine reads the agent its unit runs off the unit's main process:
//! `systemctl show` names the process, the program it runs and the program its command line
//! names print their `stops:` words, and its command line is parsed as the agent parses it,
//! the flags file read as it is now. Here the processes are a scratch directory and the
//! programs a fake; the step is a `rollback`. The flags file names no host certificate, so no
//! lease can be made as the host: the rollback's wait for the hello, on the test's clock, ends at
//! its bound saying why.

use std::cell::RefCell;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use js_agent::CommandRunner;
use js_agent::lifecycle::handover;
use js_agent::update_hook::config::{Done, HELLO_WAIT_SECS, Params, Record, Tools, run_on};
use js_agent::update_hook::{Machine, Outcome, SYSTEMCTL, Step};

use super::super::step_rig::as_root;
use super::rig::{NO_CERTIFICATE, Ticks, UnitScript, text};
use crate::support::Scratch;

/// The main process the fake `systemctl show` names.
const PID: &str = "4242";

/// What an agent that hands over in place prints to `--version`.
const IN_PLACE: &str = "js-agent 1.4.0\nruntimes: docker crun\nstops: drain handover in-place\n";

/// One machine: params over a scratch tree, the agent's state root (a private directory), the
/// flags file, the directory of the processes and the program the command line names.
struct Host {
    _files: Scratch,
    params: Params,
    proc: PathBuf,
    program: PathBuf,
}

impl Host {
    fn new(name: &str, flags: &[&str]) -> Host {
        let files = Scratch::new(name);
        let root = files.path("tree");
        fs::create_dir_all(&root).unwrap();
        let params = Params::parse(&text(&root.display().to_string(), 600, 300, 600)).unwrap();
        for dir in [&params.state_root, &params.state_dir] {
            fs::create_dir_all(dir).unwrap();
            fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let record = Record {
            session_read: true,
            restart_begun: true,
            restarted: true,
            ..Record::new(&params)
        };
        let record = serde_json::to_vec(&record).unwrap();
        fs::write(params.state_dir.join("record.json"), record).unwrap();
        fs::write(&params.flags_file, format!("{}\n", flags.join("\n"))).unwrap();
        fs::set_permissions(&params.flags_file, fs::Permissions::from_mode(0o600)).unwrap();
        let proc = files.path("proc");
        fs::create_dir_all(proc.join(PID)).unwrap();
        Host {
            program: files.path("bin/js-agent"),
            _files: files,
            params,
            proc,
        }
    }

    /// Writes the command line of the main process: the program, then `args`, each ended by a
    /// NUL (the last one too when `ended`).
    fn command_line(&self, args: &[&str], ended: bool) {
        let mut line = self.program.display().to_string();
        for arg in args {
            line.push('\0');
            line.push_str(arg);
        }
        if ended {
            line.push('\0');
        }
        fs::write(self.proc.join(PID).join("cmdline"), line).unwrap();
    }

    /// The command line of the packaged unit, on this host's flags file and state root.
    fn agent_line(&self) -> Vec<String> {
        vec![
            "--flags-file".to_owned(),
            self.params.flags_file.display().to_string(),
            "--state-root".to_owned(),
            self.params.state_root.display().to_string(),
        ]
    }

    /// Runs `rollback` over `programs` and a unit that is active.
    fn rollback(&self, programs: &Programs<'_>) -> (Done, Vec<String>) {
        let own = || Ok("web-04".to_owned());
        let machine = Machine {
            stat: &as_root,
            own_host_id: &own,
            ..Machine::system()
        };
        let units = UnitScript::default();
        let tools = Tools {
            units: &units,
            clock: &Ticks::default(),
            runner: programs,
            proc: &self.proc,
        };
        let done = run_on(Step::Rollback, None, &self.params, &machine, &tools);
        let calls = units
            .log
            .borrow()
            .iter()
            .filter(|call| *call != "show")
            .cloned()
            .collect();
        (done, calls)
    }
}

/// The flags of the host: a server and a pool, and `extra`.
fn flags(extra: &[&'static str]) -> Vec<&'static str> {
    let mut flags = vec![
        "--server=https://js.example:7300",
        "--pool=farm",
        "--host-id=web-04",
    ];
    flags.extend_from_slice(extra);
    flags
}

/// The programs of a machine: `systemctl show` answers `shown`, the running program and the
/// program the command line names print `running` and `next` (a failure when `None`), and
/// `systemctl kill` takes the request. Every call is logged.
struct Programs<'a> {
    host: &'a Host,
    shown: Result<&'static str, &'static str>,
    running: Option<&'static str>,
    next: Option<&'static str>,
    log: RefCell<Vec<String>>,
}

impl<'a> Programs<'a> {
    fn new(host: &'a Host) -> Programs<'a> {
        Programs {
            host,
            shown: Ok("4242\n"),
            running: Some(IN_PLACE),
            next: Some(IN_PLACE),
            log: RefCell::default(),
        }
    }
}

impl CommandRunner for Programs<'_> {
    fn run(&self, program: &str, args: &[&str]) -> Result<String, String> {
        self.log
            .borrow_mut()
            .push(format!("{program} {}", args.join(" ")));
        let exe = self.host.proc.join(PID).join("exe");
        let printed = |text: Option<&str>| {
            text.map(str::to_owned)
                .ok_or_else(|| format!("{program} died"))
        };
        match (program, args.first().copied()) {
            (SYSTEMCTL, Some("show")) => {
                assert_eq!(
                    args,
                    [
                        "show",
                        "--property=MainPID",
                        "--value",
                        "--",
                        super::rig::UNIT
                    ]
                );
                self.shown.map(str::to_owned).map_err(str::to_owned)
            }
            (SYSTEMCTL, Some("kill")) => {
                handover::remove(&self.host.params.state_root).unwrap();
                Ok(String::new())
            }
            (_, Some("--version")) if Path::new(program) == exe => printed(self.running),
            (_, Some("--version")) if Path::new(program) == self.host.program => printed(self.next),
            _ => panic!("{program} {args:?} is not one the hook runs"),
        }
    }

    fn run_in(&self, program: &str, _: &[&str], _: &[(&str, &str)]) -> Result<String, String> {
        panic!("the config hook runs {program} with no environment of its own");
    }
}

/// The detail of `done`, which must have one.
fn detail(done: &Done) -> String {
    done.report
        .detail
        .clone()
        .unwrap_or_else(|| panic!("no detail: {done:?}"))
}

/// What a rollback with no host certificate says of the hello: the lease cannot be made as the
/// host, which the wait says when it ends at its bound.
fn no_hello() -> String {
    format!("no hello in {HELLO_WAIT_SECS} s: {NO_CERTIFICATE}")
}

/// What a rollback with no host certificate says after it stopped and started the unit for
/// `why`.
fn restarted(why: &str) -> String {
    format!(
        "the unit was stopped and started (not in place: {why}); {}",
        no_hello()
    )
}

/// Asserts that an agent whose main process runs a program that lists `handover` and
/// `in-place`, whose command line names a program that lists `in-place` and parses as the
/// agent's flags on the params' state root with jobs on crun, has the files handed over in
/// place: the signal is sent and the unit neither stopped nor started. The command line is read
/// with and without a NUL after its last word.
///
/// Catches an agent looked at through another process than the unit's main one, a command line
/// split wrongly (the state root would not match), and a program run again looked for under
/// the wrong path.
#[test]
fn an_agent_read_off_its_main_process_takes_the_files_in_place() {
    for ended in [true, false] {
        let host = Host::new("config-machine-agent-in-place", &flags(&[]));
        let line = host.agent_line();
        host.command_line(&line.iter().map(String::as_str).collect::<Vec<_>>(), ended);
        let programs = Programs::new(&host);
        let (done, calls) = host.rollback(&programs);
        assert_eq!(done.outcome, Outcome::Success, "{done:?}");
        assert_eq!(
            detail(&done),
            format!(
                "the agent took the files in place: its jobs were handed over to its program run \
                 again, and the unit was not stopped; {}",
                no_hello()
            )
        );
        assert!(calls.is_empty(), "{calls:?}");
        let log = programs.log.borrow();
        assert_eq!(log.len(), 4, "{log:?}");
        assert!(log[3].starts_with(&format!("{SYSTEMCTL} kill ")), "{log:?}");
        assert!(
            !host
                .params
                .state_root
                .join(handover::HANDOVER_FILE)
                .exists()
        );
    }
}

/// Asserts that each way the agent cannot be read off its main process has the unit stopped and
/// started, with no signal, and the detail saying why: `systemctl` cannot be run, the unit has
/// no main process (`0`, or an answer that is no number), the command line cannot be read or is
/// not the agent's, and a program run again that cannot be run lists no word.
///
/// Catches a hand-over in place to a process the hook could not read, which would be signalled
/// on a guess.
#[test]
fn an_agent_that_cannot_be_read_off_its_main_process_has_its_unit_restarted() {
    let unit = super::rig::UNIT;
    let host = Host::new("config-machine-agent-show", &flags(&[]));
    let programs = Programs {
        shown: Err("systemctl is down"),
        ..Programs::new(&host)
    };
    let (done, calls) = host.rollback(&programs);
    assert_eq!(
        detail(&done),
        restarted(&format!(
            "cannot read the main process of {unit}: systemctl is down"
        ))
    );
    assert_eq!(calls, ["stop", "start"]);

    for shown in ["0\n", "none\n"] {
        let host = Host::new("config-machine-agent-pid", &flags(&[]));
        let programs = Programs {
            shown: Ok(shown),
            ..Programs::new(&host)
        };
        let (done, _) = host.rollback(&programs);
        assert_eq!(
            detail(&done),
            restarted(&format!("{unit} has no main process")),
            "{shown}"
        );
    }

    let host = Host::new("config-machine-agent-no-line", &flags(&[]));
    let (done, _) = host.rollback(&Programs::new(&host));
    let said = format!(
        "the unit was stopped and started (not in place: cannot read the command line of process \
         {PID} of {unit}: "
    );
    assert!(detail(&done).starts_with(&said), "{done:?}");

    let host = Host::new("config-machine-agent-bad-line", &flags(&[]));
    host.command_line(&["--no-such-flag"], true);
    let (done, _) = host.rollback(&Programs::new(&host));
    let said = format!(
        "the unit was stopped and started (not in place: the command line of process {PID} of \
         {unit}: "
    );
    assert!(detail(&done).starts_with(&said), "{done:?}");

    let host = Host::new("config-machine-agent-next", &flags(&[]));
    let line = host.agent_line();
    host.command_line(&line.iter().map(String::as_str).collect::<Vec<_>>(), true);
    let programs = Programs {
        next: None,
        ..Programs::new(&host)
    };
    let (done, calls) = host.rollback(&programs);
    assert_eq!(
        detail(&done),
        restarted("the program the agent runs again does not list `in-place` on its `stops:` line")
    );
    assert_eq!(calls, ["stop", "start"]);
}

/// Asserts that the flags the agent's command line names, its flags file read as it is now,
/// decide what is asked: no jobs, or the container engine, is no crun; an egress ceiling asks
/// `egress-handover` of both programs; the VM backend asks `vm-handover` of the running one.
///
/// Catches a hand-over in place of runs the program run again cannot adopt, one that cuts the
/// runs' network wiring, and one that leaves VM runs to a program that destroys them.
#[test]
fn the_flags_the_command_line_names_decide_what_is_asked_of_the_agent() {
    let crun = "the agent does not run its jobs on crun";
    for (extra, said) in [
        (&["--no-jobs"][..], crun),
        (
            &[
                "--allow-container-engine",
                "--container-bin=/usr/bin/docker",
            ][..],
            crun,
        ),
        (
            &["--egress=allow-list"][..],
            "the running agent does not list `egress-handover` on its `stops:` line",
        ),
        (
            &["--vm-driver=/usr/libexec/js-agent/js-vmm"][..],
            "the running agent does not list `vm-handover` on its `stops:` line",
        ),
    ] {
        let host = Host::new("config-machine-agent-flags", &flags(extra));
        let line = host.agent_line();
        host.command_line(&line.iter().map(String::as_str).collect::<Vec<_>>(), true);
        let (done, calls) = host.rollback(&Programs::new(&host));
        assert_eq!(detail(&done), restarted(said), "{extra:?}");
        assert_eq!(calls, ["stop", "start"], "{extra:?}");
    }
}
