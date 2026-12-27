//! The hook on this machine: the steps over the real unit manager ([`PlatformUnits`]), release
//! link, lease server and agent state.
//!
//! What a step needs of the machine comes from three places: the params, which name the agent's
//! state root; the host's flags file (`flags_file`, the file `js-agent --flags-file` reads),
//! which names the lease server, the certificate to trust, the host id and the host's own
//! certificate and key ([`ConnectParams`]); and the machine itself (its id, how the state
//! directory's owner and the host certificate files are looked at). A [`Machine`] holds those seams, so a test can run the same steps
//! against a real lease server in its own process and a state directory it owns.
//!
//! Nothing here is an environment variable. A lease that could not be made (a flags file that
//! cannot be used, no host certificate, an id that is no id) is not an error of the hook as a whole: a
//! step that never asks the lease server (a first install) does not need it, and one that does
//! ends with `lease_unreachable`, class environment, saying why.
//! A first install reads the flags file only to see whether it names the host certificate and
//! key, which a host cannot be installed without; a flags file that cannot be used names none,
//! and the install defers.
//!
//! The agent's state root is looked at before any step runs. An update needs the state root of
//! the agent that runs, so one that is not there ends every step `state_invalid`: an absent root
//! would otherwise read as "no taint, nothing owed". A state root that is there and is not
//! private (a link, a file, another owner, open to others) ends every step `state_invalid` too,
//! a first install's included. Only a first install may find none. Either error starts with
//! the param's name, `state_root`. The check comes before the step's lock and changes nothing;
//! a `cutover` or `rollback` whose record says it is past its commit still says
//! `reversible: false` (the record is read without the lock).
//! The state root is looked up once per step: the step's taint and owed checks come from the
//! same [`StateRoot`].
//!
//! `drain` and `resume` ([`run_maintain`]) hold the state root to the same rule, and find the
//! hold file there: one that is not private ends either `state_invalid`. One that is not there
//! ends `drain` `state_invalid` (no agent runs to be drained) and `resume` with success and
//! nothing changed (no agent ever ran, so none was held). Their host facts are read on the
//! machine as the agent reads them when it starts ([`host_facts`]): the CPUs, the memory, the
//! swap and zswap, the GPUs, and on a Mac its major version and its Xcodes.

use std::io;
use std::os::fd::BorrowedFd;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::time::Duration;

use js_agent_wire::Taint;
use js_client::HostIdentity;
use js_mac_provision::daemon::AGENT_EXIT_TIMEOUT_SECS;
use js_types::HostId;
use js_update_hook::peek;

use crate::Login;
use crate::cli::{Cli, parse_agent_flags, resolve_host_id};
use crate::facts::{
    CommandRunner, FileReader, MetalDevices, Platform, SystemCommands, SystemFiles, detect,
    host_id, machine_id, system_metal_devices,
};
use crate::flags_file::{self, FileFacts};
use crate::lifecycle::StateRoot;
use crate::own_host::{
    Cordoned, HostReading, HttpLease, Lease, LeaseError, RequestLimit, Uncordoned,
};

use super::ports::{Facts, NoGate, Ports, StateView, SystemClock, SystemLink};
use super::step::{
    self, Env, FSTAB_LEFTOVER, LookFn, MaintainEnv, PathFacts, RETIRED_HELPER_PLIST, TokenFacts,
    TokenFn,
};
use super::{
    ConnectParams, DirStat, Done, DrainParams, FLAGS_FILE_KEY, Invocation, MaintainInvocation,
    MaintenanceStep, Manager, Outcome, Params, PlatformUnits, PortError, Reason, Report,
    STATE_ROOT_KEY, Step, StopRunner, fd_stat,
};

/// How a directory of the state directory's path is looked at (see [`fd_stat`]).
pub type StatFn = dyn Fn(&Path, BorrowedFd<'_>) -> io::Result<DirStat>;

/// How the host's flags file is read (see [`flags_file::read_system`]).
pub type FlagsFn = dyn Fn(&Path) -> io::Result<FileFacts>;

/// What the hook takes from the machine besides the params.
pub struct Machine<'a> {
    /// How the state directory and the directories above it are looked at.
    pub stat: &'a StatFn,
    /// The id this machine registers under, when the flags file names none.
    pub own_host_id: &'a dyn Fn() -> Result<String, String>,
    /// How the host certificate and key files are looked at.
    pub token: &'a TokenFn,
    /// How the flags file is read.
    pub flags: &'a FlagsFn,
    /// The user the hook runs as: who may own the flags file besides root, and who must own
    /// the host key.
    pub euid: u32,
    /// How the host setup of a Mac looks at the state root and the scratch root.
    pub look: &'a LookFn,
    /// The copy of the file system table an earlier release's host setup of a Mac left beside
    /// it, which the host setup removes.
    pub fstab_leftover: &'a Path,
    /// The plist of the retired root helper job, which a Mac's cutover removes.
    pub retired_helper_plist: &'a Path,
    /// The root the first install's package setup works below (see `Env::host_root`): `/`.
    pub host_root: &'a Path,
}

