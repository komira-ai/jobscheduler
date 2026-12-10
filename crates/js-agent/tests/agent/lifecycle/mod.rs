//! The lifecycle of a job: every rule of the agent's side of a start, a stop and a
//! cleanup, driven in memory. The runtime is a fake that exits, fails and records when a
//! test says so, the clock moves only when a test moves it, and the scratch directories and
//! mount roots are real directories under the target directory. Nothing sleeps, nothing
//! waits, no process starts, so there is no hang to guard. The one exception is
//! `live_logs::s3_compat`, whose uploaders wait for the answers of the S3-compatible test
//! store; its tests are `#[ignore]`d, and CI's `test` job, which runs the store, runs them.

mod adopt;
mod blind_cgroup;
mod cleanup;
mod concurrent_start;
mod cpu_series;
mod creating;
pub mod deferring;
mod disk;
mod egress_class;
mod exclusive;
pub mod fake;
mod fake_providers;
mod fence;
mod files;
#[cfg(target_os = "linux")]
mod flags;
mod handover;
mod held;
mod hold;
mod host_memory;
mod host_ports;
mod layout;
mod lease_dir;
mod listing;
mod live_logs;
mod logs;
mod memory_series;
mod mounts;
mod native_bodies;
mod network;
mod notes;
mod open_files;
mod outputs_committed;
mod owed;
mod owed_at_start;
mod per_job;
mod per_job_fuse_device;
mod prepare;
#[cfg(target_os = "linux")]
mod provider_flags;
mod providers;
mod providers_attempts;
mod providers_backoff;
mod providers_down;
mod providers_end;
mod providers_gate;
mod providers_lost;
mod providers_principal;
mod providers_restart;
mod providers_stop;
mod providers_unmounted;
pub mod providers_unread;
pub mod quota;
mod quota_health;
mod reach;
mod removing;
mod results;
mod rootfs;
mod rules;
mod running;
mod scratch;
pub mod silence;
mod silence_jobs;
mod slots;
mod taint;
mod taint_clear;
mod taint_idle;
mod taint_pin;
mod timeline;
mod tmp_dir;
mod xcode;

use std::collections::BTreeSet;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use js_agent::lifecycle::{
    Capacity, CheckFinding, CheckHook, Clock, Config, Event, FilesRoot, Lifecycle, MARKER_FILE,
    MountRoots, RunQuota, RuntimeError, ScratchRoot, StateRoot,
};
use js_agent_wire::{Command, HeartbeatReply, HeldRun, JobSpec, Limits, RunResult};
use serde_json::{Value, json};

use crate::support::Scratch;
use fake::{FakeRuntime, Log, ManualClock, ScriptedChecks};

/// How long a stop gives a container in these tests.
pub const GRACE: Duration = Duration::from_secs(10);

/// A lifecycle over a fake runtime, with the pieces a test reaches into.
pub struct Harness {
    pub life: Lifecycle,
    pub fake: FakeRuntime,
    pub clock: ManualClock,
    pub log: Log,
    pub config: Config,
    /// Holds the scratch root and the mount root; removed when the test ends.
    pub dir: Scratch,
}

/// A harness's options.
#[derive(Default)]
pub struct Options {
    pub allow_host_jobs: bool,
    /// The agent reported `fuse-jobs`: a start with `fuse` may run.
    pub allow_fuse_jobs: bool,
    /// The agent reported `fuse-device`: a start with `fuse_device` may run.
    pub allow_fuse_device: bool,
    /// Runs whose post-job check finds something.
    pub findings: Vec<(&'static str, CheckFinding)>,
    /// The fake runtime and the checks note in the log whether the marker exists when they
    /// are called.
    pub watch_marker: bool,
    /// Checks to use instead of the scripted ones.
    pub hook: Option<Box<dyn CheckHook>>,
    /// The rules for a start that names a bundle; none by default.
    pub bundle: Option<js_agent::bundle::Admission>,
    /// Run with a scratch quota over this spy (a run without disk books
    /// [`quota::DEFAULT_BYTES`], a run is limited to [`quota::INODES`] inodes).
    pub quota: Option<Arc<quota::Spy>>,
    /// How the quota over the spy is made, instead of the scratch quota above: a test of a
    /// job's temporary directory bounds it with [`RunQuota::tmp_only`] or
    /// [`RunQuota::with_tmp_bytes`].
    pub quota_build: Option<fn(Arc<quota::Spy>) -> RunQuota>,
}

impl Harness {
    /// Four CPUs, 8 GiB and GPUs 0 and 1, no host jobs and checks that pass.
    pub fn new(name: &str) -> Self {
        Self::with(name, Options::default())
    }

