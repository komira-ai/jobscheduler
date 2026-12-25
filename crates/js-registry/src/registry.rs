use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex, MutexGuard};

use js_agent_wire::{Heartbeat, HeartbeatReply, Hello, Phase, Taint, Welcome};
use js_caps::{HostContract, RUNTIME, SCRATCH_QUOTA};
use js_provider::HostBook;
use js_types::sched::usage::NodeLoad;
use js_types::{Clock, Timestamp};
use js_types::{CordonHolder, HostId, LeaseId, MemoryHeadroom, ProviderId, Shape};

use crate::config::{ConfigError, PoolConfig, quota_default};
use crate::credential::{Binding, Credential};
use crate::load;
use crate::refusal::{Refusal, ShapeFault};
use crate::session::{OsSessions, SessionDigest, SessionSource, secret_text};

mod admit;
mod adopt;
mod beat;
mod cordon;
mod marks;
mod placer_side;
mod record;
mod rows;
mod taint;
mod view;

use record::Record;

pub use admit::Admission;
pub use adopt::{Adopted, NodeSession};
pub use beat::HeartbeatCheck;
pub use cordon::{Cordoned, NotHeld, OwnHost, Uncordoned};
pub use marks::Busy;

/// Where a host's session stands. A host put back after a restart
/// ([`Registry::restore_tainted`]) is `Awaiting` until it says hello.
pub use js_types::HostState;

/// How a host is set aside: for whole-node use, or to be scaled away. The registry sets
/// only [`HostMark::Draining`] and [`HostMark::Releasing`].
pub use js_types::HostMark;

