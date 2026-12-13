//! The placement poller's wake signal and its pass, on the job rig's agent side. Nothing waits
//! on real time: a poke is checked by polling the poller's wait once, the gap between the passes
//! heartbeats bring is read on the rig's manual clock, and the one test of the poller's own
//! task runs on tokio's paused time.

use std::time::Duration;

use js_jobs::{JobId, JobState, NewJob};
use js_types::Clock;

use super::{pass, poked_pass};
use crate::agent_api::job_rig::{FakeAgent, Rig, clocked_rig, spec};
use crate::agent_api::peer_rig::NEVER;

/// The job id `name`.
fn id(name: &str) -> JobId {
    JobId::parse(name).unwrap()
}

/// A placing rig with `host-a` registered, whose agent reports `per-job`, and the queued job
/// `job-a`, which `host-a` has room for.
fn rig_with_a_queued_job(name: &str) -> Rig {
    let mut rig = clocked_rig(name, true, NEVER);
    rig.register("host-a", true);
    let new = NewJob {
        id: Some(id("job-a")),
        spec: spec(),
        priority: 0,
        client: None,
    };
    rig.jobs.insert_queued(new).unwrap();
    rig
}

/// Asserts that no poke is waiting until one comes, that a poke is kept until the poller takes
/// it, and that pokes that come before it does are kept as one. It catches a poke that is lost
/// when no pass waits, and pokes that queue up a pass each.
#[test]
fn pokes_before_the_poller_waits_are_kept_as_one() {
    let poller = super::Poller::default();
    assert!(!poller.take_poke());
    poller.poke();
    poller.poke();
    assert!(poller.take_poke());
    assert!(!poller.take_poke());
}

/// Asserts that the poller's pass, once poked, places a queued job the host has room for, and
/// takes the poke. It catches a pass that waits for the tick, and one that leaves the poke.
#[tokio::test]
async fn a_poked_pass_places_the_queued_job() {
    let rig = rig_with_a_queued_job("poller_places");
    rig.agents.poller.poke();
    pass(&rig.agents).await;
    assert_eq!(rig.job(&id("job-a")).state, JobState::Placed);
    assert!(!rig.agents.poller.take_poke());
}

/// Asserts that the in-process turn of the poller does nothing without a poke (the job stays
/// queued), and with one takes it and places the job, leaving no poke behind. It catches a turn
/// that runs a pass unpoked, one that skips a poke, and one that leaves the poke for a second
/// pass.
#[tokio::test]
async fn a_poked_turn_runs_a_pass_only_when_poked() {
    let rig = rig_with_a_queued_job("poller_turn");
    assert!(!poked_pass(&rig.agents).await);
    assert_eq!(rig.job(&id("job-a")).state, JobState::Queued);
    rig.agents.poller.poke();
    assert!(poked_pass(&rig.agents).await);
    assert_eq!(rig.job(&id("job-a")).state, JobState::Placed);
    assert!(!rig.agents.poller.take_poke());
}

/// Asserts that a heartbeat of a host with room for a queued job places nothing itself: after
/// its reply the job is still queued and a poke waits for the poller, whose pass then places the
/// job. It catches a heartbeat that still runs the pass in its own request, and one that does
/// not poke.
#[tokio::test]
async fn a_heartbeat_pokes_the_poller_and_places_nothing_itself() {
    let rig = rig_with_a_queued_job("poller_beat_pokes");
    let agent = FakeAgent::new("host-a");
    rig.beat_unpolled(&agent, None).await.unwrap();
    assert_eq!(rig.job(&id("job-a")).state, JobState::Queued);
    assert!(rig.agents.poller.take_poke());
    rig.agents.poller.poke_after_beat();
    pass(&rig.agents).await;
    assert_eq!(rig.job(&id("job-a")).state, JobState::Placed);
}

/// Asserts that a heartbeat's poke and a submit's bring the same pass, which skips when nothing
/// it depends on changed (one host, an empty queue, after the tick's pass), and that a submit's
/// is not spaced: right after the heartbeat's, a heartbeat's poke and a submit's together bring
/// a pass at once, skipped too, and leave no poke and nothing put off. It catches a submit's
/// poke that walks the queue whatever changed, one lost to a heartbeat's, and one held to the
/// heartbeats' gap.
#[tokio::test]
async fn a_submits_and_a_heartbeats_poke_bring_the_same_skipping_pass() {
    let mut rig = clocked_rig("poller_which_pass", true, NEVER);
    rig.register("host-a", true);
    let placer = rig.agents.placer.as_ref().unwrap();
    rig.agents.place_jobs();
    let skipped = placer.passes_skipped();
    rig.agents.poller.poke_after_beat();
    assert_eq!(pass(&rig.agents).await, None);
    assert_eq!(placer.passes_skipped(), skipped + 1);
    rig.agents.poller.poke_after_beat();
    rig.agents.poller.poke();
    assert_eq!(pass(&rig.agents).await, None);
    assert_eq!(placer.passes_skipped(), skipped + 2);
    assert!(!rig.agents.poller.take_poke());
}

/// The queued job `name` of [`spec`], which `host-a` has room for.
fn queue(rig: &Rig, name: &str) {
    let new = NewJob {
        id: Some(id(name)),
        spec: spec(),
        priority: 0,
        client: None,
    };
    rig.jobs.insert_queued(new).unwrap();
}

