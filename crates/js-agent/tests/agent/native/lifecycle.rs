//! A native job through the lifecycle: the start, the exit, the stop and the wall limit
//! end the run as they end a container's, the user is removed with the run, and a start
//! the runtime cannot serve is refused with the code the server reads. The runtime is the
//! real one, over the real account pool on a fake host and the fake launcher (`mod.rs`): the
//! programs run, as the test's own user, and what the runtime asked of the supervisor is read
//! from the launcher.

use std::fs;
use std::sync::Arc;

use js_agent::bundle::{Admission, Placer, Registry, Settings};
use js_agent::lifecycle::{Config, Event, Lifecycle, NoChecks};
use js_agent::mac_accounts::{Pool, Settings as PoolSettings};
use js_agent::mac_supervisor::{Ended, ExitRecord};
use js_agent::native::{Ceiling, Enforcer, HandOver, Journal};
use js_agent_wire::{
    BookedResources, Command, InputRef, JobSpec, JobStartSpec, NetworkLevel, Outcome, RunSpec,
    refusal,
};
use js_mac_pool::seatbelt::AbsPath;
use js_oci::{Allow, Digest};
use js_types::{Arch, Os};
use serde_json::json;

use super::pf_gate::{Fake, Verdict};
use super::{
    FakeAccounts, FakeLauncher, Launched, TERM, config, keep_owner, native, open_pool,
    pool_settings,
};
use crate::bundle::wired::{Served, rig};
use crate::lifecycle::fake::ManualClock;
use crate::lifecycle::{cleanup, config_in, names, reply, reply_json};
use crate::support::Scratch;
use js_agent::native::{NativeConfig, NativeRuntime};

