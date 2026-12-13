//! What one heartbeat of a per-job host costs the store, counted by call: each read the job
//! tables send (a get, a get of many keys, a page of a scan, a read of the store's clock) and
//! each transaction they commit is one round trip, as the server's Postgres store counts a
//! statement. A host that runs more live jobs must not cost more round trips per beat: its
//! jobs' and allocations' rows are read many keys to a read. Nothing here depends on elapsed
//! time.

use std::sync::Arc;

use js_agent_wire::HeldState;
use js_jobs::interfere::Interfere;
use js_jobs::{JobState, JobStore, Retention, keys};
use js_state::fake::{Fake, Flaw};
use js_state::recording::{Read, RecordingStore};
use js_state::{ManualClock as StoreClock, Store};
use js_types::{ManualClock, Timestamp};

use super::job_rig::{Extra, FakeAgent, Rig, START_MS, rig_on, starts};
use crate::clock::SharedClock;
use crate::job_expiry::JobLimits;
use crate::job_store::ServerIds;

/// What one beat cost the store.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Cost {
    /// Its reads and its commits, each a round trip.
    round_trips: usize,
    /// Its gets of one job or allocation row by itself.
    single_row_reads: usize,
}

/// A rig named `name`, not placing, whose job tables read and write through a recording store,
/// which is returned beside it.
fn recorded_rig(name: &str) -> (Rig, Arc<RecordingStore>) {
    let clock: Arc<StoreClock> = Arc::default();
    let under = Arc::new(Interfere::new(Fake::with_flaw(
        Arc::clone(&clock),
        Flaw::None,
    )));
    let dynamic: Arc<dyn Store> = under.clone();
    let recording = Arc::new(RecordingStore::new(dynamic));
    let recorded: Arc<dyn Store> = recording.clone();
    let jobs = JobStore::new(Arc::new(recorded), ServerIds::random()).unwrap();
    let extra = Extra {
        tables: Some((under, Arc::new(jobs.with_retention(Retention::DEFAULT)))),
        ..Extra::default()
    };
    let shared = SharedClock::new(ManualClock::new(Timestamp::from_millis(START_MS)));
    let kept = (JobLimits::default(), Retention::DEFAULT);
    let rig = rig_on(name, (true, false), kept, (clock, shared), extra);
    (rig, recording)
}

/// What one steady heartbeat of a host running `live` jobs costs: the host takes each job's
/// start and lists it running, and once its listing changes nothing one more beat is counted.
async fn steady_beat(name: &str, live: usize) -> Cost {
    let (mut rig, recording) = recorded_rig(name);
    rig.register("host-a", true);
    let mut agent = FakeAgent::new("host-a");
    let ids: Vec<_> = (0..live)
        .map(|n| rig.place(&format!("job-{n}"), "host-a"))
        .collect();
    let reply = rig.beat_unpolled(&agent, None).await.unwrap();
    assert_eq!(starts(&reply).len(), live);
    agent.take(&reply);
    for id in &ids {
        agent.run(id.as_str());
    }
    let reply = rig.beat_unpolled(&agent, None).await.unwrap();
    agent.take(&reply);
    let listing = agent.listing();
    for id in &ids {
        assert_eq!(rig.job(id).state, JobState::Running);
        let running = |held: &js_agent_wire::HeldJob| {
            (held.job_id == id.as_str()) & (held.state == HeldState::Running)
        };
        assert!(listing.iter().any(running));
    }
    recording.clear();
    let commits = rig.commits();
    let reply = rig.beat_unpolled(&agent, None).await.unwrap();
    assert!(reply.commands.is_empty(), "{:?}", reply.commands);
    let reads = recording.reads();
    let committed = usize::try_from(rig.commits() - commits).unwrap();
    let single_row_reads = reads
        .iter()
        .filter(|read| match read {
            Read::Get(key) => key.starts_with(keys::JOB) | key.starts_with(keys::ALLOCATION),
            _ => false,
        })
        .count();
    let cost = Cost {
        round_trips: reads.len() + committed,
        single_row_reads,
    };
    eprintln!("a steady beat of a host with {live} live jobs: {cost:?} ({committed} commits)");
    cost
}

/// Asserts that one steady heartbeat of a host costs 14 round trips whether it runs one live
/// job or eight (12 reads and the beat's two row commits), and gets no job or allocation row by
/// itself: the live allocations' jobs and the listed jobs' allocations and jobs are read many
/// keys to a read, and the reply is built over the live allocations the beat already read. It
/// catches a beat that reads each live or listed job with reads of its own, whose cost grows
/// with the jobs the host runs, and one that reads the host's live allocations again for its
/// reply.
#[tokio::test]
async fn a_heartbeat_costs_the_same_round_trips_for_one_live_job_as_for_eight() {
    let one = steady_beat("beat_cost_one", 1).await;
    let eight = steady_beat("beat_cost_eight", 8).await;
    let bounded = Cost {
        round_trips: 14,
        single_row_reads: 0,
    };
    assert_eq!((one, eight), (bounded, bounded));
}
