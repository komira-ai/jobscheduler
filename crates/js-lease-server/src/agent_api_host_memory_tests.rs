//! A job the kernel ends for its host's memory, end to end through the route and the job pass
//! (`docs/design/memory-over-time.md`, build step 1a): a server that places with `js-sched`,
//! hosts that register and beat, and fake agents, on one manual clock that only a test moves.
//! The agent's result says the kill was its host's (`host_memory`); the server ends the attempt
//! for host memory and runs the job again at once on another host, whatever its retry policy and
//! however often, and the job ends as its last attempt does. An agent from before the flag sends
//! a plain failure, which ends the job as before.

use std::time::Duration;

use js_agent_wire::{JobUsage, Outcome};
use js_jobs::{AllocationStep, EndReason, JobId, JobSpec, JobState};
use js_proto::v1;
use serde_json::json;

use super::job_rig::{BOOKED, FakeAgent, Rig, clocked_rig, placed, spec};
use crate::job_api::read::view;
use crate::job_expiry::JobLimits;

/// How many attempts of the job the kernel ends for their host's memory in
/// [`a_host_memory_kill_runs_the_job_again_elsewhere_however_often_until_it_succeeds`]: one on each
/// host of the rig's pool (it admits 4), more than the 3 an earlier release ran again.
const HOST_MEMORY_ENDS: u32 = 4;

/// How long a round of beats steps the clock: below the registry's grace, so a host that beats
/// each round is never silent.
const STEP: Duration = Duration::from_secs(10);

/// A job with no retry policy.
fn once() -> JobSpec {
    JobSpec {
        retry: None,
        ..spec()
    }
}

/// A server with `count` hosts registered, `host-0` on, and the agent of each.
fn farm(name: &str, count: usize) -> (Rig, Vec<FakeAgent>) {
    let mut rig = clocked_rig(&format!("host_memory_{name}"), true, JobLimits::DEFAULT);
    let names: Vec<String> = (0..count).map(|n| format!("host-{n}")).collect();
    // Each agent tells two placements of one job apart (`start-fence`), so a host whose bar has
    // lapsed may take a later attempt of a job it ran before.
    let capabilities = json!({ "per-job": "true", "arch": "x86_64", "start-fence": "true" });
    names
        .iter()
        .for_each(|host| rig.register_with(host, capabilities.clone()));
    let agents = names.iter().map(|host| FakeAgent::new(host)).collect();
    (rig, agents)
}

/// One heartbeat of `agent`, and its reply taken.
async fn beat(rig: &Rig, agent: &mut FakeAgent) {
    let reply = rig.beat(agent).await.unwrap();
    agent.take(&reply);
}

/// One round: the clock moves on by [`STEP`], a tick runs (the job pass places), and each agent
/// beats and takes its reply.
async fn round(rig: &Rig, agents: &mut [FakeAgent]) {
    rig.advance(STEP);
    rig.tick();
    for agent in agents.iter_mut() {
        beat(rig, agent).await;
    }
}

/// The index in `agents` of the host that holds the job `id`'s allocation.
fn holder(rig: &Rig, agents: &[FakeAgent], id: &JobId) -> usize {
    let host = rig.allocation(id).host;
    let found = agents.iter().position(|agent| agent.host == host.as_str());
    found.expect("the job is placed on a host of the farm")
}

/// The agent `agent` takes the job `id`'s start and runs it, and lists it running.
async fn run_on(rig: &Rig, agent: &mut FakeAgent, id: &JobId) {
    beat(rig, agent).await;
    agent.run(id.as_str());
    beat(rig, agent).await;
    assert_eq!(rig.states(id), (JobState::Running, AllocationStep::Booked));
}

