//! A container runtime in memory that the test thread and the worker thread share, a
//! clock the test moves, and the machine that hands both to the agent. Nothing here starts
//! a process.
//!
//! The runtime is made on the worker thread (as the agent does), from a `World` the test
//! keeps a handle to: the test makes containers exit, makes calls fail, holds a call
//! until it lets go, and reads what was called. Every wait on the other thread has a hang
//! guard that fails the test with a message; none is a time the test expects.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread::ThreadId;
use std::time::Duration;

#[cfg(target_os = "linux")]
use js_agent::cli_runtime::Mapping;
use js_agent::integrity::{FakeHost, HostView, Mount, Process, Watched};
#[cfg(target_os = "linux")]
use js_agent::lifecycle::Exit;
use js_agent::lifecycle::{Clock, ProviderAnswer, ProviderCall, Providers, Runtime, Wake};
#[cfg(target_os = "linux")]
use js_agent::lifecycle::{
    Found, Prepared, RunHandle, RunSpec, RuntimeError, Status, Ticket, label,
};
#[cfg(target_os = "macos")]
use js_agent::native::NativeRuntime;
use js_agent::quota::{FakeQuota, ScratchQuota};
use js_agent::vm::VmSettings;
use js_agent::{Backend, FileReader, Machine, RuntimeBuild, SharedClock};
use js_vm_lease::VmDriver;
use js_vm_lease::fake::FakeDriver;

/// How long a test waits for the other thread before it fails.
pub const HANG_GUARD: Duration = Duration::from_secs(120);

/// A clock that moves only when a test says so. Clones share one reading. It has no Unix time
/// until a test gives it one ([`TestClock::set_unix_ms`]).
#[derive(Default)]
pub struct TestClock {
    ms: AtomicU64,
    unix_ms: Mutex<Option<u64>>,
}

impl TestClock {
    pub fn advance(&self, ms: u64) {
        self.ms.fetch_add(ms, Ordering::SeqCst);
    }

    /// The Unix time the clock gives from now on, none for a clock that has none.
    pub fn set_unix_ms(&self, unix_ms: Option<u64>) {
        *self.unix_ms.lock().unwrap() = unix_ms;
    }
}

impl Clock for TestClock {
    fn now_ms(&self) -> u64 {
        self.ms.load(Ordering::SeqCst)
    }

    fn unix_ms(&self) -> Option<u64> {
        *self.unix_ms.lock().unwrap()
    }
}

#[cfg(target_os = "linux")]
struct Container {
    run_id: String,
    #[cfg(target_os = "linux")]
    labels: BTreeMap<String, String>,
    exit: Option<Exit>,
}

#[derive(Default)]
struct State {
    #[cfg(target_os = "linux")]
    containers: BTreeMap<String, Container>,
    #[cfg(target_os = "linux")]
    next: u32,
    /// Calls to fail: the name of the call and how many more times it fails. On every
    /// platform: a check's process listing ([`State::fails_listing`]) reads it on both.
    failing: BTreeMap<&'static str, u32>,
    /// `create_and_start` waits while this is set.
    #[cfg(target_os = "linux")]
    hold_creates: bool,
    /// `list_labelled` waits while this is set.
    #[cfg(target_os = "linux")]
    hold_lists: bool,
    /// The host view's process listing (the first thing a post-job check reads) waits while
    /// this is set.
    hold_checks: bool,
    /// How many process listings have begun, counted again from zero by [`World::hold_checks`].
    checking: u32,
    /// How many `create_and_start` calls have begun.
    #[cfg(target_os = "linux")]
    entered: u32,
    /// How many `poll` calls were made: one for each running container at every step.
    #[cfg(target_os = "linux")]
    polls: u32,
    /// The calls, in order: `create r1`, `stop r1`, `remove r1`, `list`.
    #[cfg(target_os = "linux")]
    log: Vec<String>,
    /// The run id and isolation of each create, in order. Kept on Linux only: its one
    /// reader, `crun_gpu_hello`, is a Linux-only module.
    #[cfg(target_os = "linux")]
    isolations: Vec<(String, js_agent_wire::Isolation)>,
    /// The call that panics, once.
    #[cfg(target_os = "linux")]
    panic_at: Option<&'static str>,
    /// The directory every container is in, as `<dir>/docker-<run>.scope`.
    #[cfg(target_os = "linux")]
    cgroup_base: Option<PathBuf>,
    /// The images being pulled: `prepare` answers `Pending` for them.
    #[cfg(target_os = "linux")]
    pulling: BTreeSet<String>,
    /// What the runtime was given to ring when a pull ends (`Runtime::set_wake`).
    #[cfg(target_os = "linux")]
    wake: Wake,
}