/// One host as the registry knows it: what an operator would list.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostView {
    /// The host id.
    pub id: HostId,
    /// Whether the host is live, lost, or waiting to say hello again.
    pub state: HostState,
    /// The phase the host last announced.
    pub phase: Phase,
    /// The lease booked first on the host. No lease is booked on a host any more, so this
    /// is always `None`.
    pub lease: Option<LeaseId>,
    /// Every lease booked on the host. Always empty: no lease is booked on a host any
    /// more.
    pub leases: Vec<LeaseId>,
    /// What the host is booked at, with its memory cut to the pool's memory percent: the
    /// CPU, memory, GPUs and disk its `claim` reports (the pool's shape for a host with no
    /// claim), and the pool's capabilities. It is what may be booked on it, also for a pool whose placer keeps
    /// the percent ([`crate::PoolConfig::booking_whole_memory`]).
    pub shape: Shape,
    /// The memory the host reports (the pool's shape's for a host with no claim), the percent of it that may be booked and what that comes to (the
    /// memory of `shape`).
    pub memory: MemoryHeadroom,
    /// The shape the host announced at its last hello, whose capabilities the registry
    /// checked against the pool's; `None` for a host that has not said hello since a
    /// restart. A scaler compares it with the machine it launched.
    pub claim: Option<Shape>,
    /// Whether the host is placed by the capabilities of `claim` the pool's shape does not
    /// name as well ([`crate::PoolConfig::placing_by_hello`]); see
    /// [`HostView::placement_shape`].
    pub by_hello: bool,
    /// The labels the host announced.
    pub labels: BTreeMap<String, String>,
    /// The agent version the host announced, once it has.
    pub agent_version: Option<String>,
    /// The current session epoch; 0 for a host that has not yet said hello.
    pub epoch: u64,
    /// Whether the host has taken a heartbeat since its last hello. It is false only for a
    /// host that said hello and has not beaten since; a new hello sets it false again. A
    /// host with no session (not yet heard from since a restart) reads true: the registry
    /// cannot tell, and a scaler must not read silence there as a failed boot.
    pub heard_since_hello: bool,
    /// Whether the host's last hello or heartbeat listed a run (`held`): a run of the
    /// previous release's lease protocol, which the registry answers with nothing, so the
    /// host is not yet clear of it.
    pub releasing: bool,
    /// The taint the host reported, once it has: it can no longer be trusted clean, so it
    /// takes no new job. It is kept across a restart. It ends by the host's own word
    /// ([`Registry::heartbeat`]: it reports the taint cleared, or says it holds none while
    /// the taint is one the agent made) or by [`Registry::clear_taint`].
    pub taint: Option<Taint>,
    /// How the host is set aside, if it is: to be scaled away ([`HostMark::Draining`],
    /// [`HostMark::Releasing`]). The registry sets no other mark.
    pub mark: Option<HostMark>,
    /// The request a reserved host is set aside for. Always `None`: the registry reserves
    /// no host for a request.
    pub reserved_for: Option<js_types::RequestId>,
    /// When a reservation drains a busy host. Always `None`: the registry reserves no host
    /// for a request.
    pub drain_deadline: Option<Timestamp>,
    /// When the host's cordon lapses, when it is cordoned ([`Registry::cordon`]): it
    /// takes no new job until then.
    pub cordon_until: Option<Timestamp>,
    /// Who holds the host's cordon, when it is cordoned and a holder placed or took the
    /// cordon ([`js_types::cordon`]).
    pub cordon_holder: Option<CordonHolder>,
    /// The latest load the host reported (in the units of [`NodeLoad`]). Only the latest
    /// accepted beat's load is kept: minutes it carries that a consumer has not read before the
    /// next beat are lost to it, and a beat whose reply was lost is sent again, so a consumer
    /// that sums minutes must dedupe them by (lease, minute). Nothing says how much the agent dropped (the wire has no drop counts),
    /// so no minutes does not mean none were dropped. After a lost gap a reviving beat that
    /// repeats the old `seq` leaves the old reading in place; it is stale, not wrong, and carries
    /// its own `mono_usec`. Zero `cpu_throttled_usec` and
    /// `cpu_pressure_some_total_usec` mean not measured. `None` when the
    /// host has not reported one in this session, when its latest heartbeat carried none
    /// (the agent could not measure), and while the host is lost. A new hello clears it.
    pub load: Option<NodeLoad>,
    /// The per-second lists of the same load, for the hosts listing only: empty exactly when
    /// `load` is `None` or the agent sent none.
    pub load_seconds: crate::load::LoadSeconds,
    /// How many times the OOM killer ran for the actions cgroup's own limit, as of the same
    /// reading as `load` (a kill at a lease's own limit is not counted): `None` exactly when
    /// `load` is `None` or the agent sent none.
    pub actions_oom_events: Option<u64>,
    /// The host's swap in use, in bytes, as of the same reading as `load`: `None` exactly when
    /// `load` is `None` or the agent sent none.
    pub host_swap_used_bytes: Option<u64>,
    /// The host's swap size, in bytes, as its last hello reported it, or a heartbeat of that
    /// session since (or the row, for a host adopted from its row); `None` for a host that has not said hello since
    /// a restart and for an agent that reports none. Swap is never room.
    pub swap_bytes: Option<u64>,
    /// The agent process's own resident memory, in bytes, as of the same reading as `load`:
    /// `None` exactly when `load` is `None` or the agent sent none.
    pub agent_rss_bytes: Option<u64>,
    /// When the agent program started, in whole seconds since the Unix epoch, as its last hello
    /// reported it (or the hello its row holds, for a host adopted from its row); `None` for a
    /// host that has not said hello since a restart and for an agent that reports none.
    pub agent_start_secs: Option<u64>,
}

struct State {
    book: HostBook,
    records: BTreeMap<HostId, Record>,
    /// Ids another source of hosts owns; a hello for one is refused.
    reserved: BTreeSet<HostId>,
    /// Hosts that are being given back and are to be marked releasing from their first
    /// hello, whether or not the registry holds them yet ([`Registry::mark_ending`]).
    ending: BTreeSet<HostId>,
}

impl State {
    /// Forgets every host that has been lost for longer than the retention and that `held`
    /// says holds no work, binding included, and answers which. A host `held` says holds work
    /// stays however long it is silent. `timing` is the grace and the retention of the pool
    /// a record is in.
    fn forget_lost(
        &mut self,
        now: Timestamp,
        timing: &dyn Fn(&Record) -> (u64, u64),
        held: &dyn Fn(&HostId) -> bool,
    ) -> Vec<HostId> {
        let lost = self
            .records
            .iter()
            .filter(|(id, record)| {
                let (grace_ms, retention_ms) = timing(record);
                record.out_of_retention(now, grace_ms, retention_ms) && !held(id)
            })
            .map(|(id, _)| id.clone())
            .collect::<Vec<_>>();
        let forgotten = lost.into_iter().filter(|id| self.book.remove_free(id));
        let forgotten: Vec<HostId> = forgotten.collect();
        for id in &forgotten {
            self.records.remove(id);
        }
        forgotten
    }
}

