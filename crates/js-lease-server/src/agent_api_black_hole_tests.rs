//! A host whose agent refuses every start it is sent, among hosts that run what they are sent,
//! end to end through the heartbeat route and the server's own pass over the queued jobs: a
//! server that places with `js-sched`, hosts that register and beat, and stand-in agents, all on
//! one manual clock that only a test moves ([`Rig::advance`]). A refused start frees its host's
//! booking within two beats, so such a host always reads as the emptiest; these tests hold the
//! server to placing on it no more than its starts earn ([`crate::host_starts`]): held back after
//! its starts are refused, sent one probe job per wait, the wait doubling, and taking placements
//! again once a job starts; and never held back for a job that fails on its own, nor for a
//! refusal that is the job's fault or a host's word that it cannot take the job now.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;
use std::time::Duration;

use js_agent_wire::Outcome;
use js_jobs::{JobId, NewJob, StartStreak};
use js_types::HostId;

use super::job_rig::{FakeAgent, Rig, clocked_rig, spec, starts};
use crate::host_starts::{FIRST_PROBE, HELD_BACK_AFTER, wait};
use crate::job_expiry::JobLimits;
use crate::metrics::{Meter, NoMetrics, Recorder};

/// How long a round steps the clock: below the registry's grace (15 s), so a host that beats
/// each round is never silent.
const STEP: Duration = Duration::from_secs(10);

/// The host whose agent refuses every start.
const BLACK: &str = "host-black";

/// The hosts whose agents run every job they are sent.
const HEALTHY: [&str; 3] = ["host-a", "host-b", "host-c"];

/// The refusal the agent of [`BLACK`] answers each start with: a code no server rule reads as
/// the job's own fault, so it is the host's, with the text of a host path its agent could not
/// find.
const REFUSAL: &str =
    "start-failed: the host path /srv/inputs/a (root put): No such file or directory";

/// How many rounds a job a healthy host runs takes before it exits.
const RUN_ROUNDS: u32 = 6;

/// How many jobs are queued before the first round, and how many each round adds: more than
/// the healthy hosts finish, so the queue is never empty.
const FIRST_QUEUED: u32 = 20;
const QUEUED_PER_ROUND: u32 = 3;

/// What a stand-in agent does with each start it is sent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Answer {
    /// Refuses it at once with this detail.
    Refuse(&'static str),
    /// Runs it for [`RUN_ROUNDS`] rounds, then lists it ended with this exit code.
    Run(i32),
    /// Runs it and ends it with this exit code at once: its next beat lists it ended, never
    /// running.
    Exit(i32),
}

/// The outcome a job that exits with `code` is listed with.
fn exited(code: i32) -> Outcome {
    match code {
        0 => Outcome::Succeeded,
        _ => Outcome::Failed,
    }
}

/// A host of the farm: its stand-in agent, what that agent answers a start with, and the
/// round each job it runs started in, with the code it is to exit with.
struct Host {
    agent: FakeAgent,
    answer: Answer,
    running: BTreeMap<String, (u32, i32)>,
}

/// A server and its hosts, with what each host was sent.
struct Farm {
    rig: Rig,
    hosts: Vec<Host>,
    /// The rounds run so far.
    round: u32,
    /// The jobs queued so far.
    queued: u32,
    /// Each placement a host was sent a start of, as the job and allocation ids, by host.
    placements: BTreeMap<String, BTreeSet<(String, String)>>,
    /// The hosts each job was sent a start on, in order.
    sent: BTreeMap<String, Vec<String>>,
    /// Each round's placements, as the round and the host sent the start, in order.
    rounds: Vec<(u32, String)>,
    /// What the server counted.
    recorder: Arc<Recorder>,
}

impl Farm {
    /// A server named `name` with `hosts` registered, each answering as given, and
    /// [`FIRST_QUEUED`] jobs queued.
    fn new(name: &str, hosts: &[(&str, Answer)]) -> Farm {
        let mut rig = clocked_rig(&format!("black_hole_{name}"), true, JobLimits::DEFAULT);
        let recorder = Arc::new(Recorder::default());
        let meter = Meter::new(recorder.clone(), Arc::new(NoMetrics));
        rig.agents.set_meter(meter);
        let hosts = hosts
            .iter()
            .map(|&(host, answer)| {
                rig.register(host, true);
                Host {
                    agent: FakeAgent::new(host),
                    answer,
                    running: BTreeMap::new(),
                }
            })
            .collect();
        let mut farm = Farm {
            rig,
            hosts,
            round: 0,
            queued: 0,
            placements: BTreeMap::new(),
            sent: BTreeMap::new(),
            rounds: Vec::new(),
            recorder,
        };
        farm.queue(FIRST_QUEUED);
        farm
    }

