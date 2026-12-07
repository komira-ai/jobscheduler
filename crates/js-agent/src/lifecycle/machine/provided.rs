//! The mount providers of the agent (`docs/design/mount-providers.md`) as the lifecycle keeps
//! them: the client it was given ([`Lifecycle::attach_providers`]), the sources each run
//! holds until the run's scratch is removed, the releases that are owed, and the sweep each
//! provider is asked once when the agent has started.
//!
//! - **A run's sources** are remembered when its start is admitted (`providing`) and taken
//!   off the map at `Stage::Scratch`, once its file system is taken apart, into the
//!   releases that are owed.
//! - **An attempt** is given to each admitted start that names a provider, and named in
//!   every call of its sources: one agent-wide count, each larger than the last, and at a
//!   restart larger than every attempt the records name. The same job given to this agent
//!   again (a retry placed here while the release of its last start is still asked) is
//!   another attempt, so a provider that reads attempts never lets the late release touch
//!   the new start's tree. When that start is admitted the releases still owed for the run
//!   are dropped and reported (`provider-release-failed`): a provider that does not read
//!   attempts would take them for the new start's.
//! - **A release** is asked of the provider until it answers, for a minute after the run
//!   ended, each source paced as a start's calls are (`pace`): after a failure it waits 1 s,
//!   then 2, 4, 8 and 16 s, with one `provider-backoff` line for the run at each such wait.
//!   Then the sources left are named in a `provider-release-failed` finding and left to the
//!   provider's own collection. It never taints the host, and it holds no slot: the run's
//!   cleanup does not wait for it.
//!   Each release names the principal class its source's `Prepare` named (kept with the source
//!   and in its record).
//! - **The calls that failed** are counted for the whole agent: the `Prepare`s a provider did
//!   not serve and the calls sent again after a failure, both named in every
//!   `provider-backoff` line.
//! - **The sweep** (`Sweep(agent, keep)` with the runs the agent holds, each from the attempt
//!   its record names) is asked of each provider when the agent has started, and again every
//!   ten seconds until answered, with one `provider-sweep-failed` finding for each provider
//!   that fails it. A start that names
//!   a provider whose sweep is not answered waits (`providing`): a sweep that came after
//!   its `Prepare` would release the start's source.
//! - **A restart** reads the records of the state root (`provider_record`): a run the agent
//!   adopted keeps its sources, to release them at its own end; so does a run whose lease
//!   the runtime left alone because it cannot read the lease's ledger file
//!   ([`Runtime::unread_leases`]): its job may still run, and nothing here bounds it, so its
//!   sources are kept for as long as this process runs and are never released by it. Every
//!   other run's sources are released now, and its record removed.
//! - **A provider is down** while a mount root it serves beneath is gone
//!   ([`Runtime::gone_roots`], asked at every step): a Mac's trees root that is not mounted
//!   (`--native-trees-root`, which every provider of the Mac serves beneath:
//!   [`Runtime::served_roots`], learnt when the providers are attached). A start that names a
//!   provider down fails at once, `input-unavailable` (`providing`); one that names it after
//!   the root came back is served, with no restart of the agent. The change either way is one
//!   finding (`provider-down`, `provider-serves`), and while a provider stays down one
//!   `provider-still-down` finding every five minutes says how long and what its root last
//!   answered. On the crun runtime a root is gone while it cannot be opened, or a lookup beneath
//!   it was answered `ENOTCONN`, `EIO` or `ESTALE`, until a probe of its path answers (probes
//!   every ten seconds, one not answered not stopping the next: `crun::fs`, item 5), so it comes
//!   back with no job and no restart; a provider serves beneath each root of a directory it
//!   answered, learnt when a start's sources are bound (`providing`). Each heartbeat names the
//!   providers down ([`Lifecycle::providers_down`]), and the server places no job that names
//!   one on this host until a heartbeat no longer does.

use std::collections::{BTreeMap, BTreeSet};

use super::Lifecycle;
use super::job::Stage;
use super::pace::{Gate, Pace, Step};
use super::provider_record::{self, Source};
#[cfg(doc)]
use crate::lifecycle::runtime::Runtime;
use crate::lifecycle::taint::StateRoot;
use crate::lifecycle::{Event, Finding, ProviderAnswer, ProviderCall, Providers, code};

