//! A burst of starts on one mount provider that cannot serve them all (`pace`, the
//! provider's gate), on the test's clock: twenty starts on a provider that holds two
//! placements at once, as the black-box test J5 runs the released agent beside one. The
//! provider here is a model of tierstore's answers ([`Store`]), not a script: a `Prepare` is
//! taken (or, with the limit met at `Prepare`, refused at the limit), a `Mount` places the
//! tree or is refused "too many placements", a stalled store holds a `Mount` for 25 s and
//! then answers "the tree is not ready", and a `Release` frees the placement. The steps come
//! every 100 ms, ten times as often as an idle worker's; each job runs 1 s once started.
//!
//! The calls are counted by when they reached the provider, in the busiest 30 s.

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};
use std::rc::Rc;

use js_agent::lifecycle::{Clock, ProviderAnswer, ProviderCall, Providers};
use js_agent_wire::{HeldState, Outcome};

use super::Harness;
use super::fake::ManualClock;
use super::fake_providers::{bare, tree, with_layer};
use super::per_job::job_start;

/// The starts of a burst.
const BURST: usize = 20;

/// The placements the provider holds at once.
const LIMIT: usize = 2;

/// How long a stalled store holds a `Mount` before it answers "the tree is not ready".
const HOLD_MS: u64 = 25_000;

/// How long the store stalls at the start of a burst.
const STALL_MS: u64 = 30_000;

/// The window the calls are counted in.
const WINDOW_MS: u64 = 30_000;

/// The most calls of one kind in a [`WINDOW_MS`] of a burst: one for each start, and half as
/// many again for the starts the limit turns away.
const MOST_IN_WINDOW: usize = BURST + BURST / 2;

/// How long a job runs once it has started.
const RUN_MS: u64 = 1_000;

/// The step period, in milliseconds.
const TICK_MS: u64 = 100;

/// How long a start may wait on its provider: the agent's default `--mount-provider-wait`.
const PROVIDER_WAIT_MS: u64 = 120_000;

/// Where the provider's limit is met.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RefuseAt {
    /// At `Mount`, as tierstore refuses: every `Prepare` is taken.
    Mount,
    /// At the `Prepare` of a new source, which places its tree.
    Prepare,
}

/// A source: its run and its place.
type Source = (String, u32);

/// The provider `tier` as tierstore answers, on the test's clock.
struct Store {
    clock: ManualClock,
    refuse_at: RefuseAt,
    limit: usize,
    /// The store answers no `Mount` that would place a tree until then.
    stall_until_ms: u64,
    /// A source whose tree alone is not ready until the moment given.
    slow: Option<(Source, u64)>,
    /// The root the trees are placed under.
    root: String,
    prepared: BTreeSet<Source>,
    placed: BTreeSet<Source>,
    /// The `Mount`s held, with when each came.
    held: BTreeMap<Source, u64>,
    /// Every call that reached the provider: when, and its kind.
    calls: Vec<(u64, &'static str)>,
}

/// The [`Store`], shared between the test and the lifecycle.
#[derive(Clone)]
struct Limited(Rc<RefCell<Store>>);

/// The refusal at the limit, as tierstore gives it.
fn too_many() -> ProviderAnswer {
    let why = format!("the tree was not made: too many placements: {LIMIT} are alive");
    ProviderAnswer::Unavailable(why)
}

impl Store {
    /// The directory of the tree of `source`.
    fn path(&self, (run_id, index): &Source) -> String {
        format!("{}/{run_id}-{index}", self.root)
    }

    /// Whether the store holds a `Mount` of `source` that would place its tree at `now_ms`.
    fn stalled(&self, source: &Source, now_ms: u64) -> bool {
        let slow = self
            .slow
            .as_ref()
            .is_some_and(|(slow, until)| slow == source && now_ms < *until);
        now_ms < self.stall_until_ms || slow
    }

    /// The answer to a `Mount` of `source` that came at `since_ms`, at `now_ms`.
    fn mount(&mut self, source: &Source, since_ms: u64, now_ms: u64) -> ProviderAnswer {
        if !self.prepared.contains(source) {
            return ProviderAnswer::Unavailable("the source is not prepared here".to_owned());
        }
        if self.placed.contains(source) {
            return ProviderAnswer::Done(Some(self.path(source)));
        }
        if self.stalled(source, now_ms) {
            return match now_ms < since_ms + HOLD_MS {
                true => ProviderAnswer::Pending,
                false => ProviderAnswer::Unavailable("the tree is not ready".to_owned()),
            };
        }
        if self.placed.len() >= self.limit {
            return too_many();
        }
        self.placed.insert(source.clone());
        ProviderAnswer::Done(Some(self.path(source)))
    }

