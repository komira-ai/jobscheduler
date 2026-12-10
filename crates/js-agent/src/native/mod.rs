//! The runtime of native jobs: a program run on a Mac as an account of its own, under a
//! Seatbelt profile, started by the agent's supervisor. No other program of ours takes part.
//!
//! One run, in the order its steps are done (`native/start.rs` names each):
//!
//! 1. The start is checked and its bundle pinned (`native/bundle.rs`), and its lease
//!    (`<term>.<sequence>`, never used twice) is written to the [`Journal`].
//! 2. The account pool ([`crate::mac_accounts::Pool`], opened by the runtime when the agent
//!    holds Full Disk Access, `native/accounts.rs`) lends the run an account that never ran
//!    a job. Its home is `<homes>/<name>`.
//! 3. The agent, as root and before any process of that account exists, makes the run
//!    directory below the account's home (`exec/`, the working directory, with `.home/`,
//!    `.tmp/` and a bundle's `.trees/` inside it) and gives it to the account. A start with
//!    run files (`RunSpec::files`, written by the lifecycle into the agent's
//!    `--run-files-root`) has their directory given to the account, `0500` with its files
//!    `0400`; the profile denies writes there and `JS_FILES_DIR` names it. Its mount inputs,
//!    which the lifecycle resolved below the agent's mount roots (`RunSpec::mounts`), are
//!    copied to their `dest` below `exec/` and given to the account the same way, and the
//!    profile denies writes there too (`native/files.rs`). The working directory is `exec/`
//!    or, with a `cwd`, the directory it names below `exec/`, made when it is not there; a
//!    `cwd` that leaves `exec/` (absolute, `..`, or a link that resolves outside) fails the
//!    start (`native/cwd.rs`).
//! 4. The profile is built by [`js_mac_pool::seatbelt`] from a policy that grants writes to
//!    the run directory `exec/` and to the account's own per-user temporary and cache folders
//!    (what macOS gives it as `DARWIN_USER_TEMP_DIR` and `DARWIN_USER_CACHE_DIR`, asked of the
//!    system as the account at the start), and nothing else: the account's home itself is not
//!    writable to the job (macOS guards what a job would make in `~/Library` even against
//!    root), and no other part of `/var/folders` is. The agent's roots, its secret files,
//!    `--native-accounts` and the places only the privacy controls guard
//!    (`native/fence.rs`) are denied reads (`native/profile.rs`), and so is everything
//!    below the homes (`<homes>`: every other account's home) and below root's home,
//!    whatever their modes; the account's own home stays readable. Hard links and clones
//!    from every read-denied place and homes root are denied too (the account's own home
//!    granted both back), since a read deny matches paths.
//! 5. The agent starts `js-agent __supervise-native` ([`crate::mac_supervisor`]) with the
//!    run's environment and nothing else, the working directory, and the job's three standard
//!    streams as files in the run's scratch directory, which only the agent can enter: an
//!    empty one for standard input and one each for standard output and error. The supervisor
//!    keeps the agent's privacy responsibility (it is started without the disclaim), drops to
//!    the account, sets the run's largest file, the most processes the account may have
//!    (the configured number and one, for the supervisor itself) and the most files each of
//!    them may hold open (its slot's share of half of `kern.maxfiles`, which the agent reads
//!    at start: `js_mac_pool::open_files`), applies the profile, and
//!    starts the program, which keeps the responsibility too, so the profile is the fence.
//!    It says when the job started (its pid and audit session) and how it ended.
//! 6. The removal ends the run's processes (`native/end.rs`), unmounts every file system
//!    mounted at or below `exec/` (a run that asked for `local_mounts` may have left some),
//!    copies its declared outputs out
//!    of `exec/` into its scratch directory (`native/outputs.rs`), retires its account (every
//!    process of the uid killed, its record and home deleted, its per-user folder emptied, all
//!    shown gone) and marks the lease done (`native/remove.rs`). An account the pool cannot
//!    show gone is held: the removal fails, and the lifecycle treats it as a failed removal.
//!    Outputs that could not be copied fail it only as [`RuntimeError`] of its outputs.
//!    The lifecycle has the removal made on a thread of its own (`native/removing.rs`), never
//!    on its worker.
//!
//! A run whose start carried a sink, on a runtime given [`LiveLogs`]
//! ([`NativeRuntime::with_live_logs`]), has its two log files uploaded while it runs and
//! finished after its end ([`Runtime::logs_report`] gives the totals). See `native/logs.rs`.
//!
//! A start that pins a bundle (`RunSpec::bundle`) also has its bundle's trees pinned for
//! the run before anything is made, the trees the bundle writes to cloned into the run's
//! own `.trees` directory (below `exec/`), and `@bundle/<entrypoint>` resolved to the file in
//! the store (or the clone) that the bundle's config names; the environment and arguments are
//! the bundle's rules applied to the job's own (see `native/bundle.rs`). The pins end with
//! the run. Under `--read-model allow` its profile is an allow-list: it reads the base set of
//! the host's macOS version, its run directory, its run files and mounts, the bundle's trees,
//! the kinds the bundle declares and the Xcode the start names, and nothing else; the runtime
//! builds one only after the model's self-test passed at start (`native/allow.rs`), and a run
//! that pins no bundle keeps the open model.
//!
//! A run outlives a restart of the agent: its supervisor goes on waiting for the job and writes
//! the exit record with no agent running. The next process takes back each run of the journal
//! whose supervisor is still the process it recorded, or whose exit record is there: the
//! pool's open keeps the run's account, and the run is polled, stopped and removed as one this
//! process started. Every other account an earlier process lent is retired by the open, and
//! the other runs are listed ended (`native/adopt.rs`).
//!
//! # Privacy grants (TCC)
//!
//! The agent holds Full Disk Access, which a profile grants it; a native job and its
//! supervisor keep the responsibility and answer for the agent. A Mac agent without the grant
//! opens no pool and refuses every native job, `no-full-disk-access`. See `native/grant.rs`.
//!
//! A start named by its image runs when it carries a `run` and the runtime holds a bundle
//! store: the image reference is the bundle's name (the bundle pin of the legacy form), the
//! store pulls it by digest (an index resolves to its darwin/arm64 manifest) and the `run` is
//! the native body. A start named by its image without a `run`, or on a runtime with no
//! store, is refused `image-unsupported-here`.
//!
//! A job start's mounts of host paths (`docs/design/job-rootfs.md` 5.1, 5.2, 5.4; `native/mounts.rs`)
//! are links `exec/<rest>` for a target `/work/<rest>`, made before the run's first process,
//! with a read grant (and a write grant when read-write) of the canonical host path in its profile,
//! an exec deny for a `no_exec` mount, and every mount root but the trees root a read deny of
//! every run (a tree's link is read through the trees' rules instead, `mounts::trees_of`). Layers,
//! copy-on-write mounts, targets outside or at `/work` and a remapped host port are refused at
//! admission; a host port at its own number is refused by the lifecycle (this runtime offers none).
//! A `cwd` at or below a mount's link leaves `exec/` and fails the start (`native/cwd.rs`).
//!
//! # Stops
//!
//! [`Runtime::stop`] sends `SIGTERM` to the job's process group, so a job may flush; a second
//! stop moves nothing. The first poll after the grace that finds the job running sweeps the
//! run's processes by the job's audit session and the account's uid (`native/end.rs`), and
//! every later poll sweeps again until a sweep leaves none; only then is the job's end read
//! (`native/remove.rs`). The lifecycle holds the wall limit and calls the stop; a silence of
//! the server (`--silence-stop`) stops no native run that has begun, and the job bound (the
//! server's silence limit less the stop grace and a margin) stops them all.
//!
//! The environment of a run is the agent's (the body's own `env`, or the bundle's rules
//! applied to it, then `TMPDIR` and `JS_FILES_DIR`) with a job start's environment
//! (`RunSpec::env`) laid over it: the job's value wins where both name a variable; then the
//! account's names (`HOME`, `CFFIXED_USER_HOME`, `USER`, `LOGNAME`, `xcrun_db`), which no job
//! may set. It reaches the supervisor as its environment, never on the command line, whose
//! arguments every user of the Mac can read (`native/env.rs`).
//!
//! A start that names a `tree` input, which is retired and which no server sends, is refused
//! `native-unsupported`.
//!
//! # Loopback
//!
//! A job of the level `none` gets loopback, as a Linux job has its own: its profile lets it
//! listen on `127.0.0.1` and `::1` and connect to loopback, when the agent's ceiling
//! (`--native-network`) is `loopback` or above; under the ceiling `off` it has no network at
//! all (`native/profile.rs`, `level`). A Mac has one loopback for every user, so a job can
//! reach the host's own services on loopback and the listeners of the other jobs of the Mac.
//!
//! # Unix sockets and mounts
//!
//! A start at the network level `loopback_unix` gets loopback and, below its own run
//! directory only, binding and connecting Unix sockets (`native/profile.rs`, `net_of`); the
//! ceiling `loopback` admits it and the ceiling `off` refuses it (`native/network.rs`). A
//! start with `local_mounts` may mount a file system at a directory strictly below its run
//! directory, as its own user, whatever its level; every other run, and every other place,
//! stays denied mounts. What a run mounted below `exec/` is unmounted when it is removed,
//! before its outputs are read (`native/remove.rs`).
//!
//! A `stage` input is refused `native-unsupported`: this agent keeps no stage trees, and a
//! job's inputs are mounts of host paths (`docs/design/job-rootfs.md`, D66).
//!
//! What this runtime does not do yet: forward a declared port (a start that declares any is
//! refused `ports-not-supported`, see `native/network.rs`).
//! Toolchains get their temporary files from `TMPDIR` (inside the run directory) and may also
//! write the account's own per-user temporary and cache folders.
//!
//! The runtime is built in the macOS build only; the decisions it makes that need no Mac
//! (the account pool, the supervisor's steps) live in modules every build tests.

