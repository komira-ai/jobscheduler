//! The scheduler core: operation states, leases and fencing, result acceptance,
//! and assignment of actions to workers, as a pure state machine.
//!
//! [`Scheduler`] is a [`js_types::sched::StateMachine`]: the caller feeds it [`Input`]s
//! (submissions, worker reports, committed control-log records, ticks), each carrying
//! the farm time, and carries out the [`js_types::sched::Effect`]s it returns in order:
//! commit a record to the control log, send a `Start` to a worker, answer waiters.
//!
//! What v0 covers (`docs/design/scheduler.md`):
//!
//! - operation states `Queued -> Leased -> Running -> Completed | Failed`;
//! - commit before Start, and one accepted result per operation, fenced by lease id
//!   `(term, seq)` (see [`Scheduler`]);
//! - re-dispatch after the lease grace G and the worker's self-fence T ([`fence`]);
//! - reconciliation of held leases with the running set each worker's heartbeats
//!   send: a lease they leave out is requeued at once if its `Start` went to a session
//!   before the same daemon process registered again, or to the daemon process the
//!   current one was proven to replace (its successor killed its runs before
//!   registering: a farm fault, below), after the handover grace if it went to another
//!   daemon process registered as the worker, else once its `Start` has
//!   been out for G;
//! - placement of a CPU, memory and GPU request onto worker capacity, GPUs whole and
//!   held by one lease each until it ends, on workers whose node report lists a driver
//!   serving the lease kind and satisfies the action's platform (`js-caps` matching),
//!   spread over the workers that have room: to the one with the least booked (or, under
//!   admission by load, charged), as a share of its capacity (the larger of its CPU and
//!   memory shares), then the fewest leases, then the first by name. With load placement
//!   on, the score ranks the workers instead: slack, memory, the pack limit (a worker is
//!   packed by best fit while its bookings with the lease stay within it, and past it the
//!   least full comes first), then best fit within the limit;
//! - admission by measured and predicted load ([`LoadConfig`], [`PlacementLoad`]): an
//!   action is admitted to a worker when what the worker's readings measure, plus the
//!   predicted cost of the leases no reading covers yet, plus the cost of the new lease,
//!   stays within its CPU and its memory, each charged at a cost the lease keeps from its
//!   grant to its result; a worker with no usable reading is charged by predicted cost
//!   alone. A scheduler built with [`Scheduler::new`] places this way, by the defaults of
//!   [`LoadConfig`]: planned to 1.1x of the worker's CPU (`--placement-cpu-slack`) and
//!   1.0x of its memory.
//!   [`PlacementLoad::Off`], set through [`Scheduler::with_load_config`], is the rollback
//!   switch to the booked rule; it is not a supported mode.
//!   The rule, its settings and its counters are described in the `admission` module's
//!   source. A caller that packs CPU curves itself leaves the CPU of an operation on some
//!   workers to itself ([`Scheduler::set_cpu_judged`]): no CPU test of the scheduler is made
//!   there, and its refusals are [`RefusalKind::CpuCurve`]. Likewise it leaves the memory
//!   tests of an action on some workers to itself ([`Scheduler::set_memory_judged`]), and its
//!   refusals are [`RefusalKind::MemoryCurve`];
//! - iOS device leases ([`DEVICE_LEASES_PER_WORKER`]): a request with `ios.device=1`
//!   goes only to a worker whose report lists a device satisfying every device
//!   attribute of the request, books that one device by id until the lease ends, and
//!   its `Start` names it ([`js_types::sched::StartLease::device`]);
//! - whole-machine leases: one goes only to a worker that holds no lease, and books
//!   all of it, so nothing is placed beside it; one that fits nowhere holds a worker
//!   that could run it, in queue (QoS) order, and less urgent work is not placed there
//!   until it has emptied (the worker cheapest to drain: the least tail, the latest end of
//!   its leases, then the fewest leases), save work that ends before the request starts
//!   there ([`Scheduler::with_backfill`]). The worker is picked again every round: with
//!   [`Scheduler::with_whole_node`] a whole-machine mark stays on its worker on a tie of
//!   the tail; without them one such request per pool holds a worker in a round, the
//!   first in queue order. An action asking for a whole worker
//!   ([`Request::whole_worker`]) is placed only on a worker with no lease, books all of
//!   its CPUs, memory, GPUs and VM slots (its `Start` carries them), fits a worker of any
//!   size, and holds a worker while it waits, as a whole-machine lease does without a
//!   whole-node pool (the worker cheapest to drain that could run it, one per pool,
//!   shared with the pool's blocked head; no later request is placed there). Its memory
//!   limit is the worker's, so a kill at its own limit has nowhere to climb and
//!   finishes `OutOfMemory`. An action at the whole memory of a worker (the last step of
//!   the memory ladder) holds
//!   none: it waits until some worker's free memory meets its request, which under
//!   sustained spread load can be long, and nothing reserves a worker for it;
//! - work no live worker can run (none satisfies its platform, or none that does is
//!   large enough) waits with a reason its callers see, and is refused after
//!   [`UNSERVABLE_WAIT`], the refusal committed before its callers are answered;
//! - in-flight dedup by instance and action digest, with waiters attached to one
//!   operation;
//! - QoS levels ordering the queue (no quotas);
//! - node phases ([`NodePhase`]): a worker switching its GUI session for a
//!   whole-machine lease keeps the lease while silent for up to
//!   [`fence::SESSION_SWITCH_GRACE`] and gets its `Start` again when it registers
//!   after the restart; a quarantined worker, like a switching one, is offered no
//!   lease, and work only it could run waits as for a cordon;
//! - cordon and drain ([`Cordon`]): placement skips a cordoned worker, whose leases run
//!   on; a drain waits for them until a deadline, then pauses, and never kills. Work
//!   only cordoned workers could run waits, naming them, and is not refused for it; an
//!   uncordon places queued work at once;
//! - probes ([`Request::pin`]): a request that names one worker runs there and nowhere
//!   else, and is the only new work a worker cordoned without a drain takes; the rule
//!   ([`admit_probe`]) refuses it at once, by name, on an unknown, not serving, open,
//!   draining, mismatched or too small worker, and room and the load predicate apply to
//!   it as to any request;
//! - host end times ([`Event::HostEnd`]): a worker whose host is taken back at a time (a
//!   reserved block, say) takes an operation only if its max wall time ends by then, or it
//!   has none; the wall time is cut to the time left ([`Scheduler::max_wall`]), a hold on
//!   the worker is held no later than the end, and a worker that ends before a request
//!   could run is not held for it;
//! - a finished operation is kept for [`FINISHED_RETENTION`] after its waiters are
//!   answered, then dropped;
//! - memory kills (failure classes, 6.1): an action that passed its own memory limit
//!   runs again one rung up a fixed [`MemoryLadder`] (4, 16, 32 GiB, then a whole host,
//!   the largest node that could run it), and its action key keeps the raised booking
//!   as a floor for later submissions; a kill at that largest node finishes it. A busy node's kill below the action's
//!   own limit runs it again with the same booking, at most [`FARM_RERUNS`] times, and
//!   counts against the node ([`Scheduler::memory_pressure`]). See
//!   [`js_types::sched::MemoryRun`].
//! - farm faults (failure classes, 6.5): a busy node's memory kill, a run the
//!   worker reports lost ([`js_types::sched::Failure::Lost`]), a run the farm could not do
//!   ([`js_types::sched::Failure::Infra`]), a lease of a daemon proven stopped, and a lease
//!   whose `Start` was sent and that was given up for silence or replacement run again
//!   from one budget of [`FARM_RERUNS`] per operation, placement preferring a node none
//!   of those runs ended on; the run past it finishes the operation, its callers told
//!   every farm run ([`js_types::sched::FarmRun`]). A give-up past the budget has its result
//!   proposed through the log. A lease given up as not started (the node heartbeats but
//!   never listed it) spends none of that: it has its own budget of
//!   [`NOT_STARTED_RERUNS`] per operation, placement preferring another node, and the
//!   give-up past it ends the operation with [`js_types::sched::Failure::Infra`], proposed
//!   through the log.
//! - admission of a request to a pool before it is queued ([`admission_ever`]): whether a
//!   capable host (one whose advertised network ceiling covers the job's level and host
//!   ports, [`ceiling`], and whose report placement would match to every capability the
//!   request records, [`map`]) or a machine provider's catalog could ever serve it, else the
//!   refusal `no-capable-host`.
//! - the conversions between the server's hosts and requests and the scheduler's ([`map`]),
//!   which the placer and admission both render hosts and requests with.
//! - the order of a queue of jobs, with backfill ([`walk_in_order`]): the first entry that
//!   waits for a set of hosts holds the one where it is expected to start first (every one it
//!   could use when it can tell no start), and an entry behind it takes any other host it fits
//!   now, and a held host only where the caller says it leaves the start held there whole.
//! - the order of the machine providers of a platform, pass 1 of design 5.6
//!   ([`Scheduler::set_provider_rank`], [`ProviderRank`]): of the workers that could take a
//!   request now, those of the first provider in its platform's order, and the score or the
//!   spread decides among them alone; a whole-machine request's quiet worker is one of the
//!   first provider, and the provider breaks a tie of a new mark's drain cost, before the
//!   name (a standing mark keeps its worker on a tie of the tail). A worker told no provider
//!   ranks after every one that was.
//! - the choice of the machine provider and offer to acquire from when nothing can serve a
//!   job now ([`acquire::pick`], pass 2 of design 5.6): providers in order, the pool's
//!   limits and each provider's share, then price, fewest accelerators, least spare,
//!   purchase order and offer id. Nothing calls it yet.
//! - what a pass records of why a queued job waits ([`queue_status::note`]): the queue code
//!   and event an outcome of pass 1 or pass 2 gives a job.
//! - how each large request's reservation went, when asked
//!   ([`Scheduler::recording_reservations`]): one [`ReservationRecord`] when it leaves the
//!   queue (blocked-at, the start estimated when reserved and the last one, its actual
//!   start, its moves, the backfilled core-seconds) and one [`LeaseRelease`] per lease that
//!   ends (its placement estimate, whether it was backfilled).
//!
//! Not yet: a reservation for
//! a large `action` request (an action asking for most of a worker's cores waits, because spreading leaves no worker with the cores), reclaimed room and preemption, a budget for the
//! leases given up for reconnection, and committing submissions so that a new leader
//! inherits the queue. In v0 the scheduler runs on the leader only.
//!
//! This is a pure crate: no async runtime, network, clock, randomness or hashed
//! collections. The `clippy.toml` lists enforce it.

