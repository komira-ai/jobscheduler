//! The lifecycle's own thread.
//!
//! Every call into the container runtime blocks: an image pull, the grace of a stop, a
//! daemon that is slow to answer. The session must never wait for one, or a slow engine
//! would make the agent miss its heartbeats and the server would give up the host. So the
//! [`Lifecycle`] lives on a thread of its own, made by [`Worker::start`], and the session
//! reaches it only through this module:
//!
//! - **Replies go in through a bounded queue** ([`QUEUE`] orders). [`Worker::try_deliver`]
//!   never waits: when the worker is busy and the queue is full the reply is dropped and
//!   the caller says so. Nothing is lost for good: the server resends a start until the
//!   job is listed, a stop until it leaves the job listing (or its id is in
//!   `retired_jobs`), the acknowledgement of every result the heartbeat still carries and
//!   the acknowledgement of every heartbeat that carries the taint. The dispatch poller
//!   does not drop what the queue refused: it holds the messages and hands them over again
//!   when the worker takes an order and so makes room (module `delivery`).
//! - **State comes out as a snapshot.** After every step (the orders it took before) the worker
//!   publishes the jobs a job start began (with their results until acknowledged) and the
//!   retired job ids, the taint to report and whether the host is tainted at all
//!   ([`Snapshot`]); [`Worker::snapshot`] copies it under a lock that is held only to swap it,
//!   never across a runtime call.
//! - **The worker steps by itself.** It calls [`Lifecycle::step`] once after the orders it
//!   takes (every order that waits in the queue when it takes one, module `drain`) and
//!   whenever it has had none for the step interval of its [`Plan`], so a container that
//!   exited is found whether or not the server said anything; and at once when work its
//!   lifecycle handed off the worker (an image's pull, a lookup or an assembly of a job's
//!   file system, a provider's call, a container's create, a finished job's container
//!   removal or the removal of its directories, the post-job checks' reading of the host) is
//!   done, so a start or a cleanup that waits on it is not held to the interval (the
//!   lifecycle's [`Wake`], module `nudge`). With threads for the cleanup
//!   ([`Plan::cleanup_threads`]), a reply in the queue does not wait for those removals.
//! - **The session says when it heard the server.** [`Worker::heard`] stamps a [`Contact`]
//!   on the lifecycle's clock without waiting, at every answer the server wrote (a body that
//!   is a JSON object, whatever its status), whether or not the queue had room for it; the
//!   lifecycle reads it at every step and, once the server has been silent for the plan's
//!   bound, stops starting work ([`Lifecycle::stop_on_silence`]). [`Worker::applied`] stamps
//!   a second one at a 200 welcome or heartbeat answer alone, from which the lifecycle stops
//!   its jobs at the job bound the welcome's silence limit sets
//!   ([`Lifecycle::stop_jobs_on_silence`], [`Worker::set_silence_limit`], module `limit`).
//!   The session refuses a welcome whose grace the bound does not outlast
//!   ([`Worker::check_grace`]) and one whose limit leaves no job bound.
//! - **The runtime is made on the worker thread**, by the [`Machine`] of the plan, so it
//!   needs no `Send` bound. The lifecycle is built (and the containers the previous
//!   process left are adopted) before [`Worker::start`] returns, so the first heartbeat lists
//!   the jobs taken over.
//! - **The worker samples the usage** of the node, once per heartbeat interval (no lease is
//!   sampled, because no run is held, so the load carries no lease minutes),
//!   when `--actions-cgroup` is given on Linux, and always on a Mac (the host's own counters):
//!   after a step it calls [`Collector::step`], which takes the per-second sample when
//!   `--host-second-samples` is on and says whether a window has passed; if so, the worker
//!   reads the cgroup files (a Mac's host counters) on its own thread and publishes the reading
//!   in the [`Outbox`] the session takes it from. The session never reads a cgroup file.
//! - **A whole-node lease is prepared on the worker's thread.** The post-job checks and the
//!   readiness hook block, so the session asks through [`WorkerHost`]: it sends a prepare or
//!   restore order without waiting and reads the last answer the worker published, which
//!   is tagged with the lease it is about. An answer for another lease is never handed
//!   back; the worker drops its answers when its lifecycle follows a different lease. The
//!   hook runs here, once for each grant (and again after an agent restart that holds no job
//!   of the lease, which prepares it afresh; a lease taken over with a job held runs none).
//!   Because the hook runs on the worker's thread it holds the worker for as long as it
//!   runs, up to its bound (twice `prepare_timeout`): no reply is applied meanwhile, so
//!   starts, stops and acknowledgements wait in the queue, and replies beyond the queue are
//!   dropped and sent again.
//!   Heartbeats go on. The watchdog allows the worker that long for the hook, only while the
//!   hook runs: its limit grows by the bound when the hook is about to start, and when the hook
//!   returns it is the order's plain limit moved later by the time the hook really took
//!   ([`HookWindow`]), so the rest of the order has the plain stall bound counted from its
//!   own start, less nothing the hook used.
//! - **What the worker does is logged by the session thread**: the lifecycle's events
//!   are kept as lines ([`Worker::take_lines`]; at most [`LINES_CAP`] wait, the rest are
//!   counted and dropped) and the loop around the session prints them.
//!
//! A worker that dies (a panic in a runtime) is seen by [`Worker::ended`]; the session
//! then ends the agent, because jobs nobody supervises must not go on being listed. Two
//! signals back the end mark up: a reply the worker's queue no longer has anybody to take
//! ([`Delivery::Gone`]), and a worker that has been inside one order or step for longer than
//! [`stall_bound`] on the lifecycle's clock ([`Worker::stalled`]).
//!
//! # Leaving with jobs held
//!
//! The thread is never joined, so a worker that is stuck cannot keep the process from
//! ending. An agent that ends for a reason other than a stop request must still not leave a
//! container with nobody to enforce its wall limit. After a refusal for good the agent parks
//! the worker ([`Worker::park`]) and leaves the runs to its next process, which the
//! supervisor starts and which adopts them and enforces their limits (see `crate::run`).
//! Only a session with no state root to hand over in, which no next process can take the
//! runs from, stops them, and so does every agent after the worker's end:
//!
//! - After a refusal for good in such a session the worker is alive: [`Worker::wind_down`]
//!   closes it, asks it to stop every run and waits until none is running or the worker has
//!   ended, for at most the stop grace plus [`WIND_DOWN_MARGIN`] (and never past the
//!   [`Rescue`] bound).
//!   What is still running then is stopped by the [`Rescue`] below. The results of the
//!   stopped runs are not sent: the server no longer takes them, and they may be lost.
//! - After the worker's end the worker cannot be asked. [`Worker::rescue`] closes the
//!   worker first (a worker that wakes from a stall must not start the runs still queued),
//!   makes a runtime of its own from the machine, lists the containers by the agent's
//!   label, and stops the ones that are running (at most [`RESCUE_MAX`], each call bounded
//!   by the runner's [`CALL_LIMIT`] and the stop grace, the whole by the [`Rescue`] bound,
//!   [`RESCUE_BOUND`] unless the stop grace is longer, on a thread that is left behind
//!   when the bound passes). A container that cannot be read is still stopped, and each one
//!   that could not be read or stopped is reported as a line. What is left is the
//!   supervisor's: it restarts the agent, whose next process adopts the containers that
//!   still exist and enforces their limits. The supervisor must restart the agent after
//!   every exit, status 0 and 2 included (systemd: `Restart=always`, no
//!   `RestartPreventExitStatus=2`). So the agent's own time to leave is the wind-down wait
//!   plus the rescue bound, minutes and not hours.
//!
//! A start the worker is already inside when it is closed is not undone, nor one the runtime
//! is making off the worker (`crun`'s create pool): its container may be made after the
//! rescue listed, and then it is the next process's to adopt.