mod accounts;
mod adopt;
mod allow;
mod bundle;
mod cwd;
mod end;
mod env;
pub mod fence;
mod files;
pub mod grant;
mod journal;
mod logs;
mod mounts;
mod network;
pub(crate) mod open_files;
mod outputs;
mod pf;
mod profile;
mod put;
mod remove;
mod removing;
mod run;
mod settings;
mod start;
mod xcode;

use std::collections::BTreeMap;
use std::fmt::Display;
use std::fs::{self, File};
use std::io;
use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use js_agent_wire::{
    BUNDLE_PROGRAM_PREFIX, CpuSeries, HostPort, InputRef, JobUsage, LogReport, LogTail,
    MemorySeries, NativeSpec, PortRange, refusal,
};
use js_mac_pool::seatbelt::{AbsPath, Assurance, ReadModel};
use js_mac_session::full_disk_access::FullDiskAccess;

use crate::bundle::Placer;
use crate::egress::NetworkRefusal;
use crate::lifecycle::{
    Found, FsPrepared, JobFs, NativeRefusal, OutputsReport, Removal, RunHandle, RunSpec, Runtime,
    RuntimeError, Status, Wake,
};
use crate::logs::LiveLogs;
use crate::mac_accounts::{Pool, Retired};
use crate::mac_supervisor::{Launcher, StartOf};
use crate::mac_sweep::{MacTable, ProcessTable};
use crate::mac_usage::macos::MacProcesses;
use crate::mac_usage::{ProcessUsage, Series};
use crate::usage::{MonotonicClock, UsageClock as _};