struct Inner {
    state: Mutex<State>,
    changed: Condvar,
}

/// What the runtime and the test both see. Clones share one world.
#[derive(Clone)]
pub struct World(Arc<Inner>);

impl World {
    pub fn new() -> Self {
        Self(Arc::new(Inner {
            state: Mutex::new(State::default()),
            changed: Condvar::new(),
        }))
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.0.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The container of `run_id` exits with `code`.
    #[cfg(target_os = "linux")]
    pub fn exit(&self, run_id: &str, code: i32) {
        let mut state = self.lock();
        let found = state.containers.values_mut().find(|c| c.run_id == run_id);
        found.expect("no such container").exit = Some(Exit {
            code,
            oom_killed: false,
        });
    }

    /// Every container is in `<dir>/docker-<run>.scope`.
    #[cfg(target_os = "linux")]
    pub fn set_cgroup_base(&self, dir: &str) {
        self.lock().cgroup_base = Some(dir.into());
    }

    /// The calls so far, in order.
    #[cfg(target_os = "linux")]
    pub fn log(&self) -> Vec<String> {
        self.lock().log.clone()
    }

    /// How many `poll` calls the runtime answered so far: a step polls each running
    /// container once, so a test counts the worker's steps by them.
    #[cfg(target_os = "linux")]
    pub fn polls(&self) -> u32 {
        self.lock().polls
    }

    /// How many containers exist.
    #[cfg(target_os = "linux")]
    pub fn alive(&self) -> usize {
        self.lock().containers.len()
    }

    /// The run id and isolation of each create, in order. Linux only, like its caller
    /// `crun_gpu_hello`.
    #[cfg(target_os = "linux")]
    pub fn isolations(&self) -> Vec<(String, js_agent_wire::Isolation)> {
        self.lock().isolations.clone()
    }

    /// The run ids of the containers that were created, in order.
    #[cfg(target_os = "linux")]
    pub fn created(&self) -> Vec<String> {
        let log = self.log();
        let runs = log.iter().filter_map(|call| call.strip_prefix("create "));
        runs.map(str::to_owned).collect()
    }

    /// Makes the next `times` calls named `call` (`create`, `poll`, `stop`, `remove` or
    /// `list`, or `processes`: the process listing a post-job check reads) fail.
    #[cfg(target_os = "linux")]
    pub fn fail(&self, call: &'static str, times: u32) {
        self.lock().failing.insert(call, times);
    }

    /// Makes the next call named `call` panic.
    #[cfg(target_os = "linux")]
    pub fn panic_at(&self, call: &'static str) {
        self.lock().panic_at = Some(call);
    }

    /// From now on `create_and_start` waits for [`World::release`].
    #[cfg(target_os = "linux")]
    pub fn hold_creates(&self) {
        self.lock().hold_creates = true;
    }

    /// From now on `list_labelled` waits for [`World::release`].
    #[cfg(target_os = "linux")]
    pub fn hold_lists(&self) {
        self.lock().hold_lists = true;
    }

    /// From now on a post-job check waits, before it reads anything, for
    /// [`World::release`]; [`World::wait_checking`] counts the checks that began from here.
    #[cfg(target_os = "linux")]
    pub fn hold_checks(&self) {
        let mut state = self.lock();
        state.hold_checks = true;
        state.checking = 0;
    }

    /// Lets the held `create_and_start`, `list_labelled` and check calls go on.
    #[cfg(target_os = "linux")]
    pub fn release(&self) {
        let mut state = self.lock();
        state.hold_creates = false;
        state.hold_lists = false;
        state.hold_checks = false;
        drop(state);
        self.0.changed.notify_all();
    }

    /// Waits until `n` `create_and_start` calls have begun.
    #[cfg(target_os = "linux")]
    pub fn wait_entered(&self, n: u32) {
        let state = self.lock();
        let waited = self
            .0
            .changed
            .wait_timeout_while(state, HANG_GUARD, |state| state.entered < n)
            .unwrap_or_else(PoisonError::into_inner);
        assert!(
            !waited.1.timed_out(),
            "the worker never reached the runtime"
        );
    }

    /// Waits until `n` post-job checks have begun since [`World::hold_checks`].
    #[cfg(target_os = "linux")]
    pub fn wait_checking(&self, n: u32) {
        let state = self.lock();
        let waited = self
            .0
            .changed
            .wait_timeout_while(state, HANG_GUARD, |state| state.checking < n)
            .unwrap_or_else(PoisonError::into_inner);
        assert!(!waited.1.timed_out(), "the worker never began a check");
    }

    /// How many post-job checks have begun in this world (the agent's start takes a baseline
    /// of the host, which counts as one), or since [`World::hold_checks`].
    #[cfg(target_os = "linux")]
    pub fn checked(&self) -> u32 {
        self.lock().checking
    }

    /// A check begins: counted, and held while [`World::hold_checks`] is set. Whether its
    /// process listing fails ([`World::fail`] with `processes`).
    fn begin_check(&self) -> bool {
        let mut state = self.lock();
        state.checking += 1;
        self.0.changed.notify_all();
        while state.hold_checks {
            let (held, waited) = self
                .0
                .changed
                .wait_timeout(state, HANG_GUARD)
                .unwrap_or_else(PoisonError::into_inner);
            state = held;
            if waited.timed_out() {
                break;
            }
        }
        state.fails_listing()
    }

    /// `image` is being pulled: a start that names it waits until [`World::end_pull`].
    #[cfg(target_os = "linux")]
    pub fn begin_pull(&self, image: &str) {
        self.lock().pulling.insert(image.to_owned());
    }

    /// The pull of `image` is over: the image is here, and the runtime rings its wake when
    /// `rings`, as a runtime whose pull ends off the worker does.
    #[cfg(target_os = "linux")]
    pub fn end_pull(&self, image: &str, rings: bool) {
        let wake = {
            let mut state = self.lock();
            state.pulling.remove(image);
            state.wake.clone()
        };
        if rings {
            wake.wake();
        }
    }

    /// The runtime of the agent `host_id` on this world: it labels what it makes with the
    /// host id and lists only what carries the run label and its own host id.
    #[cfg(target_os = "linux")]
    pub fn runtime(&self, host_id: &str) -> WorldRuntime {
        WorldRuntime(self.clone(), host_id.to_owned())
    }

    /// A running container of the run `run_id` that the agent `host_id` made, which no
    /// runtime of another agent may list or stop.
    #[cfg(target_os = "linux")]
    pub fn leak(&self, run_id: &str, host_id: &str) {
        let mut state = self.lock();
        state.next += 1;
        let id = format!("c{}", state.next);
        let labels = [(label::RUN, run_id), (label::AGENT, host_id)];
        let labels = labels.map(|(key, value)| (key.to_owned(), value.to_owned()));
        let container = Container {
            run_id: run_id.to_owned(),
            labels: labels.into(),
            exit: None,
        };
        state.containers.insert(id, container);
    }
}

impl State {
    /// Whether a check's process listing fails now (and counts it).
    fn fails_listing(&mut self) -> bool {
        match self.failing.get_mut("processes") {
            Some(times) if *times > 0 => {
                *times -= 1;
                true
            }
            _ => false,
        }
    }