/// Asserts that a running job with no retry policy whose host's agent reports a kill for its
/// host's memory is queued again at once, its attempt shown failed with the host-memory reason
/// and exit status 137 and marked retried, and, once the host lists it no more, placed again
/// in that same beat under a new allocation on another host, with no wait; that this repeats
/// [`HOST_MEMORY_ENDS`] times, each attempt on a host none of the earlier ones held; that once
/// every host is barred the job waits queued, never failed, until the first host's bar lapses
/// and it is placed there; and that this attempt runs and succeeds, so the job, as a client
/// reads it, ends succeeded with that attempt's result, every kill in its history, and its
/// allocation freed for an exit. Catches a host-memory kill that fails a job with no policy, one
/// that fails it after a count of such kills, one run again on the host that ran short while it
/// is barred, one held back by a backoff, one shown as the job's own memory stop or a plain
/// exit, and a final read that is not the last attempt's.
#[tokio::test]
async fn a_host_memory_kill_runs_the_job_again_elsewhere_however_often_until_it_succeeds() {
    let hosts = usize::try_from(HOST_MEMORY_ENDS).unwrap();
    let (rig, mut agents) = farm("unbounded", hosts);
    let id = placed(&rig.jobs, "job-hm", "host-0", once(), BOOKED).0.id;
    let mut used = Vec::new();
    for attempt in 1..=HOST_MEMORY_ENDS {
        let at = holder(&rig, &agents, &id);
        assert!(
            !used.contains(&at),
            "attempt {attempt} is on a host used before"
        );
        used.push(at);
        run_on(&rig, &mut agents[at], &id).await;
        agents[at].end_for_host_memory(id.as_str(), Outcome::Failed, Some(137));
        beat(&rig, &mut agents[at]).await;

        let queued = rig.job(&id);
        assert_eq!(queued.state, JobState::Queued, "attempt {attempt}");
        let shown = view::job(&queued);
        let ended = shown.attempt_history.last().unwrap();
        assert_eq!(
            (
                ended.number,
                ended.outcome,
                ended.reason,
                ended.exit_code,
                ended.retried
            ),
            (
                attempt,
                i32::from(v1::AttemptOutcome::Failed),
                i32::from(v1::ResultReason::HostMemory),
                Some(137),
                true
            ),
            "attempt {attempt}"
        );
        let ended_ms = ended.times.as_ref().and_then(|times| times.ended_at_ms);
        assert_eq!(
            shown.retry_not_before_ms, ended_ms,
            "attempt {attempt}: no wait"
        );

        // The host lists the job no more: its allocation is freed, and the job, which waits
        // for nothing, is placed again in the same beat, under an allocation of its own, while a
        // host is left that it has not been ended on.
        let before = rig.allocation(&id).allocation_id;
        beat(&rig, &mut agents[at]).await;
        if attempt == HOST_MEMORY_ENDS {
            break;
        }
        let next = rig.allocation(&id);
        assert_ne!(next.allocation_id, before, "attempt {attempt}");
        assert_eq!(next.step, AllocationStep::Booked, "attempt {attempt}");
        round(&rig, &mut agents).await;
        let again = rig.job(&id);
        assert!(
            matches!(again.state, JobState::Placed | JobState::Starting),
            "attempt {attempt}: {:?}",
            again.state
        );
        assert_eq!(again.attempt.number(), attempt + 1);
    }
    // Every host is barred: the job waits queued, never failed, until the bar of the host it was
    // first ended on lapses, and is placed there.
    let mut rounds = 0;
    while rig.job(&id).state == JobState::Queued {
        rounds += 1;
        assert!(rounds <= 200, "the job was never placed again");
        round(&rig, &mut agents).await;
    }
    let placed_again = rig.job(&id);
    assert!(
        matches!(placed_again.state, JobState::Placed | JobState::Starting),
        "{:?}",
        placed_again.state
    );
    assert!(
        STEP * rounds >= js_jobs::RETRY_HOST_BAR / 2,
        "placed after {rounds} rounds, before the bars lapsed"
    );
    let at = holder(&rig, &agents, &id);
    assert_eq!(at, used[0], "the first host's bar lapses first");
    run_on(&rig, &mut agents[at], &id).await;
    agents[at].end(id.as_str(), Outcome::Succeeded, Some(0));
    beat(&rig, &mut agents[at]).await;

    let done = rig.job(&id);
    assert_eq!(done.state, JobState::Succeeded);
    let shown = view::job(&done);
    assert_eq!(shown.attempt, HOST_MEMORY_ENDS + 1);
    let history: Vec<_> = shown
        .attempt_history
        .iter()
        .map(|a| (a.number, a.outcome, a.reason, a.retried))
        .collect();
    let killed = (1..=HOST_MEMORY_ENDS).map(|n| {
        let failed = i32::from(v1::AttemptOutcome::Failed);
        (n, failed, i32::from(v1::ResultReason::HostMemory), true)
    });
    let last = (
        HOST_MEMORY_ENDS + 1,
        i32::from(v1::AttemptOutcome::Succeeded),
        i32::from(v1::ResultReason::Exit),
        false,
    );
    assert_eq!(history, killed.chain([last]).collect::<Vec<_>>());
    let result = view::result(&done);
    assert_eq!(
        (result.reason, result.exit_code, result.attempt),
        (
            i32::from(v1::ResultReason::Exit),
            Some(0),
            HOST_MEMORY_ENDS + 1
        )
    );
    beat(&rig, &mut agents[at]).await;
    let freed = rig.allocation(&id);
    assert_eq!(
        (freed.step, freed.end_reason),
        (AllocationStep::Freed, Some(EndReason::Exited))
    );
}