pub use accounts::Accounts;
pub use allow::{ReadAllow, read_model_named};
pub use files::HandOver;
pub use journal::{Journal, PutRecord, RunRecord};
pub use mounts::{MountRoot, roots_of};
pub use network::Ceiling;
pub use pf::{Enforcer, PfFlags, PfPolicy, ProvisionError};
pub use put::{PutConfig, PutFlags, put_of};
pub use settings::{
    DEFAULT_HOMES, DEFAULT_MAX_FILE_MIB, DEFAULT_MAX_PROCESSES, DEFAULT_TOOL_ROOTS,
    MIN_MAX_FILE_MIB, NativeFlags, NativeSettings,
};
pub use start::STEPS;

/// What a native runtime is told, from the agent's flags.
#[derive(Debug, Clone)]
pub struct NativeConfig {
    /// The account pool the runs are lent their accounts from.
    pub accounts: Accounts,
    /// Where the pool makes its accounts' homes, canonical: a profile compares the path the
    /// kernel resolves.
    pub homes: PathBuf,
    /// The most network a run may ask for (`--native-network`): a start above it is refused
    /// (`network-above-ceiling`), never run with less. It also says whether a job of the level
    /// `none` gets loopback (`loopback` and above) or no network (`off`).
    pub network: Ceiling,
    /// The directories a start's program must lie under.
    pub tool_roots: Vec<PathBuf>,
    /// Paths no run may read, such as the agent's state and scratch roots, every mount root
    /// (a run reads only the mounts it was given) and the places only the privacy controls
    /// guard.
    pub read_denies: Vec<AbsPath>,
    /// The roots a job's mounts must lie beneath once their links are followed
    /// (`--mount-root`, `--mount-root-ro`), canonical; also in `read_denies`.
    pub mount_roots: Vec<MountRoot>,
    /// The ports of the host's loopback a job may reach (`--host-port`): a start that names
    /// another is refused `input-not-allowed`, and the profile of a start that names one
    /// allows a connect to it whatever the run's level.
    pub host_ports: Vec<PortRange>,
    /// Which reads the profile of a run that pins a bundle permits (`--read-model`): under
    /// [`ReadModel::Allow`] such a run reads only what its grants name (`native/allow.rs`),
    /// which needs the runtime's [`ReadAllow`] and the assurance of its start-up self-test.
    /// A run that pins no bundle keeps [`ReadModel::Open`] under either.
    pub read_model: ReadModel,
    /// The file the lease journal is kept in (in the state root).
    pub journal: PathBuf,
    /// The most bytes any one file a run writes may reach (its output included): the
    /// run's `RLIMIT_FSIZE`. A run that writes more is ended by `SIGXFSZ`.
    pub max_file_bytes: u64,
    /// The most processes a run may start. The run's `RLIMIT_NPROC` is this and one, for the
    /// supervisor that waits on the job as the run's account; a fork bomb stops at it.
    pub max_processes: u32,
    /// The most files each process of a run may hold open: the run's `RLIMIT_NOFILE`, its
    /// slot's share of the host's open-file table (`js_mac_pool::open_files`), which the agent
    /// sets at start ([`NativeSettings::with_open_files`]). `None` sets none: the run keeps the
    /// agent's own limit.
    pub max_open_files: Option<u64>,
    /// The most open files all the processes of a run may hold together: its slot's share of
    /// half of the host's open-file table (`js_mac_pool::open_files::OpenFiles::per_job`),
    /// which the agent sets at start. Past it, the lifecycle stops the run
    /// ([`crate::mac_usage::open_files`]). `None` holds the sum to nothing.
    pub job_open_files: Option<u64>,
    /// The check that the pf anchor of the pool is in force. Required when `network` is
    /// [`Ceiling::On`]: the runtime does not open without it. A ceiling of [`Ceiling::Open`]
    /// has none: nothing filters its jobs.
    pub egress: Option<Arc<dyn Enforcer>>,
    /// Whether the agent holds Full Disk Access, as its listing found at start. Only
    /// [`FullDiskAccess::Granted`] opens the pool and runs native jobs: every start is
    /// refused `no-full-disk-access` before anything is made otherwise (`native/grant.rs`).
    pub full_disk_access: FullDiskAccess,
}