use std::cell::Cell;
use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{RecvTimeoutError, SyncSender, sync_channel};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::Duration;

use js_agent_wire::{HeartbeatReply, HeldJob, HeldState, Taint};

use crate::cli_runtime::CALL_LIMIT;
use crate::facts::Platform;

use crate::lifecycle::{Config, Contact, Lifecycle, MountProviders, MountRoots, Status, Wake};
use crate::readiness::{HookWindow, WorkerHook};

mod bell;
mod delivery;
mod drain;
mod limit;
mod nudge;
mod park;
mod quiesce;
mod replies;

use crate::system::{Backend, Machine, RuntimeBuild, SharedClock};
use crate::usage::{Collector, Outbox};
use crate::vm::VmSettings;
pub use delivery::Delivery;
pub use park::Parked;
use quiesce::take_asked;
pub use quiesce::{LeaseAnswers, WorkerHost};
use replies::{describe, stops, without_starts};

/// How many orders wait for the worker. Replies beyond it are dropped, see the module.
pub const QUEUE: usize = 16;

/// How long the worker waits for an order before it steps the lifecycle by itself.
pub const STEP_EVERY: Duration = Duration::from_secs(1);

/// The time a worker may be inside one order or step that must make `calls` calls to the
/// runtime before it counts as stalled: each call may take [`CALL_LIMIT`] and, for a stop,
/// the stop grace on top, and [`STALL_MARGIN`] more is allowed for everything else. A drain
/// that stops many runs at once legitimately takes this long, so the bound grows with the
/// calls and the grace; `calls` is held to between 1 and [`STALL_CALLS_MAX`], or a host with
/// thousands of runs would have no watchdog at all.
pub fn stall_bound(stop_grace: Duration, calls: usize) -> Duration {
    let each = CALL_LIMIT.saturating_add(stop_grace);
    let calls = u32::try_from(calls.clamp(1, STALL_CALLS_MAX)).unwrap_or(u32::MAX);
    each.saturating_mul(calls).saturating_add(STALL_MARGIN)
}

/// The calls a start is counted as: the create, and the two `nft` listings of the `crun`
/// runtime's egress check before it (the other calls of a start are inside the margin, as
/// before).
pub const CALLS_PER_START: usize = 3;

/// The most calls [`stall_bound`] allows time for.
pub const STALL_CALLS_MAX: usize = 64;

/// What is allowed on top of the calls of [`stall_bound`].
pub const STALL_MARGIN: Duration = Duration::from_secs(60);