/// How long after a run ended its release is tried at every step, before what is left is
/// reported and left to the provider's own collection.
const RELEASE_GIVE_UP_MS: u64 = 60_000;

/// How long after a failed sweep it is asked again.
const SWEEP_AGAIN_MS: u64 = 10_000;

/// How often a provider that stays down is said to be down still (`provider-still-down`).
const STILL_DOWN_EVERY_MS: u64 = 300_000;

/// A provider down: the root that is gone and why, when it went down and when it was last said
/// to be down.
struct Down {
    why: String,
    since_ms: u64,
    said_ms: u64,
}

/// The providers of an agent that was given none: no provider is there, so no start that
/// names one is admitted and no call is ever made.
struct NoProviders;

impl Providers for NoProviders {
    fn has(&self, _name: &str) -> bool {
        false
    }

    fn names(&self) -> Vec<String> {
        Vec::new()
    }

    fn ask(&mut self, provider: &str, _call: &ProviderCall) -> ProviderAnswer {
        ProviderAnswer::Unavailable(format!("this agent was not given the provider {provider}"))
    }
}

/// The sweep of one provider while it is not answered.
struct Sweep {
    /// The runs whose sources are kept, each from its attempt (0: every attempt).
    keep: Vec<(String, u64)>,
    /// When it is asked again, after a failed answer; 0 until one failed.
    again_ms: u64,
    /// Whether a finding was made of it.
    told: bool,
}

/// A source whose release is owed, with the pace of its tries.
struct Owed {
    source: Source,
    pace: Pace,
}

/// The sources of a run that ended, whose release is owed.
struct Leaving {
    run_id: String,
    /// The run's attempt.
    attempt: u64,
    /// When the run's scratch was removed.
    since_ms: u64,
    /// The sources not yet released.
    left: Vec<Owed>,
}

/// A call to a provider that failed and now waits ([`Attached::backoff`]): which source, which
/// call, what the pace made of it, and the provider's reason.
pub(super) struct Backed {
    /// The source's provider.
    pub(super) provider: String,
    /// The source's place.
    pub(super) index: u32,
    /// The call that failed: `Prepare`, `Mount` or `Release`.
    pub(super) call: &'static str,
    /// The failures in a row and the wait.
    pub(super) step: Step,
    /// What the provider (or the transport) said.
    pub(super) why: String,
}

/// What tells a source apart for the jitter of its pace.
pub(super) fn seed(provider: &str, run_id: &str, index: u32) -> String {
    format!("{provider}/{run_id}#{index}")
}

/// The sources `left` as a finding names them: `tier source 0, tier source 2`.
fn names_of(left: &[Owed]) -> String {
    let names: Vec<String> = left
        .iter()
        .map(|owed| format!("{} source {}", owed.source.provider, owed.source.index))
        .collect();
    names.join(", ")
}

/// The providers the lifecycle was given and what it holds for them.
pub(super) struct Attached {
    providers: Box<dyn Providers>,
    /// How long a start may wait on its providers, from its admission.
    wait_ms: u64,
    /// The sweeps not answered yet, by provider.
    sweeps: BTreeMap<String, Sweep>,
    /// The sources of the runs that have not ended, each with the run's attempt, by run id.
    runs: BTreeMap<String, (u64, Vec<Source>)>,
    /// The attempt the next start that names a provider is given.
    next_attempt: u64,
    /// The releases that are owed.
    leaving: Vec<Leaving>,
    /// The pace of the `Prepare`s of each provider that failed a `Prepare` or a `Mount`, by
    /// name, with its last reason; removed once it has served a run of `Mount`s (`pace`).
    gates: BTreeMap<String, (Gate, String)>,
    /// The `Prepare`s a provider did not serve (unavailable or refused), since the agent
    /// started.
    turned_away: u64,
    /// The calls sent again after a failure of the same source's call, since the agent
    /// started.
    retries: u64,
    /// The mount roots each provider serves beneath, by provider: a root that is gone takes
    /// the providers it serves down ([`Attached::judge_roots`]).
    roots: BTreeMap<String, BTreeSet<String>>,
    /// The providers down, by name, each with the root that is gone and why.
    down: BTreeMap<String, Down>,
}