    /// Whether the call `call` fails now (and counts it), and panics if it is to.
    #[cfg(target_os = "linux")]
    fn fails(&mut self, call: &'static str) -> bool {
        if self.panic_at.take_if(|at| *at == call).is_some() {
            panic!("the {call} of the fake runtime panics");
        }
        match self.failing.get_mut(call) {
            Some(times) if *times > 0 => {
                *times -= 1;
                true
            }
            _ => false,
        }
    }
}

#[cfg(target_os = "linux")]
fn failed(call: &str) -> RuntimeError {
    RuntimeError::new(format!("{call} failed"))
}

/// The container runtime the worker thread makes.
#[cfg(target_os = "linux")]
pub struct WorldRuntime(World, String);

#[cfg(target_os = "linux")]
impl Runtime for WorldRuntime {
    fn set_wake(&mut self, wake: Wake) {
        self.0.lock().wake = wake;
    }

    fn prepare(&mut self, image: &str, _waited: Option<Ticket>) -> Prepared {
        match self.0.lock().pulling.contains(image) {
            true => Prepared::Pending(Ticket(1)),
            false => Prepared::Ready,
        }
    }

    fn create_and_start(&mut self, spec: &RunSpec) -> Result<RunHandle, RuntimeError> {
        let world = &self.0;
        let mut state = world.lock();
        state.entered += 1;
        world.0.changed.notify_all();
        while state.hold_creates {
            let (held, waited) = world
                .0
                .changed
                .wait_timeout(state, HANG_GUARD)
                .unwrap_or_else(PoisonError::into_inner);
            state = held;
            if waited.timed_out() {
                return Err(RuntimeError::new("the test never released the runtime"));
            }
        }
        state.log.push(format!("create {}", spec.run_id));
        #[cfg(target_os = "linux")]
        state.isolations.push((spec.run_id.clone(), spec.isolation));
        if state.fails("create") {
            return Err(failed("create"));
        }
        state.next += 1;
        let id = format!("c{}", state.next);
        let mut labels = spec.labels.clone();
        labels.insert(label::AGENT.to_owned(), self.1.clone());
        let container = Container {
            run_id: spec.run_id.clone(),
            labels,
            exit: None,
        };
        state.containers.insert(id.clone(), container);
        Ok(RunHandle(id))
    }