fn system_stat(_: &Path, fd: BorrowedFd<'_>) -> io::Result<DirStat> {
    fd_stat(fd)
}

/// A root as the system has it, a link followed: its file system's device and its owner.
fn system_look(path: &Path) -> io::Result<PathFacts> {
    let meta = std::fs::metadata(path)?;
    Ok(PathFacts {
        device: meta.dev(),
        uid: meta.uid(),
    })
}

/// A secret file as the system has it, a link followed (secret mounts are links).
fn system_token(path: &Path) -> io::Result<TokenFacts> {
    let meta = std::fs::metadata(path)?;
    Ok(TokenFacts {
        regular: meta.is_file(),
        mode: meta.mode() & 0o7777,
        uid: meta.uid(),
    })
}

/// The id the agent registers under, a salted hash of the machine id that `runner` and `files`
/// read on `platform`.
///
/// # Errors
/// The machine id could not be read.
pub fn own_host_id(
    platform: &Platform,
    runner: &dyn CommandRunner,
    files: &dyn FileReader,
) -> Result<String, String> {
    machine_id(platform, runner, files).map(|machine| host_id(&machine))
}

fn system_host_id() -> Result<String, String> {
    own_host_id(
        &Platform::current(),
        &SystemCommands::default(),
        &SystemFiles,
    )
}

impl Machine<'static> {
    /// This machine: directories and files looked at as they are, and the agent's own host id.
    #[must_use]
    pub fn system() -> Self {
        Self {
            stat: &system_stat,
            own_host_id: &system_host_id,
            token: &system_token,
            flags: &flags_file::read_system,
            euid: rustix::process::geteuid().as_raw(),
            look: &system_look,
            fstab_leftover: Path::new(FSTAB_LEFTOVER),
            retired_helper_plist: Path::new(RETIRED_HELPER_PLIST),
            host_root: Path::new("/"),
        }
    }
}

/// How the lease connection proves who it is: the host's certificate and key, which the flags
/// file names (the agent presents them). A host has no other identity, so a flags file that
/// names none is an error, told by the key `flags_file`.
fn credential(params: &ConnectParams) -> Result<Login, String> {
    params
        .host_identity
        .clone()
        .map(Login::HostCertificate)
        .ok_or_else(|| {
            format!(
                "{FLAGS_FILE_KEY}: the flags file names no --host-cert and --host-key: a host is \
                 identified by its certificate"
            )
        })
}

/// The lease server's own-host routes for the host the params name; a connection that could not
/// be made answers every call with the reason it could not.
pub struct MachineLease {
    client: Result<HttpLease, String>,
}

impl MachineLease {
    /// Connects as the params say; `own_host_id` is asked when they name no host. Every call
    /// ends within `limit` (the machine's is [`RequestLimit::DEFAULT`]): a server that is down
    /// or does not answer is [`LeaseError::Unreachable`], and the steps that wait on the server
    /// bound their waits by their own clock. A connection that could not be made answers every
    /// call [`LeaseError::Unusable`], with the reason.
    #[must_use]
    pub fn connect(
        params: &ConnectParams,
        own_host_id: &dyn Fn() -> Result<String, String>,
        limit: RequestLimit,
    ) -> Self {
        Self {
            client: Self::open(params, own_host_id, limit),
        }
    }

    fn open(
        params: &ConnectParams,
        own_host_id: &dyn Fn() -> Result<String, String>,
        limit: RequestLimit,
    ) -> Result<HttpLease, String> {
        let server = params
            .server
            .as_deref()
            .ok_or_else(|| "no lease server is named (--server)".to_owned())?;
        let id = match &params.host_id {
            Some(id) => id.clone(),
            None => own_host_id()?,
        };
        HostId::new(&id).map_err(|why| format!("--host-id: {why}"))?;
        let login = credential(params)?;
        HttpLease::connect(server, &login, params.ca_cert.as_deref(), &id, limit)
            .map_err(|why| why.to_string())
    }

    /// A connection that could not be made, for the reason `why`.
    fn failed(why: String) -> Self {
        Self { client: Err(why) }
    }

    fn client(&self) -> Result<&HttpLease, LeaseError> {
        self.client
            .as_ref()
            .map_err(|why| LeaseError::Unusable(why.clone()))
    }
}

impl Lease for MachineLease {
    fn cordon(&self, lease_secs: u64) -> Result<Cordoned, LeaseError> {
        self.client()?.cordon(lease_secs)
    }

    fn uncordon(&self) -> Result<Uncordoned, LeaseError> {
        self.client()?.uncordon()
    }