struct Shared {
    /// The first pool: the one [`Registry::pool_id`] and [`Registry::whole_node`] name, and
    /// the one a host put back after a restart is counted in until it says hello.
    first: PoolConfig,
    /// The pools after the first, in the order they were given ([`Registry::with_pools`]).
    more: Vec<PoolConfig>,
    clock: Arc<dyn Clock + Send + Sync>,
    sessions: Box<dyn SessionSource>,
    state: Mutex<State>,
    /// The placer the registry tells of its hosts, given at construction
    /// ([`Registry::new`]).
    placer: Arc<dyn crate::Placer>,
}

/// The hosts of one pool, or of a few, that registered themselves.
///
/// A registry serves one pool ([`Registry::new`]) or several ([`Registry::with_pools`]),
/// each with its own name, shape, execution mode, machine limit and timing. A hello names
/// its pool and is checked against that pool alone; the host stays in it until it is
/// forgotten, and a hello for its id in another pool is refused (`host-listed`). Everything
/// else (the bindings, the views, the marks, the cordons and the taints) is over the hosts
/// of every pool, keyed by host id, so a host id is one host in one pool.
///
/// A handle: clones share one registry. The transport calls [`Registry::hello`] and
/// [`Registry::heartbeat`] from the agent's requests. Every call takes the one
/// internal mutex for the length of the call and returns; none awaits, and no call
/// holds the mutex while calling out. Time comes only from the clock given at
/// construction: a host is *lost* when the clock reads more than the grace period past
/// its last hello or heartbeat, computed when asked, so nothing ticks. A lost host that
/// its placer holds no work on is forgotten, binding included, once it has been lost for
/// the pool's lost-host retention ([`PoolConfig::with_lost_retention`]), also computed when
/// asked: every call forgets such hosts first, so they stop counting toward the pool's
/// limit ([`Registry::check_heartbeat`], which changes nothing, answers as if it had).
/// A host that its placer holds work on ([`crate::Placer::holds_work_on`]) is never
/// forgotten. An awaiting host (put back after a restart, never heard) is counted from the
/// time it was put back: it is forgotten after the grace period and the retention have
/// passed since then, so an agent that never returns does not hold a place until the next
/// restart.
///
/// A call that panics while it holds the mutex leaves the state as the panic left it: a
/// poisoned mutex is recovered, not propagated.
///
/// # Lock order
///
/// The registry's lock is taken before the placer's, never the reverse: the placer never
/// calls the registry.
#[derive(Clone)]
pub struct Registry {
    shared: Arc<Shared>,
}

impl Registry {
    /// An empty registry for the pool `config` describes, reading time from `clock` and
    /// session secrets from the operating system ([`OsSessions`]), telling `placer` of its
    /// hosts.
    ///
    /// The placer is told when a host says hello, when a heartbeat is accepted and when a
    /// host is forgotten, and is asked which hosts it holds work on ([`crate::Placer`]); the
    /// registry keeps every admission decision.
    pub fn new(
        config: PoolConfig,
        clock: impl Clock + Send + Sync + 'static,
        placer: Arc<dyn crate::Placer>,
    ) -> Self {
        Self::with_sessions(config, clock, OsSessions, placer)
    }

    /// As [`Registry::new`], drawing session secrets from `sessions`. A deterministic
    /// source ([`crate::SequentialSessions`]) makes a test repeatable; production uses
    /// [`Registry::new`].
    pub fn with_sessions(
        config: PoolConfig,
        clock: impl Clock + Send + Sync + 'static,
        sessions: impl SessionSource + 'static,
        placer: Arc<dyn crate::Placer>,
    ) -> Self {
        Self::build(
            (config, Vec::new()),
            Arc::new(clock),
            Box::new(sessions),
            placer,
        )
    }