/// The most log lines kept for the session thread to print.
pub const LINES_CAP: usize = 256;

/// What the worker is made from. Everything in it is handed to the worker thread.
pub struct Plan {
    /// How the lifecycle is set up.
    pub config: Config,
    /// What the jobs run with, checked.
    pub backend: Backend,
    /// The id the agent registered under.
    pub host_id: String,
    /// The mount providers the agent was given (`--mount-provider`); none for an agent
    /// given none.
    pub providers: MountProviders,
    /// The platform the agent runs on.
    pub platform: Platform,
    /// The directories the post-job checks watch.
    pub watch: Vec<PathBuf>,
    /// How long the host settles before the checks and the blindness rule count what they
    /// see against a job (`--settle-ms`).
    pub settle: Duration,
    /// How long the lifecycle waits between the re-checks of a taint that may clear itself
    /// (`--taint-recheck-ms`).
    pub taint_recheck: Duration,
    /// The clock, the runtime and the host view.
    pub machine: Arc<dyn Machine>,
    /// How long the worker waits for an order before it steps by itself.
    pub step_every: Duration,
    /// Where the usage of the leases is published for the session to take. Without it, or
    /// without `--actions-cgroup` in the settings, nothing is sampled.
    pub usage: Option<Arc<Outbox>>,
    /// The bound of the [`Rescue`] in place of [`RESCUE_BOUND`]: for a test.
    pub rescue_bound: Option<Duration>,
    /// The readiness hook the worker runs for a whole-node lease whose host it found quiet;
    /// none when the operator gave no `--readiness-hook`.
    pub readiness: Option<WorkerHook>,
    /// How long the server may be silent before the agent stops starting work
    /// (`--silence-stop`); none for a worker that never does, which the agent never builds.
    pub silence_stop: Option<Duration>,
    /// The VM backend (`--vm-driver`, `--vm-store`); none when it is off.
    pub vm: Option<VmSettings>,
    /// The threads that remove each finished run's directories off the worker
    /// ([`Lifecycle::with_cleanup_threads`]), beside which the post-job checks read the host on
    /// a thread of their own (`Integrity::reading_off`); 0 removes them and reads the host on
    /// the worker, for a test that
    /// looks at a run's cleanup as soon as the worker settled.
    pub cleanup_threads: usize,
}

/// The most containers [`Rescue::stop_all`] stops; the rest are reported as not tried. It
/// is far above what a host runs at once, so every container the agent started is stopped,
/// and it keeps the number of calls bounded.
pub const RESCUE_MAX: usize = 256;

/// How long a [`Rescue`] may take, unless the stop grace is longer (then the grace plus
/// [`WIND_DOWN_MARGIN`]). The stops are made one after the other, so with many containers
/// the bound can pass first; what is left is adopted by the next process, which the
/// supervisor starts.
pub const RESCUE_BOUND: Duration = Duration::from_secs(600);

/// What [`Worker::wind_down`] allows on top of the stop grace for the worker to stop the
/// runs itself.
pub const WIND_DOWN_MARGIN: Duration = Duration::from_secs(60);

/// How the agent stops its containers without the worker: a runtime of its own, made by
/// the machine the worker was made from.
#[derive(Clone)]
pub struct Rescue {
    machine: Arc<dyn Machine>,
    backend: Backend,
    host_id: String,
    platform: Platform,
    stop_grace: Duration,
    max: usize,
    bound: Duration,
    wind: Duration,
    vm: Option<VmSettings>,
}

impl Rescue {
    /// A rescue over `machine` for the agent `host_id`, bounded by [`RESCUE_BOUND`] (or the
    /// stop grace and [`WIND_DOWN_MARGIN`], when that is longer) and stopping at most
    /// [`RESCUE_MAX`] containers. [`Worker::wind_down`] waits for the worker for the stop
    /// grace and [`WIND_DOWN_MARGIN`].
    pub fn new(
        machine: Arc<dyn Machine>,
        backend: Backend,
        host_id: String,
        platform: Platform,
        stop_grace: Duration,
    ) -> Self {
        Self {
            machine,
            backend,
            host_id,
            platform,
            stop_grace,
            max: RESCUE_MAX,
            bound: RESCUE_BOUND.max(stop_grace.saturating_add(WIND_DOWN_MARGIN)),
            wind: stop_grace.saturating_add(WIND_DOWN_MARGIN),
            vm: None,
        }
    }

    /// The same, whose runtime has the VM runtime of `vm` beside it, so the rescue destroys
    /// the VMs it finds as well.
    #[must_use]
    pub fn with_vms(mut self, vm: Option<VmSettings>) -> Self {
        self.vm = vm;
        self
    }

    /// The same, with the number of stops and the time they may take given: for a test.
    #[must_use]
    pub fn limited(mut self, max: usize, bound: Duration) -> Self {
        self.max = max;
        self.bound = bound;
        self
    }

    /// The same, with the time [`Worker::wind_down`] waits for the worker given: for a test.
    #[must_use]
    pub fn winding(mut self, wait: Duration) -> Self {
        self.wind = wait;
        self
    }