    /// The farm of the incident: [`BLACK`], which refuses every start with [`REFUSAL`], and the
    /// [`HEALTHY`] hosts, which run every job and exit 0.
    fn black_hole(name: &str) -> Farm {
        let mut hosts = vec![(BLACK, Answer::Refuse(REFUSAL))];
        hosts.extend(HEALTHY.map(|host| (host, Answer::Run(0))));
        Farm::new(name, &hosts)
    }

    /// Queues `count` more jobs, with no retry policy of their own (the farm's requeue).
    fn queue(&mut self, count: u32) {
        for _ in 0..count {
            self.queued += 1;
            let id = JobId::parse(&format!("job-{:04}", self.queued)).unwrap();
            let new = NewJob {
                id: Some(id),
                spec: spec(),
                priority: 0,
                client: None,
            };
            self.rig.jobs.insert_queued(new).unwrap();
        }
    }

    /// One round: [`QUEUED_PER_ROUND`] more jobs queued, the clock moved by [`STEP`], a tick of
    /// the server (its job pass and its pass over the queued jobs), then each host in turn
    /// lists its jobs (ending those that ran their rounds), takes the reply, and answers each
    /// start the reply carries as its [`Answer`] says.
    async fn round(&mut self) {
        self.round += 1;
        self.queue(QUEUED_PER_ROUND);
        self.rig.advance(STEP);
        self.rig.tick();
        for host in &mut self.hosts {
            let due: Vec<(String, i32)> = host
                .running
                .iter()
                .filter(|&(_, &(began, _))| self.round >= began + RUN_ROUNDS)
                .map(|(job, &(_, code))| (job.clone(), code))
                .collect();
            for (job, code) in due {
                host.running.remove(&job);
                host.agent.end(&job, exited(code), Some(code));
            }
            let reply = self.rig.beat(&host.agent).await.unwrap();
            host.agent.take(&reply);
            // A start is answered once: when its placement is new and the agent took it.
            let name = host.agent.host.clone();
            let placed = self.placements.entry(name.clone()).or_default();
            let agent = &host.agent;
            let fresh: Vec<_> = starts(&reply)
                .into_iter()
                .filter(|start| {
                    let placement = (start.job_id.clone(), start.allocation_id.clone());
                    placed.insert(placement) & agent.holds(&start.job_id)
                })
                .collect();
            for start in fresh {
                self.rounds.push((self.round, name.clone()));
                self.sent
                    .entry(start.job_id.clone())
                    .or_default()
                    .push(name.clone());
                match host.answer {
                    Answer::Refuse(detail) => {
                        let ended = (Outcome::FailedToStart, None);
                        host.agent
                            .end_naming(&start.job_id, ended, (Some(detail), None));
                    }
                    Answer::Run(code) => {
                        host.agent.run(&start.job_id);
                        let began = (self.round, code);
                        host.running.insert(start.job_id.clone(), began);
                    }
                    Answer::Exit(code) => {
                        host.agent.run(&start.job_id);
                        host.agent.end(&start.job_id, exited(code), Some(code));
                    }
                }
            }
        }
    }

    /// Runs `rounds` rounds.
    async fn run(&mut self, rounds: u32) {
        for _ in 0..rounds {
            self.round().await;
        }
    }

    /// Runs rounds until `done` holds of the farm, at most `rounds` of them; whether it held.
    async fn run_until(&mut self, rounds: u32, done: impl Fn(&Farm) -> bool) -> bool {
        let mut left = rounds;
        while !done(self) & (left > 0) {
            self.round().await;
            left -= 1;
        }
        done(self)
    }

    /// How many placements `host` was sent a start of.
    fn placed_on(&self, host: &str) -> usize {
        self.placements.get(host).map_or(0, BTreeSet::len)
    }

    /// The rounds after `round` in which `host` was sent a start, each with how many.
    fn sent_after(&self, host: &str, round: u32) -> BTreeMap<u32, usize> {
        let mut counted = BTreeMap::new();
        let after = self.rounds.iter().filter(|(at, _)| *at > round);
        for (at, _) in after.filter(|(_, sent)| sent == host) {
            *counted.entry(*at).or_default() += 1;
        }
        counted
    }

    /// The start streak `host`'s row holds.
    fn streak(&self, host: &str) -> StartStreak {
        let host = HostId::new(host).unwrap();
        let row = self.rig.jobs.read_node(&host).unwrap().unwrap();
        row.record.state.starts
    }