/// Runs native jobs as accounts of the agent's pool, started by its supervisor.
pub struct NativeRuntime {
    /// The account pool; `None` when the agent does not hold Full Disk Access, and then every
    /// start is refused.
    pool: Option<Arc<Pool>>,
    /// What starts the supervisor of a run.
    launcher: Arc<dyn Launcher>,
    config: NativeConfig,
    term: u64,
    next: u64,
    runs: BTreeMap<String, run::Run>,
    /// The mounts of the job starts whose file system was resolved, by run id, until their
    /// start takes them (`native/mounts.rs`).
    plans: mounts::Plans,
    /// The bundle store, on an agent that has one.
    bundles: Option<Arc<Placer>>,
    xcodes: xcode::Table,
    journal: Journal,
    /// Gives a run's files to its account.
    hand_over: HandOver,
    /// Live logs, when the runtime uploads them ([`NativeRuntime::with_live_logs`]).
    logs: Option<LiveLogs>,
    /// The wall clock, in milliseconds since the Unix epoch: when a run started and each step
    /// of its start was done, and when a stop's grace ends.
    now_ms: Clock,
    /// Whether each run's supervisor opens an audit session of its own (which needs root).
    new_session: bool,
    /// The process table a run's processes are swept from (`native/end.rs`).
    table: Arc<dyn ProcessTable + Send + Sync>,
    /// The account the last removal retired, and what its retirement showed.
    last_retired: Option<(String, Retired)>,
    /// The put ingest runs' outputs are committed to, when the agent was given one
    /// (`native/put.rs`).
    put: Option<PutConfig>,
    /// The put of each run that has a put target, by lease, until its removal is done.
    puts: BTreeMap<String, put::PutRun>,
    /// What each removed run committed, by lease, until the lifecycle asks.
    committed: BTreeMap<String, OutputsReport>,
    /// What finds the lent account's own per-user temporary and cache folders, which its
    /// run may write; none grants nothing there.
    own_folders: Option<OwnFolders>,
    /// How many polls the self-test makes for its run to end; none is the default
    /// ([`NativeRuntime::with_self_test_polls`] sets it for tests).
    self_test_polls: Option<u32>,
    /// What the allow read model needs of the host, under `--read-model allow`
    /// ([`NativeRuntime::with_read_allow`]).
    read_allow: Option<ReadAllow>,
    /// The proof that the allow read model's self-test passed in this process: only with it
    /// does a run that pins a bundle get a profile under that model.
    assurance: Option<Assurance>,
    /// What a run's processes are sampled from at each poll ([`crate::mac_usage`]).
    processes: Arc<dyn ProcessUsage>,
    /// The series each run records (`--cpu-series`, `--memory-series`).
    series: Series,
    /// The monotonic clock the samples are timed by, in microseconds.
    mono_us: Clock,
    /// When a process started, by which a supervisor is known again after a restart
    /// (`native/adopt.rs`).
    start_of: StartOf,
    /// What unmounts the file systems mounted at or below a run's directory when the run is
    /// removed ([`NativeRuntime::with_unmounter`]); the pool's by default.
    unmounter: Unmounter,
    /// The removals under way off the lifecycle's worker (`native/removing.rs`).
    removals: removing::Removals,
    /// The name of the trees root among the mount roots (`--native-trees-root`), under which
    /// every provider serves ([`NativeRuntime::with_trees_name`]).
    trees_name: Option<String>,
}

/// Finds an account's own per-user temporary and cache folders (its uid's, below
/// `/private/var/folders`), given the account and its home.
pub type OwnFolders =
    Arc<dyn Fn(&crate::mac_accounts::Account, &Path) -> io::Result<Vec<PathBuf>> + Send + Sync>;

/// Unmounts every file system mounted at or below a directory, the deepest first, and says in
/// words which mount points it could not unmount.
pub type Unmounter = Arc<dyn Fn(&Path) -> Result<(), String> + Send + Sync>;

/// The unmounts of `pool`, which a runtime with no pool has none of ([`Pool::unmount_below`]).
fn pool_unmounter(pool: Option<Arc<Pool>>) -> Unmounter {
    Arc::new(move |dir: &Path| pool.as_ref().map_or(Ok(()), |p| p.unmount_below(dir)))
}

/// A wall clock: milliseconds since the Unix epoch.
pub type Clock = Arc<dyn Fn() -> u64 + Send + Sync>;

/// The system's monotonic clock, in microseconds since the runtime was made.
fn system_mono_clock() -> Clock {
    let clock = MonotonicClock::new();
    Arc::new(move || clock.now_usec())
}

/// The system's wall clock.
fn system_clock() -> Clock {
    Arc::new(|| {
        let since = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default();
        u64::try_from(since.as_millis()).unwrap_or(u64::MAX)
    })
}

impl NativeRuntime {
    /// A runtime whose runs start through `launcher`, over the account pool of
    /// `config.accounts` on this Mac, which it opens when `config.full_disk_access` is
    /// [`FullDiskAccess::Granted`] (and leaves closed otherwise: every start is then refused).
    /// The pool keeps the accounts of the runs of the journal this process takes back
    /// ([`NativeRuntime::adoptable`]) and retires every other account an earlier process
    /// lent. Its run ids are `term.0`, `term.1` and so on.
    ///
    /// # Errors
    ///
    /// A ceiling of `on` with no check of the pf anchor, or a pool that cannot be opened.
    pub fn open(
        launcher: Arc<dyn Launcher>,
        config: NativeConfig,
        term: u64,
    ) -> Result<Self, RuntimeError> {
        gate(&config)?;
        let adopted = Self::adoptable(&config.journal);
        let pool = accounts::open(&config.accounts, config.full_disk_access, &adopted)?;
        // Asked once for each slot: a later account of it has the kept folders checked again.
        let known = Arc::new(crate::mac_accounts::user_dirs::KnownFolders::default());
        let own: OwnFolders =
            Arc::new(move |account: &crate::mac_accounts::Account, home: &Path| {
                crate::mac_accounts::macos::own_folders_known(&known, account, home)
            });
        Ok(Self::open_ungated(pool, launcher, config, term)?.with_own_folders(own))
    }