    fn answer(&mut self, call: &ProviderCall) -> ProviderAnswer {
        let now = self.clock.now_ms();
        match call {
            ProviderCall::Sweep { .. } => ProviderAnswer::Done(None),
            ProviderCall::Prepare { run_id, index, .. } => {
                self.calls.push((now, "Prepare"));
                let source = (run_id.clone(), *index);
                let new = !self.prepared.contains(&source);
                if self.refuse_at == RefuseAt::Prepare && new {
                    if self.placed.len() >= self.limit {
                        return too_many();
                    }
                    self.placed.insert(source.clone());
                }
                self.prepared.insert(source);
                ProviderAnswer::Done(None)
            }
            ProviderCall::Mount { run_id, index, .. } => {
                let source = (run_id.clone(), *index);
                let since = match self.held.get(&source) {
                    Some(since) => *since,
                    None => {
                        self.calls.push((now, "Mount"));
                        now
                    }
                };
                let answer = self.mount(&source, since, now);
                if answer == ProviderAnswer::Pending {
                    self.held.insert(source, since);
                } else {
                    self.held.remove(&source);
                }
                answer
            }
            ProviderCall::Release { run_id, index, .. } => {
                self.calls.push((now, "Release"));
                let source = (run_id.clone(), *index);
                self.prepared.remove(&source);
                self.placed.remove(&source);
                ProviderAnswer::Done(None)
            }
        }
    }
}

impl Providers for Limited {
    fn has(&self, name: &str) -> bool {
        name == "tier"
    }

    fn names(&self) -> Vec<String> {
        vec!["tier".to_owned()]
    }