    /// Stops every container the agent labelled, on a runtime of its own. One line for each
    /// thing that did not work. Blocks for as long as the runtime does; see [`Rescue::run`].
    fn stop_all(&self) -> Vec<String> {
        let wanted = RuntimeBuild {
            backend: &self.backend,
            host_id: &self.host_id,
            platform: &self.platform,
            stop_grace: self.stop_grace,
        };
        let built = self.machine.runtime(&wanted).and_then(|(runtime, _)| {
            // The rescue ends the runs it finds and starts none, so it opens no host path.
            let roots = MountRoots::default();
            crate::vm::with_vms(&*self.machine, self.vm.as_ref(), &roots, runtime)
        });
        let mut runtime = match built {
            Ok(runtime) => runtime,
            Err(why) => return vec![format!("rescue: no runtime: {why}")],
        };
        // The runs a native runtime cannot list are ended from its journal.
        let reclaimed: Vec<String> = runtime
            .reclaim()
            .into_iter()
            .map(|line| format!("rescue: {line}"))
            .collect();
        let ids = match runtime.list_ids() {
            Ok(ids) => ids,
            Err(why) => {
                let mut lines = reclaimed;
                lines.push(format!("rescue: cannot list the containers: {why}"));
                return lines;
            }
        };
        // Exited containers (the listing holds them too) must not use up the limit. One
        // that cannot be read is still tried: it may be running.
        let mut unread = Vec::new();
        let mut found = Vec::new();
        for id in ids {
            match runtime.poll(&id) {
                Ok(Status::Exited(_)) => {}
                Ok(_) => found.push(id),
                Err(why) => {
                    unread.push(format!(
                        "rescue: cannot read {}: {why}; stopping it anyway",
                        id.0
                    ));
                    found.push(id);
                }
            }
        }
        let stopped = found.iter().take(self.max).filter_map(|id| {
            let done = runtime.stop(id, self.stop_grace);
            done.err()
                .map(|why| format!("rescue: cannot stop {}: {why}", id.0))
        });
        let stopped: Vec<String> = stopped.collect();
        let skipped = found
            .iter()
            .skip(self.max)
            .map(|id| format!("rescue: {} not tried: too many containers", id.0));
        reclaimed
            .into_iter()
            .chain(unread)
            .chain(stopped)
            .chain(skipped)
            .collect()
    }

    /// [`Rescue::stop_all`] on a thread of its own, waited for at most the bound. A thread
    /// that is still inside the runtime then is left behind; the process ends anyway.
    fn run(&self) -> Vec<String> {
        let (done, lines) = sync_channel(1);
        let own = self.clone();
        thread::spawn(move || {
            let _ = done.send(own.stop_all());
        });
        lines.recv_timeout(self.bound).unwrap_or_else(|_| {
            vec!["rescue: did not finish in time; the next process adopts what is left".to_owned()]
        })
    }
}

/// What the next heartbeat carries of the jobs.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Snapshot {
    /// The taint to report, until the server acknowledges it.
    pub taint: Option<Taint>,
    /// The taint to report cleared, until the server acknowledges that.
    pub taint_cleared: Option<Taint>,
    /// Whether the host is tainted, acknowledged or not: until the clear of a taint that
    /// clears itself has been acknowledged it is. `None` only in the default snapshot of a
    /// session with no worker, which says nothing about it.
    pub tainted: Option<bool>,
    /// What changed, in one line, as the check that found the taint said it
    /// ([`Lifecycle::taint_detail`]); none when the host is not tainted, for a taint no check
    /// found and for one read from the marker at start. Kept for the health route: the
    /// heartbeat does not carry it.
    pub taint_detail: Option<String>,
    /// Every job a job start began, with its result until acknowledged.
    pub jobs: Vec<HeldJob>,
    /// The job ids retired on a stop for a job the agent did not hold, until acknowledged.
    pub retired_jobs: Vec<String>,
    /// The ids among `jobs` whose checks found the taint: they leave with it alone.
    pub blocked: Vec<String>,
    /// The mount providers the agent finds down ([`Lifecycle::providers_down`]), by name.
    pub providers_down: Vec<String>,
}

impl Snapshot {
    fn of(life: &Lifecycle) -> Self {
        Self {
            taint: life.pending_taint(),
            taint_cleared: life.pending_taint_clear(),
            tainted: Some(life.is_tainted()),
            taint_detail: life.taint_detail(),
            jobs: life.held_jobs(),
            retired_jobs: life.retired_jobs(),
            blocked: life.blocked(),
            providers_down: life.providers_down(),
        }
    }

    /// Whether a job a job start began is in the running state.
    pub fn running(&self) -> bool {
        self.jobs.iter().any(|job| job.state == HeldState::Running)
    }

    /// Whether the agent holds nothing and owes nothing.
    pub fn is_empty(&self) -> bool {
        self.jobs.is_empty() && self.retired_jobs.is_empty()
    }
}