    /// As [`Registry::with_sessions`], serving the pool `first` and the pools `more`
    /// beside it: a hello is admitted into the pool it names. `first` is the pool
    /// [`Registry::pool_id`] and [`Registry::whole_node`] answer for.
    ///
    /// # Errors
    ///
    /// [`ConfigError::PoolNamedTwice`] when two of the pools have one name: a hello could
    /// not say which it joins.
    pub fn with_pools(
        (first, more): (PoolConfig, Vec<PoolConfig>),
        clock: impl Clock + Send + Sync + 'static,
        sessions: impl SessionSource + 'static,
        placer: Arc<dyn crate::Placer>,
    ) -> Result<Self, ConfigError> {
        let mut names = BTreeSet::new();
        for pool in std::iter::once(&first).chain(&more) {
            if !names.insert(pool.name().clone()) {
                return Err(ConfigError::PoolNamedTwice(pool.name().to_string()));
            }
        }
        let (clock, sessions) = (Arc::new(clock), Box::new(sessions));
        Ok(Self::build((first, more), clock, sessions, placer))
    }

    fn build(
        (first, more): (PoolConfig, Vec<PoolConfig>),
        clock: Arc<dyn Clock + Send + Sync>,
        sessions: Box<dyn SessionSource>,
        placer: Arc<dyn crate::Placer>,
    ) -> Self {
        let state = State {
            book: HostBook::new(),
            records: BTreeMap::new(),
            reserved: BTreeSet::new(),
            ending: BTreeSet::new(),
        };
        Self {
            shared: Arc::new(Shared {
                first,
                more,
                clock,
                sessions,
                state: Mutex::new(state),
                placer,
            }),
        }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.lock_at(self.shared.clock.now())
    }

    /// The name of the pool this registry serves (the first, when it serves several): the
    /// provider the bindings of the machines launched for it name.
    pub fn pool_id(&self) -> ProviderId {
        self.shared.first.name().clone()
    }

    /// The whole-node settings of the pool this registry serves (the first, when it serves
    /// several), when it has them: the one source of the prepare timeout and the other
    /// whole-node figures for everything that counts them (the job engine, the scaler).
    pub fn whole_node(&self) -> Option<&crate::WholeNodeConfig> {
        self.shared.first.whole_node()
    }

    /// The shortest heartbeat interval of the pools this registry serves (each welcome names
    /// its own pool's): the longest a server holds a heartbeat's reply open, so that no host's
    /// beats arrive further apart than its own interval.
    pub fn heartbeat_interval(&self) -> std::time::Duration {
        let first = self.shared.first.heartbeat_interval_ms();
        let more = self.shared.more.iter();
        let ms = more.fold(first, |ms, pool| ms.min(pool.heartbeat_interval_ms()));
        std::time::Duration::from_millis(ms)
    }

    /// The pool at `index`: 0 is the first, 1 the first of the others, and so on. An index
    /// past the end is the first pool, which no record holds.
    fn pool_at(&self, index: usize) -> &PoolConfig {
        let more = index.checked_sub(1).and_then(|at| self.shared.more.get(at));
        more.unwrap_or(&self.shared.first)
    }

    /// The pool `record` is in: the one its last hello joined, or the first for a host put
    /// back after a restart that has not said hello since.
    fn pool_of(&self, record: &Record) -> &PoolConfig {
        self.pool_at(record.pool.unwrap_or(0))
    }

    /// The index of the pool named `name`, if the registry serves one of that name.
    fn pool_named(&self, name: &str) -> Option<usize> {
        let pools = std::iter::once(&self.shared.first).chain(&self.shared.more);
        pools
            .enumerate()
            .find(|(_, pool)| pool.name().as_str() == name)
            .map(|(index, _)| index)
    }