    /// As [`NativeRuntime::open`], over `pool` (opened by the caller, over a host of its
    /// own): how the tests give a pool over a fake host. An agent never calls it.
    ///
    /// # Errors
    ///
    /// A ceiling of `on` with no check of the pf anchor.
    #[doc(hidden)]
    pub fn over(
        pool: Option<Arc<Pool>>,
        launcher: Arc<dyn Launcher>,
        config: NativeConfig,
        term: u64,
    ) -> Result<Self, RuntimeError> {
        gate(&config)?;
        Self::open_ungated(pool, launcher, config, term)
    }

    /// As [`NativeRuntime::over`], without refusing a cap of `on` that has no check. For
    /// tests of the gate itself, which must refuse on its own whatever `open` let through;
    /// an agent never calls it.
    ///
    /// # Errors
    ///
    /// The thread of the removal pool could not be made.
    #[doc(hidden)]
    pub fn open_ungated(
        pool: Option<Arc<Pool>>,
        launcher: Arc<dyn Launcher>,
        config: NativeConfig,
        term: u64,
    ) -> Result<Self, RuntimeError> {
        let journal = Journal::new(&config.journal);
        let unmounter = pool_unmounter(pool.clone());
        let removals = removing::Removals::new().map_err(|why| fail(&"the removal pool", &why))?;
        Ok(Self {
            pool,
            launcher,
            config,
            term,
            next: 0,
            runs: BTreeMap::new(),
            plans: BTreeMap::new(),
            bundles: None,
            xcodes: BTreeMap::new(),
            journal,
            hand_over: files::lchown(),
            logs: None,
            now_ms: system_clock(),
            new_session: true,
            table: Arc::new(MacTable),
            last_retired: None,
            put: None,
            puts: BTreeMap::new(),
            committed: BTreeMap::new(),
            own_folders: None,
            self_test_polls: None,
            read_allow: None,
            assurance: None,
            processes: Arc::new(MacProcesses::new()),
            series: Series::default(),
            mono_us: system_mono_clock(),
            start_of: Arc::new(crate::mac_supervisor::macos::start_of),
            unmounter,
            removals,
            trees_name: None,
        })
    }

    /// The same runtime with `name` as the name of the trees root among the mount roots
    /// (`--native-trees-root`; the root itself is the one `config.mount_roots` marks): every
    /// provider serves beneath it ([`Runtime::served_roots`]), and it is gone while no file
    /// system is mounted on it ([`Runtime::gone_roots`]).
    #[must_use]
    pub fn with_trees_name(self, name: Option<String>) -> Self {
        Self {
            trees_name: name,
            ..self
        }
    }

    /// The account the last removal retired and what its retirement showed (the processes it
    /// killed, each item of the proof that it is gone): what the development verb prints.
    #[doc(hidden)]
    #[must_use]
    pub fn last_retired(&self) -> Option<&(String, Retired)> {
        self.last_retired.as_ref()
    }

    /// Whether the runtime has an account pool: the agent holds Full Disk Access.
    #[must_use]
    pub fn has_pool(&self) -> bool {
        self.pool.is_some()
    }

    /// The same runtime, reading the wall clock from `now_ms`. For tests; an agent never
    /// calls it.
    #[doc(hidden)]
    #[must_use]
    pub fn with_clock(self, now_ms: Clock) -> Self {
        Self { now_ms, ..self }
    }

    /// The same runtime, finding each lent account's own per-user temporary and cache folders
    /// with `find`, which the run may then write (as [`NativeRuntime::open`] does with the
    /// system's answer, asked as the account). A runtime made otherwise grants none.
    #[must_use]
    pub fn with_own_folders(self, find: OwnFolders) -> Self {
        Self {
            own_folders: Some(find),
            ..self
        }
    }

    /// Whether the runtime finds the lent account's own per-user folders
    /// ([`NativeRuntime::with_own_folders`]): [`NativeRuntime::open`] sets it, the other
    /// constructors do not. For tests; an agent never calls it.
    #[doc(hidden)]
    #[must_use]
    pub fn has_own_folders(&self) -> bool {
        self.own_folders.is_some()
    }

    /// The same runtime, its self-test making at most `polls` polls for its run to end (the
    /// default when never called): with none, the run is still going when the count is
    /// reached, so the self-test stops and removes it. For tests; an agent never calls it.
    #[doc(hidden)]
    #[must_use]
    pub fn with_self_test_polls(self, polls: u32) -> Self {
        Self {
            self_test_polls: Some(polls),
            ..self
        }
    }

    /// The same runtime, its supervisors opening no audit session of their own, which only root
    /// may: how a test runs the real supervisor as the user running the tests. An agent never
    /// calls it.
    #[doc(hidden)]
    #[must_use]
    pub fn without_new_session(self) -> Self {
        Self {
            new_session: false,
            ..self
        }
    }

    /// The same runtime, sampling the usage of a run's processes from `processes` in place of
    /// the Mac's own. For tests, whose runs are the test user's own processes; an agent never
    /// calls it.
    #[doc(hidden)]
    #[must_use]
    pub fn with_process_usage(self, processes: Arc<dyn ProcessUsage>) -> Self {
        Self { processes, ..self }
    }