    fn poll(&mut self, id: &RunHandle) -> Result<Status, RuntimeError> {
        let mut state = self.0.lock();
        state.polls += 1;
        if state.fails("poll") {
            return Err(failed("poll"));
        }
        Ok(match state.containers.get(&id.0) {
            None => Status::Gone,
            Some(container) => container.exit.map_or(Status::Running, Status::Exited),
        })
    }

    fn stop(&mut self, id: &RunHandle, _grace: Duration) -> Result<(), RuntimeError> {
        let mut state = self.0.lock();
        let run = state.containers.get(&id.0).map(|c| c.run_id.clone());
        state.log.push(format!("stop {}", run.unwrap_or_default()));
        if state.fails("stop") {
            return Err(failed("stop"));
        }
        if let Some(container) = state.containers.get_mut(&id.0) {
            container.exit.get_or_insert(Exit {
                code: 137,
                oom_killed: false,
            });
        }
        Ok(())
    }

    fn remove(&mut self, id: &RunHandle) -> Result<(), RuntimeError> {
        let mut state = self.0.lock();
        let run = state.containers.get(&id.0).map(|c| c.run_id.clone());
        state
            .log
            .push(format!("remove {}", run.unwrap_or_default()));
        if state.fails("remove") {
            return Err(failed("remove"));
        }
        state.containers.remove(&id.0);
        Ok(())
    }

    fn cgroup(&mut self, id: &RunHandle) -> Option<PathBuf> {
        let state = self.0.lock();
        let run = &state.containers.get(&id.0)?.run_id;
        let base = state.cgroup_base.as_ref()?;
        Some(base.join(format!("docker-{run}.scope")))
    }

    fn check_egress(&self) -> Result<(), RuntimeError> {
        match self.0.lock().fails("egress") {
            true => Err(failed("egress")),
            false => Ok(()),
        }
    }