#![deny(clippy::disallowed_methods, clippy::disallowed_types)]

pub mod acquire;
mod admission;
pub mod admission_ever;
mod backfill;
pub mod ceiling;
mod cordon;
mod devices;
pub mod failover;
pub mod fence;
pub mod harness;
mod headroom;
mod input;
mod load;
pub mod map;
mod probe;
mod provider_rank;
mod queue;
pub mod queue_status;
mod refusal;
pub use load::{
    Charge, Choice, DEFAULT_PACK_LIMIT_PERMILLE, DecidedBy, EVALUATIONS_PER_WORKER, FitShape,
    H_PLUS, HORIZON, HostFacts, LeaseFacts, Load, MAX_BALANCE, MAX_PACK_LIMIT_PERMILLE, Pack,
    PredictedLoad, SLOTS, ScoreConfig, ScoreKey, Scorer, least_loaded,
};
pub use probe::{ProbeHost, ProbeRefusal, admit_probe};
pub use provider_rank::ProviderRank;
pub use queue::{QueueBackfill, Walked, walk_in_order, walk_on};
pub use refusal::{
    CurveTerms, HostRefusal, MAX_KEPT as MAX_KEPT_REFUSALS, Refusal, RefusalKind, Refusals,
};
mod requeue;
mod reservation;
mod scheduler;
mod servable;
mod unservable;