    fn host(&self) -> Result<HostReading, LeaseError> {
        self.client()?.host()
    }
}

/// How to reach the lease server: the server, the certificate to trust, the host certificate and
/// key, and the host id of the host's own agent flags (`flags_file`), read as `js-agent
/// --flags-file` reads them.
///
/// # Errors
/// The flags file cannot be used (see [`flags_file::expand_with`]), its flags are not the
/// agent's (the server and the pool are required, as for the agent), or its host id cannot be
/// resolved. The text starts with the params key, `flags_file`.
pub(super) fn connect_with(
    flags_file: &Path,
    machine: &Machine<'_>,
) -> Result<ConnectParams, String> {
    let cli = read_flags(flags_file, machine)?;
    connect_from(cli, machine)
}

/// The agent's flags as the flags file names them.
///
/// # Errors
/// The flags file cannot be used, or holds flags the agent does not take. The text starts with
/// the params key, `flags_file`.
fn read_flags(flags_file: &Path, machine: &Machine<'_>) -> Result<Cli, String> {
    let args = vec![
        "js-agent".into(),
        flags_file::FLAG.into(),
        flags_file.as_os_str().to_owned(),
    ];
    parse_agent_flags(args, machine.euid, machine.flags)
        .map_err(|why| format!("{FLAGS_FILE_KEY}: {why}"))
}

/// The first refusal of the agent's start among the paths and users of the host's neighbours
/// that the flags `cli` name ([`crate::platform::neighbours`]), `None` when the start would take
/// them all.
fn neighbours_problem(cli: &Cli) -> Option<String> {
    crate::platform::neighbours(cli).err()
}

/// Whether the flags set an egress ceiling above `none` (`--egress allow-list` or `open`): an
/// agent started with one wires each run's network, so an update hands the runs over only
/// between agents that both list `egress-handover` (see `prepare`).
#[cfg(target_os = "linux")]
pub(super) fn egress_of(cli: &Cli) -> bool {
    egress_set(cli.os.egress.as_deref())
}

/// Whether `--egress` given as `mode` (`None` when it is not given) sets a ceiling: anything but
/// `none`, a value the agent would refuse included (such an agent does not start).
#[cfg(target_os = "linux")]
fn egress_set(mode: Option<&str>) -> bool {
    mode.is_some_and(|mode| mode != "none")
}

/// Off Linux there is no `--egress`: the macOS build's network ceiling keeps no wiring that
/// needs an agent to keep it.
#[cfg(not(target_os = "linux"))]
pub(super) fn egress_of(_cli: &Cli) -> bool {
    false
}

/// Whether the flags turn the VM backend on (`--vm-driver`): the agent never adopts a VM run, so
/// an update on a Mac drains the host (see `prepare`).
#[cfg(target_os = "macos")]
pub(super) fn vms_of(cli: &Cli) -> bool {
    cli.os.vm_driver.is_some()
}

/// Whether the flags turn the VM backend on (`--vm-driver`): the agent never adopts a VM run, so
/// an update on a Linux host with the backend on asks the agent to stop its VM runs, and drains
/// the host when one runs and the agent cannot (see `prepare`).
/// A host that fails the backend's start check still counts as on: the flags are the
/// operator's, and the check may pass when the agent starts again.
#[cfg(target_os = "linux")]
pub(super) fn vms_of(cli: &Cli) -> bool {
    cli.os.vm.vm_driver.is_some()
}

/// Whether the VM backend is on by the host's flags `cli`; `None`, flags that could not be read,
/// counts as on.
fn vms_on(cli: Option<&Cli>) -> bool {
    cli.is_none_or(vms_of)
}

/// The host's certificate and key when the flags name both. It does not depend on the host id:
/// a host id that cannot be resolved leaves the files named.
fn identity_of(cli: &Cli) -> Option<HostIdentity> {
    cli.host_cert
        .clone()
        .zip(cli.host_key.clone())
        .map(|(cert, key)| HostIdentity::new(cert, key))
}

/// The connection the flags `cli` describe.
///
/// # Errors
/// The host id cannot be resolved (`--host-id-from-facts` names a facts file that cannot be
/// used). The text starts with the params key, `flags_file`.
fn connect_from(cli: Cli, machine: &Machine<'_>) -> Result<ConnectParams, String> {
    let host_id = resolve_host_id(&cli, machine.euid, machine.flags)
        .map_err(|why| format!("{FLAGS_FILE_KEY}: {why}"))?;
    let host_identity = identity_of(&cli);
    Ok(ConnectParams {
        server: Some(cli.server),
        ca_cert: cli.ca_cert,
        host_id,
        host_identity,
    })
}

/// The agent's state root as the hook finds it.
enum Root {
    /// None is named, or none is there (the agent never ran): no taint, no owed check. Only a
    /// first install may find this (see [`agent_state`]).
    Absent,
    /// A private directory of the agent's.
    Open(StateRoot),
}