    fn list_labelled(&mut self) -> Result<Vec<Found>, RuntimeError> {
        let world = &self.0;
        let mut state = world.lock();
        while state.hold_lists {
            let (held, waited) = world
                .0
                .changed
                .wait_timeout(state, HANG_GUARD)
                .unwrap_or_else(PoisonError::into_inner);
            state = held;
            if waited.timed_out() {
                break;
            }
        }
        state.log.push("list".to_owned());
        if state.fails("list") {
            return Err(failed("list"));
        }
        let mine = |container: &&Container| {
            let agent = container.labels.get(label::AGENT);
            container.labels.contains_key(label::RUN) && agent == Some(&self.1)
        };
        Ok(state
            .containers
            .iter()
            .filter(|(_, container)| mine(container))
            .map(|(id, container)| Found {
                id: RunHandle(id.clone()),
                labels: container.labels.clone(),
                running_ms: 0,
                never_started: false,
            })
            .collect())
    }
}

/// How a [`FakeMachine`] misbehaves when the worker builds the lifecycle on it.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Build {
    /// It builds.
    Fine,
    /// The runtime cannot be made.
    RuntimeFails,
    /// The runtime panics while it is made.
    #[cfg(target_os = "linux")]
    Panics,
    /// The agent cannot see the host the checks read.
    HostNotSeen,
}

/// The limits of a native runtime's settings: the most bytes of one file, the most processes,
/// and the most open files of each process (none when the settings set none).
#[cfg(target_os = "macos")]
pub type NativeLimits = (u64, u32, Option<u64>);

/// The machine the agent is given in a test: the world's runtime, a quiet host and the test
/// clock.
#[derive(Clone)]
pub struct FakeMachine {
    pub world: World,
    pub clock: Arc<TestClock>,
    pub build: Build,
    pub files: SharedFiles,
    /// The scratch quota of the machine: one that works, unless a test replaces it.
    pub quota: Arc<FakeQuota>,
    /// For each native runtime made: whether its settings carried a bundle store.
    #[cfg(target_os = "macos")]
    pub bundles_seen: Arc<Mutex<Vec<bool>>>,
    /// For each native runtime made: the file size, process and open-file limits of its
    /// settings.
    #[cfg(target_os = "macos")]
    pub limits_seen: Arc<Mutex<Vec<NativeLimits>>>,
    /// For each native runtime made: the open files of all of a run's processes together.
    #[cfg(target_os = "macos")]
    pub job_files_seen: Arc<Mutex<Vec<Option<u64>>>>,
    /// The VM driver of the VM backend; none for a machine that runs no VMs (the default
    /// driver, which runs none off macOS).
    pub vms: Option<Arc<FakeDriver>>,
    /// What `providers` makes for an agent given mount providers: stand-ins that write what
    /// they are asked in the shared list, or why the machine cannot make them.
    pub providers: Result<Arc<Mutex<Vec<String>>>, String>,
    /// What the providers were given to ring (`Providers::set_wake`).
    provider_wake: Arc<Mutex<Wake>>,
}

/// The mount providers of a worker test: they have the names they were made for, write each
/// call they are sent as one line, and answer every call that it is done.
struct AskedProviders {
    host_id: String,
    names: Vec<String>,
    calls: Arc<Mutex<Vec<String>>>,
    wake: Arc<Mutex<Wake>>,
}

impl Providers for AskedProviders {
    fn has(&self, name: &str) -> bool {
        self.names.iter().any(|have| have == name)
    }

    fn names(&self) -> Vec<String> {
        self.names.clone()
    }

    fn ask(&mut self, provider: &str, call: &ProviderCall) -> ProviderAnswer {
        let mut calls = self.calls.lock().unwrap_or_else(PoisonError::into_inner);
        calls.push(format!("{} {provider} {call:?}", self.host_id));
        ProviderAnswer::Done(None)
    }

    fn set_wake(&mut self, wake: Wake) {
        *self.wake.lock().unwrap_or_else(PoisonError::into_inner) = wake;
    }
}

/// Cgroup files the test writes and the worker thread reads, and the threads that read.
#[derive(Clone, Default)]
pub struct SharedFiles(Arc<Mutex<Files>>);

#[derive(Default)]
struct Files {
    text: BTreeMap<String, String>,
    readers: Vec<ThreadId>,
}

impl SharedFiles {
    /// The file at `path` holds `text` from now on.
    #[cfg(target_os = "linux")]
    pub fn set(&self, path: &str, text: &str) {
        let mut state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        state.text.insert(path.to_owned(), text.to_owned());
    }

    /// The threads that read a file, one entry for each read.
    #[cfg(target_os = "linux")]
    pub fn readers(&self) -> Vec<ThreadId> {
        let state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        state.readers.clone()
    }
}

