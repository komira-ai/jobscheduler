//! A host whose agent refuses every start it is sent, among hosts that run what they are sent,
//! end to end through the heartbeat route and the server's own pass over the queued jobs: a
//! server that places with `js-sched`, hosts that register and beat, and stand-in agents, all on
//! one manual clock that only a test moves ([`Rig::advance`]). A refused start frees its host's
//! booking within two beats, so such a host always reads as the emptiest; these tests hold the
//! server to placing on it no more than its starts earn.

use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use js_agent_wire::Outcome;
use js_jobs::{JobId, NewJob};

use super::job_rig::{FakeAgent, Rig, clocked_rig, spec, starts};
use crate::job_expiry::JobLimits;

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
}

/// A host of the farm: its stand-in agent, what that agent answers a start with, and the
/// round each job it runs started in.
struct Host {
    agent: FakeAgent,
    answer: Answer,
    running: BTreeMap<String, u32>,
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
}

impl Farm {
    /// A server named `name` with `hosts` registered, each answering as given, and
    /// [`FIRST_QUEUED`] jobs queued.
    fn new(name: &str, hosts: &[(&str, Answer)]) -> Farm {
        let mut rig = clocked_rig(&format!("black_hole_{name}"), true, JobLimits::DEFAULT);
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
            let due: Vec<String> = host
                .running
                .iter()
                .filter(|&(_, &began)| self.round >= began + RUN_ROUNDS)
                .map(|(job, _)| job.clone())
                .collect();
            for job in due {
                host.running.remove(&job);
                if let Answer::Run(code) = host.answer {
                    let outcome = match code {
                        0 => Outcome::Succeeded,
                        _ => Outcome::Failed,
                    };
                    host.agent.end(&job, outcome, Some(code));
                }
            }
            let reply = self.rig.beat(&host.agent).await.unwrap();
            host.agent.take(&reply);
            for start in starts(&reply) {
                let placement = (start.job_id.clone(), start.allocation_id.clone());
                let name = host.agent.host.clone();
                let fresh = self
                    .placements
                    .entry(name.clone())
                    .or_default()
                    .insert(placement);
                if !fresh | !host.agent.holds(&start.job_id) {
                    continue;
                }
                self.sent
                    .entry(start.job_id.clone())
                    .or_default()
                    .push(name);
                match host.answer {
                    Answer::Refuse(detail) => {
                        let ended = (Outcome::FailedToStart, None);
                        host.agent
                            .end_naming(&start.job_id, ended, (Some(detail), None));
                    }
                    Answer::Run(_) => {
                        host.agent.run(&start.job_id);
                        host.running.insert(start.job_id.clone(), self.round);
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

    /// How many placements `host` was sent a start of.
    fn placed_on(&self, host: &str) -> usize {
        self.placements.get(host).map_or(0, BTreeSet::len)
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