/// What the session thread asks of the worker.
enum Order {
    /// A heartbeat reply, and when it arrived on the lifecycle's clock.
    Reply {
        reply: Box<HeartbeatReply>,
        received_ms: u64,
        /// Whether the reply speaks for the lease and the acknowledgements: a heartbeat's
        /// does, a dispatch poll's answer (commands only) does not.
        whole: bool,
    },
    /// Look at the flags and step: there is no other work.
    Nudge,
    /// Answer on `0` once every order before this one is done and one step more is.
    Settle(SyncSender<()>),
    /// Stop for good if closed and quiet for a handover, answering on `done`; one that holds a
    /// VM run then stops it when `stop_vms` (module `park`).
    Park {
        done: SyncSender<Parked>,
        stop_vms: bool,
    },
    /// Find out whether the host is quiet for the lease asked about last (the order names
    /// none: see `Shared::asked_prepare`), run the readiness hook if there is one, and
    /// publish the answer.
    Prepare,
    /// Run the clean-up check of the lease asked about last (`Shared::asked_restore`), and
    /// publish the answer.
    Restore,
}

/// The worker's side of the lock: what it published.
#[derive(Default)]
struct Published {
    snapshot: Snapshot,
    answers: LeaseAnswers,
    lines: VecDeque<String>,
    lost: u64,
}

/// Everything both threads see.
#[derive(Default)]
struct Shared {
    published: Mutex<Published>,
    changed: Condvar,
    /// The agent takes no new job: a job start is not acted on.
    closed: AtomicBool,
    /// Stop every run the agent holds, once.
    stop_all: AtomicBool,
    /// A prepare order waits in the queue: set by [`WorkerHost`] when it sends one, cleared
    /// by the worker when it takes the order, so questions never crowd replies out.
    prepare_queued: AtomicBool,
    /// The same for a restore order.
    restore_queued: AtomicBool,
    /// A nudge the lifecycle's [`Wake`](crate::lifecycle::Wake) sent waits in the queue: set
    /// by the ring that sends it, cleared when the worker takes any order (`nudge`).
    nudge_queued: AtomicBool,
    /// The lease the latest prepare question was about. The order carries none, so the one
    /// that waits in the queue is always about the lease asked most recently.
    asked_prepare: Mutex<Option<String>>,
    /// The same for restore.
    asked_restore: Mutex<Option<String>>,
    /// The worker thread has ended: it returned, or it panicked.
    ended: AtomicBool,
    /// How many orders the worker has taken from its queue: each made room (module `delivery`).
    taken: AtomicU64,
    /// When the order or step the worker is inside is due to be done, on the lifecycle's
    /// clock ([`stall_bound`] after it began), plus one; 0 while it waits for an order.
    busy_until: AtomicU64,
    /// Rung when what the worker publishes holds news for the server (module `bell`).
    bell: std::sync::OnceLock<Wake>,
    /// The silence limit of the last welcome, until the worker takes it (module `limit`).
    limit: limit::Told,
}

/// Marks the worker as ended when the thread leaves, however it leaves. It is dropped
/// before the thread's channel is, so a caller that finds its order unanswered because the
/// thread is gone finds the mark set.
struct Ending<'a>(&'a Shared);

impl Drop for Ending<'_> {
    fn drop(&mut self) {
        self.0.ended.store(true, Ordering::SeqCst);
        // Taking the lock between the mark and the wake-up keeps a waiter that has just
        // read the mark as unset from missing the wake-up.
        drop(self.0.lock());
        self.0.changed.notify_all();
    }
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, Published> {
        self.published
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    fn publish(&self, snapshot: Snapshot, answers: &LeaseAnswers, lines: Vec<String>) {
        let mut published = self.lock();
        published.snapshot = snapshot;
        published.answers = answers.clone();
        for line in lines {
            match published.lines.len() < LINES_CAP {
                true => published.lines.push_back(line),
                false => published.lost += 1,
            }
        }
        drop(published);
        self.changed.notify_all();
    }
}

/// A way to talk to the worker that can be copied: for a test to wait for it.
#[derive(Clone)]
pub struct Handle {
    orders: Arc<SyncSender<Order>>,
    shared: Arc<Shared>,
}

impl Handle {
    /// Waits until the worker has done every order sent before this call and one step
    /// more, and published. False when the worker ended first.
    pub fn settle(&self) -> bool {
        let (done, finished) = sync_channel(1);
        // A worker that is gone drops the order, and with it `done`.
        let _ = self.orders.send(Order::Settle(done));
        finished.recv().is_ok()
    }

    /// Waits until `ready` holds of the published snapshot, for at most `guard`: a guard
    /// against a hang, not a time the caller expects. False when the guard ran out.
    pub fn wait_until(&self, ready: &dyn Fn(&Snapshot) -> bool, guard: Duration) -> bool {
        let published = self.shared.lock();
        let waited = self
            .shared
            .changed
            .wait_timeout_while(published, guard, |published| !ready(&published.snapshot))
            .unwrap_or_else(PoisonError::into_inner);
        !waited.1.timed_out()
    }

    /// What the next heartbeat would carry.
    pub fn snapshot(&self) -> Snapshot {
        self.shared.lock().snapshot.clone()
    }

    /// Whether the worker thread has ended.
    pub fn ended(&self) -> bool {
        self.shared.ended.load(Ordering::SeqCst)
    }
}