/// The rest of the gap at the server's clock now: [`super::BEAT_PASS_GAP`] less the time since
/// the last pass a heartbeat brought began. Read off the clock, not summed from the test's own
/// steps: the rig's store moves the same clock on each of its syncs.
fn gap_left(rig: &Rig) -> Duration {
    let began = *rig.agents.poller.beat_pass.lock().unwrap();
    let began = began.expect("a heartbeat's pass ran");
    let since = rig.agents.clock.now().millis() - began.millis();
    super::BEAT_PASS_GAP - Duration::from_millis(since)
}

/// Asserts that a heartbeat's poke that comes less than the gap after the last pass a
/// heartbeat brought began runs no pass and answers the rest of the gap, and that one at the
/// gap's end runs it: a pass that places `job-a`, `job-b` queued and a poke 100 ms on (no pass:
/// the rest of the gap, less than 150 ms as the store's syncs move the clock too, and `job-b`
/// still queued), then a poke when that rest is over, whose pass places it. It catches a
/// heartbeat's pass that is not spaced, one put off past the gap, and a wait told from the
/// wrong start.
#[tokio::test]
async fn a_heartbeats_poke_within_the_gap_runs_no_pass_until_the_gap_is_over() {
    let rig = rig_with_a_queued_job("poller_gap");
    rig.agents.poller.poke_after_beat();
    assert_eq!(pass(&rig.agents).await, None);
    assert_eq!(rig.job(&id("job-a")).state, JobState::Placed);
    queue(&rig, "job-b");
    rig.advance(Duration::from_millis(100));
    let left = gap_left(&rig);
    assert!(left > Duration::ZERO && left <= Duration::from_millis(150));
    rig.agents.poller.poke_after_beat();
    assert_eq!(pass(&rig.agents).await, Some(left));
    assert_eq!(rig.job(&id("job-b")).state, JobState::Queued);
    rig.advance(gap_left(&rig));
    rig.agents.poller.poke_after_beat();
    assert_eq!(pass(&rig.agents).await, None);
    assert_eq!(rig.job(&id("job-b")).state, JobState::Placed);
}

/// Asserts the gap's arithmetic on the server's clock: the first pass a heartbeat brings runs,
/// one 249 ms after it waits 1 ms, one at 250 ms runs and starts the next gap, one 10 ms after
/// that waits 240 ms. It catches a gap counted from the last poke rather than the last pass, and
/// an off-by-one at its end.
#[test]
fn a_heartbeats_pass_waits_for_the_rest_of_the_gap_from_the_last_one() {
    let poller = super::Poller::default();
    let at = |ms: u64| js_types::Timestamp::from_millis(1_000 + ms);
    assert_eq!(poller.beat_wait(at(0)), None);
    assert_eq!(poller.beat_wait(at(249)), Some(Duration::from_millis(1)));
    assert_eq!(poller.beat_wait(at(250)), None);
    assert_eq!(poller.beat_wait(at(260)), Some(Duration::from_millis(240)));
    assert_eq!(super::BEAT_PASS_GAP, Duration::from_millis(250));
}

/// Asserts that the server's poller runs a heartbeat's pass the gap put off once the gap is
/// over, with no other poke: a pass a heartbeat brought, `job-b` queued, a heartbeat's poke at
/// once (put off: the server's clock stands still), and the poller, told to stop only two gaps
/// later, has placed `job-b` by the time it stops. Time is tokio's, paused: the poller's wait
/// ends first, and the stop, which the poller heeds only between passes, comes after the pass
/// it began. It catches a put-off pass that waits for the next poke or the tick.
#[tokio::test(start_paused = true)]
async fn the_poller_runs_a_put_off_heartbeats_pass_once_the_gap_is_over() {
    let rig = rig_with_a_queued_job("poller_put_off");
    rig.agents.poller.poke_after_beat();
    assert_eq!(pass(&rig.agents).await, None);
    queue(&rig, "job-b");
    rig.agents.poller.poke_after_beat();
    let (stop, stopped) = tokio::sync::oneshot::channel();
    let polling = tokio::spawn(super::poll(std::sync::Arc::clone(&rig.agents), stopped));
    tokio::time::sleep(super::BEAT_PASS_GAP * 2).await;
    stop.send(()).unwrap();
    polling.await.unwrap();
    assert_eq!(rig.job(&id("job-b")).state, JobState::Placed);
}

/// Asserts that the tick's pass answers a heartbeat's pass the gap put off before it: a pass a
/// heartbeat brought, a heartbeat's poke at once (put off), the tick's pass, then `job-b`
/// queued; the put-off pass, once its wait is over, runs no pass (`job-b` stays queued). It
/// catches a put-off pass that runs after a pass that already read what its beat committed,
/// at a moment nothing but its wait decides.
#[tokio::test]
async fn the_ticks_pass_answers_a_heartbeats_pass_put_off_before_it() {
    let rig = rig_with_a_queued_job("poller_tick_answers");
    rig.agents.poller.poke_after_beat();
    assert_eq!(pass(&rig.agents).await, None);
    rig.agents.poller.poke_after_beat();
    assert!(pass(&rig.agents).await.is_some(), "the pass is put off");
    rig.agents.place_jobs();
    queue(&rig, "job-b");
    super::run_put_off(&rig.agents).await;
    assert_eq!(rig.job(&id("job-b")).state, JobState::Queued);
}

/// Asserts that a server that drains places nothing when poked: its hosts are leaving for
/// another server. It catches a poller that places past the start of a drain.
#[tokio::test]
async fn a_poked_pass_of_a_draining_server_places_nothing() {
    let rig = rig_with_a_queued_job("poller_draining");
    rig.agents.draining.begin();
    rig.agents.poller.poke();
    pass(&rig.agents).await;
    assert_eq!(rig.job(&id("job-a")).state, JobState::Queued);
}