impl Attached {
    /// An agent given no provider.
    pub(super) fn none() -> Self {
        Self::of(Box::new(NoProviders), 0)
    }

    fn of(providers: Box<dyn Providers>, wait_ms: u64) -> Self {
        Self {
            providers,
            wait_ms,
            sweeps: BTreeMap::new(),
            runs: BTreeMap::new(),
            next_attempt: 1,
            leaving: Vec::new(),
            gates: BTreeMap::new(),
            turned_away: 0,
            retries: 0,
            roots: BTreeMap::new(),
            down: BTreeMap::new(),
        }
    }

    /// Remembers that the provider `provider` serves beneath the mount root `root`.
    pub(super) fn learn(&mut self, provider: &str, root: &str) {
        let roots = self.roots.entry(provider.to_owned()).or_default();
        roots.insert(root.to_owned());
    }

    /// Takes the mount roots that are gone at `now_ms` (`gone`, by name, each with why): each
    /// provider that serves beneath one of them is down, with the first such root and why, and
    /// every other provider serves. A provider that went down gives one `provider-down`
    /// finding, one that stays down one `provider-still-down` finding every
    /// [`STILL_DOWN_EVERY_MS`] (with how long, and the root's latest why), and one that serves
    /// again one `provider-serves` finding.
    pub(super) fn judge_roots(
        &mut self,
        gone: &BTreeMap<String, String>,
        now_ms: u64,
        events: &mut Vec<Event>,
    ) {
        let now_down = self.roots.iter().filter_map(|(provider, roots)| {
            let (root, why) = roots.iter().find_map(|root| gone.get_key_value(root))?;
            Some((provider.clone(), format!("the mount root {root}: {why}")))
        });
        let finding = |code: &'static str, message: String| {
            Event::Finding(Finding {
                run_id: None,
                code,
                message,
            })
        };
        let mut down = BTreeMap::new();
        for (provider, why) in now_down {
            let held = match self.down.remove(&provider) {
                None => {
                    let message = format!(
                        "the provider {provider} is down ({why}): each start that names it \
                         fails input-unavailable until the root serves again"
                    );
                    events.push(finding(code::PROVIDER_DOWN, message));
                    Down {
                        why,
                        since_ms: now_ms,
                        said_ms: now_ms,
                    }
                }
                Some(was) if now_ms.saturating_sub(was.said_ms) >= STILL_DOWN_EVERY_MS => {
                    let secs = now_ms.saturating_sub(was.since_ms) / 1_000;
                    let message = format!(
                        "the provider {provider} is still down after {secs} s ({why}): each start \
                         that names it fails input-unavailable until the root serves again"
                    );
                    events.push(finding(code::PROVIDER_STILL_DOWN, message));
                    Down {
                        why,
                        said_ms: now_ms,
                        ..was
                    }
                }
                Some(was) => Down { why, ..was },
            };
            down.insert(provider, held);
        }
        for provider in self.down.keys() {
            let message = format!("the provider {provider} serves again: its roots are there");
            events.push(finding(code::PROVIDER_SERVES, message));
        }
        self.down = down;
    }

    /// The providers down, by name.
    pub(super) fn down(&self) -> Vec<String> {
        self.down.keys().cloned().collect()
    }

    /// Why the provider `name` is down (the root that is gone and why), or `None` while it
    /// serves.
    pub(super) fn down_reason(&self, name: &str) -> Option<&str> {
        self.down.get(name).map(|down| down.why.as_str())
    }

    /// Whether the agent was given the provider `name`.
    pub(super) fn has(&self, name: &str) -> bool {
        self.providers.has(name)
    }

    /// How long a start may wait on its providers, in milliseconds.
    pub(super) fn wait_ms(&self) -> u64 {
        self.wait_ms
    }

    /// Whether the provider `name` has answered its sweep (so a start may be asked of it).
    pub(super) fn swept(&self, name: &str) -> bool {
        !self.sweeps.contains_key(name)
    }

    /// The reason the provider `name` gave for the last `Prepare` or `Mount` it failed, while
    /// its gate is shut at `now_ms`: a `Prepare` that is not out yet is not sent.
    pub(super) fn gate_shut(&self, name: &str, now_ms: u64) -> Option<&str> {
        self.gates
            .get(name)
            .filter(|(gate, _)| !gate.open(now_ms))
            .map(|(_, why)| why.as_str())
    }

    /// Asks the provider `provider` for the call `call` of a source whose pace is `pace`
    /// (`seed` names the source, [`seed`]), at `now_ms`, and keeps the count: a call sent
    /// after the source's last call failed is a retry; a `Prepare` sent takes the turn of the
    /// provider's gate and, unless it succeeds or is still out, counts as one turned away. A
    /// `Prepare` or a `Mount` answered unavailable shuts the provider's gate (`pace`); a
    /// `Mount` answered with a directory counts as served, and the gate is removed at the end
    /// of a run of them. A `Mount` answered with no directory counts as a failure for the
    /// source's pace, so it is not asked at every step, and leaves the gate as it is. The
    /// step is the pace's, when the answer was a failure.
    pub(super) fn paced(
        &mut self,
        (provider, call): (&str, &ProviderCall),
        pace: &mut Pace,
        now_ms: u64,
        seed: &str,
    ) -> (ProviderAnswer, Option<Step>) {
        let prepare = matches!(call, ProviderCall::Prepare { .. });
        if pace.idle() {
            if pace.retrying() {
                self.retries = self.retries.saturating_add(1);
            }
            if prepare && let Some((gate, _)) = self.gates.get_mut(provider) {
                gate.sent(now_ms, provider);
            }
        }
        pace.asked(now_ms);
        let sent_ms = pace.sent_at().unwrap_or(now_ms);
        let answer = self.providers.ask(provider, call);
        match (call, &answer) {
            (
                ProviderCall::Prepare { .. } | ProviderCall::Mount { .. },
                ProviderAnswer::Unavailable(said),
            ) => {
                let (gate, why) = self.gates.entry(provider.to_owned()).or_default();
                gate.failed(sent_ms, provider);
                said.clone_into(why);
            }
            (ProviderCall::Mount { .. }, ProviderAnswer::Done(Some(_))) => self.served(provider),
            _ => {}
        }
        if prepare && !matches!(answer, ProviderAnswer::Done(_) | ProviderAnswer::Pending) {
            self.turned_away = self.turned_away.saturating_add(1);
        }
        let empty = ProviderAnswer::Unavailable("the provider answered no directory".to_owned());
        let paced = match (call, &answer) {
            (ProviderCall::Mount { .. }, ProviderAnswer::Done(None)) => &empty,
            _ => &answer,
        };
        let step = pace.answered(paced, now_ms, seed);
        (answer, step)
    }

    /// The provider `provider` answered a `Mount` with a directory: its gate, if it has one,
    /// counts one more served, and is removed at the end of a run of them.
    fn served(&mut self, provider: &str) {
        let removed = self
            .gates
            .get_mut(provider)
            .is_some_and(|(gate, _)| gate.served());
        if removed {
            self.gates.remove(provider);
        }
    }

    /// The one `provider-backoff` line of the run `run_id` for the calls of it that failed in
    /// one step and now wait (`backed`, at least one): the first, how many more wait with it,
    /// and the agent's counts.
    pub(super) fn backoff(&self, run_id: &str, backed: &[Backed]) -> Option<Event> {
        let first = backed.first()?;
        let more = match backed.len() - 1 {
            0 => String::new(),
            1 => "; 1 more source waits too".to_owned(),
            n => format!("; {n} more sources wait too"),
        };
        let message = format!(
            "the provider {} did not serve the {} of source {} ({} in a row): {}; asked again in \
             {} ms{more}; this agent: {} Prepares not served, {} calls sent again",
            first.provider,
            first.call,
            first.index,
            first.step.failures,
            first.why,
            first.step.wait_ms,
            self.turned_away,
            self.retries,
        );
        Some(Event::Finding(Finding {
            run_id: Some(run_id.to_owned()),
            code: code::PROVIDER_BACKOFF,
            message,
        }))
    }

    /// Remembers `sources` as the ones the attempt `attempt` of the run `run_id` holds.
    fn keep(&mut self, (run_id, attempt): (&str, u64), sources: Vec<Source>) {
        self.runs.insert(run_id.to_owned(), (attempt, sources));
    }

    /// A start of the run `run_id` that names `sources` is admitted at `now_ms`: gives it the
    /// next attempt and remembers its sources. Releases still owed for the run, of an earlier
    /// attempt, are dropped, each run's with one `provider-release-failed` finding: a provider
    /// that does not read attempts takes the new start's sources for the same, and a late
    /// release would take its tree. Their record is the new start's now.
    pub(super) fn begin(
        &mut self,
        run_id: &str,
        sources: Vec<Source>,
        now_ms: u64,
        events: &mut Vec<Event>,
    ) -> u64 {
        let attempt = self.next_attempt;
        self.next_attempt = attempt.saturating_add(1);
        let (dropped, kept) = std::mem::take(&mut self.leaving)
            .into_iter()
            .partition(|leave| leave.run_id == run_id);
        self.leaving = kept;
        for leave in dropped {
            let since = now_ms.saturating_sub(leave.since_ms) / 1000;
            events.push(Event::Finding(Finding {
                run_id: Some(run_id.to_owned()),
                code: code::PROVIDER_RELEASE_FAILED,
                message: format!(
                    "attempt {} of the run ended {since} s ago and is not released: {}; no \
                     longer asked, as attempt {attempt} of the run is prepared now, and left to \
                     the providers' own collection",
                    leave.attempt,
                    names_of(&leave.left)
                ),
            }));
        }
        self.keep((run_id, attempt), sources);
        attempt
    }

    /// The run `run_id` has ended and its file system is taken apart: its sources, when it
    /// holds any, are to be released. A run is taken once, so a cleanup that goes through
    /// the same step again owes nothing twice.
    pub(super) fn leave(&mut self, run_id: &str, now_ms: u64) {
        if let Some((attempt, left)) = self.runs.remove(run_id) {
            let left = left
                .into_iter()
                .map(|source| Owed {
                    source,
                    pace: Pace::default(),
                })
                .collect();
            self.leaving.push(Leaving {
                run_id: run_id.to_owned(),
                attempt,
                since_ms: now_ms,
                left,
            });
        }
    }

    /// Asks again for every release that is owed and whose pace allows it. A run whose
    /// sources are all released has its record removed; one that is not, a minute after it
    /// ended, is reported with the sources left, its record removed, and dropped. A run with
    /// a release that failed in this step has one `provider-backoff` line.
    fn release(&mut self, state: &StateRoot, now_ms: u64, events: &mut Vec<Event>) {
        let mut leaving = std::mem::take(&mut self.leaving);
        leaving.retain_mut(|leave| {
            let run_id = leave.run_id.clone();
            let attempt = leave.attempt;
            let mut backed = Vec::new();
            leave.left.retain_mut(|owed| {
                if !owed.pace.due(now_ms) {
                    return true;
                }
                let index = owed.source.index;
                let call = ProviderCall::Release {
                    run_id: run_id.clone(),
                    attempt,
                    index,
                    principal: owed.source.principal,
                };
                let provider = owed.source.provider.as_str();
                let seed = seed(provider, &run_id, index);
                let (answer, step) = self.paced((provider, &call), &mut owed.pace, now_ms, &seed);
                if let (
                    Some(step),
                    ProviderAnswer::Refused(why)
                    | ProviderAnswer::Failed(why)
                    | ProviderAnswer::Unavailable(why),
                ) = (step, &answer)
                {
                    backed.push(Backed {
                        provider: provider.to_owned(),
                        index,
                        call: "Release",
                        step,
                        why: why.clone(),
                    });
                }
                !matches!(answer, ProviderAnswer::Done(_))
            });
            events.extend(self.backoff(&run_id, &backed));
            let late = now_ms.saturating_sub(leave.since_ms) >= RELEASE_GIVE_UP_MS;
            match (leave.left.is_empty(), late) {
                (true, _) => {
                    provider_record::remove(state, &run_id);
                    false
                }
                (false, true) => {
                    events.push(Event::Finding(Finding {
                        run_id: Some(run_id.clone()),
                        code: code::PROVIDER_RELEASE_FAILED,
                        message: format!(
                            "not released within a minute: {}; left to the providers' own \
                             collection",
                            names_of(&leave.left)
                        ),
                    }));
                    provider_record::remove(state, &run_id);
                    false
                }
                (false, false) => true,
            }
        });
        self.leaving = leaving;
    }

    /// Asks every sweep that is not answered and is due; one that failed is asked again
    /// ten seconds later, and reported the first time.
    fn sweep(&mut self, now_ms: u64, events: &mut Vec<Event>) {
        let Self {
            providers, sweeps, ..
        } = self;
        sweeps.retain(|name, sweep| {
            if now_ms < sweep.again_ms {
                return true;
            }
            let call = ProviderCall::Sweep {
                keep: sweep.keep.clone(),
            };
            match providers.ask(name, &call) {
                ProviderAnswer::Done(_) => false,
                ProviderAnswer::Pending => true,
                ProviderAnswer::Refused(why)
                | ProviderAnswer::Failed(why)
                | ProviderAnswer::Unavailable(why) => {
                    sweep.again_ms = now_ms.saturating_add(SWEEP_AGAIN_MS);
                    if !sweep.told {
                        sweep.told = true;
                        events.push(Event::Finding(Finding {
                            run_id: None,
                            code: code::PROVIDER_SWEEP_FAILED,
                            message: format!(
                                "the provider {name} has not answered the sweep at start: {why}; \
                                 asked again every ten seconds, and a start that names it waits"
                            ),
                        }));
                    }
                    true
                }
            }
        });
    }
}