/// Asserts that a plain failure with exit status 137, as an agent from before the host-memory
/// flag reports every kill, ends a job with no retry policy failed with the reason exit at its
/// first attempt, as before; and that a host-memory flag beside a `killed` result the server
/// asked for is not read, so the job ends as that stop says. Catches a server that reads every
/// 137 as its host's memory, and one that trusts the flag on an outcome it does not go with.
#[tokio::test]
async fn a_plain_137_and_a_flag_beside_a_stop_end_the_job_as_before() {
    let (rig, mut agents) = farm("plain", 2);
    let plain = placed(&rig.jobs, "job-plain", "host-0", once(), BOOKED)
        .0
        .id;
    run_on(&rig, &mut agents[0], &plain).await;
    agents[0].end(plain.as_str(), Outcome::Failed, Some(137));
    beat(&rig, &mut agents[0]).await;
    let ended = rig.job(&plain);
    assert_eq!(ended.state, JobState::Failed);
    let result = view::result(&ended);
    assert_eq!(
        (result.reason, result.exit_code),
        (i32::from(v1::ResultReason::Exit), Some(137))
    );
    assert_eq!(view::job(&ended).attempt, 1);

    let stopped = placed(&rig.jobs, "job-stopped", "host-1", once(), BOOKED)
        .0
        .id;
    run_on(&rig, &mut agents[1], &stopped).await;
    agents[1].end_for_host_memory(stopped.as_str(), Outcome::Killed, None);
    beat(&rig, &mut agents[1]).await;
    let ended = rig.job(&stopped);
    assert_eq!(ended.state, JobState::Failed);
    let result = view::result(&ended);
    assert_ne!(result.reason, i32::from(v1::ResultReason::HostMemory));
}

/// Asserts that a job that names its memory, whose host's agent reports a kill for its host's
/// memory with a usage that held all the job named, ends through the route failed for memory
/// (its own), its result's reason `MEMORY` and its exit status 137, its one attempt in its
/// history with that reason and not retried, and its allocation freed for memory. Catches a job
/// whose own memory filled a booking that cannot grow run again on host after host, and one that
/// ends with the reason of its host's memory.
#[tokio::test]
async fn a_host_memory_kill_that_held_all_a_named_booking_ends_the_job_for_memory() {
    let (rig, mut agents) = farm("filled", 2);
    let id = placed(&rig.jobs, "job-filled", "host-0", once(), BOOKED)
        .0
        .id;
    run_on(&rig, &mut agents[0], &id).await;
    agents[0].end_for_host_memory(id.as_str(), Outcome::Failed, Some(137));
    agents[0].report(
        id.as_str(),
        JobUsage {
            peak_memory_bytes: 1 << 30,
            cpu_usage_usec: 30_000_000,
            cpu_throttle: None,
            cpu_pressure_some_usec: None,
            cpu_peak: None,
            peak_swap_bytes: None,
            peak_open_files: None,
        },
    );
    beat(&rig, &mut agents[0]).await;

    let ended = rig.job(&id);
    assert_eq!(ended.state, JobState::Failed);
    let result = view::result(&ended);
    assert_eq!(
        (result.reason, result.exit_code, result.attempt),
        (i32::from(v1::ResultReason::Memory), Some(137), 1)
    );
    let shown = view::job(&ended);
    let history: Vec<_> = shown
        .attempt_history
        .iter()
        .map(|a| (a.number, a.reason, a.retried))
        .collect();
    assert_eq!(history, [(1, i32::from(v1::ResultReason::Memory), false)]);
    beat(&rig, &mut agents[0]).await;
    let freed = rig.allocation(&id);
    assert_eq!(
        (freed.step, freed.end_reason),
        (AllocationStep::Freed, Some(EndReason::Memory))
    );
}