    fn ask(&mut self, _provider: &str, call: &ProviderCall) -> ProviderAnswer {
        self.0.borrow_mut().answer(call)
    }
}

/// A harness given the provider `tier` as a [`Store`] that meets `limit` at `refuse_at` and
/// stalls until `stall_until_ms`.
fn rig(
    name: &str,
    (refuse_at, limit): (RefuseAt, usize),
    stall_until_ms: u64,
) -> (Harness, Limited) {
    let mut h = bare(name);
    let store = Store {
        clock: h.clock.clone(),
        refuse_at,
        limit,
        stall_until_ms,
        slow: None,
        root: tree(&h, "ro", "trees"),
        prepared: BTreeSet::new(),
        placed: BTreeSet::new(),
        held: BTreeMap::new(),
        calls: Vec::new(),
    };
    let store = Limited(Rc::new(RefCell::new(store)));
    h.life
        .attach_providers(Box::new(store.clone()), PROVIDER_WAIT_MS);
    (h, store)
}

/// The jobs `j<first>` to `j<first + count - 1>`.
fn jobs(first: usize, count: usize) -> Vec<String> {
    (first..first + count).map(|n| format!("j{n:02}")).collect()
}

/// Steps `h` every [`TICK_MS`] for `ms` milliseconds; a job that runs ends [`RUN_MS`] after it
/// was first seen running (`began`, kept across calls).
fn run_for(h: &mut Harness, ms: u64, began: &mut BTreeMap<String, u64>) {
    for _ in 0..ms / TICK_MS {
        h.clock.advance(TICK_MS);
        h.life.step();
        let now = h.clock.now_ms();
        for job in h.life.held_jobs() {
            if job.state == HeldState::Running && !began.contains_key(&job.job_id) {
                began.insert(job.job_id.clone(), now);
                continue;
            }
            let ends = began.get(&job.job_id).is_some_and(|at| now == at + RUN_MS);
            if ends {
                h.fake.exit(&job.job_id, 0);
            }
        }
    }
}

/// The most calls of `kind` that came within any [`WINDOW_MS`], and when the first of them
/// came.
fn busiest(calls: &[(u64, &'static str)], kind: &str) -> (usize, u64) {
    let times: Vec<u64> = calls
        .iter()
        .filter(|(_, called)| *called == kind)
        .map(|(at, _)| *at)
        .collect();
    let mut most = (0, 0);
    for (first, from) in times.iter().enumerate() {
        let count = times[first..]
            .iter()
            .take_while(|at| **at < from + WINDOW_MS)
            .count();
        if count > most.0 {
            most = (count, *from);
        }
    }
    most
}

/// The calls of `kind`, each as `<second>:<count>`, for a failure's message.
fn per_second(calls: &[(u64, &'static str)], kind: &str) -> String {
    let mut seconds: BTreeMap<u64, usize> = BTreeMap::new();
    for (at, _) in calls.iter().filter(|(_, called)| *called == kind) {
        *seconds.entry(at / 1000).or_default() += 1;
    }
    let counted: Vec<String> = seconds.iter().map(|(s, n)| format!("{s}:{n}")).collect();
    counted.join(" ")
}

/// Runs a burst of [`BURST`] starts admitted at once on a provider that meets [`LIMIT`] at
/// `refuse_at` and stalls until `stall_until_ms`, until every job has ended, and asserts that
/// each ran and succeeded, that each source was released once, and that no [`WINDOW_MS`]
/// saw more than [`MOST_IN_WINDOW`] `Prepare`s or `Mount`s.
fn assert_burst(name: &str, refuse_at: RefuseAt, stall_until_ms: u64) {
    let (mut h, store) = rig(name, (refuse_at, LIMIT), stall_until_ms);
    let burst = jobs(0, BURST);
    h.apply(burst.iter().map(|job| job_start(with_layer(job))).collect());
    let mut began = BTreeMap::new();
    run_for(&mut h, PROVIDER_WAIT_MS + 10_000, &mut began);
    for job in &burst {
        let listed = h.life.held_jobs().into_iter().find(|j| &j.job_id == job);
        let outcome = listed.and_then(|j| j.result).map(|result| result.outcome);
        assert_eq!(outcome, Some(Outcome::Succeeded), "{name}: {job}");
    }
    let calls = store.0.borrow().calls.clone();
    let released = calls.iter().filter(|(_, kind)| *kind == "Release").count();
    assert_eq!(released, BURST, "{name}: each source released once");
    for kind in ["Prepare", "Mount"] {
        let (count, from) = busiest(&calls, kind);
        assert!(
            count <= MOST_IN_WINDOW,
            "{name}: {count} {kind} calls in the 30 s from {from} ms, more than \
             {MOST_IN_WINDOW}; per second {}",
            per_second(&calls, kind)
        );
    }
}

/// Asserts that twenty starts on a provider that holds two placements, refuses the next at
/// `Mount` (taking every `Prepare`, as tierstore does) and stalls for the first 30 s (each
/// `Mount` held 25 s, then "the tree is not ready"), all run and succeed with each source
/// released once, while no 30 s sees more than thirty `Prepare`s or thirty `Mount`s: a `Mount`
/// answered unavailable shuts the provider's gate, so the starts ask again one at a time, and
/// the one `Mount` the provider serves each time a placement is freed does not open it to
/// every start at once. Catches a gate that only a failed `Prepare` moves (then each start
/// paces itself alone, and the provider is sent about eighty `Prepare`s and as many `Mount`s
/// in 30 s), and one that a `Prepare` taken or one served `Mount` opens.
#[test]
fn a_burst_refused_at_mount_asks_one_start_at_a_time() {
    assert_burst("gate-burst-mount", RefuseAt::Mount, STALL_MS);
}

/// Asserts the same of a provider that meets its limit at `Prepare` (it places the tree
/// there, and answers a new source unavailable while two are placed), with no stall. Catches
/// a gate that the first `Prepare` it takes after a placement is freed opens to every waiting
/// start at once, so that each freed placement is followed by a `Prepare` of every start that
/// waits.
#[test]
fn a_burst_refused_at_prepare_asks_one_start_at_a_time() {
    assert_burst("gate-burst-prepare", RefuseAt::Prepare, 0);
}

/// Asserts that a provider that serves every call is sent the `Prepare` and the `Mount` of
/// every start of a burst at its admission, all twenty in the same moment, and that every
/// job runs within a second. Catches a gate that paces a provider that never failed.
#[test]
fn a_provider_that_serves_is_asked_for_every_start_at_once() {
    let (mut h, store) = rig("gate-serving", (RefuseAt::Mount, BURST), 0);
    let burst = jobs(0, BURST);
    h.apply(burst.iter().map(|job| job_start(with_layer(job))).collect());
    let mut began = BTreeMap::new();
    run_for(&mut h, RUN_MS, &mut began);
    let calls = store.0.borrow().calls.clone();
    let at_admission = |kind: &str| calls.iter().filter(|c| **c == (0, kind)).count();
    assert_eq!(at_admission("Prepare"), BURST);
    assert_eq!(at_admission("Mount"), BURST);
    assert_eq!(began.len(), BURST, "{began:?}");
}

/// Asserts that on a provider with room to spare one tree that is not ready (its `Mount` held
/// 25 s and answered "the tree is not ready", then held again) holds back the starts admitted
/// after it only for the few turns it takes the provider to serve four `Mount`s in a row
/// (one turn each, at most 1 s apart): ten starts admitted just after that answer all run
/// within 5 s, while the slow one still waits. Catches a gate shut by one source's failure that stays shut while that source waits
/// (the provider serves every other start), and one that one served `Mount` opens.
#[test]
fn one_slow_tree_holds_the_starts_after_it_only_for_a_few_turns() {
    let (mut h, store) = rig("gate-slow-tree", (RefuseAt::Mount, BURST * 2), 0);
    store.0.borrow_mut().slow = Some((("j00".to_owned(), 0), 60_000));
    h.apply(vec![job_start(with_layer("j00"))]);
    let mut began = BTreeMap::new();
    run_for(&mut h, HOLD_MS + TICK_MS, &mut began);
    assert!(began.is_empty(), "{began:?}");
    let later = jobs(1, 10);
    h.apply(later.iter().map(|job| job_start(with_layer(job))).collect());
    let admitted = h.clock.now_ms();
    run_for(&mut h, 5_000, &mut began);
    for job in &later {
        let at = began.get(job).copied();
        assert!(
            at.is_some_and(|at| at <= admitted + 5_000),
            "{job}: began at {at:?}, admitted at {admitted}"
        );
    }
    assert!(!began.contains_key("j00"), "the slow tree still waits");
    let prepares = store
        .0
        .borrow()
        .calls
        .iter()
        .filter(|(_, kind)| *kind == "Prepare")
        .count();
    assert_eq!(prepares, 12, "j00 twice, then each later start once");
}