    /// Admits a host, or says why not. `credential` is what the transport authenticated
    /// the request with.
    ///
    /// The hello is checked as the wire rules say first ([`Hello::negotiate`] and
    /// [`Hello::validate`], which include the reserved label prefix), then in this
    /// order: the pool is one this registry serves, and every later check is that pool's;
    /// the host id is not reserved to another source ([`Registry::reserve`]) and is not
    /// a host of another of the registry's pools (both `host-listed`); the host id is not bound to another credential, nor
    /// to another instance when its binding names one; the host id is not live; when
    /// the pool declares an execution mode ([`PoolConfig::with_exec`]), the host meets its
    /// contract ([`Refusal::HostContract`] and [`Refusal::ExecutionMismatch`] name the
    /// capability at fault); the shape claimed meets the pool's capabilities and GPU class
    /// (`shape-not-accepted`, `below-floor`; the CPU, memory, disk and GPUs it reports are
    /// not compared with the pool's shape: the host is booked at what it reports, more or less than
    /// the pool's numbers), and a scratch-quota default fits the disk it is booked at; the pool has room for a host it
    /// does not know (its own hosts only; hosts forgotten after the lost-host retention do
    /// not count); a
    /// session secret can be made. A
    /// refused hello creates and changes nothing. An admitted one starts a new session:
    /// the epoch is one more than the host's last, the host is live, and the id is bound
    /// to `credential`, and to `Hello::instance` when the hello names one, if it was not
    /// bound yet. A host that is lost or only awaiting is replaced.
    /// The welcome carries a fresh session secret from the registry's
    /// [`SessionSource`]; the registry keeps only its digest, and every heartbeat of the
    /// session must carry it ([`Registry::heartbeat`]). The secret of the replaced
    /// session stops working.
    ///
    /// The binding is as strong as what the first hello presented. With an instance
    /// identity it names the machine. Without one it holds at the level of the credential
    /// only: whoever holds that credential can say hello for the id once the host is lost.
    /// A host certificate's credential is the host's alone. A binding is not upgraded by a
    /// later hello that names an instance.
    ///
    /// The pool-full check does not stop one credential from filling the pool: retention
    /// bounds only silent squatters. A caller can say hello for `max_machines` made-up ids
    /// and keep them live with the sessions it was issued, or refill the pool every grace
    /// plus retention, and every real new host then gets pool-full. The transport
    /// rate-limits hellos per credential; there is no per-credential cap here. A pool with no
    /// machine cap ([`PoolConfig::uncapped`]) refuses no hello `pool-full`: it admits every
    /// host whose credential passes.
    ///
    /// A pool that names `scratch-quota` also refuses (`shape-not-accepted`) a host whose
    /// quota default does not count (see `quota_default`) or is more than the disk the host
    /// reports. A pool that does
    /// not name `scratch-quota` refuses (also `shape-not-accepted`) a host booked no disk
    /// (the pool books none, or the host reports none) that reports a quota with a default
    /// that counts: the pool would book nothing for jobs the host books at its default.
    ///
    /// The runs a hello lists as held (the previous release's lease protocol) are never
    /// adopted, and no heartbeat reply carries a command for them (a welcome carries no
    /// commands either).
    pub fn hello(&self, hello: &Hello, credential: &Credential) -> Result<Welcome, Refusal> {
        let admission = self.judge_hello(hello, credential, false)?;
        Ok(self.take_hello(admission))
    }

    /// [`Registry::hello`] for a hello authenticated by a host certificate
    /// ([`Credential::of_host_certificate`]): a host id bound to another credential (one
    /// from before host certificates, say) that is not live is bound to `credential` instead, by this hello,
    /// keeping its taint and cordon; its instance becomes the hello's. A live host is
    /// refused [`Refusal::HostLive`] as for any hello, and every other check is as
    /// `hello`'s. The caller keeps its own record of the binding in step (see
    /// [`Registry::bindings`]).
    pub fn hello_as_certified_host(
        &self,
        hello: &Hello,
        credential: &Credential,
    ) -> Result<Welcome, Refusal> {
        let admission = self.judge_hello(hello, credential, true)?;
        Ok(self.take_hello(admission))
    }