pub use admission::{
    FlagError, HORIZON_MINUTES, LoadConfig, LoadCounters, LoadView, MAX_CPU_SLACK_PERMILLE,
    PlacementLoad, Prediction,
};
pub use backfill::Backfill;
pub use cordon::Cordon;
pub use devices::DEVICE_LEASES_PER_WORKER;
pub use fence::SelfFence;
pub use headroom::{MEMORY_SCHEDULABLE_PERCENT, MemoryPercent, PercentError};
pub use input::{DaemonInstance, Event, Input, Request};
pub use js_types::sched::NodePhase;
pub use requeue::{Gib, Requeue, RequeueReason};
pub use reservation::{LeaseRelease, ReservationEnd, ReservationEvent, ReservationRecord};
pub use scheduler::loss::LOSS_REQUEUES;
pub use scheduler::memory::{
    FARM_RERUNS, Floor, FloorChange, KeyFloor, LadderError, MEMORY_FLOORS, MemoryLadder,
    MemoryState, NOT_STARTED_RERUNS,
};
pub use scheduler::{
    Avoided, Bar, Cancelled, FINISHED_RETENTION, Fate, LeasePhase, LeaseView, MAX_AVOIDED, OpState,
    PLACEMENT_ROUND, QueueGroup, QueueView, Recovered, RecoveredLease, RestoredMark, RestoredWhole,
    Room, Scheduler, Snapshot, UNSERVABLE_WAIT, WaitingGroup, WholeError, WholeMark, WholeReason,
    WholeState, WholeSummary, WholeWait, platform_label,
};
pub use unservable::Unservable;