/// Why the hook will not read the agent's state root: every step ends `state_invalid` with it,
/// before it takes its lock. The text starts with the params key, [`STATE_ROOT_KEY`].
#[derive(Debug, thiserror::Error)]
enum RootError {
    /// An update, and nothing is at the path the params name.
    #[error(
        "{key}: {} is not there, and an update needs the state root of the agent that runs",
        .0.display(),
        key = STATE_ROOT_KEY
    )]
    NotThere(PathBuf),
    /// Something is at `path`, and it is not a private directory of the user the hook runs
    /// as (a link, a dangling one included, a file, another owner, open to others), or it
    /// cannot be looked at. `why` is the agent's own check's, as [`StateRoot::open`] says it.
    #[error("{key}: {}: {why}", path.display(), key = STATE_ROOT_KEY)]
    Unusable {
        /// The path the params name.
        path: PathBuf,
        /// Why it is not a state root.
        why: String,
    },
}

/// The prefix of [`StateRoot::open`]'s errors: the agent's flag, which the hook does not have.
const AGENT_FLAG: &str = "--state-root: ";

/// The state root at `path`: [`Root::Absent`] when nothing is at it.
///
/// # Errors
/// [`RootError::Unusable`]: something is at `path` and it is not usable, or the path cannot be
/// looked at. Nothing can be said of a taint in it.
fn find_root(path: &Path) -> Result<Root, RootError> {
    // The path itself, not what a link at it points to: a link is refused by the open.
    match std::fs::symlink_metadata(path) {
        Err(why) if why.kind() == io::ErrorKind::NotFound => Ok(Root::Absent),
        _ => StateRoot::open(path)
            .map(Root::Open)
            .map_err(|text| RootError::Unusable {
                path: path.to_owned(),
                why: text.strip_prefix(AGENT_FLAG).unwrap_or(&text).to_owned(),
            }),
    }
}

/// The state root the step reads: an update must find the private state root of the agent that
/// runs; a first install may find none.
///
/// # Errors
/// What [`find_root`] says; for an update, [`RootError::NotThere`] when it finds none.
fn agent_state(params: &Params) -> Result<Root, RootError> {
    let root = find_root(&params.state_root)?;
    if !matches!(root, Root::Absent) || params.previous_version.is_none() {
        return Ok(root);
    }
    Err(RootError::NotThere(params.state_root.clone()))
}

/// The ending of a step whose state root the hook will not read: `state_invalid` with `why`,
/// before the lock is taken and with nothing changed. A `cutover` or `rollback` whose record
/// says it is past its commit ([`step::committed`]) says `reversible: false`, as its body would;
/// the record is read without the lock ([`peek`]). A record that cannot be read, or that the
/// rules of the params refuse ([`validate`](super::validate)), says nothing of a commit, as for
/// a step whose body cannot read or refuses its record under the lock.
fn refused(step: Step, params: &Params, stat: &StatFn, why: &RootError) -> Done {
    let committed = peek(&params.settings.state_dir, stat)
        .ok()
        .flatten()
        .filter(|record| super::validate(record, params).is_ok())
        .is_some_and(|record| step::committed(step, &record));
    Done {
        outcome: Outcome::Failure,
        report: Report {
            reversible: !committed,
            ..Report::failure(Reason::StateInvalid, why.to_string())
        },
    }
}

impl Root {
    /// The state root when one is there: the one place an absent root is told apart, so
    /// that each view below delegates without an arm of its own.
    fn open(&self) -> Option<&StateRoot> {
        match self {
            Root::Open(root) => Some(root),
            Root::Absent => None,
        }
    }
}

impl StateView for Root {
    fn taint(&self) -> Option<Taint> {
        self.open().and_then(StateView::taint)
    }

    fn restored_rechecks(&self, taint: &Taint) -> bool {
        self.open()
            .is_some_and(|root| StateView::restored_rechecks(root, taint))
    }

    fn owed(&self) -> Result<Vec<String>, PortError> {
        self.open().map_or_else(|| Ok(Vec::new()), StateView::owed)
    }

    fn request_handover(&self) -> Result<(), PortError> {
        match self.open() {
            Some(root) => root.request_handover(),
            None => Err(PortError::Io("there is no state root".to_owned())),
        }
    }

    fn request_handover_stopping_vms(&self) -> Result<(), PortError> {
        match self.open() {
            Some(root) => root.request_handover_stopping_vms(),
            None => Err(PortError::Io("there is no state root".to_owned())),
        }
    }

    fn withdraw_handover(&self) -> Result<(), PortError> {
        self.open().map_or(Ok(()), StateView::withdraw_handover)
    }

    fn handover_pending(&self) -> Result<bool, PortError> {
        self.open().map_or(Ok(false), StateView::handover_pending)
    }