impl Lifecycle {
    /// Gives the lifecycle the mount providers the agent was given (`--mount-provider`), once
    /// it has adopted what an earlier process left, and asks each provider for its sweep:
    /// every source of an earlier process that is not a run this lifecycle holds is released.
    /// `wait_ms` is how long a start may wait on its providers, from its admission.
    ///
    /// The runs held are the adopted jobs and the containers that could not be removed: they
    /// keep their sources, which are released when their scratch is removed. So are the runs
    /// whose lease the runtime left alone, its ledger file unreadable
    /// ([`Runtime::unread_leases`]): their sources are kept and never released by this
    /// process, as their jobs may still run. The record of every other run in the state root
    /// is read and its sources are released now (a record that names a provider this agent
    /// was not given is reported and its source left; one that cannot be read is removed and
    /// reported). The sweep keeps each held run from the attempt its record names. The first
    /// attempt given after this is larger than every attempt a record names. The sweeps are
    /// asked at once and again at every step until answered; a start that names a provider
    /// waits for its sweep.
    ///
    /// Without this a start that names a provider is refused (`input-not-allowed`): the
    /// agent was not given one.
    pub fn attach_providers(
        &mut self,
        mut providers: Box<dyn Providers>,
        wait_ms: u64,
    ) -> Vec<Event> {
        providers.set_wake(self.wake.clone());
        let mut events = Vec::new();
        let now = self.clock.now_ms();
        let stuck = self.stuck.iter().filter_map(|held| held.run_id.clone());
        let jobs = self.jobs.iter().filter(|job| job.stage != Stage::Freed);
        let unread = self
            .runtime
            .unread_leases()
            .into_iter()
            .map(|lease| lease.run_id);
        let kept: BTreeSet<String> = jobs
            .map(|job| job.run_id.clone())
            .chain(stuck)
            .chain(unread)
            .collect();
        let mut attached = Attached::of(providers, wait_ms);
        let mut attempts = BTreeMap::new();
        for record in provider_record::load(&self.config.state, &mut events) {
            let provider_record::Recorded {
                run_id,
                attempt,
                sources,
            } = record;
            attached.next_attempt = attached.next_attempt.max(attempt.saturating_add(1));
            attempts.insert(run_id.clone(), attempt);
            let (known, unknown): (Vec<Source>, Vec<Source>) = sources
                .into_iter()
                .partition(|source| attached.has(&source.provider));
            if !unknown.is_empty() {
                let names: Vec<&str> = unknown.iter().map(|s| s.provider.as_str()).collect();
                events.push(Event::Finding(Finding {
                    run_id: None,
                    code: code::PROVIDER_RECORD_FAILED,
                    message: format!(
                        "the provider record of run {run_id} names {}, which this agent was not \
                         given: those sources are left to the provider's own collection",
                        names.join(", ")
                    ),
                }));
            }
            attached.keep((run_id.as_str(), attempt), known);
            if !kept.contains(&run_id) {
                attached.leave(&run_id, now);
            }
        }
        let keep: Vec<(String, u64)> = kept
            .into_iter()
            .map(|run_id| {
                let attempt = attempts.get(&run_id).copied().unwrap_or(0);
                (run_id, attempt)
            })
            .collect();
        let served = self.runtime.served_roots();
        for name in attached.providers.names() {
            for root in &served {
                attached.learn(&name, root);
            }
            let sweep = Sweep {
                keep: keep.clone(),
                again_ms: 0,
                told: false,
            };
            attached.sweeps.insert(name, sweep);
        }
        self.providers = attached;
        self.retry_providers(&mut events);
        events
    }