/// A named change to the agent's bundle settings, made against the registry served.
type SettingsCase = (&'static str, fn(&mut Settings, &Served));
/// A named change to a start.
type SpecCase = (&'static str, fn(&mut JobSpec));

/// The slots of the pool of a lifecycle that gives nothing away ([`keep_owner`]): enough for
/// the runs of the lifecycle's four CPUs at once.
const SLOTS: u32 = 4;

/// A lifecycle over a native runtime over a pool on a fake host and a fake launcher.
pub(super) struct Native {
    pub(super) life: Lifecycle,
    pub(super) launcher: Arc<FakeLauncher>,
    pub(super) accounts: Arc<FakeAccounts>,
    pub(super) pool: Arc<Pool>,
    pub(super) settings: PoolSettings,
    pub(super) clock: ManualClock,
    pub(super) dir: Scratch,
    /// The lifecycle's configuration, for the lifecycle of a restart.
    config: Config,
}

/// The most steps a test takes for a program to end.
const STEPS: u32 = 50_000_000;

fn canonical(dir: &Scratch, name: &str) -> AbsPath {
    AbsPath::new(&fs::canonicalize(dir.path(name)).unwrap()).unwrap()
}

impl Native {
    pub(super) fn new(name: &str) -> Self {
        Self::with(name, None)
    }

    /// A lifecycle whose runtime holds the bundle store `bundles` names, and which judges
    /// starts that pin a bundle by the admission it names.
    pub(super) fn with(name: &str, bundles: Option<(Arc<Placer>, Admission)>) -> Self {
        Self::built(name, bundles, |_| {})
    }

    /// As [`Native::with`], with the runtime's configuration changed by `adjust`.
    pub(super) fn built(
        name: &str,
        bundles: Option<(Arc<Placer>, Admission)>,
        adjust: impl FnOnce(&mut NativeConfig),
    ) -> Self {
        Self::assembled(name, bundles, adjust, true)
    }

    /// As [`Native::built`], over a runtime opened without the refusal of a cap of `on` that
    /// has no check.
    pub(super) fn ungated(name: &str, adjust: impl FnOnce(&mut NativeConfig)) -> Self {
        Self::assembled(name, None, adjust, false)
    }

    fn assembled(
        name: &str,
        bundles: Option<(Arc<Placer>, Admission)>,
        adjust: impl FnOnce(&mut NativeConfig),
        gated: bool,
    ) -> Self {
        Self::made(name, bundles, adjust, gated, |_| {}, None, SLOTS)
    }

    /// A lifecycle whose configuration `life` has changed (its files root is `files` in the
    /// test's directory, the agent's), over a runtime that gives a run's files to its user
    /// through `hand_over` when one is given and with `lchown` otherwise (the pool has one
    /// slot then, the test's own uid, so `lchown` gives nothing away).
    pub(super) fn with_files(
        name: &str,
        life: impl FnOnce(&mut Config),
        hand_over: Option<HandOver>,
    ) -> Self {
        Self::made(
            name,
            None,
            |_: &mut NativeConfig| {},
            true,
            life,
            hand_over,
            1,
        )
    }

    fn made(
        name: &str,
        bundles: Option<(Arc<Placer>, Admission)>,
        adjust: impl FnOnce(&mut NativeConfig),
        gated: bool,
        life: impl FnOnce(&mut Config),
        hand_over: Option<HandOver>,
        slots: u32,
    ) -> Self {
        let dir = Scratch::new(&format!("native-life-{name}"));
        let mut config = config_in(&dir, false);
        life(&mut config);
        let accounts = FakeAccounts::new();
        let launcher = FakeLauncher::new();
        let settings = pool_settings(&dir, slots);
        let pool = open_pool(&dir, &settings, &accounts);
        let mut runtime_config = self::config(&dir, &settings);
        runtime_config.read_denies = vec![canonical(&dir, "state"), canonical(&dir, "scratch")];
        adjust(&mut runtime_config);
        let opened = match gated {
            true => NativeRuntime::over(Some(pool.clone()), launcher.clone(), runtime_config, TERM),
            false => NativeRuntime::open_ungated(
                Some(pool.clone()),
                launcher.clone(),
                runtime_config,
                TERM,
            ),
        };
        let mut runtime = opened
            .unwrap()
            .with_process_table(super::end::GroupTable::new(launcher.clone()));
        match (hand_over, slots) {
            (Some(hand_over), _) => runtime = runtime.with_hand_over(hand_over),
            (None, 1) => {}
            (None, _) => runtime = runtime.with_hand_over(keep_owner()),
        }
        if let Some((store, admission)) = bundles {
            config.bundle = Some(admission);
            runtime = runtime.with_bundles(store);
        }
        let clock = ManualClock::default();
        let kept = config.clone();
        let (life, _) = Lifecycle::adopt(
            config,
            Box::new(runtime),
            Box::new(NoChecks),
            Box::new(clock.clone()),
        )
        .unwrap();
        Self {
            life,
            launcher,
            accounts,
            pool,
            settings,
            clock,
            dir,
            config: kept,
        }
    }

    /// Replaces the lifecycle with the one an agent's next process starts over the same state
    /// (a pool that keeps the accounts of the runs it takes back, the same journal, the same
    /// state root and clock), the earlier one dropped as a process that ends drops it; the
    /// events of the start.
    pub(super) fn restarted(&mut self) -> Vec<Event> {
        let pool = super::reopen_pool(&self.dir, &self.settings, &self.accounts);
        let mut runtime_config = self::config(&self.dir, &self.settings);
        runtime_config.read_denies = vec![
            canonical(&self.dir, "state"),
            canonical(&self.dir, "scratch"),
        ];
        let runtime = NativeRuntime::over(
            Some(pool.clone()),
            self.launcher.clone(),
            runtime_config,
            TERM + 1,
        )
        .unwrap()
        .with_process_table(super::end::GroupTable::new(self.launcher.clone()))
        .with_hand_over(keep_owner());
        let (life, events) = Lifecycle::adopt(
            self.config.clone(),
            Box::new(runtime),
            Box::new(NoChecks),
            Box::new(self.clock.clone()),
        )
        .unwrap();
        drop(std::mem::replace(&mut self.life, life));
        self.pool = pool;
        events
    }

    /// The `n`th launch the runtime asked of the supervisor (the runs, in the order they
    /// started).
    pub(super) fn launch(&self, n: usize) -> Launched {
        self.launcher.launched()[n].clone()
    }

    /// The account of the `n`th launch.
    pub(super) fn account_of(&self, n: usize) -> String {
        let launched = self.launch(n);
        launched.var("USER").expect("the run's USER").to_owned()
    }

    /// The home of the account of the `n`th launch.
    pub(super) fn home_of(&self, n: usize) -> std::path::PathBuf {
        self.settings.homes.join(self.account_of(n))
    }

    /// Asserts that nothing was started or lent: no launch, and no lease in the journal.
    pub(super) fn made_no_run(&self) {
        assert!(self.launcher.launched().is_empty(), "no supervisor");
        let journal = Journal::new(&self.dir.path("native-leases"));
        assert_eq!(journal.live().unwrap(), Vec::<String>::new(), "no lease");
    }

    pub(super) fn apply(&mut self, commands: Vec<Command>) -> Vec<String> {
        names(&self.life.apply(&reply(commands)))
    }

    /// Starts `spec` through [`Lifecycle::start_spec`] after the check the wire applied to a
    /// start of a [`JobSpec`] while one was carried ([`JobSpec::validate`], then
    /// [`JobSpec::require_pinned`]), which `start_spec` does not run: a spec the check refuses
    /// is reported `invalid #0 <code>`, as a reply's command that fails its check is, and is
    /// not started.
    pub(super) fn start(&mut self, spec: JobSpec) -> Vec<String> {
        if let Err(error) = spec.validate().and_then(|()| spec.require_pinned()) {
            return names(&[Event::Invalid {
                index: 0,
                code: error.code(),
            }]);
        }
        names(&self.life.start_spec(&spec))
    }

    /// Steps the lifecycle until `done`, and returns the events of the steps.
    pub(super) fn until(&mut self, done: impl Fn(&Lifecycle) -> bool) -> Vec<Event> {
        let mut events = Vec::new();
        for _ in 0..STEPS {
            events.extend(self.life.step());
            if done(&self.life) {
                return events;
            }
            std::thread::yield_now();
        }
        panic!("the lifecycle never got there: the program never ended");
    }

    /// Waits until the job of `run_id` has printed `want` on its standard output (the file
    /// in its scratch directory the job writes itself); panics when it never does.
    pub(super) fn printed(&self, run_id: &str, want: &str) {
        let stdout = self.scratch_of(run_id).join("stdout");
        for _ in 0..STEPS {
            if fs::read(&stdout).is_ok_and(|text| text == want.as_bytes()) {
                return;
            }
            std::thread::yield_now();
        }
        panic!("{run_id} never printed {want:?} to {}", stdout.display());
    }

    pub(super) fn scratch_of(&self, run_id: &str) -> std::path::PathBuf {
        fs::canonicalize(self.dir.path("scratch"))
            .unwrap()
            .join(run_id)
    }
}

/// A native start of `program`: no image, one CPU, a minute.
pub(super) fn job(run_id: &str, program: &str) -> JobSpec {
    let mut spec = crate::lifecycle::job(run_id);
    spec.image = String::new();
    spec.args = Vec::new();
    spec.native = Some(native(program, &[]));
    spec
}

/// A native start of `program` with `args`, as [`job`] with the program's arguments.
pub(super) fn job_with(run_id: &str, program: &str, args: &[&str]) -> JobSpec {
    let mut spec = job(run_id, program);
    spec.native = Some(native(program, args));
    spec
}

/// A start of a program that runs until it is stopped.
pub(super) fn sleeper(run_id: &str) -> JobSpec {
    job_with(run_id, "/bin/sleep", &["3600"])
}

/// Asserts the whole life of a native job: it starts (the supervisor is asked once), its
/// exit makes a result with the code and the tail of what it printed, the cleanup runs in
/// the container order (the account is retired and its home goes, the scratch directory
/// goes, the checks pass, the slot is freed), nothing of the account is left, and the
/// acknowledged result is forgotten. It catches a native job that runs without the
/// lifecycle's accounting, a result without its log, and an account left on the Mac.
#[test]
fn a_native_job_runs_to_its_result_and_its_user_is_removed() {
    let mut h = Native::new("run");
    assert_eq!(
        h.start(job_with("r1", "/bin/echo", &["hello"])),
        ["started r1"]
    );
    assert_eq!(crate::lifecycle::held(&h.life).len(), 1);
    assert!(h.scratch_of("r1").is_dir());
    let (account, home) = (h.account_of(0), h.home_of(0));
    assert!(h.accounts.records().contains(&account));
    let events = h.until(|life| life.busy_slots().is_empty());
    let mut want = vec!["result r1".to_owned()];
    want.extend(cleanup("r1"));
    assert_eq!(names(&events), want);
    let result = &crate::lifecycle::results(&h.life)[0];
    assert_eq!(
        (result.outcome, result.exit_code),
        (Outcome::Succeeded, Some(0))
    );
    assert_eq!(result.log_tail.as_ref().unwrap().stdout, "hello\n");
    assert_eq!(h.launcher.launched().len(), 1);
    assert!(!h.scratch_of("r1").exists());
    assert!(!home.exists());
    assert!(!h.accounts.records().contains(&account));
    let ack = reply_json(&json!({ "job_acks": [{ "job_id": "r1", "ack": "ACCEPTED" }] }));
    h.life.apply(&ack);
    assert!(crate::lifecycle::held(&h.life).is_empty());
}

/// Asserts a native job through a restart of the agent: the job runs on while the lifecycle
/// and the runtime are dropped and the next ones start over the same state; the next lifecycle
/// adopts the run at its start (the event `adopted`), lists it among its held jobs,
/// keeps its account, and once the supervisor records the job's exit (written here where the
/// supervisor writes it: the fake supervisor writes none) reports the result once, with the
/// code and what the job printed, and removes the run, its account and its scratch directory.
/// It catches a restart that ends or forgets a running native job, and a result reported twice.
#[test]
fn a_native_job_outlives_a_restart_and_its_result_is_reported_once() {
    let mut h = Native::new("restart");
    let script = "echo before the restart; exec /bin/sleep 600";
    h.start(job_with("r1", "/bin/sh", &["-c", script]));
    let (account, home) = (h.account_of(0), h.home_of(0));
    // The exit written below stands for one after the job printed: wait for the line, so
    // the record never comes before the shell has run its `echo`.
    h.printed("r1", "before the restart\n");
    let events = h.restarted();
    let adopted: Vec<String> = names(&events)
        .into_iter()
        .filter(|name| name.starts_with("adopted"))
        .collect();
    assert_eq!(adopted, ["adopted r1"], "{events:?}");
    let held: Vec<String> = crate::lifecycle::held(&h.life)
        .into_iter()
        .map(|run| run.run_id)
        .collect();
    assert_eq!(held, ["r1"]);
    assert!(h.accounts.records().contains(&account), "the user is kept");
    assert!(crate::lifecycle::results(&h.life).is_empty());
    let record = ExitRecord {
        ended: Ended::Exited(5),
        job_pid: None,
        asid: None,
        usage: None,
    };
    let exit = h.launch(0).record_dir.join("exit.json");
    fs::write(exit, serde_json::to_vec(&record).unwrap()).unwrap();
    let events = h.until(|life| life.busy_slots().is_empty());
    let results: Vec<String> = names(&events)
        .into_iter()
        .filter(|name| name.starts_with("result"))
        .collect();
    assert_eq!(results, ["result r1"], "{events:?}");
    let result = &crate::lifecycle::results(&h.life)[0];
    assert_eq!(
        (result.outcome, result.exit_code),
        (Outcome::Failed, Some(5))
    );
    assert_eq!(
        result.log_tail.as_ref().unwrap().stdout,
        "before the restart\n"
    );
    assert_eq!(crate::lifecycle::results(&h.life).len(), 1);
    assert!(!home.exists());
    assert!(!h.accounts.records().contains(&account));
    assert!(!h.scratch_of("r1").exists());
    assert_eq!(h.launcher.launched().len(), 1, "started once");
}

/// Asserts that a stop ends the run (the job's group is sent `SIGTERM`) and the run ends as
/// stopped, and that the removal retires its account and takes its home. It catches a stop
/// that leaves the program running and a result that reports the stop's signal as the job's
/// own failure.
#[test]
fn a_stop_kills_the_user_and_the_run_ends_as_killed() {
    let mut h = Native::new("stop");
    h.start(sleeper("r1"));
    let (account, home) = (h.account_of(0), h.home_of(0));
    assert!(
        h.apply(vec![Command::JobStop {
            job_id: "r1".to_owned(),
            reason: None
        }])
        .is_empty()
    );
    h.until(|life| !crate::lifecycle::results(life).is_empty());
    let result = &crate::lifecycle::results(&h.life)[0];
    assert_eq!((result.outcome, result.exit_code), (Outcome::Killed, None));
    h.until(|life| life.busy_slots().is_empty());
    assert!(!home.exists());
    assert!(!h.accounts.records().contains(&account));
}

/// Asserts that a run past its wall limit is stopped and reported timed out, and its account
/// is retired. It catches a native job that runs for ever.
#[test]
fn a_run_past_its_wall_limit_is_killed_and_timed_out() {
    let mut h = Native::new("wall");
    h.start(sleeper("r1"));
    let home = h.home_of(0);
    h.clock.advance(60_000);
    h.until(|life| !crate::lifecycle::results(life).is_empty());
    let result = &crate::lifecycle::results(&h.life)[0];
    assert_eq!(result.outcome, Outcome::TimedOut);
    h.until(|life| life.busy_slots().is_empty());
    assert!(!home.exists());
}

/// Asserts that a start named by its image, an image alone and an image with a `run`,
/// `os` and `arch`, is refused by a native runtime that holds no bundle store with
/// `image-unsupported-here` before anything is made: no account is lent, no run
/// directory is made and the booking is intact. It catches an image start answered
/// `native-unsupported` (the code of a native body this runtime cannot stage), one that
/// reaches the supervisor and fails late, and a runtime without a store that claims it can run
/// the image.
#[test]
fn an_image_start_on_the_native_path_is_refused_with_a_typed_code() {
    let image_only = crate::lifecycle::job("r1");
    let mut with_run = crate::lifecycle::job("r1");
    with_run.args = Vec::new();
    with_run.run = Some(RunSpec::from(native("/bin/sh", &[])));
    with_run.os = Some(Os::Macos);
    with_run.arch = Some(Arch::Arm64);
    for (n, spec) in [image_only, with_run].into_iter().enumerate() {
        let mut h = Native::new(&format!("image{n}"));
        assert_eq!(h.start(spec), ["refused r1 image-unsupported-here"], "{n}");
        h.made_no_run();
        assert!(!h.scratch_of("r1").exists());
        assert_eq!(h.life.free().cpu_millis, 4000);
        let result = &crate::lifecycle::results(&h.life)[0];
        assert_eq!(result.outcome, Outcome::FailedToStart);
        assert_eq!(result.detail.as_deref(), Some("image-unsupported-here"));
    }
}

/// A job start of `job_id`, named by its image, with the environment `env`.
pub(super) fn job_start(job_id: &str, env: &[(&str, &str)]) -> Command {
    Command::JobStart(Box::new(job_start_spec(job_id, env)))
}

/// The body of [`job_start`].
fn job_start_spec(job_id: &str, env: &[(&str, &str)]) -> JobStartSpec {
    JobStartSpec {
        vm_outputs: Vec::new(),
        egress_class: None,
        principal: None,
        job_id: job_id.to_owned(),
        allocation_id: format!("alloc-{job_id}"),
        image: crate::lifecycle::job(job_id).image,
        command: Vec::new(),
        run: None,
        os: None,
        arch: None,
        env: env
            .iter()
            .map(|(name, value)| ((*name).to_owned(), (*value).to_owned()))
            .collect(),
        files: Vec::new(),
        booked: BookedResources {
            cpu_millis: 1000,
            memory_bytes: 1 << 30,
            disk_bytes: None,
            gpu_indices: Vec::new(),
            open_files: None,
        },
        wall_ms: 60_000,
        network: Default::default(),
        ports: Vec::new(),
        log_sink: None,
        kind: Default::default(),
        isolation: Default::default(),
        fuse: false,
        fuse_device: false,
        layers: Vec::new(),
        mounts: Vec::new(),
        host_ports: Vec::new(),
        placed_at_ms: None,
        xcode: None,
        sizing: None,
    }
}

/// Asserts that a job start with an environment on the native runtime is no longer refused
/// for it: a job start named by its image on a runtime with no bundle store is answered for
/// its image (`image-unsupported-here`) whether or not it carries an environment, and
/// nothing is made. It catches the environment refusal kept for a runtime that now carries
/// the environment, which would refuse every kbf action on a Mac.
#[test]
fn a_native_job_start_with_env_is_answered_for_its_image_not_its_env() {
    let mut h = Native::new("job-env");
    let events = h.apply(vec![job_start("j1", &[("A", "1")]), job_start("j2", &[])]);
    let refused = format!("refused j1 {}", refusal::IMAGE_UNSUPPORTED_HERE);
    assert_eq!(
        events,
        [
            refused,
            format!("refused j2 {}", refusal::IMAGE_UNSUPPORTED_HERE)
        ]
    );
    h.made_no_run();
    assert!(!h.scratch_of("j1").exists());
    assert_eq!(h.life.free().cpu_millis, 4000);
}

/// Asserts the starts this runtime refuses before it makes anything, each with the code
/// the server reads: a program outside the tool roots (`invalid-program`), a `stage` input
/// it keeps no tree for and a retired `tree` input (`native-unsupported`), a mount input
/// whose path is not below the root (`invalid-mount`). (A working directory that leaves
/// `exec/` is refused by the wire before it gets here, `invalid-job`.) Nothing is made: no account is lent, the scratch directory is not made and the
/// booking is intact. It catches a refused start that still costs a user, and a job whose
/// inputs are dropped without a word. (Outputs and run files are served:
/// `native/outputs.rs` and `native/files.rs`.)
#[test]
fn a_start_the_runtime_cannot_serve_is_refused_and_makes_nothing() {
    let with_input = |input: InputRef| {
        let mut spec = job("r1", "/bin/sh");
        spec.native.as_mut().unwrap().inputs.push(input);
        spec
    };
    let table: Vec<(&str, JobSpec)> = vec![
        ("invalid-program", job("r1", "/opt/tool/run")),
        (
            "native-unsupported",
            with_input(InputRef::Stage {
                stage_id: format!("sha256:{}", "a".repeat(64)),
                dest: "in".to_owned(),
                placement: Default::default(),
            }),
        ),
        (
            "native-unsupported",
            with_input(InputRef::Tree {
                digest: format!("sha256:{}", "a".repeat(64)),
                dest: "in".to_owned(),
                placement: Default::default(),
                unavailable: Default::default(),
            }),
        ),
        (
            "invalid-mount",
            with_input(InputRef::Mount {
                root_name: "data".to_owned(),
                rel: "missing".to_owned(),
                dest: "in".to_owned(),
            }),
        ),
    ];
    for (n, (code, spec)) in table.into_iter().enumerate() {
        let mut h = Native::new(&format!("refuse{n}"));
        assert_eq!(h.start(spec), [format!("refused r1 {code}")], "{code}");
        h.made_no_run();
        assert!(!h.scratch_of("r1").exists());
        assert_eq!(h.life.free().cpu_millis, 4000);
        let result = &crate::lifecycle::results(&h.life)[0];
        assert_eq!(result.outcome, Outcome::FailedToStart);
        assert_eq!(result.detail.as_deref(), Some(code));
    }
}

/// A lifecycle over a runtime with a bundle store that fetches from a registry in memory
/// (`--bundle-pull missing`), whose admission allows the registry's `team/` namespace for
/// images unless a test says otherwise, and the registry that serves the bundle by an index.
struct Imaged {
    h: Native,
    served: Served,
    store: Arc<Placer>,
    _dir: Scratch,
}

/// As [`imaged_with`], with the registry's namespace allowed and nothing changed.
fn imaged(name: &str) -> Imaged {
    imaged_with(name, true, |_, _| {}, |_| {})
}

/// A lifecycle over a store and its registry. The image entry of the registry's namespace is
/// allowed only when `allowed` says so; `change` then alters the bundle settings and
/// `adjust` the runtime's configuration.
fn imaged_with(
    name: &str,
    allowed: bool,
    change: impl FnOnce(&mut Settings, &Served),
    adjust: impl FnOnce(&mut NativeConfig),
) -> Imaged {
    let dir = Scratch::new(&format!("native-image-{name}"));
    let served = Served::new(&dir);
    let entries = if allowed {
        vec![served.entry()]
    } else {
        Vec::new()
    };
    let (store, admission) = rig(&dir, &served, &entries, |rules| change(rules, &served));
    let h = Native::built(name, Some((Arc::clone(&store), admission)), adjust);
    Imaged {
        h,
        served,
        store,
        _dir: dir,
    }
}

impl Imaged {
    /// The image reference that names the index.
    fn image(&self) -> String {
        self.served.image()
    }

    /// Starts a job that begins the fetch of the bundle (refused `bundle-pending`) and waits
    /// until the store holds it.
    fn fetched(&mut self) {
        let spec = image_job("r0", &self.image(), "@bundle/tool");
        assert_eq!(self.h.start(spec), ["refused r0 bundle-pending"]);
        self.store.settle();
    }

    /// The result of the run `run_id`.
    fn result_of(&self, run_id: &str) -> (Outcome, Option<String>) {
        let results = crate::lifecycle::results(&self.h.life);
        let found = results.iter().find(|result| result.run_id == run_id);
        let result = found.expect("a result for the run");
        (result.outcome, result.detail.clone())
    }

    /// Asserts nothing was started or lent: no account was made for a run.
    fn made_no_user(&self) {
        self.h.made_no_run();
    }
}

/// A start named by `image` that runs `program` of the bundle it resolves to, on macOS and
/// arm64.
fn image_job(run_id: &str, image: &str, program: &str) -> JobSpec {
    let mut spec = crate::lifecycle::job(run_id);
    spec.image = image.to_owned();
    spec.args = Vec::new();
    spec.run = Some(RunSpec::from(native(program, &[])));
    spec.os = Some(Os::Macos);
    spec.arch = Some(Arch::Arm64);
    spec
}

/// The names in the directory `dir`, ascending.
fn entries(dir: &std::path::Path) -> Vec<String> {
    let mut names: Vec<String> = fs::read_dir(dir)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    names
}

/// Two jobs that name the same image run from the one pinned bundle and the registry is
/// asked once: the first start begins the fetch (refused `bundle-pending`), and the jobs that
/// follow, one after the other and then two at once, fetch nothing more (the request log of
/// the registry does not grow), see the same tree paths for the read-only trees, and each
/// has its own copy of the writable tree; the pins end with the runs. It catches a second
/// job that fetches the bundle again, a writable tree shared between two runs, and a pin
/// that outlives its run.
#[test]
fn a_second_job_reuses_the_pinned_bundle() {
    let mut s = imaged("reuse");
    s.fetched();
    let image = s.image();
    let fetched = s.served.fx.requests();
    let artifact = &s.served.bundle.artifact;
    let manifest = artifact.digest.to_string();
    let blobs = std::iter::once(&artifact.config).chain(&artifact.layers);
    let mut wanted = vec![format!("/manifests/{manifest}")];
    wanted.extend(blobs.map(|blob| format!("/blobs/{}", Digest::of(blob))));
    for path in wanted {
        let asked = fetched.iter().filter(|line| line.contains(&path)).count();
        assert_eq!(asked, 1, "{path} was asked once: {fetched:?}");
    }
    assert_eq!(
        s.h.start(image_job("r1", &image, "@bundle/tool")),
        ["started r1"]
    );
    let tool = s.h.launch(0).program;
    s.h.until(|life| life.busy_slots().is_empty());
    for (n, (run_id, lease)) in [("r2", "7.1"), ("r3", "7.2")].into_iter().enumerate() {
        let started = s.h.start(image_job(run_id, &image, "@bundle/tool"));
        assert_eq!(started, [format!("started {run_id}")]);
        assert!(
            s.store.pin(&image, lease).is_err(),
            "{lease} holds the pin while it runs"
        );
        let run = s.h.launch(n + 1);
        assert_eq!(run.program, tool, "{lease} runs the same tree");
        let work = s.h.home_of(n + 1).join("exec/.trees/work");
        assert_eq!(run.var("WORKROOT"), Some(work.to_str().unwrap()));
        assert!(work.join("run.sh").is_file(), "{lease} has its own copy");
    }
    assert_ne!(s.h.home_of(1), s.h.home_of(2));
    s.h.until(|life| life.busy_slots().is_empty());
    for lease in ["7.0", "7.1", "7.2"] {
        assert!(
            s.store.pin(&image, lease).is_ok(),
            "{lease} released its pin"
        );
    }
    assert_eq!(s.served.fx.requests(), fetched, "no job fetched again");
}

/// Two starts that name the same missing index pin before its fetch ends are both refused
/// `bundle-pending` and share the one fetch: the registry is asked for the index and for the
/// manifest it lists once each, and the bundle is held afterwards. It catches a second
/// download begun for a pin whose fetch is already running.
#[test]
fn two_starts_racing_on_a_missing_index_pin_share_one_fetch() {
    let mut s = imaged("race");
    let image = s.image();
    for run_id in ["r0", "r1"] {
        let spec = image_job(run_id, &image, "@bundle/tool");
        assert_eq!(
            s.h.start(spec),
            [format!("refused {run_id} bundle-pending")]
        );
    }
    s.store.settle();
    let asked = s.served.fx.requests();
    for digest in [s.served.index.to_string(), s.served.bundle.digest()] {
        let path = format!("/manifests/{digest}");
        let count = asked.iter().filter(|line| line.contains(&path)).count();
        assert_eq!(count, 1, "{path} was asked once: {asked:?}");
    }
    assert!(s.store.pin(&image, "lease-1").is_ok(), "the bundle is held");
}

/// A layer the registry serves with one byte changed makes the background fetch fail: the
/// start that began it is refused `bundle-pending`, the next is refused
/// `bundle-fetch-failed` with the failure reported once, no user is made, and the store
/// holds no tree, manifest, config or index alias. It catches a bundle that is stored and
/// run although a byte did not hash to its digest, and a failure that is never reported.
#[test]
fn a_bundle_blob_that_fails_its_digest_is_refused() {
    let mut s = imaged("flipped");
    let layer = &s.served.bundle.artifact.layers[0];
    let mut flipped = layer.clone();
    flipped[0] ^= 1;
    s.served.fx.publish_blob_as(&Digest::of(layer), &flipped);
    let image = s.image();
    assert_eq!(
        s.h.start(image_job("r1", &image, "@bundle/tool")),
        ["refused r1 bundle-pending"]
    );
    s.store.settle();
    assert_eq!(
        s.h.start(image_job("r2", &image, "@bundle/tool")),
        ["refused r2 bundle-fetch-failed"]
    );
    let want = (
        Outcome::FailedToStart,
        Some("bundle-fetch-failed".to_owned()),
    );
    assert_eq!(s.result_of("r2"), want);
    s.made_no_user();
    let objects = s.store.root().join("v1/objects");
    for dir in ["trees", "manifests", "configs", "indexes"] {
        assert!(entries(&objects.join(dir)).is_empty(), "{dir}");
    }
}

/// An image on none of the `--image-allow` entries is refused `image-not-allowed` before any
/// request reaches the registry and before any user is made: with no entry at all, with an
/// entry on another namespace of the same registry, and with the registry listed only in the
/// bundle registries (`--bundle-registry-allow`), which the legacy pin reads and an image
/// does not. It catches an image fetched from a registry the operator did not allow for
/// images.
#[test]
fn a_non_allowed_prefix_is_refused() {
    let cases: [SettingsCase; 3] = [
        ("none", |_, _| {}),
        ("other", |rules, served| {
            let other = format!("{}/other", served.fx.at(js_testkit::oci_registry::REGISTRY));
            rules.image_allow = vec![Allow::parse(&other).unwrap()];
        }),
        ("bundle-list", |rules, served| {
            rules.registries = vec![Registry {
                host: served.fx.at(js_testkit::oci_registry::REGISTRY),
                prefix: "team".to_owned(),
                private: false,
            }];
        }),
    ];
    for (name, change) in cases {
        let mut s = imaged_with(&format!("refused-{name}"), false, change, |_| {});
        let spec = image_job("r1", &s.image(), "@bundle/tool");
        assert_eq!(s.h.start(spec), ["refused r1 image-not-allowed"], "{name}");
        assert!(s.served.fx.requests().is_empty(), "{name}");
        assert_eq!(
            s.result_of("r1"),
            (Outcome::FailedToStart, Some("image-not-allowed".to_owned())),
            "{name}"
        );
        s.made_no_user();
    }
}

/// An image whose bundle is held but whose `run` names an entrypoint the bundle lacks is
/// refused `invalid-program` before the runtime is asked: no account is lent, and no pin is
/// left. It catches an entrypoint checked after a user was made for it,
/// and an image start whose program is read from nowhere.
#[test]
fn an_image_reference_whose_entrypoint_is_missing_makes_no_user() {
    let mut s = imaged("no-entrypoint");
    s.fetched();
    let spec = image_job("r1", &s.image(), "@bundle/gcc");
    assert_eq!(s.h.start(spec), ["refused r1 invalid-program"]);
    s.made_no_user();
    assert!(s.store.pin(&s.image(), "7.0").is_ok());
}

/// A start named by its image that this runtime cannot run is refused with the code that says
/// why before its bundle is fetched, though the registry would serve it and the image is
/// allowed: an image with no `run` (`image-unsupported-here`, a bundle has no command of its
/// own), and a `run` with a `stage` input (`native-unsupported`: this agent keeps no stage
/// trees) or a retired `tree` input (`native-unsupported`). The registry sees no request and
/// no user is made. It catches an image start that
/// begins a download for a job that can never run, and one answered with the wrong code.
#[test]
fn an_image_start_the_runtime_cannot_run_is_refused_before_its_bundle_is_fetched() {
    let table: [SpecCase; 3] = [
        ("image-unsupported-here", |spec| spec.run = None),
        ("native-unsupported", |spec| {
            spec.run.as_mut().unwrap().inputs.push(InputRef::Stage {
                stage_id: format!("sha256:{}", "a".repeat(64)),
                dest: "in".to_owned(),
                placement: Default::default(),
            });
        }),
        ("native-unsupported", |spec| {
            spec.run.as_mut().unwrap().inputs.push(InputRef::Tree {
                digest: format!("sha256:{}", "a".repeat(64)),
                dest: String::new(),
                placement: js_agent_wire::Placement::Writable,
                unavailable: Default::default(),
            });
        }),
    ];
    for (n, (code, shape)) in table.into_iter().enumerate() {
        let mut s = imaged(&format!("cannot{n}"));
        let mut spec = image_job("r1", &s.image(), "@bundle/tool");
        shape(&mut spec);
        assert_eq!(s.h.start(spec), [format!("refused r1 {code}")], "{code}");
        assert!(s.served.fx.requests().is_empty(), "{code}");
        s.made_no_user();
    }
}

/// Asserts that a job start with a `run` and an environment, on a Mac runtime that runs
/// image starts (it holds a bundle store), starts once its bundle is held and runs with the
/// job's environment in the supervisor's request. It catches the job's environment dropped on the
/// one path where a job start reaches the native runtime.
#[test]
fn an_image_job_start_with_env_runs_with_its_env() {
    let mut s = imaged("job-env");
    s.fetched();
    let mut spec = job_start_spec("j1", &[("A", "1")]);
    spec.image = s.image();
    spec.run = Some(RunSpec::from(native("@bundle/tool", &[])));
    spec.os = Some(Os::Macos);
    spec.arch = Some(Arch::Arm64);
    let events = s.h.apply(vec![Command::JobStart(Box::new(spec))]);
    assert_eq!(events, ["started j1"]);
    let env = s.h.launch(0).env;
    assert!(env.contains(&("A".to_owned(), "1".to_owned())), "{env:?}");
}

/// An image run that asks for the network is held to the packet-filter check as a native
/// body is: refused `egress-unchecked` while the anchor is not enforced, started when it is.
/// It catches a `run` that skips the network check because it has no `native` body.
#[test]
fn an_image_run_that_asks_for_the_network_is_checked_against_the_anchor() {
    let check = Fake::new(Verdict::PfDisabled);
    let enforcer: Arc<dyn Enforcer> = check.clone();
    let mut s = imaged_with(
        "egress",
        true,
        |_, _| {},
        move |config| {
            config.network = Ceiling::On;
            config.egress = Some(enforcer);
        },
    );
    s.fetched();
    let mut networked = image_job("r1", &s.image(), "@bundle/tool");
    networked.run.as_mut().unwrap().network = NetworkLevel::On;
    assert_eq!(
        s.h.start(networked.clone()),
        ["refused r1 egress-unchecked"]
    );
    s.made_no_user();
    check.answer(Verdict::Enforced);
    networked.run_id = "r2".to_owned();
    assert_eq!(s.h.start(networked), ["started r2"]);
}

/// A start that carries both a `bundle` pin and a `run` is skipped as invalid by the wire
/// (`invalid-bundle`: a bundle needs a native body and no image) and fetches nothing. It
/// catches an image start that is also a bundle start being admitted twice or run.
#[test]
fn a_start_with_a_run_and_a_bundle_pin_is_invalid() {
    let mut s = imaged("both");
    let image = s.image();
    let mut spec = image_job("r1", &image, "@bundle/tool");
    spec.bundle = Some(image);
    assert_eq!(s.h.start(spec), ["invalid #0 invalid-bundle"]);
    assert!(s.served.fx.requests().is_empty());
    s.made_no_user();
}