    fn request_drain_bound(&self, secs: u64) -> Result<(), PortError> {
        match self.open() {
            Some(root) => root.request_drain_bound(secs),
            None => Err(PortError::Io("there is no state root".to_owned())),
        }
    }

    fn withdraw_drain_bound(&self) -> Result<(), PortError> {
        self.open().map_or(Ok(()), StateView::withdraw_drain_bound)
    }
}

/// The unit manager of this platform: on a Mac, [`launch_units`], gated on the flags file.
#[cfg(target_os = "macos")]
pub(super) fn platform_units<'a>(
    commands: &'a SystemCommands,
    stop: &'a StopRunner,
    flags_file: &'a Path,
) -> PlatformUnits<'a> {
    launch_units(commands, stop, flags_file)
}

#[cfg(not(target_os = "macos"))]
pub(super) fn platform_units<'a>(
    commands: &'a SystemCommands,
    _stop: &'a StopRunner,
    _flags_file: &'a Path,
) -> PlatformUnits<'a> {
    super::SystemUnits::new(commands)
}

/// The unit manager the hook is built for.
const MANAGER: Manager = if cfg!(target_os = "macos") {
    Manager::Launchd
} else {
    Manager::Systemd
};

/// The units of a Mac: `launchctl` through `commands`, `bootout` through `stop` (it waits for the
/// agent to exit, which its plist allows [`AGENT_EXIT_TIMEOUT_SECS`], so `stop` must wait
/// longer: see [`StopRunner`]), and a kickstart held back while the host's flags file (the
/// `flags_file` param, which the plist's `KeepAlive` also waits on) is absent. The gate is the
/// flags file. Built for the tests on every platform, so that a test off a Mac checks the wiring the Mac's hook runs with.
#[cfg(any(target_os = "macos", test))]
fn launch_units<'a>(
    commands: &'a dyn CommandRunner,
    stop: &'a dyn CommandRunner,
    flags_file: &'a Path,
) -> super::LaunchUnits<'a> {
    super::LaunchUnits::new(commands)
        .with_stop_runner(stop)
        .with_gate(flags_file)
}

/// Runs the step the invocation names on this machine.
#[must_use]
pub fn run_step(invocation: &Invocation, params: &Params, machine: &Machine<'_>) -> Done {
    let state = match agent_state(params) {
        Ok(state) => state,
        Err(why) => return refused(invocation.step, params, machine.stat, &why),
    };
    let commands = SystemCommands::default();
    let stop = StopRunner::new(Duration::from_secs(u64::from(AGENT_EXIT_TIMEOUT_SECS)));
    let units = platform_units(&commands, &stop, &params.flags_file);
    // A flags file that cannot be read names no host certificate: a first install then defers,
    // and a step that asks the lease server ends with the reason.
    let flags = read_flags(&params.flags_file, machine);
    // For `prepare` alone: a path or user of the host's neighbours that the agent's start would
    // refuse defers it (see `prepare`, items 0 and 4).
    let neighbours = match invocation.step {
        Step::Prepare => flags.as_ref().ok().and_then(neighbours_problem),
        _ => None,
    };
    let host_identity = flags.as_ref().ok().and_then(identity_of);
    // A flags file that cannot be read says nothing of the egress: it counts as one, and the
    // update hands over only between agents that both keep egress wiring.
    let egress = flags.as_ref().map_or(true, egress_of);
    // Nor of the VM backend: it counts as on. On a Mac the update then drains; on Linux that
    // matters only when a VM run runs (see `step::prepare`).
    let vms = vms_on(flags.as_ref().ok());
    let connect = flags.and_then(|cli| connect_from(cli, machine));
    let lease = match &connect {
        Ok(connect) => MachineLease::connect(connect, machine.own_host_id, RequestLimit::DEFAULT),
        Err(why) => MachineLease::failed(why.clone()),
    };
    let env = Env {
        ports: Ports {
            units: &units,
            link: &SystemLink,
            lease: &lease,
            state: &state,
            clock: &SystemClock,
            gate: &NoGate,
        },
        runner: &commands,
        manager: MANAGER,
        euid: machine.euid,
        token: machine.token,
        host_identity: host_identity.as_ref(),
        egress,
        vms,
        stat: machine.stat,
        look: machine.look,
        fstab_leftover: machine.fstab_leftover,
        retired_helper_plist: machine.retired_helper_plist,
        neighbours: neighbours.as_deref(),
        host_root: machine.host_root,
    };
    match invocation.step {
        Step::Prepare => step::prepare(&env, params),
        Step::Cutover => step::cutover(&env, params),
        Step::Verify => step::verify(&env, params),
        Step::Rollback => step::rollback(&env, params),
        Step::Cleanup => step::cleanup(&env, params),
    }
}