/// The session thread's end of the worker.
pub struct Worker {
    handle: Handle,
    clock: SharedClock,
    rescue: Rescue,
    /// When the server was last heard, which the lifecycle reads.
    contact: Contact,
    /// When the server last applied a welcome or a heartbeat of this host, which the lifecycle
    /// reads for the job bound.
    applied: Contact,
    /// The silence bound and the stop grace, when the lifecycle watches for a silence (it
    /// then ends the jobs that wait to start, refuses new starts and stops its jobs at the
    /// job bound).
    silence: Option<(Duration, Duration)>,
}

impl Worker {
    /// Starts the worker thread, builds the lifecycle on it from `plan` and adopts the
    /// containers the previous process left. Returns when that is done.
    ///
    /// # Errors
    ///
    /// The runtime or the checks cannot be made, the runtime cannot list its containers
    /// (the agent must not say hello with a held list it does not know), or the thread
    /// died while it built them. The text says why.
    pub fn start(mut plan: Plan) -> Result<Self, String> {
        let (orders, inbox) = sync_channel(QUEUE);
        let orders = Arc::new(orders);
        let (ready, built) = sync_channel(1);
        let shared = Arc::new(Shared::default());
        let wake = nudge::wake(&orders, &shared);
        let clock = plan.machine.clock();
        let hook = plan.readiness.take();
        let (own, step_every, thread_clock) = (shared.clone(), plan.step_every, clock.clone());
        let stop_grace = plan.config.stop_grace;
        let (contact, applied) = (Contact::default(), Contact::default());
        let (bound, thread_contact) = (plan.silence_stop, (contact.clone(), applied.clone()));
        // A Linux host runs a VM for each schedulable whole CPU: the runtime, the worker's and the
        // rescue's, is told the CPUs the host offers.
        let offered = plan.config.capacity.cpu_millis;
        plan.vm = plan.vm.take().map(|vm| vm.sized_for(offered));
        let rescue = Rescue::new(
            plan.machine.clone(),
            plan.backend.clone(),
            plan.host_id.clone(),
            plan.platform.clone(),
            stop_grace,
        )
        .with_vms(plan.vm.clone());
        let rescue = plan
            .rescue_bound
            .into_iter()
            .fold(rescue, |rescue, bound| rescue.limited(RESCUE_MAX, bound));
        // The thread is not joined, so a stuck worker cannot keep the process from ending;
        // the agent stops the containers it still holds itself (see the module) and a
        // container that is still there is adopted by the next process.
        thread::spawn(move || {
            // Made before the end mark, the queue is dropped after it, and the orders it took
            // and has not done after its receiver (module `drain`).
            let mut queue = drain::Queue::new(inbox);
            let _ending = Ending(&own);
            match build(plan, thread_clock.clone(), wake) {
                Err(why) => {
                    let _ = ready.send(Err(why));
                }
                Ok((mut life, usage, lines)) => {
                    if let Some(bound) = bound {
                        life.stop_on_silence(bound, thread_contact.0);
                        life.stop_jobs_on_silence(thread_contact.1);
                    }
                    own.publish(Snapshot::of(&life), &LeaseAnswers::default(), lines);
                    let _ = ready.send(Ok(()));
                    let seams = (step_every, stop_grace);
                    work(life, usage, hook, (&mut queue, &own, &thread_clock), seams);
                }
            }
        });
        let outcome = match built.recv() {
            Ok(outcome) => outcome,
            Err(_) => Err("the job worker stopped while it started".to_owned()),
        };
        outcome.map(|()| Self {
            handle: Handle { orders, shared },
            clock,
            rescue,
            contact,
            applied,
            silence: bound.map(|bound| (bound, stop_grace)),
        })
    }

    /// The lifecycle's clock, which a session that follows a whole-node lease counts its
    /// deadline on.
    pub fn clock(&self) -> SharedClock {
        self.clock.clone()
    }

    /// A copy of the handle, for waiting on the worker.
    pub fn handle(&self) -> Handle {
        self.handle.clone()
    }

    /// What the next heartbeat carries.
    pub fn snapshot(&self) -> Snapshot {
        self.handle.snapshot()
    }

    /// A worker whose thread is gone and left no end mark, which only a fault in the
    /// thread's exit could leave: for the tests of the signals that do not rely on the
    /// mark. Its queue has no reader, so every reply is [`Delivery::Gone`]; it publishes
    /// `snapshot` and no more.
    #[doc(hidden)]
    pub fn orphaned(clock: SharedClock, snapshot: Snapshot, rescue: Rescue) -> Self {
        let (orders, _) = sync_channel(QUEUE);
        let orders = Arc::new(orders);
        let published = Published {
            snapshot,
            ..Published::default()
        };
        let shared = Shared {
            published: Mutex::new(published),
            ..Shared::default()
        };
        Self {
            handle: Handle {
                orders,
                shared: Arc::new(shared),
            },
            clock,
            rescue,
            contact: Contact::default(),
            applied: Contact::default(),
            silence: None,
        }
    }

    /// From now on a `JobStart` is not acted on. Job stops and acknowledgements still are.
    pub fn close(&self) {
        self.handle.shared.closed.store(true, Ordering::SeqCst);
        let _ = self.handle.orders.try_send(Order::Nudge);
    }

    /// Stops every run the agent holds, once. Each result is sent and acknowledged as
    /// for any stop.
    pub fn stop_all(&self) {
        self.handle.shared.stop_all.store(true, Ordering::SeqCst);
        let _ = self.handle.orders.try_send(Order::Nudge);
    }

