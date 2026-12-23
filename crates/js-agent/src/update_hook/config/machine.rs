//! The config hook on this machine: the steps over the real unit manager and the lease server
//! the host's flags file names.
//!
//! Where the lease server is, and the host id the agent registers under, come from the flags
//! file now in place, read as `js-agent --flags-file` reads it (the same words as the update
//! hook's: see [`Machine`]); the host authenticates by its own certificate and key, which the
//! flags file names with `--host-cert` and `--host-key`. Nothing here is an environment
//! variable.
//!
//! What the agent the unit runs can take in place is read off its main process (see
//! [`agent_of`]): `systemctl show` names it, its program (`/proc/<pid>/exe`, the program it runs
//! even when the file was replaced since) prints the words of the stop that reaches it, and its
//! command line (`/proc/<pid>/cmdline`) names the program the signal runs again and the flags
//! that program starts on, the flags file read as it is now.

use std::ffi::OsString;
use std::os::unix::ffi::OsStringExt;
use std::path::Path;
use std::time::Duration;

use js_mac_provision::daemon::AGENT_EXIT_TIMEOUT_SECS;
use js_types::HostId;
use js_update_hook::{Clock, Outcome, SYSTEMCTL, Step, Units};

use crate::cli::{Cli, parse_agent_flags};
use crate::facts::{CommandRunner, SystemCommands};
use crate::own_host::{Lease, RequestLimit};
use crate::update_hook::machine::{connect_with, egress_of, platform_units, vms_of};
use crate::update_hook::step::stops_words;
use crate::update_hook::{FLAGS_FILE_KEY, Machine, MachineLease, StopRunner, SystemClock};

use super::reason::{Reason, Report};
use super::steps::{self, Env, RunningAgent};
use super::{Done, Params};
use crate::update_hook::ArgsError;

/// The lease server's own-host routes as the flags file now in place says, for the host it
/// names (its own id when the file names none).
///
/// # Errors
/// The flags file cannot be used (see the update hook's `flags_file` errors), or no valid host
/// id can be had. The text starts with the params key, `flags_file`.
fn lease_of(params: &Params, machine: &Machine<'_>) -> Result<Box<dyn Lease>, String> {
    let mut connect = connect_with(&params.flags_file, machine)?;
    let id = match connect.host_id.take() {
        Some(id) => id,
        None => {
            (machine.own_host_id)().map_err(|why| format!("{FLAGS_FILE_KEY}: no host id: {why}"))?
        }
    };
    HostId::new(&id).map_err(|why| format!("{FLAGS_FILE_KEY}: --host-id: {why}"))?;
    connect.host_id = Some(id);
    Ok(Box::new(MachineLease::connect(
        &connect,
        machine.own_host_id,
        RequestLimit::DEFAULT,
    )))
}

/// What a step runs on besides the params and the rest of the machine.
pub struct Tools<'a> {
    /// The unit manager.
    pub units: &'a dyn Units,
    /// Time, and waiting for it to pass.
    pub clock: &'a dyn Clock,
    /// Runs `systemctl` (`show` for the unit's main process, `kill` for the signal of a
    /// hand-over in place) and the agent's programs' `--version`.
    pub runner: &'a dyn CommandRunner,
    /// Where the processes are (`/proc` on a machine): `<pid>/cmdline` is a process's command
    /// line and `<pid>/exe` its program.
    pub proc: &'a Path,
}

/// The agent the unit runs, read off its main process: the pid `systemctl show` names, the
/// `stops:` words of its program (`<pid>/exe` below `tools.proc`) and of the program its command
/// line names (the one the signal runs again), and that command line parsed as the agent parses
/// it, its flags file read as it is now.
///
/// # Errors
/// The unit has no main process (on a Mac `systemctl` is not there), or its command line cannot
/// be read or is not the agent's.
fn agent_of(
    params: &Params,
    machine: &Machine<'_>,
    tools: &Tools<'_>,
) -> Result<RunningAgent, String> {
    let unit = params.unit.as_str();
    let args = ["show", "--property=MainPID", "--value", "--", unit];
    let shown = tools
        .runner
        .run(SYSTEMCTL, &args)
        .map_err(|why| format!("cannot read the main process of {unit}: {why}"))?;
    let pid = shown
        .trim()
        .parse::<u32>()
        .ok()
        .filter(|pid| *pid != 0)
        .ok_or_else(|| format!("{unit} has no main process"))?;
    let dir = tools.proc.join(pid.to_string());
    let line = std::fs::read(dir.join("cmdline"))
        .map_err(|why| format!("cannot read the command line of process {pid} of {unit}: {why}"))?;
    let args = words_of(&line);
    let program = args.first().cloned().unwrap_or_default();
    let cli = parse_agent_flags(args, machine.euid, machine.flags)
        .map_err(|why| format!("the command line of process {pid} of {unit}: {why}"))?;
    let stops = |program: &Path| {
        let printed = tools.runner.run(&program.to_string_lossy(), &["--version"]);
        printed.as_deref().map(stops_words).unwrap_or_default()
    };
    Ok(RunningAgent {
        running: stops(&dir.join("exe")),
        next: stops(Path::new(&program)),
        crun: crun_of(&cli),
        egress: egress_of(&cli),
        vms: vms_of(&cli),
        state_root: cli.state_root,
    })
}

