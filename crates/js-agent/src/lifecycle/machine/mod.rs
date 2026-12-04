//! The state machine: one [`Job`] per job the agent holds, moved by the commands of a
//! reply ([`Lifecycle::apply`]) and by the passing of time ([`Lifecycle::step`]).
//!
//! The jobs and what they book are in `job`, a restart in `adopt`, the end of a job
//! (watching its container and the cleanup in order) in `cleanup`, what a silence of the
//! server stops in `silence` (the starts) and `job_bound` (the jobs, with the record of the
//! silence in `silence_record`), the mount providers a start waits on and a job releases in
//! `providing` and `provided`, and what a heartbeat carries in `listing`.

mod adopt;
mod cleanup;
mod clear;
mod exclusive;
mod handover;
mod held;
mod job;
mod job_bound;
mod listing;
mod owed;
mod pace;
mod per_job;
mod prepare;
mod provided;
mod provider_record;
mod providing;
mod reason;
mod rootfs;
mod run_dirs;
mod silence;
mod silence_record;
mod slots;
mod tails;
mod timeline;
mod vm;

use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use js_agent_wire::{
    Ack, Command, HeartbeatReply, Isolation, JobSpec, NativeSpec, Outcome, StartSizing, Taint,
    limits, refusal,
};
use js_types::JobNetwork;

pub use self::exclusive::{Quiet, Restored};
use self::held::Records;
use self::job::{Given, Job, Retired, Stage, Stuck, blind_taint, host_taint};
pub use self::per_job::RETIRED_LISTED;
pub use self::slots::Slots;
use super::hold;
use super::quota::QuotaHealth;
use super::runtime::{ResolvedMount, Runtime, RuntimeError};
use super::taint::TaintState;
use super::{
    Capacity, CheckHook, Clock, Config, Event, Finding, Skip, StartTimeline, Wake, code, detail,
};
use crate::quota::QuotaError;

/// How many fences of finished or stopped work the agent remembers (a job id with its
/// allocation id), so a late or repeated start for one of them runs nothing. The
/// oldest is forgotten first; a start for work older than the last [`RETIRED_CAP`] is the
/// server's to stop sending.
pub const RETIRED_CAP: usize = limits::MAX_HELD;

/// The most jobs the wire lets a heartbeat list, each in its `jobs`. What the agent holds is
/// bounded tighter, by the bytes of the listing (`listing`), wherever a job is added: a
/// start, a container taken over, a result read back. A job carries at most one result, so
/// the results stay within the wire limit as well.
const MAX_JOBS: usize = limits::MAX_HELD;
const _: () = assert!(limits::MAX_HELD <= limits::MAX_RESULTS);

/// How many slots the agent has: one for each job it can hold. A slot's container user is
/// the base of `--container-user` plus the slot, so the base plus this many must fit in the
/// ids of a user namespace, which the agent checks when it starts.
pub const SLOTS: u32 = MAX_JOBS as u32;

/// How many free slots a start tries before it is refused `no-capacity` (see `take_slot`).
const MAX_SLOT_ATTEMPTS: usize = 8;

/// Which bound a directory of a run is put under ([`Lifecycle::bind`]).
#[derive(Clone, Copy)]
enum Bound {
    /// The run's scratch project, at the bytes the run booked.
    Scratch(u64),
    /// The slot's temporary project, at the bound of a job's temporary directory.
    Tmp,
}