/// The host facts that work on the host besides an update can change, as the agent reads them
/// when it starts (the CPUs, the memory, the swap and whether zswap is on, the GPUs, and on a Mac
/// the major version of macOS and the builds of the installed Xcodes, `xcode=16C5032a,16F6`, as
/// [`crate::xcode::probe`] finds them: every Xcode found, ready or not), as one line: equal facts
/// give equal lines, and a host that gains swap, turns zswap off or gains an Xcode gives a
/// different line. The swap size in bytes (`swap_bytes=68719476736`, `swap_bytes=0` for none)
/// and the zswap state (`zswap=true`, `zswap=false`) follow the memory, each only when the agent
/// reads it ([`crate::usage::host_swap_bytes`], [`crate::usage::host_zswap`]): a part that is
/// read and one that is not give different lines, and a host that reads neither (a Mac, which
/// reads no swap here) gives the line the previous release gave. Off a Mac the line has no
/// `xcode` part and nothing is listed. Whether an Xcode is ready, and its simulator runtimes
/// ([`crate::xcode::survey`]), are not part of the line: a change in those is advertised when
/// the agent next starts. `metal` lists a Mac's Metal devices, as for the agent ([`detect`]).
///
/// # Errors
/// A fact cannot be read (see [`detect`]).
pub fn host_facts(
    platform: &Platform,
    runner: &dyn CommandRunner,
    files: &dyn FileReader,
    metal: MetalDevices,
) -> Result<String, String> {
    let detected = detect(platform, runner, files, metal)?;
    let (os_version, _) = crate::os_version::report(platform, runner);
    let devices: Vec<String> = detected
        .gpus
        .devices
        .iter()
        .map(|gpu| {
            format!(
                "{}:{}:{}:{}",
                gpu.index, gpu.uuid, gpu.model, gpu.memory_bytes
            )
        })
        .collect();
    let mut line = format!(
        "os={} arch={} os_version={} cpu_millis={} memory_bytes={}",
        platform.os,
        platform.arch,
        os_version.unwrap_or_default(),
        detected.cpu_millis,
        detected.memory_bytes,
    );
    if let Some(swap) = detected.swap_bytes {
        line = format!("{line} swap_bytes={swap}");
    }
    if let Some(zswap) = detected.zswap {
        line = format!("{line} zswap={zswap}");
    }
    line = format!(
        "{line} gpus={} gpu_class={} gpu_devices={}",
        detected.gpus.count,
        detected.gpus.class.unwrap_or_default(),
        devices.join(",")
    );
    if platform.is_macos() {
        let (xcodes, _) = crate::xcode::probe(files);
        line = format!("{line} xcode={}", crate::xcode::joined(&xcodes));
    }
    Ok(line)
}

/// [`Facts`] on a machine: [`host_facts`] of `platform`, read through `runner`, `files` and
/// `metal`.
pub struct SystemFacts<'a> {
    /// The platform the facts are read on.
    pub platform: Platform,
    /// Starts the programs the facts are read with.
    pub runner: &'a dyn CommandRunner,
    /// Reads the files the facts are read from.
    pub files: &'a dyn FileReader,
    /// Lists a Mac's Metal devices: [`system_metal_devices`] outside a test.
    pub metal: MetalDevices,
}

impl Facts for SystemFacts<'_> {
    fn read(&self) -> Result<String, String> {
        host_facts(&self.platform, self.runner, self.files, self.metal)
    }
}

/// A maintenance step refused for its state root: `state_invalid`, with nothing changed.
fn invalid_root(detail: String) -> Done {
    Done {
        outcome: Outcome::Failure,
        report: Report::failure(Reason::StateInvalid, detail),
    }
}

/// Runs the maintenance step the invocation names on this machine: the lease server the host's
/// flags file names, the hold file of the agent's state root, the platform's unit manager and
/// the machine's host facts.
#[must_use]
pub fn run_maintain(
    invocation: &MaintainInvocation,
    params: &DrainParams,
    machine: &Machine<'_>,
) -> Done {
    let state = match find_root(&params.state_root) {
        Ok(state) => state,
        Err(why) => return invalid_root(why.to_string()),
    };
    let Some(root) = state.open() else {
        return match invocation.step {
            MaintenanceStep::Drain => invalid_root(format!(
                "{STATE_ROOT_KEY}: {} is not there, and a drain needs the state root of the agent that runs",
                params.state_root.display()
            )),
            // No agent ever ran here, so none was held: nothing to put back.
            MaintenanceStep::Resume => Done {
                outcome: Outcome::Success,
                report: Report::default(),
            },
        };
    };
    let commands = SystemCommands::default();
    let stop = StopRunner::new(Duration::from_secs(u64::from(AGENT_EXIT_TIMEOUT_SECS)));
    let units = platform_units(&commands, &stop, &params.flags_file);
    let lease = match connect_with(&params.flags_file, machine) {
        Ok(connect) => MachineLease::connect(&connect, machine.own_host_id, RequestLimit::DEFAULT),
        Err(why) => MachineLease::failed(why),
    };
    let facts = SystemFacts {
        platform: Platform::current(),
        runner: &commands,
        files: &SystemFiles,
        metal: system_metal_devices,
    };
    let env = MaintainEnv {
        lease: &lease,
        holds: root,
        units: &units,
        facts: &facts,
        clock: &SystemClock,
        gate: &NoGate,
    };
    match invocation.step {
        MaintenanceStep::Drain => step::drain(&env, params),
        MaintenanceStep::Resume => step::resume(&env, params),
    }
}