/// Whether the agent's flags `cli` run its jobs on crun: neither `--no-jobs` nor the container
/// engine (`--allow-container-engine`).
#[cfg(target_os = "linux")]
fn crun_of(cli: &Cli) -> bool {
    !cli.no_jobs && !cli.os.allow_container_engine
}

/// Off Linux there is no crun.
#[cfg(not(target_os = "linux"))]
fn crun_of(_cli: &Cli) -> bool {
    false
}

/// The words of a command line as `/proc/<pid>/cmdline` holds it: each ended by a NUL.
fn words_of(line: &[u8]) -> Vec<OsString> {
    let line = line.strip_suffix(&[0]).unwrap_or(line);
    line.split(|byte| *byte == 0)
        .map(|word| OsString::from_vec(word.to_vec()))
        .collect()
}

/// Runs `step` over `tools` and the rest of `machine`, on the host's root `/`. `artifact` is
/// the staged release directory, which `prepare` needs and no other step takes; `prepare`
/// without it fails `bad_args` and does nothing.
#[must_use]
pub fn run_on(
    step: Step,
    artifact: Option<&Path>,
    params: &Params,
    machine: &Machine<'_>,
    tools: &Tools<'_>,
) -> Done {
    let lease = |params: &Params| lease_of(params, machine);
    let agent = |params: &Params| agent_of(params, machine, tools);
    let env = Env {
        units: tools.units,
        clock: tools.clock,
        stat: machine.stat,
        lease: &lease,
        root: Path::new("/"),
        runner: tools.runner,
        agent: &agent,
    };
    match (step, artifact) {
        (Step::Prepare, Some(staged)) => steps::prepare(&env, params, staged),
        (Step::Prepare, None) => Done {
            outcome: Outcome::Failure,
            report: Report::failure(Reason::BadArgs, ArgsError::MissingArtifact.to_string()),
        },
        (Step::Cutover, _) => steps::cutover(&env, params),
        (Step::Verify, _) => steps::verify(&env, params),
        (Step::Rollback, _) => steps::rollback(&env, params),
        (Step::Cleanup, _) => steps::cleanup(&env, params),
    }
}

/// Runs `step` on this machine: the unit manager of the platform (`systemctl`, or `launchctl`
/// with the kickstart held back while the flags file is absent), the real clock, the system's
/// programs and `/proc`. `artifact` is as [`run_on`] takes it.
#[must_use]
pub fn run_step(
    step: Step,
    artifact: Option<&Path>,
    params: &Params,
    machine: &Machine<'_>,
) -> Done {
    let commands = SystemCommands::default();
    let stop = StopRunner::new(Duration::from_secs(u64::from(AGENT_EXIT_TIMEOUT_SECS)));
    let units = platform_units(&commands, &stop, &params.flags_file);
    let tools = Tools {
        units: &units,
        clock: &SystemClock,
        runner: &commands,
        proc: Path::new("/proc"),
    };
    run_on(step, artifact, params, machine, &tools)
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use std::fs;
    use std::os::unix::fs::PermissionsExt as _;

    use js_testkit::dir::TestDir;

    use super::{Machine, Params, lease_of};

    /// The config hook refuses a flags file whose scratch volume is an image without its size,
    /// before it reaches the lease server, naming the params key and the missing flag; `cutover`
    /// ends such a step `bad_config` with nothing restarted. Catches a setting with no size that
    /// reaches a host, where the scratch oneshot could not make the image.
    #[test]
    fn the_hook_refuses_a_scratch_image_without_its_size() {
        let dir = TestDir::under(std::env::temp_dir(), "config-hook-scratch-size");
        let flags = dir.path().join("flags");
        fs::write(
            &flags,
            "--server=http://127.0.0.1:1\n--pool=farm\n--host-id=linux-1\n\
             --scratch-image=/var/lib/js-agent-scratch.img\n",
        )
        .unwrap();
        fs::set_permissions(&flags, fs::Permissions::from_mode(0o600)).unwrap();
        let params = Params {
            unit: "js-agent-crun.service".to_owned(),
            flags_file: flags,
            state_root: dir.path().join("state"),
            state_dir: dir.path().join("hook"),
            cutover_secs: 4320,
            verify_secs: 600,
            rollback_secs: 4320,
            previous_version: None,
        };
        let why = lease_of(&params, &Machine::system())
            .err()
            .expect("the flags file is refused");
        assert!(
            why.starts_with(
                "flags_file: error: the following required arguments were not provided:"
            ) && why.ends_with("--scratch-image-gib <GIB>"),
            "{why}"
        );
    }
}