    /// Records that a host is alive in its session, with the phase it announces. A host
    /// that was lost is live again.
    ///
    /// `credential` is what the transport authenticated the request with. Refused when the
    /// message breaks the wire rules, when the host has no session (the
    /// registry restarted, or the host only awaits its first hello after one), when the
    /// credential is not the one the host id is bound to (checked before the epoch, which
    /// is a small counter and no proof of a session), when it
    /// names an epoch that is not the current one, or when it does not carry the session
    /// secret ([`Heartbeat::session`]) issued at the host's last hello. The agent answers
    /// the first and the epoch refusal by saying hello again.
    ///
    /// The session secret is what proves the sender is the host that was admitted: the
    /// host id and epoch are guessable, so neither names a session. The registry keeps only the SHA-256
    /// digest of the secret and compares digests in constant time. A refusal for the
    /// session (`session-mismatch`) is the last check and, like every refusal, changes
    /// nothing: the host's last-heard time, phase and epoch stay as they were. A hello
    /// replaces the secret, so the old one stops working at once.
    ///
    /// What this does not cover: the secret travels in the heartbeat, so it protects a
    /// session only as far as the transport does.
    ///
    /// The reply carries no command and no result acknowledgement, whatever held runs and
    /// results the heartbeat lists ([`beat::answer`]); nothing is queued for the host. The
    /// job half of the reply is added by the transport.
    ///
    /// The placer is told the beat ([`crate::Placer::heard`]) and, unless the beat is late
    /// (its sequence number no newer than the newest taken in the session), what each job it
    /// lists as running holds now ([`crate::Placer::jobs_memory`]).
    ///
    /// **Swap facts.** A beat that is not late and carries a swap size or zswap
    /// ([`Heartbeat::swap_bytes`], [`Heartbeat::zswap`]) that changes the host's claim writes
    /// them over it ([`js_agent_wire::swap_claim`]), so the host is listed and placed by them as by
    /// a hello that claimed them, and the placer is told the new shape
    /// ([`crate::Placer::host_reshaped`]) before the beat. A host whose agent set up its swap
    /// after its hello is then placed by that swap without a new hello.
    ///
    /// **Taint.** The first taint report a host sends is kept, and the reply says
    /// `taint_ack` whenever the heartbeat carries one, and `taint_cleared_ack` whenever it
    /// carries a cleared taint (`taint_cleared`). The caller must make the taint (or its clearing) durable
    /// ([`Registry::bindings`]) before it lets the acknowledgement go, since the agent stops
    /// reporting once it has it. A tainted host takes no new job and is never forgotten for
    /// being silent. A taint ends here by the host's own word, in two ways. The host reports
    /// that it cleared the taint held for it: `taint_cleared` equal to the held taint, field
    /// for field, or any `taint_cleared` when the held taint is the one a refused start made
    /// (reason `host-tainted`); a report of a different taint changes nothing otherwise. Or
    /// the host says it holds none (`tainted` is false) while the taint held is one the agent
    /// made (any but a host job's, `host-job`, and a refused whole-host prepare's,
    /// `host-unsafe`, which the server makes and only [`Registry::clear_taint`] ends); a beat
    /// without `tainted` (an agent that predates it) ends nothing this way. A beat that says
    /// the host is tainted (`tainted` is true), reports no clear and finds the host holding
    /// no taint gives it the `host-tainted` mirror, so the registry holds the taint the
    /// agent's marker holds. A beat whose sequence number ([`Heartbeat::seq`]) is not newer
    /// than the newest the registry took in the host's session is late, and its `tainted`
    /// is not acted on: it ends no taint and gives no mirror (its taint report and its
    /// cleared taint count as before). The numbering starts over at every hello, and a beat
    /// without a sequence number is never late. The reply names the taint the host holds
    /// after the beat (`host_taint`), none when it holds none.
    ///
    /// This records the beat: it changes the registry. [`Registry::check_heartbeat`] runs
    /// the same checks and finds the taint the beat would record, changing nothing, so a
    /// caller can make that taint durable first.
    pub fn heartbeat(
        &self,
        heartbeat: &Heartbeat,
        credential: &Credential,
    ) -> Result<HeartbeatReply, Refusal> {
        let host = beat::parse(heartbeat)?;
        let now = self.shared.clock.now();
        let mut guard = self.lock_at(now);
        let State { book, records, .. } = &mut *guard;
        let record = beat::admitted(records.get_mut(&host), heartbeat, credential)?;
        let taint = beat::taint_after(record, heartbeat);
        let down = beat::providers_down_after(record, heartbeat);
        let late = beat::overtaken(record, heartbeat);
        record.heard = Some(now);
        record.phase = heartbeat.phase;
        record.beats = record.beats.saturating_add(1);
        record.last_seq = heartbeat.seq.into_iter().chain(record.last_seq).max();
        if !late {
            let config = self.pool_of(record);
            if let Some(told) = beat::reshape((&host, record, book), heartbeat, config) {
                self.tell_reshaped(&host, &told);
            }
        }
        let reading = record.load.take(heartbeat.load.as_ref());
        self.tell_heard(&host, reading);
        if !late {
            self.tell_jobs_memory(&host, &beat::jobs_memory(heartbeat));
        }
        record.held = heartbeat
            .held
            .iter()
            .map(|run| run.run_id.clone())
            .collect();
        record.taint = taint;
        record.providers_down = down;
        Ok(beat::answer(heartbeat, record.taint.clone()))
    }