    /// The end after a refusal for good with no state root to hand over in: closes the
    /// worker, asks it to stop every run and waits until none is running or the worker has
    /// ended, for at most the stop grace and [`WIND_DOWN_MARGIN`] (and the [`Rescue`] bound,
    /// when that is shorter); a worker that ended, or runs that still run then, are stopped
    /// by [`Worker::rescue`]. The lines say what could not be stopped.
    pub fn wind_down(&self) -> Vec<String> {
        self.close();
        self.stop_all();
        let shared = &self.handle.shared;
        let published = shared.lock();
        let waiting = |published: &mut Published| {
            published.snapshot.running() && !shared.ended.load(Ordering::SeqCst)
        };
        let wait = self.rescue.wind.min(self.rescue.bound);
        let _ = shared
            .changed
            .wait_timeout_while(published, wait, waiting)
            .unwrap_or_else(PoisonError::into_inner);
        // A worker that ended may have been inside a start: what it made is not in the
        // snapshot.
        match self.snapshot().running() || self.ended() {
            true => self.rescue(),
            false => Vec::new(),
        }
    }

    /// Closes the worker, so one that wakes from a stall takes no start that still waits in
    /// its queue, and stops every container of the agent without it, see the module. One
    /// line for each container that could not be stopped.
    pub fn rescue(&self) -> Vec<String> {
        self.close();
        self.rescue.run()
    }

    /// The lines the worker wants printed since the last call; a first line says how many
    /// were dropped when more than [`LINES_CAP`] piled up.
    pub fn take_lines(&self) -> Vec<String> {
        let mut published = self.handle.shared.lock();
        let mut lines: Vec<String> = published.lines.drain(..).collect();
        if published.lost > 0 {
            lines.insert(0, format!("{} log line(s) were dropped", published.lost));
            published.lost = 0;
        }
        lines
    }

    /// Whether the worker thread has ended.
    pub fn ended(&self) -> bool {
        self.handle.ended()
    }

    /// Whether the worker has been inside one order or step for longer than its
    /// [`stall_bound`] on the lifecycle's clock. A worker that waits for an order is never
    /// stalled.
    pub fn stalled(&self) -> bool {
        match self.handle.shared.busy_until.load(Ordering::SeqCst) {
            0 => false,
            due => self.clock.now_ms() > due - 1,
        }
    }
}

/// What `build` makes: the lifecycle, the usage collector when there is one, and the lines
/// to print.
type Built = (Lifecycle, Option<Collector>, Vec<String>);

/// The lifecycle, built and with the previous process's containers adopted, the collector of
/// the usage, and the lines to print about them.
fn build(plan: Plan, clock: SharedClock, wake: Wake) -> Result<Built, String> {
    let Plan {
        config,
        backend,
        host_id,
        providers,
        platform,
        watch,
        settle,
        taint_recheck,
        machine,
        usage,
        vm,
        cleanup_threads,
        ..
    } = plan;
    let stop_grace = config.stop_grace;
    let wanted = RuntimeBuild {
        backend: &backend,
        host_id: &host_id,
        platform: &platform,
        stop_grace,
    };
    let (runtime, mut lines) = machine.runtime(&wanted)?;
    let mut runtime = crate::vm::with_vms(&*machine, vm.as_ref(), &config.mounts, runtime)?;
    // What an earlier process left that no list of the runtime's can say (a native run).
    lines.extend(runtime.reclaim());
    // At start only: the rescue at the agent's end builds its runtime by `machine.runtime`
    // alone, so a firewall that has gone never keeps it from stopping the containers.
    runtime.check_egress().map_err(|why| why.to_string())?;
    // The checks read the host off the worker when the cleanup runs off it.
    let reading = (cleanup_threads > 0).then(|| wake.clone());
    let waits = (settle, reading);
    let (checks, actions) = crate::platform::checks(&backend, &machine, watch, waits)?;
    let (life, events) = Lifecycle::adopt(config, runtime, checks, Box::new(clock))
        .map_err(|why| format!("cannot list the containers of an earlier run: {why}"))?;
    let life = life
        .with_blind_wait(settle)
        .with_taint_recheck(taint_recheck)
        .with_wake(wake);
    // After the wake, which the pool rings when a removal answered.
    let mut life = match cleanup_threads {
        0 => life,
        threads => life.with_cleanup_threads(threads),
    };
    lines.extend(describe(&events));
    // The mount providers, once the earlier process's runs are adopted: what it left of
    // theirs is released.
    lines.extend(describe(&providers.attach(&mut life, &*machine, &host_id)?));
    let collector = usage.and_then(|outbox| match actions {
        Ok(sampler) => Some(Collector::with_sampler(
            sampler,
            machine.usage_clock(),
            outbox,
        )),
        Err(why) => {
            lines.push(why.to_owned());
            None
        }
    });
    Ok((life, collector, lines))
}