    pub fn with(name: &str, options: Options) -> Self {
        let dir = Scratch::new(&format!("life-{name}"));
        let scratch = dir.path("scratch");
        let mut config = config_in(&dir, options.allow_host_jobs);
        config.allow_fuse_jobs = options.allow_fuse_jobs;
        config.allow_fuse_device = options.allow_fuse_device;
        config.bundle = options.bundle;
        let (clock, log) = (ManualClock::default(), Log::default());
        let fake = FakeRuntime::new(&log, &clock);
        if let Some(spy) = &options.quota {
            config.quota = Some(match options.quota_build {
                Some(build) => build(spy.clone()),
                None => RunQuota::new(spy.clone(), quota::DEFAULT_BYTES, quota::INODES),
            });
            let seen = spy.clone();
            fake.watch_quota(move |dir| seen.applied(dir));
        }
        if options.watch_marker {
            fake.watch_marker(dir.path("state").join(MARKER_FILE));
        }
        let checks = options
            .hook
            .unwrap_or_else(|| hook(&log, &fake, &scratch, &options.findings));
        let (life, _) = Lifecycle::adopt(
            config.clone(),
            Box::new(fake.clone()),
            checks,
            Box::new(clock.clone()),
        )
        .unwrap();
        Self {
            life,
            fake,
            clock,
            log,
            config,
            dir,
        }
    }

    /// Replaces the lifecycle with a fresh one over the same runtime, clock and scratch
    /// root, as the process of an agent that has just started: it adopts what the runtime
    /// lists. Its post-job checks are the scripted ones, which pass.
    pub fn restart(&mut self) -> Result<Vec<Event>, RuntimeError> {
        let scratch = self.dir.path("scratch");
        let checks = hook(&self.log, &self.fake, &scratch, &[]);
        self.restart_with(checks)
    }

    /// As [`Harness::restart`], with `checks` as the post-job checks of the new process.
    pub fn restart_with(&mut self, checks: Box<dyn CheckHook>) -> Result<Vec<Event>, RuntimeError> {
        self.restart_on(checks, Box::new(self.clock.clone()))
    }

    /// As [`Harness::restart`], with `clock` as the clock of the new process.
    pub fn restart_with_clock(
        &mut self,
        clock: Box<dyn Clock>,
    ) -> Result<Vec<Event>, RuntimeError> {
        let scratch = self.dir.path("scratch");
        let checks = hook(&self.log, &self.fake, &scratch, &[]);
        self.restart_on(checks, clock)
    }

    fn restart_on(
        &mut self,
        checks: Box<dyn CheckHook>,
        clock: Box<dyn Clock>,
    ) -> Result<Vec<Event>, RuntimeError> {
        let (life, events) = Lifecycle::adopt(
            self.config.clone(),
            Box::new(self.fake.clone()),
            checks,
            clock,
        )?;
        self.life = life;
        Ok(events)
    }

    /// The taint marker file, which may not exist.
    pub fn marker(&self) -> PathBuf {
        self.dir.path("state").join(MARKER_FILE)
    }

    /// The scratch directory of a run, by the canonical path the scratch root keeps.
    pub fn scratch_of(&self, run_id: &str) -> PathBuf {
        let root = fs::canonicalize(self.dir.path("scratch")).unwrap();
        root.join(run_id)
    }

    /// Applies a reply of the commands.
    pub fn apply(&mut self, commands: Vec<Command>) -> Vec<Event> {
        self.life.apply(&reply(commands))
    }

    /// Starts `spec` through [`Lifecycle::start_spec`]: keyed by job, its run id the job id
    /// and its lease id the allocation id.
    pub fn start(&mut self, spec: JobSpec) -> Vec<Event> {
        self.life.start_spec(&spec)
    }

    /// Applies a reply that stops the job `job_id`.
    pub fn stop(&mut self, job_id: &str) -> Vec<Event> {
        self.apply(vec![Command::JobStop {
            job_id: job_id.to_owned(),
            reason: None,
        }])
    }

    /// Applies a reply that acknowledges the result of the job `job_id` with `ack`, in the
    /// server's text.
    pub fn ack(&mut self, job_id: &str, ack: &str) -> Vec<Event> {
        let reply = reply_json(&json!({
            "job_acks": [{ "job_id": job_id, "ack": ack }]
        }));
        self.life.apply(&reply)
    }