    /// Whether `host`'s row holds it back.
    fn held_back(&self, host: &str) -> bool {
        self.streak(host).failed >= HELD_BACK_AFTER
    }

    /// Has `host`'s agent answer each start it is sent from now on as `answer` says.
    fn answer(&mut self, host: &str, answer: Answer) {
        let found = self.hosts.iter_mut().find(|each| each.agent.host == host);
        found.unwrap().answer = answer;
    }

    /// What the server counted of `host`'s streak changes, by change.
    fn changes(&self, host: &str) -> BTreeMap<&'static str, u64> {
        let counted = self.recorder.start_streaks().into_iter();
        let of_host = counted.filter(|((each, _), _)| each == host);
        of_host
            .map(|((_, change), count)| (change, count))
            .collect()
    }
}

/// The most placements [`BLACK`] may be sent in the ten minutes of
/// [`a_host_that_refuses_every_start_is_not_placed_on_again_and_again`]: the jobs the first
/// pass gives it while every host is empty (it fits five), and a few more while the server
/// learns its starts all fail. A host that reads as free after each refusal is sent a job on
/// most passes: about a hundred in those ten minutes.
const BLACK_BOUND: usize = 12;

/// Catches a server that treats a host whose starts all fail as free capacity: a refused
/// start frees the host's booking, so the host reads as the emptiest and takes most
/// placements while the healthy hosts are busy. Over ten minutes of a farm of one such host and
/// three healthy ones, the failing host is sent at most [`BLACK_BOUND`] placements, the healthy
/// hosts take the rest, and no job is sent to the failing host twice: each refused job's next
/// attempt is on a healthy host.
#[tokio::test]
async fn a_host_that_refuses_every_start_is_not_placed_on_again_and_again() {
    let mut farm = Farm::black_hole("bounded");
    farm.run(60).await;
    let black = farm.placed_on(BLACK);
    let healthy: usize = HEALTHY.iter().map(|host| farm.placed_on(host)).sum();
    assert!(
        black <= BLACK_BOUND,
        "the failing host was sent {black} placements in ten minutes (healthy hosts: {healthy})"
    );
    assert!(
        healthy >= 60,
        "the healthy hosts were sent {healthy} placements"
    );
    let refused: Vec<&Vec<String>> = farm
        .sent
        .values()
        .filter(|hosts| hosts.iter().any(|host| host == BLACK))
        .collect();
    assert!(!refused.is_empty(), "no job was sent to the failing host");
    for hosts in &refused {
        let on_black = hosts.iter().filter(|host| *host == BLACK).count();
        assert_eq!(
            on_black, 1,
            "a job was sent to the failing host again: {hosts:?}"
        );
    }
    let moved = refused.iter().filter(|hosts| hosts.len() > 1);
    let healthy_next = moved
        .clone()
        .all(|hosts| HEALTHY.contains(&hosts[1].as_str()));
    assert!(moved.count() > 0, "no refused job was placed again");
    assert!(
        healthy_next,
        "a refused job's next attempt was not on a healthy host"
    );
}

/// Catches a held-back host sent more than one job at its probe time, a probe sent before its
/// wait, and a wait that does not grow or never comes: once [`BLACK`] is held back, each round
/// sends it at most one job, the first [`FIRST_PROBE`] after the hold, and each next one the
/// doubled wait after the refusal of the one before (30 s, then 60 s, 120 s, 240 s, 300 s),
/// within the rounds a refusal takes to be listed and a pass to run; each refused probe is
/// counted on the row and told to the metrics.
#[tokio::test]
async fn a_held_back_host_is_sent_one_job_per_wait_and_the_wait_doubles() {
    let mut farm = Farm::black_hole("probes");
    assert!(farm.run_until(6, |farm| farm.held_back(BLACK)).await);
    let held_at = farm.round;
    farm.run(90).await;
    let probes = farm.sent_after(BLACK, held_at);
    let rounds: Vec<u32> = probes.keys().copied().collect();
    assert!(probes.values().all(|sent| *sent == 1), "{probes:?}");
    assert!(
        rounds.len() >= 5,
        "probes in rounds {rounds:?}, held at {held_at}"
    );
    let secs = |rounds: u32| u64::from(rounds) * STEP.as_secs();
    let first = secs(rounds[0] - held_at);
    let to_first = FIRST_PROBE.as_secs();
    assert!(
        (to_first..=to_first + STEP.as_secs()).contains(&first),
        "first probe {first} s after the hold"
    );
    for (refused, pair) in (1..).zip(rounds.windows(2).take(4)) {
        let gap = secs(pair[1] - pair[0]);
        let least = wait(refused).as_secs();
        assert!(
            (least..=least + 2 * STEP.as_secs()).contains(&gap),
            "probe {refused}: {gap} s after the one before, at least {least} s"
        );
    }
    let streak = farm.streak(BLACK);
    let refused = streak.probes;
    assert!(
        refused + 1 >= u32::try_from(rounds.len()).unwrap(),
        "{streak:?}"
    );
    let changes = farm.changes(BLACK);
    assert_eq!(changes.get("held-back"), Some(&1));
    assert_eq!(changes.get("probe-refused"), Some(&u64::from(refused)));
    assert_eq!(changes.get("recovered"), None);
}