    /// The same runtime, its runs recording the series `series` names (`--cpu-series`,
    /// `--memory-series`) and sending them with their results.
    #[must_use]
    pub fn with_series(self, series: Series) -> Self {
        Self { series, ..self }
    }

    /// The same runtime, unmounting the file systems below a removed run's directory with
    /// `unmounter` in place of the pool's. For tests, whose pool is over a fake host and has
    /// nothing mounted; an agent never calls it.
    #[doc(hidden)]
    #[must_use]
    pub fn with_unmounter(self, unmounter: Unmounter) -> Self {
        Self { unmounter, ..self }
    }

    /// The same runtime, sweeping a run's processes from `table` in place of the Mac's own.
    /// For tests, whose runs are the test user's own processes; an agent never calls it.
    #[doc(hidden)]
    #[must_use]
    pub fn with_process_table(self, table: Arc<dyn ProcessTable + Send + Sync>) -> Self {
        Self { table, ..self }
    }

    /// The same runtime, giving a run's files to its account through `hand_over` in place of
    /// `lchown`, which needs root. For tests; an agent never calls it.
    #[doc(hidden)]
    #[must_use]
    pub fn with_hand_over(self, hand_over: HandOver) -> Self {
        Self { hand_over, ..self }
    }

    /// The same runtime, with `placer` as its bundle store: a start that names a bundle
    /// pins the bundle's trees through it for the run.
    #[must_use]
    pub fn with_bundles(self, placer: Arc<Placer>) -> Self {
        Self {
            bundles: Some(placer),
            ..self
        }
    }

    /// The same runtime, committing the output of each run with a put target to the put
    /// ingest `put` (`native/put.rs`), whose root becomes a read deny of every run; `None`
    /// commits nothing.
    #[must_use]
    pub fn with_put(mut self, put: Option<PutConfig>) -> Self {
        let denied = put.as_ref().and_then(|put| AbsPath::new(&put.root).ok());
        if let Some(denied) = denied.filter(|root| !self.config.read_denies.contains(root)) {
            self.config.read_denies.push(denied);
        }
        Self { put, ..self }
    }

    /// The same runtime, uploading with `logs` the output of each run whose start carries a
    /// sink (`native/logs.rs`).
    #[must_use]
    pub fn with_live_logs(self, logs: LiveLogs) -> Self {
        let logs = Some(logs);
        Self { logs, ..self }
    }

    /// The bundle store, if the runtime has one.
    #[must_use]
    pub fn bundles(&self) -> Option<&Arc<Placer>> {
        self.bundles.as_ref()
    }

    /// Whether the pf anchor of the pool is in force right now, when the ceiling is `on`
    /// (the one value whose jobs the anchor limits; an `open` ceiling has no filter to
    /// check). Asked afresh at every call: a reload of the main ruleset can drop the anchor
    /// at any time, so no answer is kept. The text is the first line of what the provisioner
    /// said, with the flag that makes the check necessary.
    fn pf_in_force(&self) -> Result<(), RuntimeError> {
        if self.config.network != Ceiling::On {
            return Ok(());
        }
        // Fails closed: `open` refuses a cap of `on` with no check, and this does not rely
        // on it.
        let Some(check) = &self.config.egress else {
            return Err(fail(
                &"--native-network",
                &"on has no check of the pf anchor of the pool",
            ));
        };
        check.enforced().map_err(|why| {
            tracing::warn!("the pf anchor is not in force: {why}");
            let said = why.to_string();
            fail(
                &"--native-network",
                &format!(
                    "on needs the pf anchor of the pool in force: {}",
                    said.lines().next().unwrap_or_default()
                ),
            )
        })
    }
}

/// Refuses a ceiling of `on` with no check of the pf anchor.
fn gate(config: &NativeConfig) -> Result<(), RuntimeError> {
    match config.network == Ceiling::On && config.egress.is_none() {
        true => Err(RuntimeError::new(
            "--native-network: on needs the check of the pf anchor of the pool \
             (--native-pf-uid-start and --native-pf-uid-count)",
        )),
        false => Ok(()),
    }
}

impl Runtime for NativeRuntime {
    fn create_and_start(&mut self, spec: &RunSpec) -> Result<RunHandle, RuntimeError> {
        self.start(spec)
    }

    /// The first sample of `id`'s processes that held more open files than its share, as the
    /// result of its stop says it.
    fn open_files_over(&self, id: &RunHandle) -> Option<String> {
        let over = self.runs.get(&id.0)?.job.as_ref()?.over?;
        Some(over.to_string())
    }

    /// The steps of the start of `id` ([`STEPS`]), each with when it was done; once.
    fn start_steps(&mut self, id: &RunHandle) -> Vec<(&'static str, u64)> {
        let run = self.runs.get_mut(&id.0);
        run.map(|run| std::mem::take(&mut run.marks))
            .unwrap_or_default()
    }

    fn poll(&mut self, id: &RunHandle) -> Result<Status, RuntimeError> {
        Ok(self.poll_run(id))
    }

    /// `SIGTERM` to the job's process group; its processes are ended at the first poll after
    /// `grace` (`native/remove.rs`).
    fn stop(&mut self, id: &RunHandle, grace: Duration) -> Result<(), RuntimeError> {
        self.stop_run(id, grace);
        Ok(())
    }