/// A refusal: the wire code and a local explanation.
type Refusal = (&'static str, String);

/// A start that failed after the slot was taken: the detail for the wire (a code, or a code
/// and the reason a provider gave or an input was unavailable for, `reason`), the finding's
/// code, its text, and whether the agent cannot see the host (see `RuntimeError::blind`).
type Failure = (Cow<'static, str>, &'static str, String, bool);

/// The failure of a runtime call that was to create the container.
fn runtime_failure(why: &RuntimeError) -> Failure {
    (
        Cow::Borrowed(detail::RUNTIME_FAILED),
        code::START_FAILED,
        why.to_string(),
        why.is_blind(),
    )
}

/// The jobs of one agent. See the [module](super) for what it guarantees.
pub struct Lifecycle {
    config: Config,
    runtime: Box<dyn Runtime>,
    checks: Box<dyn CheckHook>,
    clock: Box<dyn Clock>,
    jobs: Vec<Job>,
    /// Containers no job stands for that could not be removed; not held jobs.
    stuck: Vec<Stuck>,
    retired: Retired,
    /// The files in the state root that keep the held results and the retired list.
    records: Records,
    /// The job ids retired on a `JobStop` for a job the agent did not hold, oldest first,
    /// listed in `retired_jobs` until a reply's `retired_acks` names them (see `per_job`).
    answered: Vec<String>,
    /// The jobs the last heartbeat reply named unknown to the server (`unknown_jobs`), as
    /// last reported ([`Event::UnknownToServer`]).
    unknown_here: Vec<String>,
    /// The slots the runs hold, and the ones taken out of use.
    slots: Slots,
    taint: TaintState,
    /// The whole-node lease the server told this host to prepare for, and whether the host
    /// has been found quiet for it (see `exclusive`).
    exclusive: Option<exclusive::Hold>,
    /// The leases of the runs taken over at start, until a reply that names a lease is followed: a
    /// restart while a lease was ready (see `exclusive`).
    adopted_leases: Vec<String>,
    /// Whether the scratch quota works, from the outcome of its calls.
    quota_health: QuotaHealth,
    /// When the slots that stay parked were last reported, on the clock; none while no slot
    /// is parked.
    parked_reminded_ms: Option<u64>,
    /// What a silence of the server stops, once it is set (see `silence`).
    silence: Option<silence::Watch>,
    /// What stops the jobs after a silence, once it is armed (see `job_bound`).
    job_bound: job_bound::JobBound,
    /// How long a run must be seen with no control group before the host counts as blind
    /// to it ([`Lifecycle::with_blind_wait`]).
    blind_wait: Duration,
    /// The wait between the re-checks of a taint that may clear itself
    /// ([`Lifecycle::with_taint_recheck`]).
    taint_recheck: Duration,
    /// The mount providers the agent was given and the sources the runs hold of them (see
    /// `provided`, `providing`).
    providers: provided::Attached,
    /// What the runtime and the providers ring when work they do off the worker is done
    /// ([`Lifecycle::with_wake`]).
    wake: Wake,
    /// The timelines of the starts admitted and not yet started or ended (`timeline`).
    starting: BTreeMap<String, StartTimeline>,
    /// What the booking of each of those starts came from, when its start said
    /// ([`JobStartSpec::sizing`](js_agent_wire::JobStartSpec::sizing)): kept with its
    /// timeline and given to its job when it starts or ends (`timeline`).
    sizing: BTreeMap<String, StartSizing>,
    /// The removals of finished runs' directories, on the lifecycle's pool when it has one
    /// ([`Lifecycle::with_cleanup_threads`]).
    run_dirs: run_dirs::RunDirs,
}

impl Lifecycle {
    /// The same lifecycle, with `wait` as the time a running run must go without a control
    /// group the runtime can name, from the first step that sees it so, before the host is
    /// tainted as unchecked: `--settle-ms`. The default is [`DEFAULT_SETTLE`].
    #[must_use]
    pub fn with_blind_wait(self, wait: Duration) -> Self {
        Self {
            blind_wait: wait,
            ..self
        }
    }

    /// The same lifecycle, removing each finished run's directories (its scratch directory
    /// and those beside it) on a pool of `threads` threads (`js-scratch`) instead of on the
    /// thread that steps it: the job waits in its cleanup until the pool answers, and the
    /// pool rings the lifecycle's wake ([`Lifecycle::with_wake`]) when it has. Without it,
    /// and when its threads cannot be made (the runtime's pools, made when the agent starts,
    /// fail the start first), the removal runs on the stepping thread.
    #[must_use]
    pub fn with_cleanup_threads(self, threads: usize) -> Self {
        let pooled = run_dirs::RunDirs::pooled(threads, self.wake.clone());
        Self {
            run_dirs: pooled.unwrap_or_default(),
            ..self
        }
    }

    /// Acts on a heartbeat reply: validates it as the wire demands, starts what can be
    /// started, stops what is to be stopped and drops the results the server acknowledged
    /// (`job_acks`). A reply's `result_acks` are not read: no result is held under one. A command that fails validation is skipped and reported; the commands
    /// beside it still count.
    pub fn apply(&mut self, reply: &HeartbeatReply) -> Vec<Event> {
        let received = self.clock.now_ms();
        self.apply_at(reply, received)
    }

    /// [`Lifecycle::apply`] for a reply that arrived at `received` on the lifecycle's clock
    /// (milliseconds, [`Clock::now_ms`]): a start's timeline counts its wait from then, so
    /// a reply that waited for a worker busy with a slow runtime call shows the time it
    /// spent waiting.
    pub fn apply_at(&mut self, reply: &HeartbeatReply, received: u64) -> Vec<Event> {
        self.apply_reply(reply, received, true)
    }

    /// [`Lifecycle::apply_at`] for a reply that carries commands and nothing else (what a
    /// dispatch poll answers with): the whole-node lease held, the acknowledgements and the
    /// taint's are left as they are, as a reply that says nothing of them must not end a
    /// hold the last heartbeat's reply granted.
    pub fn apply_commands_at(&mut self, reply: &HeartbeatReply, received: u64) -> Vec<Event> {
        self.apply_reply(reply, received, false)
    }

    /// Starts `spec`, the start that is not on the wire. Nothing in the agent calls it: no
    /// server sends a start of a [`JobSpec`], and a job start comes through [`Lifecycle::apply`].
    /// It is the one way the features that only a [`JobSpec`] carries (the legacy native body
    /// and bundle, the legacy mount roots, labels and pids) are reached, by their tests, until
    /// they are deleted (komira-ai/jobscheduler#1247). It is started exactly as a job
    /// start is: keyed by job (its `run_id` is the job id and its `lease_id` the allocation
    /// id), listed in [`Lifecycle::held_jobs`] with its result inside, acknowledged by
    /// `job_acks`, stopped by a `JobStop`, and fenced by its job id with its allocation id.
    /// It gives the start nothing a `JobStartSpec` adds beyond the [`JobSpec`] (no
    /// environment, no live-log sink, not a VM, no host ports, no layers or mounts of a job's
    /// file system, no placement time, no Xcode, no sizing, no principal class). The start is
    /// received at the lifecycle's clock now. The jobs are then swept and the held results
    /// written down, as [`Lifecycle::apply`] does, and the events are returned.
    pub fn start_spec(&mut self, spec: &JobSpec) -> Vec<Event> {
        let received = self.clock.now_ms();
        let mut events = Vec::new();
        self.start(spec, received, &mut events);
        self.sweep();
        self.persist_held(&mut events);
        events
    }

    /// The body of [`Lifecycle::apply_at`]; `whole` is whether the reply speaks for the
    /// lease it grants (a heartbeat's does, a dispatch poll's does not).
    fn apply_reply(&mut self, reply: &HeartbeatReply, received: u64, whole: bool) -> Vec<Event> {
        let checked = reply.validate();
        let mut events: Vec<Event> = checked
            .refused
            .iter()
            .map(|refused| Event::Invalid {
                index: refused.index,
                code: refused.error.code(),
            })
            .collect();
        // The lease is followed before the commands, so a start in the reply that grants
        // an exclusive lease is judged against it.
        if whole && checked.exclusive.is_ok() {
            self.follow(reply.exclusive.as_deref());
        }
        for command in &checked.commands {
            match command {
                Command::JobStart(spec) => self.start_job(spec, received, &mut events),
                Command::JobStop { job_id, reason } => {
                    self.stop_job(job_id, *reason, &mut events);
                }
                Command::Unknown => {}
            }
        }
        if checked.job_acks.is_ok() {
            reply
                .job_acks
                .iter()
                .for_each(|ack| self.acknowledge_job(ack));
        }
        if checked.retired_acks.is_ok() {
            self.acknowledge_retired(&reply.retired_acks);
        }
        if whole && checked.unknown_jobs.is_ok() {
            self.note_unknown(&reply.unknown_jobs, &mut events);
        }
        self.taint.ack(reply.taint_ack);
        self.finish_taint_clear(reply.taint_cleared_ack, &mut events);
        self.sweep();
        self.persist_held(&mut events);
        events
    }

    /// The taint the next heartbeat must carry in `taint`: set from the moment the host is
    /// tainted (or found tainted when the agent starts) until the server acknowledges the
    /// report with `taint_ack`. The acknowledgement stops the report and keeps the marker
    /// and the refusal of new starts: nothing but a reimaged host ends a taint.
    pub fn pending_taint(&self) -> Option<Taint> {
        self.taint.pending()
    }

    /// Whether the host is tainted, acknowledged or not. It is until the clear of a taint
    /// that clears itself has been acknowledged ([`Lifecycle::pending_taint_clear`]).
    pub fn is_tainted(&self) -> bool {
        self.taint.is_tainted()
    }

    /// Lets the jobs make progress: ends every job that waits to start when the server has
    /// been silent for the bound ([`Lifecycle::stop_on_silence`]), stops every job when it has
    /// been silent for the job bound ([`Lifecycle::stop_jobs_on_silence`]), takes each job
    /// that waits to start one step on, watches each running container and its wall-time
    /// limit, then takes each finished job as far through its cleanup as it will go, and
    /// tries again to remove the
    /// containers no job stands for that could not be removed. Every start is advanced
    /// before any job is watched or cleaned, so a start that waits is never behind another
    /// job's cleanup (its fsyncs, its checks) in the same step; a start that has settled to
    /// running is watched in that step. The container's removal and the removal of the
    /// run's directories are asked of the runtime's and the lifecycle's threads when they
    /// have them, and the step takes their answer once they rang the wake: the step does not
    /// wait for them. Nor does it wait for the post-job checks' settle wait: a job whose
    /// checks wait is checked again by the first step after the wait has passed (the
    /// worker steps at least once each step interval). Call it on every tick.
    pub fn step(&mut self) -> Vec<Event> {
        let mut events = Vec::new();
        // A marker that could not be written is tried again; the failure was noted when it
        // happened, and the agent refuses starts and frees no slot until it is written.
        let _ = self.taint.persist();
        self.watch_silence(&mut events);
        self.watch_job_bound(&mut events);
        // The jobs are only ever added at the end and a settled start replaces its own entry,
        // so the indexes stay valid from one pass to the next.
        for index in 0..self.jobs.len() {
            self.advance(index, &mut events);
        }
        for index in 0..self.jobs.len() {
            self.supervise(index, &mut events);
            self.clean(index, &mut events);
        }
        self.retry_stuck(&mut events);
        self.retry_providers(&mut events);
        self.recheck_taint(&mut events);
        self.retry_parked(&mut events);
        self.watch_quota(&mut events);
        self.fit_log_tails_to_beat(&mut events);
        self.sweep();
        self.persist_held(&mut events);
        events
    }

    /// Asks the runtime again for the control group of each job that is running, was
    /// started by this process and has none yet: a runtime that could not say once (a
    /// container it had just started) may say later. Returns one line for each job that is
    /// still without, the first time only. Adopted jobs are left alone. The group is what
    /// the post-job checks read; the per-lease usage sampler it once fed has no lease to
    /// sample, since no run is held (komira-ai/jobscheduler#1247 deletes it).
    pub fn find_cgroups(&mut self) -> Vec<String> {
        let mut lines = Vec::new();
        for job in &mut self.jobs {
            let Stage::Running(id) = &job.stage else {
                continue;
            };
            if job.adopted || job.cgroup.is_some() {
                continue;
            }
            job.cgroup = self.runtime.cgroup(id);
            if job.cgroup.is_none() && !job.cgroup_missing_told {
                job.cgroup_missing_told = true;
                lines.push(format!(
                    "usage: the control group of run {} is not known; \
                     looking again at every window",
                    job.run_id
                ));
            }
        }
        lines
    }

    /// The slots held by a run that has not passed its cleanup.
    pub fn busy_slots(&self) -> Vec<u32> {
        self.slots.held()
    }

    /// The slots that take no new run because the cleanup of their last run did not pass.
    pub fn quarantined_slots(&self) -> Vec<u32> {
        self.slots.quarantined()
    }

    /// The slots whose project id holds usage, or whose usage cannot be read, under a
    /// scratch quota: they take no run until it reads zero again.
    pub fn parked_slots(&self) -> Vec<u32> {
        self.slots.parked()
    }

    /// What is still free to book.
    pub fn free(&self) -> Capacity {
        let (offered, used) = (&self.config.capacity, self.booked());
        Capacity {
            cpu_millis: offered.cpu_millis.saturating_sub(used.cpu_millis),
            memory_bytes: offered.memory_bytes.saturating_sub(used.memory_bytes),
            disk_bytes: offered.disk_bytes.saturating_sub(used.disk_bytes),
            gpus: offered.gpus.difference(&used.gpus).copied().collect(),
        }
    }

    /// The findings of the jobs the agent still holds.
    pub fn findings(&self) -> Vec<Finding> {
        self.jobs
            .iter()
            .flat_map(|job| job.findings.iter().cloned())
            .collect()
    }

    /// What the booked slots hold: the sum of the jobs whose slot is not free, and of the
    /// containers that could not be removed.
    fn booked(&self) -> Capacity {
        let mut used = Capacity {
            cpu_millis: 0,
            memory_bytes: 0,
            disk_bytes: 0,
            gpus: BTreeSet::new(),
        };
        let jobs = self.jobs.iter().filter(|job| job.stage != Stage::Freed);
        let bookings = jobs
            .map(|job| &job.booking)
            .chain(self.stuck.iter().map(|held| &held.booking));
        for booking in bookings {
            used.cpu_millis = used.cpu_millis.saturating_add(booking.cpu_millis);
            used.memory_bytes = used.memory_bytes.saturating_add(booking.memory_bytes);
            used.disk_bytes = used.disk_bytes.saturating_add(booking.disk_bytes);
            used.gpus.extend(booking.gpus.iter().copied());
        }
        used
    }

    /// Drops the jobs that hold nothing and owe nothing, remembering their ids.
    fn sweep(&mut self) {
        let gone: Vec<Job> = self
            .jobs
            .extract_if(.., |job| job.stage == Stage::Freed && job.result.is_none())
            .collect();
        for job in &gone {
            self.retired.insert_with(&job.run_id, Some(&job.lease_id));
        }
    }

    /// Drops the result of the job named `id` on a verdict the agent knows; an unknown
    /// verdict keeps it, to be sent again.
    fn drop_result(&mut self, id: &str, ack: Ack) {
        if ack == Ack::Unknown {
            return;
        }
        self.jobs
            .iter_mut()
            .filter(|job| job.run_id == id)
            .for_each(|job| job.result = None);
    }

    /// Whether a start may run now, and its mounts resolved when it may.
    ///
    /// A start must fit the machine (`limits-exceed-shape`) and what is free of it
    /// (`no-capacity`). What is free is the offer less the bookings of the jobs held, in disk,
    /// GPUs and slots. A job was placed by the job service, which packs a host by measured
    /// load within its CPU slack and books each job its peak: its CPU and memory are the job
    /// service's to judge, and the agent sums neither. Its CPU is not limited, and its memory
    /// is a booking, not a limit: its lease has no `memory.max`.
    fn admit(&self, spec: &JobSpec, given: &Given) -> Result<Vec<ResolvedMount>, Refusal> {
        let no = |code: &'static str, why: &str| -> Refusal { (code, why.to_owned()) };
        if self.taint.is_tainted() {
            return Err(no(refusal::HOST_TAINTED, "this host is tainted"));
        }
        // A held host (its hold file is there) starts nothing, and is not tainted for it.
        if let Some(why) = hold::read_own(&self.config.state).why() {
            return Err(no(refusal::HOST_HELD, &why));
        }
        // A host whose server has been silent for the bound starts nothing until it is heard
        // again (see `silence`): what it would start could not be reported.
        if let Some(silent) = self.silenced() {
            let why = format!("the server was not heard for {silent} ms");
            return Err(no(detail::SILENCE_STOP, &why));
        }
        // A bundle is judged before the native body it belongs to, so a host without the
        // capability says so (`bundle-unsupported`) and a host with it applies the bundle's
        // rules before the native body is checked.
        if spec.bundle.is_some() {
            self.admit_bundle(spec)?;
        }
        // A VM start runs its command in a guest of its own, so the checks of a body on the
        // host do not apply to it; the VM ones do (`vm`).
        let body = match given.vm {
            true => self.admit_vm(spec).map(|()| None)?,
            false => self.admit_body(spec, given)?,
        };
        if let Some(why) = self.quota_health.why() {
            return Err(no(
                refusal::QUOTA_UNAVAILABLE,
                &format!("the scratch quota is unhealthy: {why}"),
            ));
        }
        self.admit_exclusive(spec)?;
        if (spec.isolation, self.config.allow_host_jobs) == (Isolation::Host, false) {
            return Err(no(
                refusal::HOST_JOBS_NOT_ALLOWED,
                "this agent runs no host jobs",
            ));
        }
        if given.fuse && !self.config.allow_fuse_jobs {
            return Err(no(
                refusal::FUSE_JOBS_NOT_ALLOWED,
                "this agent gives no job the FUSE device",
            ));
        }
        if given.fuse_device & !self.config.allow_fuse_device & false {
            return Err(no(
                refusal::FUSE_DEVICE_NOT_ALLOWED,
                "this agent gives no job the FUSE device alone",
            ));
        }
        if !spec.files.is_empty() && spec.isolation == Isolation::Host {
            return Err(no(
                detail::FILES_NEED_CONTAINER,
                "run files are delivered to contained jobs only",
            ));
        }
        if !spec.files.is_empty() && self.config.files.is_none() {
            return Err(no(
                detail::FILES_UNSUPPORTED,
                "this agent has no run files directory",
            ));
        }
        if !spec.gpu_indices.is_empty() && !self.runtime.supports_gpus() {
            return Err(no(
                detail::GPU_UNSUPPORTED,
                "containers on this host cannot use a GPU",
            ));
        }
        let (offered, want) = (&self.config.capacity, &spec.limits);
        // What the run books: its own disk, or the quota's default, as the server books it.
        let disk = self.config.disk_of(want);
        let exists = [
            want.cpu_millis <= offered.cpu_millis,
            want.memory_bytes <= offered.memory_bytes,
            disk <= offered.disk_bytes,
            spec.gpu_indices
                .iter()
                .all(|gpu| offered.gpus.contains(gpu)),
        ];
        if !exists.into_iter().all(|ok| ok) {
            return Err(no(
                refusal::LIMITS_EXCEED_SHAPE,
                "the job is larger than the machine",
            ));
        }
        let used = self.booked();
        let room = [
            disk <= offered.disk_bytes.saturating_sub(used.disk_bytes),
            spec.gpu_indices.iter().all(|gpu| !used.gpus.contains(gpu)),
            self.slots.has_room(),
        ];
        if !room.into_iter().all(|ok| ok) {
            return Err(no(
                refusal::NO_CAPACITY,
                "the job does not fit what is free",
            ));
        }
        // A native body's mount inputs are resolved as mounts are, read-only, each with its
        // `dest` as its target: the native runtime stages them into the run directory.
        let inputs = body.iter().flat_map(|native| &native.inputs);
        let staged = inputs.filter_map(|input| self.config.mounts.resolve_input(input));
        let mounts = spec
            .mounts
            .iter()
            .map(|mount| self.config.mounts.resolve(mount))
            .chain(staged)
            .collect::<Result<Vec<_>, _>>()
            .map_err(|why| (refusal::INVALID_MOUNT, why.to_string()))?;
        // A job above the runtime's ceiling is refused, never run with less; it costs no call.
        crate::egress::admit(&self.runtime.network_ceiling(), spec)
            .map_err(|refused| (refused.code, refused.detail))?;
        if !given.vm {
            let checked = self.runtime.check_job_fs(&given.fs, &given.host_ports);
            checked.map_err(|why| (why.code, why.why))?;
        }
        // So is a host port the runtime does not offer; a VM's runtime offers none.
        let offered = (!given.vm).then(|| self.runtime.host_ports());
        crate::host_ports::admit(&offered.unwrap_or_default(), &given.host_ports)
            .map_err(|why| (refusal::INPUT_NOT_ALLOWED, why))?;
        // And layers and mounts it does not give, or paths beneath no root of the agent's.
        self.admit_fs(spec, given)?;
        // Last, so that a job refused for another reason costs no call. Before every
        // contained create of a job the firewall carries (`allow-list`, `open`): the firewall
        // can change between two jobs. A `none` job's namespace has loopback alone and is
        // never wired, so no rule of the host's is its to check, and it is not asked for. A
        // native job has its own check (a Mac pool is limited by a packet filter, not a
        // container network).
        let wired = spec.network != JobNetwork::None;
        let egress = match &body {
            Some(native) => self.runtime.check_native_egress(native),
            None if spec.isolation == Isolation::Contained && !given.vm && wired => {
                self.runtime.check_egress()
            }
            None => Ok(()),
        };
        egress.map_err(|why| (detail::EGRESS_UNCHECKED, why.to_string()))?;
        Ok(mounts)
    }

    /// The checks of a start's body on the host, for every start but a VM one: the runtime
    /// must carry its environment, hold the Xcode it names and run its image or native body.
    /// The native body, if any.
    fn admit_body(&self, spec: &JobSpec, given: &Given) -> Result<Option<NativeSpec>, Refusal> {
        let no = |code: &'static str, why: &str| -> Refusal { (code, why.to_owned()) };
        // The runtime must carry the job's environment; asked before the image and the body,
        // so a runtime that carries none answers for the environment (`env-unsupported`).
        self.runtime
            .check_env(&given.env)
            .map_err(|refused| (refused.code, refused.why))?;
        // The Xcode the start names must be one the runtime holds, before anything is created.
        if let Some(build) = &given.xcode {
            self.runtime
                .check_xcode(build)
                .map_err(|refused| (refused.code, refused.why))?;
        }
        // The native body of the start: the legacy `native` one, or the `run` of a start
        // named by its image on a runtime that runs those (the Mac one, by the bundle the
        // image resolves to).
        let image_run = spec.native.is_none() && self.runtime.runs_image_runs();
        let body = match (&spec.native, &spec.run) {
            (Some(native), _) => Some(native.clone()),
            (None, Some(run)) if image_run => Some(NativeSpec::from(run.clone())),
            _ => None,
        };
        // A start named by its image that the runtime cannot run (no `run`, or no store) is
        // refused, and a `run` where no runtime runs it is refused rather than dropped.
        if spec.native.is_none() && body.is_none() {
            self.runtime
                .check_image()
                .map_err(|refused| (refused.code, refused.why))?;
            if spec.run.is_some() {
                return Err(no(
                    refusal::RUN_UNSUPPORTED,
                    "this agent runs an image's own command and no run body yet",
                ));
            }
        }
        // A native start with files is admitted like a container's: below, it needs this
        // agent's files root, and the runtime gives the run's directory to the run's user.
        if let Some(native) = &body {
            self.runtime
                .check_native(native)
                .map_err(|refused| (refused.code, refused.why))?;
        }
        // An image start is a bundle start: the image is the bundle's name. It is admitted
        // after the checks above so that a start the runtime refuses begins no fetch. (A
        // start with a `bundle` and no `native` body never gets here: the wire refuses it.)
        if image_run {
            self.admit_bundle(spec)?;
        }
        Ok(body)
    }

    /// The bundle of a start, by the agent's bundle rules; a host without a store refuses.
    fn admit_bundle(&self, spec: &JobSpec) -> Result<(), Refusal> {
        match &self.config.bundle {
            None => Err((
                refusal::BUNDLE_UNSUPPORTED,
                "this agent holds no bundle store".to_owned(),
            )),
            Some(bundle) => bundle.admit(spec),
        }
    }

    /// Taints the host for a job that may change it, and writes the marker.
    fn taint_host_job(&mut self, spec: &JobSpec, events: &mut Vec<Event>) -> Result<(), Refusal> {
        match spec.isolation {
            Isolation::Contained => Ok(()),
            Isolation::Host => self
                .taint
                .seal(host_taint(&spec.run_id), None, events)
                .map_err(|why| (detail::TAINT_FAILED, why.to_string())),
        }
    }

    /// Answers a start `failed_to_start` with `wire` as the detail, having created nothing.
    fn refuse(&mut self, spec: &JobSpec, wire: &'static str, why: String, events: &mut Vec<Event>) {
        let mut job = Job::of(spec, Stage::Freed, 0, None, 0);
        job.result = Some(job.report(Outcome::FailedToStart, None, Some(wire)));
        self.jobs.push(job);
        events.push(Event::Refused {
            run_id: spec.run_id.clone(),
            code: wire,
            why,
        });
    }

    /// Takes the lowest free slot whose project id holds no usage, when a scratch quota is
    /// on. A slot whose project still holds usage (a finished run's files that the file
    /// system has not freed yet, or what a crash left) is parked and reported, and the next
    /// free slot is tried, up to [`MAX_SLOT_ATTEMPTS`] times: the run is refused
    /// `no-capacity` when none of those is clean, so a fault that makes every slot read in
    /// use costs a start eight reads and eight findings, not thousands. A usage that cannot be read parks that slot
    /// and refuses the run `scratch-failed` at once (the host's quota fails; trying the
    /// other slots would park them all), and counts toward the quota's health.
    fn take_slot(&mut self, run_id: &str, events: &mut Vec<Event>) -> Result<u32, Refusal> {
        let Some(quota) = self.config.quota.clone() else {
            return Ok(self.slots.take());
        };
        let mut refusal: Refusal = (
            refusal::NO_CAPACITY,
            "the project of every free slot still holds usage".to_owned(),
        );
        for _ in 0..MAX_SLOT_ATTEMPTS {
            if !self.slots.has_room() {
                break;
            }
            let slot = self.slots.take();
            let Err(why) = quota.claim(slot) else {
                return Ok(slot);
            };
            self.slots.park(slot);
            events.push(Event::Finding(Finding {
                run_id: Some(run_id.to_owned()),
                code: code::QUOTA_SLOT_BUSY,
                message: format!("slot {slot} is parked until its project reads clean: {why}"),
            }));
            if matches!(why, QuotaError::InUse { .. }) {
                refusal = (refusal::NO_CAPACITY, why.to_string());
                continue;
            }
            let (now, dir) = (self.clock.now_ms(), self.config.scratch.health_dir());
            self.quota_health.failed(&quota, now, &dir, events);
            return Err((detail::SCRATCH_FAILED, why.to_string()));
        }
        Err(refusal)
    }

    /// Bounds the empty directory `dir` of the run in `slot`, when a quota is on: a scratch
    /// directory to the bytes the run booked (when the run's scratch is bounded), or the job's
    /// temporary directory to its own bound; the outcome counts toward the quota's health.
    fn bind(
        &mut self,
        dir: &std::path::Path,
        slot: u32,
        bound: Bound,
        events: &mut Vec<Event>,
    ) -> Result<(), QuotaError> {
        let Some(quota) = self.config.quota.clone() else {
            return Ok(());
        };
        let bound = match bound {
            Bound::Scratch(booked) => quota.apply(dir, slot, booked),
            Bound::Tmp => quota.apply_tmp(dir, slot),
        };
        match &bound {
            Ok(()) => self.quota_health.ok(),
            Err(_) => {
                let (now, dir) = (self.clock.now_ms(), self.config.scratch.health_dir());
                self.quota_health.failed(&quota, now, &dir, events);
            }
        }
        bound
    }

    /// At every step: an unhealthy quota is probed and reported again when its time is
    /// up; slots that stay parked are reported again every hour.
    fn watch_quota(&mut self, events: &mut Vec<Event>) {
        let Some(quota) = self.config.quota.clone() else {
            return;
        };
        let now = self.clock.now_ms();
        let dir = self.config.scratch.health_dir();
        self.quota_health.tick(&quota, now, &dir, events);
        let parked = self.parked_slots();
        if parked.is_empty() {
            self.parked_reminded_ms = None;
            return;
        }
        let since = *self.parked_reminded_ms.get_or_insert(now);
        if now.saturating_sub(since) >= super::quota::REMIND_PARKED_MS {
            self.parked_reminded_ms = Some(now);
            events.push(Event::Finding(Finding {
                run_id: None,
                code: code::QUOTA_SLOT_BUSY,
                message: format!(
                    "slots {parked:?} are still parked: their projects still hold usage, and \
                     the agent reads them again at every step"
                ),
            }));
        }
    }

    /// Reads the usage of each parked slot again; one that reads zero takes runs again.
    pub(super) fn retry_parked(&mut self, events: &mut Vec<Event>) {
        let Some(quota) = &self.config.quota else {
            return;
        };
        for slot in self.slots.parked() {
            if quota.claim(slot).is_ok() {
                self.slots.unpark(slot);
                events.push(Event::Finding(Finding {
                    run_id: None,
                    code: code::QUOTA_SLOT_RELEASED,
                    message: format!("slot {slot}: its project reads clean; the slot takes runs"),
                }));
            }
        }
    }

    /// Starts the job `spec` stands for, if it may start now.
    fn start(&mut self, spec: &JobSpec, received: u64, events: &mut Vec<Event>) {
        if self.may_start(spec, events) {
            self.admit_and_start(spec, &Given::default(), received, events);
        }
    }

    /// Whether a start is new work this agent may take on: not held (a start of held work
    /// changes nothing), not retired (its fence, the job id with the allocation id,
    /// `Skip::FenceRetired`), and not beyond the jobs a heartbeat can list. A start that may
    /// not is skipped, with an event when that is worth a line. Nothing is booked or made
    /// before this has passed.
    fn may_start(&mut self, spec: &JobSpec, events: &mut Vec<Event>) -> bool {
        let run_id = &spec.run_id;
        if self.jobs.iter().any(|job| &job.run_id == run_id) {
            return false;
        }
        if self.retired.fenced(run_id, &spec.lease_id) {
            events.push(Event::Skipped {
                run_id: run_id.clone(),
                why: Skip::FenceRetired,
            });
            return false;
        }
        if !self.listable(run_id) {
            events.push(Event::Skipped {
                run_id: run_id.clone(),
                why: Skip::Full,
            });
            return false;
        }
        true
    }

    /// Admits a start [`Lifecycle::may_start`] let through and starts it, or refuses it.
    /// `given` is what the start gives its run: the environment its container is given ([`RunSpec::env`](crate::lifecycle::RunSpec::env)) and its
    /// live-log sink.
    fn admit_and_start(
        &mut self,
        spec: &JobSpec,
        given: &Given,
        received: u64,
        events: &mut Vec<Event>,
    ) {
        let run_id = &spec.run_id;
        let taken = self.clock.now_ms();
        // A job that may change the host taints it before it exists: whatever it does, and
        // however the agent or the host ends, the marker is already there. One whose marker
        // cannot be written is not started.
        let admitted = self
            .admit(spec, given)
            .and_then(|mounts| self.taint_host_job(spec, events).map(|()| mounts));
        let mounts = match admitted {
            Ok(mounts) => mounts,
            Err((wire, why)) => {
                self.refuse(spec, wire, why, events);
                return;
            }
        };
        // On a host no other job is on, what changed since the last check is the host's. A
        // container that could not be removed, or a check that found something, has tainted
        // the host, and `admit` refused this start; so every other job being freed is enough.
        // The baseline is retaken before this run's scratch directory and files exist, so
        // neither becomes part of it.
        if self.jobs.iter().all(|job| job.stage == Stage::Freed) {
            self.checks.idle();
        }
        // The slot is held from here until the run's cleanup has passed (`clean`); `admit`
        // found one free.
        let booked = self.config.disk_of(&spec.limits);
        // The slot's project id is claimed before anything is made: slots that still hold
        // usage are passed over, and when none is clean the run costs its refusal only.
        let slot = match self.take_slot(run_id, events) {
            Ok(slot) => slot,
            Err((wire, why)) => {
                self.refuse(spec, wire, why, events);
                return;
            }
        };
        // What the start needs is asked for after the slot is taken and before anything is
        // made: a run whose images are still being fetched, or whose file system is being
        // prepared, waits as `starting`, holding its booking, and costs the worker nothing
        // until it is ready (see `Runtime::prepare` and `prepare`).
        self.begin_timeline(run_id, (received, taken), given.placed_at_ms);
        if let Some(sizing) = &given.sizing {
            self.sizing.insert(run_id.clone(), sizing.clone());
        }
        let made = (mounts, slot, booked);
        self.prepare_or_begin(spec, given, made, events);
    }
}