    /// At every step: asks again for the sweeps that are not answered and the releases that
    /// are owed, and takes the mount roots the runtime finds gone ([`Runtime::gone_roots`])
    /// into the providers down ([`Attached::judge_roots`]).
    pub(super) fn retry_providers(&mut self, events: &mut Vec<Event>) {
        let now = self.clock.now_ms();
        self.providers.sweep(now, events);
        self.providers.release(&self.config.state, now, events);
        let gone = self.runtime.gone_roots(now);
        self.providers.judge_roots(&gone, now, events);
    }

    /// The mount providers this agent finds down, by name: each serves beneath a mount root
    /// the runtime finds gone ([`Runtime::gone_roots`]) at the last step. Empty while every
    /// provider serves.
    pub fn providers_down(&self) -> Vec<String> {
        self.providers.down()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Asserts that the providers of an agent given none have no provider by any name, name
    /// none, and answer a call `unavailable` naming the provider. Catches a stand-in that
    /// admits a provider the agent was never given.
    #[test]
    fn an_agent_given_no_provider_has_none() {
        let mut none = Attached::none();
        assert!(!none.has("tierstore"));
        assert!(none.providers.names().is_empty());
        assert_eq!(
            none.providers
                .ask("tierstore", &ProviderCall::Sweep { keep: Vec::new() }),
            ProviderAnswer::Unavailable(
                "this agent was not given the provider tierstore".to_owned()
            )
        );
    }

    /// The finding, naming no run, of `code` and `message`.
    fn said(code: &'static str, message: &str) -> Event {
        Event::Finding(Finding {
            run_id: None,
            code,
            message: message.to_owned(),
        })
    }

    /// Asserts that a provider whose root goes and comes back is said down once and serving
    /// once, each by exact equality, and nothing while it stays as it is; and that a root it
    /// does not serve beneath takes it down not at all. Catches a provider kept down once its
    /// root is back, and a line repeated at each judgement.
    #[test]
    fn a_provider_whose_root_comes_back_is_said_to_serve_again_once() {
        let mut attached = Attached::none();
        attached.learn("tier", "ro");
        let gone = BTreeMap::from([("ro".to_owned(), "not mounted".to_owned())]);
        let mut events = Vec::new();
        attached.judge_roots(&gone, 0, &mut events);
        attached.judge_roots(&gone, 1, &mut events);
        let down = "the provider tier is down (the mount root ro: not mounted): each start that \
                    names it fails input-unavailable until the root serves again";
        assert_eq!(events, [said(code::PROVIDER_DOWN, down)]);
        assert_eq!(attached.down(), ["tier"]);
        assert_eq!(
            attached.down_reason("tier"),
            Some("the mount root ro: not mounted")
        );

        let mut events = Vec::new();
        let other = BTreeMap::from([("data".to_owned(), "not mounted".to_owned())]);
        attached.judge_roots(&other, 2, &mut events);
        attached.judge_roots(&BTreeMap::new(), 3, &mut events);
        let serves = "the provider tier serves again: its roots are there";
        assert_eq!(events, [said(code::PROVIDER_SERVES, serves)]);
        assert!(attached.down().is_empty());
        assert_eq!(attached.down_reason("tier"), None);
    }
}