    /// Ends the run's processes, copies its outputs, retires its account, and only then
    /// reports outputs that could not be copied (`native/remove.rs`), on the caller's thread.
    fn remove(&mut self, id: &RunHandle) -> Result<(), RuntimeError> {
        self.remove_run(id)
    }

    /// As [`Runtime::remove`], on the thread of the removal pool (`native/removing.rs`).
    fn removing(&mut self, id: &RunHandle) -> Removal {
        self.remove_off_worker(id)
    }

    /// The removal pool rings `wake` once a removal answered.
    fn set_wake(&mut self, wake: Wake) {
        self.removals.set_wake(wake);
    }

    /// Drops the leases an earlier process left whose job never started (`native/adopt.rs`).
    fn reclaim(&mut self) -> Vec<String> {
        self.drop_unstarted()
    }

    /// Every run this runtime holds, the runs an earlier process left taken back or listed
    /// ended first (`native/adopt.rs`).
    fn list_labelled(&mut self) -> Result<Vec<Found>, RuntimeError> {
        self.take_back()?;
        Ok(self.found())
    }

    /// Refuses a job start's environment that sets a name of the run's account
    /// (`invalid-env`): the runtime sets those itself (`native/env.rs`).
    fn check_env(&self, env: &[(String, String)]) -> Result<(), NativeRefusal> {
        env::check_names("env", env.iter().map(|(name, _)| name.as_str())).map_err(|why| {
            NativeRefusal {
                code: refusal::INVALID_ENV,
                why: why.0,
            }
        })
    }

    fn log_tail(&mut self, id: &RunHandle) -> Result<Option<LogTail>, RuntimeError> {
        match self.runs.get(&id.0) {
            None => Ok(None),
            Some(run) => logs::tail(&run.scratch)
                .map(Some)
                .map_err(|why| fail(&"the log", &why)),
        }
    }

    fn logs_report(&mut self, id: &RunHandle) -> Option<LogReport> {
        self.runs.get(&id.0).and_then(|run| run.logs.report())
    }

    /// What the run's processes used: from the samples of the polls and the supervisor's wait
    /// of the job (`crate::mac_usage`); none for a run an earlier process left that was not
    /// taken back, or one with neither. A run taken back is sampled from its first poll here.
    fn usage(&mut self, id: &RunHandle) -> Option<JobUsage> {
        let job = self.runs.get(&id.0)?.job.as_ref()?;
        job.usage.usage(job.reaped)
    }

    /// The run's CPU second by second, with `--cpu-series`.
    fn cpu_series(&mut self, id: &RunHandle) -> Option<CpuSeries> {
        let job = self.runs.get(&id.0)?.job.as_ref()?;
        job.usage.cpu_series((self.mono_us)(), job.reaped)
    }

    /// The run's memory (the footprint of its processes) second by second, with
    /// `--memory-series`.
    fn memory_series(&mut self, id: &RunHandle) -> Option<MemorySeries> {
        let job = self.runs.get(&id.0)?.job.as_ref()?;
        job.usage.memory_series((self.mono_us)())
    }

    /// What the removal of `id` committed to the put ingest (`native/put.rs`), once.
    fn outputs_report(&mut self, id: &RunHandle) -> Option<OutputsReport> {
        self.committed.remove(&id.0)
    }

    fn supports_gpus(&self) -> bool {
        false
    }

    /// At the agent's start: with a ceiling of `on`, the pf anchor must be in force.
    fn check_egress(&self) -> Result<(), RuntimeError> {
        self.pf_in_force()
    }

    /// Before every native start, after [`Runtime::check_native`] admitted its level: a job
    /// that asks for the filtered network (`on`, the job level `allow-list`) on an agent
    /// whose ceiling is `on` is refused unless the pf anchor is in force now. The check
    /// follows the job: a job with no network, loopback only or `open` never asks pf and never
    /// fails for a missing anchor. Under a ceiling of `open` an `on` job is not checked
    /// either: that operator set no filter, which only the ceiling `on` asks for. A job whose
    /// bundle lowers the network after this is still checked, which only refuses more.
    fn check_native_egress(&self, native: &NativeSpec) -> Result<(), RuntimeError> {
        match network::needs_anchor(network::of_body(native.network)) {
            true => self.pf_in_force(),
            false => Ok(()),
        }
    }

    /// A start named by its image that reaches here is one this runtime cannot run: a
    /// bundle has no command of its own, so a start without a `run` is refused, and so is
    /// any image start on a runtime with no bundle store. It is refused before anything is
    /// made, with the code that says so, never as a native start it is not. (A start with a
    /// `run` on a runtime with a store never asks: [`Runtime::runs_image_runs`].)
    fn check_image(&self) -> Result<(), NativeRefusal> {
        Err(NativeRefusal {
            code: refusal::IMAGE_UNSUPPORTED_HERE,
            why: "this agent runs an image only as a bundle, with a run".to_owned(),
        })
    }

    /// The host ports `--host-port` allows: a native job reaches each it names at its own
    /// number on the host's loopback, which its profile opens to that port whatever its level
    /// (`native/profile.rs`). A run taken back after a restart keeps the profile it started
    /// with, so it loses none ([`Runtime::host_port_lost`] keeps its default).
    fn host_ports(&self) -> Vec<PortRange> {
        self.config.host_ports.clone()
    }

    /// Mounts of host paths, as links in `exec/` (`native/mounts.rs`); layers are refused.
    fn layered_rootfs(&self) -> bool {
        true
    }