    /// The ids of the jobs held, in order.
    pub fn held(&self) -> Vec<String> {
        held(&self.life).into_iter().map(|run| run.run_id).collect()
    }
}

/// The jobs `life` holds as the older run listing shows them: each entry of
/// [`Lifecycle::held_jobs`] with the job id as the run id.
pub fn held(life: &Lifecycle) -> Vec<HeldRun> {
    life.held_jobs()
        .into_iter()
        .map(|job| HeldRun {
            run_id: job.job_id,
            state: job.state,
        })
        .collect()
}

/// The results `life` holds as the older run listing shows them: the result inside each
/// entry of [`Lifecycle::held_jobs`], the job id as the run id and the allocation id as the
/// lease id.
pub fn results(life: &Lifecycle) -> Vec<RunResult> {
    life.held_jobs()
        .into_iter()
        .filter_map(|job| job.result)
        .map(|result| RunResult {
            run_id: result.job_id,
            lease_id: result.allocation_id,
            outcome: result.outcome,
            exit_code: result.exit_code,
            detail: result.detail,
            log_tail: result.log_tail,
        })
        .collect()
}

/// The lifecycle's configuration under `dir`: four CPUs, 8 GiB and GPUs 0 and 1, a
/// private scratch root and one mount root `data`.
pub fn config_in(dir: &Scratch, allow_host_jobs: bool) -> Config {
    let scratch = dir.path("scratch");
    fs::create_dir(&scratch).unwrap();
    fs::set_permissions(&scratch, fs::Permissions::from_mode(0o700)).unwrap();
    fs::create_dir(dir.path("data")).unwrap();
    let state = dir.path("state");
    fs::create_dir(&state).unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    Config {
        capacity: Capacity {
            cpu_millis: 4000,
            memory_bytes: 8 << 30,
            disk_bytes: 10 << 30,
            gpus: BTreeSet::from([0, 1]),
        },
        allow_host_jobs,
        allow_fuse_jobs: false,
        allow_fuse_device: false,
        mounts: MountRoots::new(&[("data".to_owned(), dir.path("data"))]).unwrap(),
        scratch: ScratchRoot::open(&scratch).unwrap(),
        files: Some(FilesRoot::open(&dir.path("files")).unwrap()),
        state: StateRoot::open(&state).unwrap(),
        stop_grace: GRACE,
        bundle: None,
        quota: None,
    }
}

/// Checks that pass, except for the runs of `findings`, and note when they ran.
pub(super) fn hook(
    log: &Log,
    fake: &FakeRuntime,
    scratch_root: &std::path::Path,
    findings: &[(&'static str, CheckFinding)],
) -> Box<dyn CheckHook> {
    let checks = ScriptedChecks::new(log, fake, scratch_root);
    Box::new(
        findings
            .iter()
            .fold(checks, |c, (run, found)| c.find(run, found.clone())),
    )
}

/// A valid start for `run_id`: one CPU, 1 GiB, a minute, no GPU, no mount.
pub fn job(run_id: &str) -> JobSpec {
    JobSpec {
        run_id: run_id.to_owned(),
        lease_id: format!("lease-{run_id}"),
        image: "registry.example/job:1@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef".to_owned(),
        args: vec!["--go".to_owned()],
        limits: Limits {
            cpu_millis: 1000,
            memory_bytes: 1 << 30,
            disk_bytes: None,
            pids: Some(100),
            wall_ms: 60_000,
        },
        gpu_indices: Vec::new(),
        mounts: Vec::new(),
        isolation: js_agent_wire::Isolation::Contained,
        labels: std::collections::BTreeMap::new(),
        heartbeat_seq: 0,
        files: Vec::new(),
        bundle: None,
        native: None,
        network: Default::default(),
        ports: Vec::new(),
        run: None,
        os: None,
        arch: None,
    }
}

/// A reply of these commands.
pub fn reply(commands: Vec<Command>) -> HeartbeatReply {
    HeartbeatReply {
        commands,
        ..HeartbeatReply::default()
    }
}

/// A reply as the server's JSON says it.
pub fn reply_json(body: &Value) -> HeartbeatReply {
    serde_json::from_value(body.clone()).unwrap()
}

/// Events as short texts, so a test reads an order at a glance. The timeline of a cleanup
/// that passed ([`Event::Cleaned`], after `freed`) is left out: the tests of it read it whole.
pub fn names(events: &[Event]) -> Vec<String> {
    events
        .iter()
        .filter(|event| !matches!(event, Event::Cleaned { .. }))
        .map(|event| match event {
            Event::Adopted { run_id } => format!("adopted {run_id}"),
            Event::Started { run_id, .. } => format!("started {run_id}"),
            Event::Refused { run_id, code, .. } => format!("refused {run_id} {code}"),
            Event::Skipped { run_id, why } => format!("skipped {run_id} {why:?}"),
            Event::Invalid { index, code } => format!("invalid #{index} {code}"),
            Event::ResultReady { run_id, .. } => format!("result {run_id}"),
            Event::ContainerRemoved { run_id } => format!("container removed {run_id}"),
            Event::ScratchRemoved { run_id } => format!("scratch removed {run_id}"),
            Event::ChecksPassed { run_id } => format!("checks passed {run_id}"),
            Event::Tainted { taint, .. } => format!(
                "tainted {} {}",
                taint.run_id.as_deref().unwrap_or("-"),
                taint.reason
            ),
            Event::SlotFreed { run_id } => format!("freed {run_id}"),
            Event::Cleaned { run_id, .. } => format!("cleaned {run_id}"),
            Event::StopReasoned { run_id, reason } => format!("stopped {run_id} {reason:?}"),
            Event::UnknownToServer { run_ids } => format!("unknown {}", run_ids.join(",")),
            Event::Finding(finding) => format!(
                "finding {} {}",
                finding.run_id.as_deref().unwrap_or("-"),
                finding.code
            ),
        })
        .collect()
}

/// The events of a run's cleanup, in order, as `names` gives them.
pub fn cleanup(run_id: &str) -> Vec<String> {
    [
        "container removed",
        "scratch removed",
        "checks passed",
        "freed",
    ]
    .map(|step| format!("{step} {run_id}"))
    .to_vec()
}