impl FileReader for SharedFiles {
    fn read(&self, path: &str) -> Result<String, String> {
        let mut state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        state.readers.push(std::thread::current().id());
        let found = state.text.get(path).cloned();
        found.ok_or_else(|| format!("{path}: No such file or directory"))
    }

    fn link(&self, _path: &str) -> Result<String, String> {
        Err("no links here".to_owned())
    }

    fn device(&self, _path: &Path) -> Result<u64, String> {
        Err("no devices here".to_owned())
    }

    fn is_tmpfs(&self, _path: &Path) -> Result<bool, String> {
        Err("no file systems here".to_owned())
    }

    fn facts(&self, _path: &Path) -> std::io::Result<js_agent::flags_file::FileFacts> {
        Err(std::io::Error::other("no facts here"))
    }

    fn entries(&self, _dir: &Path) -> Result<Vec<String>, std::io::Error> {
        Err(std::io::Error::from(std::io::ErrorKind::NotFound))
    }
}

impl FakeMachine {
    pub fn new() -> Self {
        Self::of(&World::new())
    }

    /// A machine over `world`: a second process on the same engine.
    pub fn of(world: &World) -> Self {
        Self {
            world: world.clone(),
            clock: Arc::default(),
            build: Build::Fine,
            files: SharedFiles::default(),
            quota: Arc::new(FakeQuota::new()),
            #[cfg(target_os = "macos")]
            bundles_seen: Arc::default(),
            #[cfg(target_os = "macos")]
            limits_seen: Arc::default(),
            #[cfg(target_os = "macos")]
            job_files_seen: Arc::default(),
            vms: None,
            providers: Ok(Arc::default()),
            provider_wake: Arc::default(),
        }
    }

    /// Rings the wake the machine's providers were given, as a provider's answer does. Only
    /// the Linux build's provider tests ring it.
    #[cfg(target_os = "linux")]
    pub fn ring_providers(&self) {
        let wake = self
            .provider_wake
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        wake.clone().wake();
    }

    /// The same machine, which cannot make the client of the mount providers: `why`.
    #[cfg(target_os = "linux")]
    pub fn without_providers(self, why: &str) -> Self {
        Self {
            providers: Err(why.to_owned()),
            ..self
        }
    }

    /// The calls the mount providers were sent so far, each as `<host id> <provider> <call>`.
    #[cfg(target_os = "linux")]
    pub fn provider_calls(&self) -> Vec<String> {
        match &self.providers {
            Ok(calls) => calls.lock().unwrap_or_else(PoisonError::into_inner).clone(),
            Err(_) => Vec::new(),
        }
    }

    /// The same machine, whose VMs `driver` makes.
    pub fn with_vms(self, driver: &Arc<FakeDriver>) -> Self {
        Self {
            vms: Some(Arc::clone(driver)),
            ..self
        }
    }

    /// For each native runtime made: whether its settings carried a bundle store.
    #[cfg(target_os = "macos")]
    pub fn bundles_seen(&self) -> Vec<bool> {
        self.bundles_seen.lock().unwrap().clone()
    }

    /// For each native runtime made: its settings' most bytes of one file, most processes and
    /// most open files of each process.
    #[cfg(target_os = "macos")]
    pub fn limits_seen(&self) -> Vec<NativeLimits> {
        self.limits_seen.lock().unwrap().clone()
    }

    /// For each native runtime made: its settings' most open files of a run's processes
    /// together.
    #[cfg(target_os = "macos")]
    pub fn job_files_seen(&self) -> Vec<Option<u64>> {
        self.job_files_seen.lock().unwrap().clone()
    }

    /// The same machine with `quota` as its scratch quota.
    #[cfg(target_os = "linux")]
    pub fn with_quota(self, quota: FakeQuota) -> Self {
        Self {
            quota: Arc::new(quota),
            ..self
        }
    }

    pub fn failing(build: Build) -> Self {
        Self {
            build,
            ..Self::new()
        }
    }
}

impl Machine for FakeMachine {
    fn clock(&self) -> SharedClock {
        self.clock.clone()
    }