    /// Reserves `ids` to another source of hosts: a hello for one is refused as
    /// host-listed, whoever sends it. A host id then belongs to one source only, which
    /// keeps a consumer from being offered two hosts of one name. The reservation is in
    /// memory and adds to what was reserved before; the caller makes it again at every
    /// start, before the registry takes a hello.
    pub fn reserve(&self, ids: impl IntoIterator<Item = HostId>) {
        self.lock().reserved.extend(ids);
    }

    /// The mount providers each host's agent last reported down
    /// ([`Heartbeat::providers_down`]), by host id, for the hosts that hold any: a job that
    /// names one of a host's is not placed on it. A hello ends a host's report.
    pub fn providers_down(&self) -> BTreeMap<HostId, BTreeSet<String>> {
        let now = self.shared.clock.now();
        let state = self.lock_at(now);
        let records = state.records.iter();
        let down = records.filter(|(_, record)| !record.providers_down.is_empty());
        down.map(|(id, record)| (id.clone(), record.providers_down.clone()))
            .collect()
    }

    /// What every known host id is bound to, in id order, with the taint the host
    /// reported when it has and the cordon that has not lapsed when it is cordoned. A
    /// caller that persists bindings writes this, so that a restart can hand the bindings
    /// to [`Registry::restore_tainted`].
    pub fn bindings(&self) -> BTreeMap<HostId, Binding> {
        let now = self.shared.clock.now();
        let state = self.lock_at(now);
        let bound = state.records.iter();
        let bound = bound.filter_map(|(id, record)| {
            let binding = record.binding.clone()?;
            let cordon = record.cordon.filter(|until| *until > now);
            let binding = binding.with_taint(record.taint.clone());
            Some((
                id.clone(),
                binding.with_cordon(cordon.map(|until| until.millis())),
            ))
        });
        bound.collect()
    }

    /// Taints `host` with `taint` unless it is tainted already: the first taint a host has
    /// stands, whichever side set it (a heartbeat's report or this call). From then on the
    /// host's view ([`Registry::hosts`]) and [`Registry::bindings`] carry the taint, and the
    /// host takes no new job. Returns whether this call set the taint: `false`
    /// when the registry does not hold `host` or its taint was set before.
    pub fn taint_host(&self, host: &HostId, taint: Taint) -> bool {
        let mut guard = self.lock_at(self.shared.clock.now());
        let Some(record) = guard.records.get_mut(host) else {
            return false;
        };
        let was = record.taint.is_some();
        record.taint.get_or_insert(taint);
        !was
    }

    /// Puts back a host that reported a taint, or was cordoned, before a restart: an
    /// awaiting host, bound as it was, tainted or cordoned as it was, that counts toward the
    /// pool's limit and is not forgotten for being silent. A host the registry already knows
    /// is left as it is. `binding` is what [`Registry::bindings`] returned for it; one that
    /// carries no taint and no cordon that is still in force is ignored. The host is in no
    /// pool until it says hello (a binding does not name one): it is listed and timed as
    /// the first pool's, which matters little, as an awaiting host takes no job, and its
    /// hello may join any pool its binding's credential is let into.
    pub fn restore_tainted(&self, host: &HostId, binding: Binding) {
        let now = self.shared.clock.now();
        let mut guard = self.lock_at(now);
        let State { book, records, .. } = &mut *guard;
        let cordoned = binding
            .cordon_until_ms()
            .is_some_and(|until| until > now.millis());
        let kept = [binding.taint().is_some(), cordoned]
            .into_iter()
            .any(|kept| kept);
        if !kept || records.contains_key(host) {
            return;
        }
        self.shared.first.list_in(book, host.clone());
        records.insert(host.clone(), Record::awaiting(Some(binding), now));
    }

    /// Every host the registry holds, in id order.
    pub fn hosts(&self) -> Vec<HostView> {
        let now = self.shared.clock.now();
        let state = self.lock_at(now);
        self.host_views(&state, now)
    }
}