    /// A mount source beneath `--native-put-root`: the run's put target, or a mount the
    /// lookup refuses (`native/mounts.rs`), never one held to the mount roots.
    fn owns_host_path(&self, path: &str) -> bool {
        self.put
            .as_ref()
            .is_some_and(|put| Path::new(path).starts_with(&put.root))
    }

    fn check_job_fs(&self, fs: &JobFs, host_ports: &[HostPort]) -> Result<(), NativeRefusal> {
        mounts::check(fs, host_ports)
    }

    /// The trees root while no file system is mounted on it, as the table of mounts says
    /// ([`crate::native_fs::trees_unmounted`]): it is read at every step, and never the root
    /// itself, which a provider's file system that hangs would hang.
    fn gone_roots(&mut self, _now_ms: u64) -> BTreeMap<String, String> {
        let root = self.config.mount_roots.iter().find(|root| root.trees);
        let gone = self.trees_name.as_ref().zip(root).and_then(|(name, root)| {
            let table = crate::mac_accounts::macos::mounted();
            crate::native_fs::trees_unmounted(&root.path, table).map(|why| (name.clone(), why))
        });
        gone.into_iter().collect()
    }

    /// The trees root: every provider of a Mac serves beneath it.
    fn served_roots(&self) -> Vec<String> {
        self.trees_name.iter().cloned().collect()
    }

    fn resolve_fs(&mut self, run_id: &str, _image: &str, fs: &JobFs, _now_ms: u64) -> FsPrepared {
        let put_root = self.put.as_ref().map(|put| put.root.as_path());
        let roots = (self.config.mount_roots.as_slice(), put_root);
        mounts::resolve(roots, &mut self.plans, run_id, fs)
    }

    fn discard_fs(&mut self, run_id: &str) -> Result<(), RuntimeError> {
        self.plans.remove(run_id);
        Ok(())
    }

    /// With a bundle store, the image of a start with a `run` is the bundle it runs from.
    fn runs_image_runs(&self) -> bool {
        self.bundles.is_some()
    }

    fn check_xcode(&self, build: &str) -> Result<(), NativeRefusal> {
        xcode::check(&self.xcodes, build)
    }

    /// Refuses, before anything is made: first a host whose agent does not hold Full Disk
    /// Access (`no-full-disk-access`, `native/grant.rs`), then a body whose environment sets
    /// a name of the run's account (`invalid-env`), then a level above the agent's ceiling
    /// (`network-above-ceiling`; it is never run with less), then any declared port
    /// (`ports-not-supported`: a Mac forwards none), then a `stage` input
    /// (`native-unsupported`: this agent keeps no stage trees) or a retired `tree` input
    /// (`native-unsupported`: no server sends one, and nothing here attaches it), then a
    /// working directory whose text leaves `exec/` (`invalid-job`). Mount inputs are staged
    /// into `exec/` when the run starts and outputs are collected when it is removed.
    fn check_native(&self, native: &NativeSpec) -> Result<(), NativeRefusal> {
        grant::admit(self.config.full_disk_access)?;
        env::check_names("native.env", native.env.keys().map(String::as_str)).map_err(|why| {
            NativeRefusal {
                code: refusal::INVALID_ENV,
                why: why.0,
            }
        })?;
        let refused = |why: NetworkRefusal| NativeRefusal {
            code: why.code,
            why: why.detail,
        };
        network::admit(self.config.network, network::of_body(native.network)).map_err(refused)?;
        network::check_ports(&native.ports).map_err(refused)?;
        for input in &native.inputs {
            let why = match input {
                InputRef::Mount { .. } => continue,
                InputRef::Stage { .. } => {
                    "this agent keeps no stage trees: only mount inputs are staged"
                }
                InputRef::Tree { .. } => "a tree input is retired: only mount inputs are staged",
            };
            return Err(NativeRefusal {
                code: refusal::NATIVE_UNSUPPORTED,
                why: why.to_owned(),
            });
        }
        cwd::check(&native.cwd).map_err(|why| NativeRefusal {
            code: refusal::INVALID_JOB,
            why: why.to_string(),
        })?;
        if native.program.starts_with(BUNDLE_PROGRAM_PREFIX) {
            return match self.bundles {
                Some(_) => Ok(()),
                None => Err(NativeRefusal {
                    code: refusal::BUNDLE_UNSUPPORTED,
                    why: "this agent holds no bundle store".to_owned(),
                }),
            };
        }
        let program = Path::new(&native.program);
        if !self
            .config
            .tool_roots
            .iter()
            .any(|root| program.starts_with(root))
        {
            return Err(NativeRefusal {
                code: refusal::INVALID_PROGRAM,
                why: format!("{} lies under no tool root", native.program),
            });
        }
        Ok(())
    }
}

/// An error of `what`, for the operator's log.
fn fail(what: &dyn Display, why: &dyn Display) -> RuntimeError {
    RuntimeError::new(format!("{what}: {why}"))
}

/// Makes the directory `path`, private to `uid`, given to it through `hand_over` (its group
/// unchanged), and opens it. No process of that account exists yet, so nothing can race the
/// steps.
fn make_dir(path: &Path, uid: u32, hand_over: &HandOver) -> io::Result<File> {
    fs::create_dir(path)?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    let gid = fs::symlink_metadata(path)?.gid();
    hand_over(path, uid, gid)?;
    File::open(path)
}