    fn runtime(&self, build: &RuntimeBuild<'_>) -> Result<(Box<dyn Runtime>, Vec<String>), String> {
        match self.build {
            Build::RuntimeFails => Err("the engine does not answer".to_owned()),
            #[cfg(target_os = "linux")]
            Build::Panics => panic!("the runtime panics while it is made"),
            Build::Fine | Build::HostNotSeen => {
                // What opening the real runtime does for jobs mapped onto a range: the
                // checks take the range from the settings (the fake engine maps nothing).
                // A native agent's runtime (a macOS build's) is the real one, over a fake
                // supervisor; its settings hold no Full Disk Access, so it opens no pool.
                #[cfg(target_os = "macos")]
                {
                    let Backend::Native(native) = build.backend;
                    let launcher = crate::native::fake_launcher::FakeLauncher::new();
                    let opened = NativeRuntime::open(launcher, native.config().clone(), 1);
                    let runtime = opened.map_err(|why| why.to_string())?;
                    self.bundles_seen
                        .lock()
                        .unwrap()
                        .push(native.bundles().is_some());
                    let config = native.config();
                    self.limits_seen.lock().unwrap().push((
                        config.max_file_bytes,
                        config.max_processes,
                        config.max_open_files,
                    ));
                    let job_files = config.job_open_files;
                    self.job_files_seen.lock().unwrap().push(job_files);
                    let runtime = match native.bundles() {
                        Some(store) => runtime.with_bundles(Arc::clone(store)),
                        None => runtime,
                    };
                    Ok((Box::new(runtime), Vec::new()))
                }
                #[cfg(target_os = "linux")]
                {
                    let Backend::Container(settings) = build.backend;
                    settings.resolve(Mapping::new(231_072, 462_144));
                    Ok((
                        Box::new(self.world.runtime(build.host_id)),
                        vec!["the fake engine is ready".to_owned()],
                    ))
                }
            }
        }
    }

    fn cgroup_files(&self) -> Box<dyn FileReader> {
        Box::new(self.files.clone())
    }

    fn scratch_quota(&self, _root: &Path) -> Arc<dyn ScratchQuota> {
        self.quota.clone()
    }

    fn vm_driver(&self, settings: &VmSettings) -> Result<Arc<dyn VmDriver>, String> {
        match &self.vms {
            Some(driver) => Ok(driver.clone()),
            None => js_agent::vm::system_driver(settings),
        }
    }

    fn providers(
        &self,
        host_id: &str,
        sockets: &[(String, PathBuf, u32)],
    ) -> std::io::Result<Box<dyn Providers>> {
        let calls = self.providers.clone().map_err(std::io::Error::other)?;
        let names = sockets.iter().map(|(name, _, _)| name.clone()).collect();
        Ok(Box::new(AskedProviders {
            host_id: host_id.to_owned(),
            names,
            calls,
            wake: Arc::clone(&self.provider_wake),
        }))
    }

    fn view(&self) -> Box<dyn HostView> {
        let host = FakeHost::quiet();
        if self.build == Build::HostNotSeen {
            host.move_to_namespace("self", "pid", "pid:[4026539999]");
        }
        Box::new(AnyDirectory(host, self.world.clone()))
    }
}

/// A quiet host whose every watched directory exists and never changes. Its process listing
/// can be held by the test (see [`World::hold_checks`]).
struct AnyDirectory(FakeHost, World);

impl HostView for AnyDirectory {
    fn processes(&self) -> Result<Vec<Process>, String> {
        if self.1.begin_check() {
            return Err("the fake host's process listing fails".to_owned());
        }
        self.0.processes()
    }

    fn mounts(&self) -> Result<Vec<Mount>, String> {
        self.0.mounts()
    }

    fn users(&self) -> Result<BTreeSet<String>, String> {
        self.0.users()
    }

    fn groups(&self) -> Result<BTreeSet<String>, String> {
        self.0.groups()
    }

    fn modules(&self) -> Result<BTreeSet<String>, String> {
        self.0.modules()
    }

    fn watched(&self, _dir: &Path) -> Result<Watched, String> {
        Ok(Watched::Digest("quiet".to_owned()))
    }

    fn link(&self, path: &str) -> Result<String, String> {
        self.0.link(path)
    }

    fn file(&self, path: &str) -> Result<String, String> {
        self.0.file(path)
    }
}