/// Catches a held-back host that never comes back once its starts succeed, or that needs an
/// operator to: once its agent runs what it is sent, the next probe starts, the row's streak is
/// cleared, the recovery is counted, and the host takes placements as any other again.
#[tokio::test]
async fn a_held_back_host_takes_placements_again_once_its_probe_starts() {
    let mut farm = Farm::black_hole("recovers");
    let probed = |farm: &Farm| farm.streak(BLACK).probes >= 1;
    assert!(farm.run_until(20, probed).await);
    farm.answer(BLACK, Answer::Run(0));
    let cleared = |farm: &Farm| farm.streak(BLACK) == StartStreak::default();
    assert!(
        farm.run_until(30, cleared).await,
        "{:?}",
        farm.streak(BLACK)
    );
    let since = farm.round;
    farm.run(10).await;
    let sent: usize = farm.sent_after(BLACK, since).values().sum();
    assert!(
        sent >= 5,
        "the host was sent {sent} jobs after it recovered"
    );
    let changes = farm.changes(BLACK);
    assert_eq!(changes.get("held-back"), Some(&1));
    assert_eq!(changes.get("recovered"), Some(&1));
}

/// Catches a job's own failure taken for its host's: a host whose every job exits 1, listed
/// running first or ended before any beat listed it running, is never held back and keeps
/// taking placements, and its streak is never written.
#[tokio::test]
async fn a_host_whose_jobs_fail_on_their_own_is_never_held_back() {
    let hosts = [
        ("host-exits", Answer::Exit(1)),
        ("host-fails", Answer::Run(1)),
        ("host-a", Answer::Run(0)),
    ];
    let mut farm = Farm::new("own_failures", &hosts);
    farm.run(30).await;
    for host in ["host-exits", "host-fails"] {
        assert_eq!(farm.streak(host), StartStreak::default(), "{host}");
        assert!(farm.changes(host).is_empty(), "{host}");
        let sent = farm.placed_on(host);
        assert!(sent >= 10, "{host} was sent {sent} jobs");
    }
}

/// Catches a refusal the host does not own counted against it: a refusal for the job's own
/// fault (which every host would give), and the refusals that send the job back to the queue by
/// design (the host cannot take it now), each given to every start the host is sent, leave its
/// streak at none and it takes more jobs than a held-back host would.
#[tokio::test]
async fn a_refusal_the_host_does_not_own_does_not_hold_it_back() {
    for (index, code) in [
        "invalid-job: the job names no program",
        "no-capacity",
        "host-held",
    ]
    .into_iter()
    .enumerate()
    {
        let hosts = [
            ("host-refusing", Answer::Refuse(code)),
            ("host-a", Answer::Run(0)),
        ];
        let mut farm = Farm::new(&format!("not_owned_{index}"), &hosts);
        farm.run(20).await;
        let streak = farm.streak("host-refusing");
        assert_eq!(streak.failed, 0, "{code}: {streak:?}");
        let sent = farm.placed_on("host-refusing");
        let least = usize::try_from(HELD_BACK_AFTER).unwrap() + 3;
        assert!(sent >= least, "{code}: the host was sent {sent} jobs");
    }
}

/// Catches a hello that forgets a held-back host's streak: an agent that says hello again (it
/// restarted) has not shown that it can start a job, so its row keeps the streak, and the host
/// stays held back until a probe starts.
#[tokio::test]
async fn a_hello_keeps_a_held_back_hosts_streak() {
    let mut farm = Farm::black_hole("hello");
    assert!(farm.run_until(6, |farm| farm.held_back(BLACK)).await);
    let held = farm.streak(BLACK);
    farm.rig.register(BLACK, true);
    assert_eq!(farm.streak(BLACK), held);
}