/// The worker's loop: an order or a step interval, then a step, then a publication.
fn work(
    mut life: Lifecycle,
    mut usage: Option<Collector>,
    hook: Option<WorkerHook>,
    (queue, shared, clock): (&mut drain::Queue, &Shared, &SharedClock),
    (step_every, stop_grace): (Duration, Duration),
) {
    let mut answers = LeaseAnswers::default();
    // A readiness hook that takes its whole time is not a stuck worker: while a hook runs
    // the watchdog's limit is its bound longer, and when the hook returns the order has its
    // plain limit again, moved later by the time the hook really took. (The worker is the
    // only writer of `busy_until` during an order.)
    let (plain, opened) = (Cell::new(0), Cell::new(0));
    let mut told = Snapshot::of(&life);
    let watch = |window: HookWindow| {
        let limit = shared.busy_until.load(Ordering::SeqCst);
        let now = clock.now_ms();
        let moved = window.moves(limit, plain.get(), opened.get(), now);
        shared.busy_until.store(moved, Ordering::SeqCst);
        opened.set(now);
    };
    loop {
        let mut lines = Vec::new();
        let first = match queue.inbox.recv_timeout(step_every) {
            Ok(order) => Some(order),
            Err(RecvTimeoutError::Timeout) => None,
            Err(RecvTimeoutError::Disconnected) => return,
        };
        // Every order waiting behind the first is taken with it, before the one step below
        // (module `drain`).
        queue.take(first, shared);
        // The step below sees all that was done before it: a ring from now on nudges again.
        shared.nudge_queued.store(false, Ordering::SeqCst);
        let asked = queue
            .orders
            .iter()
            .map(drain::calls)
            .fold(0, usize::saturating_add);
        // A job held may cost three calls (a stop, then an inspect, the read of its log and a
        // remove).
        let held = life.held_jobs().len();
        let calls = held.saturating_mul(3).saturating_add(asked);
        let bound = stall_bound(stop_grace, calls);
        let bound = u64::try_from(bound.as_millis()).unwrap_or(u64::MAX);
        let due = clock.now_ms().saturating_add(bound).saturating_add(1);
        shared.busy_until.store(due, Ordering::SeqCst);
        plain.set(due);
        while let Some(order) = queue.orders.pop_front() {
            match order {
                Order::Reply {
                    reply,
                    received_ms,
                    whole,
                } => {
                    let closed = shared.closed.load(Ordering::SeqCst);
                    let (reply, skipped) = match closed {
                        true => without_starts(*reply),
                        false => (*reply, Vec::new()),
                    };
                    lines.extend(skipped);
                    let events = match whole {
                        true => life.apply_at(&reply, received_ms),
                        false => life.apply_commands_at(&reply, received_ms),
                    };
                    lines.extend(describe(&events));
                }
                Order::Settle(done) => queue.settled.push(done),
                Order::Park { done, stop_vms } => {
                    // A park follows a step: a process that adopted runs and is refused at its
                    // first hello parks within the first wait, and its step stops a run past its
                    // wall limit, which then holds the park until it is stopped.
                    lines.extend(describe(&life.step()));
                    // What the orders before it did is published before the look, as it was
                    // when each order had its own step.
                    let said = std::mem::take(&mut lines);
                    shared.publish_news(&mut told, (Snapshot::of(&life), &answers, said));
                    match park::park(&life, shared, &done, queue) {
                        Parked::Parked => return,
                        // The step below stops what this asks to stop.
                        Parked::Holding if stop_vms => {
                            lines.extend(describe(&life.stop_unadopted()));
                        }
                        _ => {}
                    }
                }
                Order::Prepare => {
                    shared.prepare_queued.store(false, Ordering::SeqCst);
                    // A second order whose lease the first took does nothing.
                    let asked = take_asked(&shared.asked_prepare);
                    let mut events = Vec::new();
                    asked.into_iter().for_each(|lease| {
                        answers.prepare(&mut life, hook.as_ref(), lease, &mut events, &watch);
                    });
                    lines.extend(describe(&events));
                }
                Order::Restore => {
                    shared.restore_queued.store(false, Ordering::SeqCst);
                    // A second order whose lease the first took does nothing.
                    let asked = take_asked(&shared.asked_restore);
                    let mut events = Vec::new();
                    asked.into_iter().for_each(|lease| {
                        answers.restore(&mut life, lease, &mut events);
                    });
                    lines.extend(describe(&events));
                }
                Order::Nudge => {}
            }
        }
        if shared.stop_all.swap(false, Ordering::SeqCst) {
            // The agent's own stop, not the server's: each result says so (`host-stop`).
            lines.extend(describe(&life.stop_for_host()));
            lines.extend(describe(&life.apply(&stops(&life))));
        }
        shared.limit.apply(&mut life);
        lines.extend(describe(&life.step()));
        answers.follow(life.exclusive());
        let sampled = usage
            .as_mut()
            .and_then(|collector| collector.step().then_some(collector))
            .map(|collector| {
                let mut said = life.find_cgroups();
                // No run is held, so no lease is sampled: the load carries the node alone.
                said.extend(collector.run(&[]));
                said
            });
        lines.extend(sampled.into_iter().flatten());
        shared.publish_news(&mut told, (Snapshot::of(&life), &answers, lines));
        shared.busy_until.store(0, Ordering::SeqCst);
        queue.settled.drain(..).for_each(|done| {
            let _ = done.send(());
        });
    }
}