// The hook on a Mac through `run_step`, with a flags file read from disk.
#[cfg(all(test, target_os = "macos"))]
#[path = "machine_mac_tests.rs"]
mod mac_tests;

// `vms_of` on Linux, with a flags file read from disk.
#[cfg(all(test, target_os = "linux"))]
#[path = "machine_linux_tests.rs"]
mod linux_tests;

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::path::Path;

    use super::{CommandRunner, Root, StateView, Taint, launch_units};
    use crate::update_hook::{LAUNCHCTL, Units};

    /// A `launchctl` that shows every service running, and notes each command it is given.
    #[derive(Default)]
    struct Noting {
        seen: RefCell<Vec<String>>,
    }

    impl CommandRunner for Noting {
        fn run(&self, program: &str, args: &[&str]) -> Result<String, String> {
            self.seen
                .borrow_mut()
                .push(format!("{program} {}", args.join(" ")));
            Ok("\tstate = running\n".to_owned())
        }

        fn run_in(
            &self,
            program: &str,
            args: &[&str],
            _: &[(&str, &str)],
        ) -> Result<String, String> {
            self.run(program, args)
        }
    }

    /// Asserts the wiring of a Mac's units: a read, an `is_active` and the start of a running
    /// service each print the service through the commands; a stop prints it through the
    /// commands and boots it out through the stop runner, which runs nothing else; and the
    /// kickstart waits on the host's flags file. It catches units built without the stop
    /// runner or the gate, or with the two runners swapped or one runner for both.
    #[test]
    fn the_units_of_a_mac_read_through_the_commands_stop_through_the_stop_runner_and_wait_on_the_flags()
     {
        let label = "com.example.agent";
        let flags = Path::new("/etc/example/flags");
        let print = format!("{LAUNCHCTL} print system/{label}");
        let commands = Noting::default();
        let stop = Noting::default();
        let units = launch_units(&commands, &stop, flags);
        assert_eq!(units.show(label).unwrap().active, "active");
        assert!(units.is_active(label).unwrap());
        units.start(label).unwrap();
        assert!(stop.seen.borrow().is_empty());
        units.stop_no_block(label).unwrap();
        assert_eq!(
            *stop.seen.borrow(),
            [format!("{LAUNCHCTL} bootout system/{label}")]
        );
        assert_eq!(*commands.seen.borrow(), vec![print; 4]);
        assert_eq!(units.gate(), Some(flags));
        // The fake's other entry, which the units never use, answers as `run` does.
        let other = Noting::default();
        assert_eq!(
            other.run_in(LAUNCHCTL, &["list"], &[]),
            other.run(LAUNCHCTL, &["list"])
        );
    }

    /// Asserts that a state root that is not there (a first install) holds no taint, re-checks
    /// none, and owes no check. It catches an absent root read as tainted, or as one whose
    /// taint a restart re-checks, which would let the hook go on over a taint it never read.
    #[test]
    fn an_absent_state_root_holds_no_taint_rechecks_none_and_owes_nothing() {
        let root = Root::Absent;
        let taint = Taint {
            reason: "residue".to_owned(),
            run_id: None,
            check: Some("daemonised-child".to_owned()),
        };
        assert_eq!(root.taint(), None);
        assert!(!root.restored_rechecks(&taint));
        assert_eq!(root.owed().unwrap(), Vec::<String>::new());
    }

    /// Asserts which `--egress` values of the flags file need the stricter agents of an update
    /// that hands the runs over: `allow-list`, `open` and anything else but `none`; not the flag
    /// left out, nor `none`. Catches a host with egress wiring handed over between agents that do
    /// not both keep it, and one without any asked for them.
    #[cfg(target_os = "linux")]
    #[test]
    fn every_egress_but_none_asks_the_agents_to_keep_egress_wiring() {
        use super::egress_set;
        assert!(!egress_set(None));
        assert!(!egress_set(Some("none")));
        assert!(egress_set(Some("allow-list")));
        assert!(egress_set(Some("open")));
        assert!(egress_set(Some("other")));
    }

    /// Asserts the handover request through the hook's state root: with no state root it
    /// cannot be made (the error says why) and withdrawing it is a no-op; with one, the request
    /// writes the handover file, asking for the VM runs to be stopped or not as it was made, and
    /// the withdrawal removes it, twice over. It catches a request reported as made where no
    /// agent could read it.
    #[test]
    fn a_handover_is_asked_in_the_state_root_and_cannot_be_without_one() {
        use crate::lifecycle::handover::Handover;
        let absent = Root::Absent;
        assert_eq!(
            absent.request_handover().unwrap_err().to_string(),
            "there is no state root"
        );
        let stopping = absent.request_handover_stopping_vms().unwrap_err();
        assert_eq!(stopping.to_string(), "there is no state root");
        assert!(absent.withdraw_handover().is_ok());

        let dir = js_testkit::dir::TestDir::under(std::env::temp_dir(), "hook-root-handover");
        let path = dir.path().join("state");
        std::fs::create_dir(&path).unwrap();
        std::fs::set_permissions(&path, std::os::unix::fs::PermissionsExt::from_mode(0o700))
            .unwrap();
        let open = Root::Open(crate::lifecycle::StateRoot::open(&path).unwrap());
        let file = path.join(crate::lifecycle::handover::HANDOVER_FILE);
        let owner = rustix::process::geteuid().as_raw();
        let read = || crate::lifecycle::handover::read(&path, owner);
        open.request_handover_stopping_vms().unwrap();
        assert_eq!(read(), Handover::AskedStoppingVms);
        open.request_handover().unwrap();
        assert_eq!(read(), Handover::Asked);
        assert!(file.is_file());
        open.withdraw_handover().unwrap();
        assert!(!file.exists());
        open.withdraw_handover().unwrap();
    }

    /// Asserts an update's drain bound through the hook's state root: with no state root it
    /// cannot be asked (the error says why) and withdrawing it is a no-op; with one, the request
    /// writes the bound the agent reads and the withdrawal removes it, twice over. It catches a
    /// bound reported as asked where no agent could read it.
    #[test]
    fn a_drain_bound_is_asked_in_the_state_root_and_cannot_be_without_one() {
        use crate::lifecycle::drain_bound::{self, DRAIN_BOUND_FILE, DrainBound};
        let absent = Root::Absent;
        assert_eq!(
            absent.request_drain_bound(300).unwrap_err().to_string(),
            "there is no state root"
        );
        assert!(absent.withdraw_drain_bound().is_ok());

        let dir = js_testkit::dir::TestDir::under(std::env::temp_dir(), "hook-root-drain-bound");
        let path = dir.path().join("state");
        std::fs::create_dir(&path).unwrap();
        std::fs::set_permissions(&path, std::os::unix::fs::PermissionsExt::from_mode(0o700))
            .unwrap();
        let open = Root::Open(crate::lifecycle::StateRoot::open(&path).unwrap());
        open.request_drain_bound(120).unwrap();
        let owner = rustix::process::geteuid().as_raw();
        assert_eq!(
            drain_bound::read(&path, owner),
            DrainBound::Asked(std::time::Duration::from_secs(120))
        );
        open.withdraw_drain_bound().unwrap();
        assert!(!path.join(DRAIN_BOUND_FILE).exists());
        open.withdraw_drain_bound().unwrap();

        std::fs::remove_dir(&path).unwrap();
        std::fs::write(&path, "not a directory").unwrap();
        assert!(open.request_drain_bound(120).is_err());
        assert!(open.withdraw_drain_bound().is_err());
    }

    /// Asserts the look at the request through the hook's state root: with no state root it is
    /// not pending; with one it is pending exactly while the handover file is there; and a root
    /// whose directory cannot be looked into is an error, not an answer. It catches an agent
    /// that has taken the request read as one that has not (the wait would run to its bound),
    /// and an unreadable root read as a taken request.
    #[test]
    fn a_pending_request_is_the_handover_file_and_an_unreadable_root_is_an_error() {
        assert!(!Root::Absent.handover_pending().unwrap());

        let dir = js_testkit::dir::TestDir::under(std::env::temp_dir(), "hook-root-pending");
        let path = dir.path().join("state");
        std::fs::create_dir(&path).unwrap();
        std::fs::set_permissions(&path, std::os::unix::fs::PermissionsExt::from_mode(0o700))
            .unwrap();
        let open = Root::Open(crate::lifecycle::StateRoot::open(&path).unwrap());
        assert!(!open.handover_pending().unwrap());
        open.request_handover().unwrap();
        assert!(open.handover_pending().unwrap());
        open.withdraw_handover().unwrap();
        assert!(!open.handover_pending().unwrap());

        std::fs::remove_dir(&path).unwrap();
        std::fs::write(&path, "not a directory").unwrap();
        assert!(open.handover_pending().is_err());
    }
}
