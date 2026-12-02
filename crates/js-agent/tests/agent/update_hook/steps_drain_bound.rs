//! An update that drains under its own bound: the previous release's agent lists `drain-bound`,
//! so `prepare` waits at most `UPDATE_DRAIN_SECS` for the host to be idle and `cutover` stops the
//! agent with what is left of that bound in the drain bound file, after which the agent stops
//! the runs still running (`killed`, `host-stop`). The agent is the rig's (`RigAgent`): it reads
//! the file with the agent's own reader and drains for the bound or its `--drain-wait`, whichever
//! is shorter. Time is the fakes' clock, which moves only at the steps' pauses.

use std::time::Duration;

use js_agent::lifecycle::drain_bound::{DRAIN_BOUND_FILE, DrainBound};
use js_agent::update_hook::step::UPDATE_DRAIN_SECS;
use js_agent::update_hook::{Class, Clock, Outcome, Reason, Units};

use super::step_rig::{
    DRAIN_WAIT_SECS, DRAINS_NO_HANDOVER, POLL_SECS, Rig, RigAgent, START, Spy, UNIT,
};

/// What the previous release's agent prints to `--version`: it drains under the update's bound
/// and hands nothing over.
const BOUNDED: &str = "js-agent 1.3.0\nruntimes: docker crun\nstops: drain drain-bound\n";

/// The run the rig's agent holds, which never ends on its own.
const RUN: &str = "run-1";

/// A spy whose previous release's agent lists `drain-bound` and whose agent, with the
/// `--drain-wait` of the params (an hour), holds `runs`.
fn bounded<'a>(rig: &'a Rig, runs: &[&str]) -> Spy<'a> {
    let spy = Spy::new(rig);
    *spy.previous_version.borrow_mut() = Some(Ok(BOUNDED.to_owned()));
    *spy.agent.borrow_mut() = Some(RigAgent::new(UNIT, DRAIN_WAIT_SECS, runs));
    spy
}

/// An update on a host whose agent runs, with `leases` running.
fn busy(name: &str, leases: u64) -> Rig {
    let rig = Rig::new(name);
    rig.world.seed_unit(UNIT, "active", "running");
    rig.set_leases(leases);
    rig
}

/// The seconds the fakes' clock has moved since the rig began.
fn elapsed_secs(rig: &Rig) -> u64 {
    (rig.world.now_ms() - START) / 1000
}

/// The results of the runs the rig's agent stopped: the run, the outcome and the detail.
type Ended = Vec<(String, &'static str, &'static str)>;

/// What the rig's agent read of the drain bound file at the stop, and the results of the runs
/// it stopped.
fn agent_saw(spy: &Spy<'_>) -> (Option<DrainBound>, Ended) {
    let agent = spy.agent.borrow();
    let agent = agent.as_ref().expect("the rig's agent");
    (agent.read.clone(), agent.ended.clone())
}

fn killed() -> Ended {
    vec![(RUN.to_owned(), "killed", "host-stop")]
}

/// Whether the drain bound file is in the agent's state root.
fn bound_file(rig: &Rig) -> bool {
    let root = rig.world.state_root();
    root.path().join(DRAIN_BOUND_FILE).exists()
}

fn unit_state(rig: &Rig) -> String {
    let state = rig.world.show(UNIT).unwrap();
    format!("{} {}", state.active, state.sub)
}

/// The detail of a `prepare` whose wait reached the update's bound with `leases` leases running,
/// and `owed` after it when checks are owed.
fn at_bound(leases: u64, owed: &str) -> String {
    format!(
        "{DRAINS_NO_HANDOVER}; {leases} lease(s) still running at the update's drain bound of \
         {UPDATE_DRAIN_SECS} s: the cutover's stop ends them (killed, host-stop) and the lease \
         server runs them again{owed}"
    )
}

/// Asserts the update of a host whose run never ends, under an agent with `--drain-wait 3600`:
/// `prepare` waits the update's bound of 300 s on the fakes' clock and succeeds, cordon kept and
/// the run named in its detail; `cutover` asks the agent for what is left of the bound (0 s),
/// the agent stops the run (`killed`, `host-stop`, which the lease server runs again elsewhere)
/// and ends, and the stop is done one poll after the bound, not at 3600 s; the file is removed
/// once the unit is down. Catches an update drain that holds the host for the agent's whole
/// drain wait (the incident: three of five nodes out of service for 18 minutes and more).
#[test]
fn an_update_drain_ends_at_its_own_bound_not_the_agents_drain_wait() {
    let rig = busy("hook-drain-bound", 1);
    let spy = bounded(&rig, &[RUN]);

    let prepared = spy.prepare(&rig);
    assert_eq!(prepared.outcome, Outcome::Success, "{prepared:?}");
    assert_eq!(prepared.report.detail, Some(at_bound(1, "")));
    assert_eq!(elapsed_secs(&rig), UPDATE_DRAIN_SECS);
    let record = rig.record().unwrap();
    assert!(record.bounded_drain);
    assert!(record.cordon.placed);
    assert!(rig.cordon_expiry().is_some(), "the cordon is kept");

    let done = spy.cutover(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        agent_saw(&spy),
        (Some(DrainBound::Asked(Duration::ZERO)), killed())
    );
    assert_eq!(elapsed_secs(&rig), UPDATE_DRAIN_SECS + POLL_SECS);
    assert_eq!(
        spy.act_names(),
        [
            "drain_bound.request(0)".to_owned(),
            format!("units.stop({UNIT})"),
            "drain_bound.withdraw".to_owned(),
            format!("units.start({UNIT})"),
        ]
    );
    assert!(!bound_file(&rig), "withdrawn");
    assert_eq!(unit_state(&rig), "active running");
    assert_eq!(rig.host().leases, 0);
}

/// Asserts that the bound is counted from the first placement of the update's cordon: a host
/// that was idle in `prepare` and took a lease 100 s later is stopped with the 200 s left, the
/// agent drains them (the unit `deactivating` while the cutover polls) and stops the run at
/// 300 s. Catches a bound that starts again at the cutover, which would hold the host for twice
/// the bound.
#[test]
fn the_stop_asks_the_agent_for_what_is_left_of_the_bound() {
    let rig = busy("hook-drain-bound-left", 0);
    let spy = bounded(&rig, &[RUN]);
    assert_eq!(spy.prepare(&rig).outcome, Outcome::Success);
    assert_eq!(elapsed_secs(&rig), 0, "an idle host is not waited for");
    assert!(rig.record().unwrap().bounded_drain);
    rig.world.pause(Duration::from_secs(100));
    rig.set_leases(1);

    let done = spy.cutover(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        agent_saw(&spy),
        (Some(DrainBound::Asked(Duration::from_secs(200))), killed())
    );
    assert_eq!(elapsed_secs(&rig), UPDATE_DRAIN_SECS);
    assert_eq!(spy.act_names()[0], "drain_bound.request(200)");
}

/// Asserts that under an operator's cordon, which is not the update's, the bound is counted from
/// the start of each step: `prepare` waits 300 s and the stop asks for the whole bound again.
/// Catches a bound counted from a cordon the update never placed (a stamp of 0, read as long
/// passed, would kill the runs at once).
#[test]
fn under_an_operators_cordon_the_bound_counts_from_each_step() {
    let rig = busy("hook-drain-bound-operator", 1);
    rig.operator_cordons();
    let spy = bounded(&rig, &[RUN]);
    let prepared = spy.prepare(&rig);
    assert_eq!(prepared.report.detail, Some(at_bound(1, "")));
    assert!(!rig.record().unwrap().cordon.placed);

    let done = spy.cutover(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        agent_saw(&spy).0,
        Some(DrainBound::Asked(Duration::from_secs(UPDATE_DRAIN_SECS)))
    );
    assert_eq!(elapsed_secs(&rig), 2 * UPDATE_DRAIN_SECS);
}

/// Asserts that a check the running agent still owes at the bound is named in the detail beside
/// the leases, defers nothing, and does not hold the stop: the agent finishes it in its drain, or
/// its next start runs it. Catches an owed check that keeps a bounded update waiting past its
/// bound.
#[test]
fn a_check_owed_at_the_bound_is_named_and_holds_nothing() {
    let rig = busy("hook-drain-bound-owed", 0);
    rig.state_root().owe("run-7").unwrap();
    let spy = bounded(&rig, &[]);
    let prepared = spy.prepare(&rig);
    assert_eq!(prepared.outcome, Outcome::Success, "{prepared:?}");
    assert_eq!(
        prepared.report.detail,
        Some(at_bound(0, "; checks are owed for run-7"))
    );
    let done = spy.cutover(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(spy.act_names()[1], format!("units.stop({UNIT})"));
}

/// Asserts that a drain bound file that cannot be written fails the cutover before the stop:
/// the agent runs on with its run, nothing reached it, and the failure says why. Catches a stop
/// issued without the bound, which would drain for the agent's whole drain wait.
#[test]
fn a_bound_that_cannot_be_written_fails_the_stop_before_it_is_issued() {
    let rig = busy("hook-drain-bound-unwritable", 1);
    let spy = bounded(&rig, &[RUN]);
    assert_eq!(spy.prepare(&rig).outcome, Outcome::Success);
    spy.fail("drain-bound");
    let done = spy.cutover(&rig);
    assert_eq!(done.outcome, Outcome::Failure);
    assert_eq!(done.report.reason, Some(Reason::StopFailed));
    assert_eq!(done.report.class, Class::Environment);
    assert!(!done.report.reversible, "the stop was begun");
    let detail = done.report.detail.unwrap();
    assert!(
        detail.starts_with("cannot ask the agent to end its drain at the update's bound: "),
        "{detail}"
    );
    assert_eq!(spy.act_names(), ["drain_bound.request(0)"]);
    assert_eq!(agent_saw(&spy), (None, Vec::new()));
    assert_eq!(unit_state(&rig), "active running");
}

/// Asserts that a stop the unit manager refuses withdraws the bound it asked for: no stop reached
/// the agent, so a later stop (an operator's) must not find it. Catches a bound left behind
/// that would cut a later drain short.
#[test]
fn a_stop_the_unit_manager_refuses_withdraws_the_bound() {
    let rig = busy("hook-drain-bound-refused", 1);
    let spy = bounded(&rig, &[RUN]);
    assert_eq!(spy.prepare(&rig).outcome, Outcome::Success);
    spy.fail("stop");
    let done = spy.cutover(&rig);
    assert_eq!(done.outcome, Outcome::Failure);
    assert_eq!(done.report.reason, Some(Reason::StopFailed));
    assert_eq!(
        spy.act_names(),
        [
            "drain_bound.request(0)".to_owned(),
            format!("units.stop({UNIT})"),
            "drain_bound.withdraw".to_owned(),
        ]
    );
    assert!(!bound_file(&rig), "withdrawn");
}

/// Asserts that an update whose previous agent does not list `drain-bound` drains as before: the
/// record says no bound, `prepare` waits the whole `drain_wait_secs` and defers, and nothing is
/// asked of the agent. Catches a bound written for an agent that would not read it, whose stop
/// would then hold the cutover for its whole drain wait.
#[test]
fn an_agent_without_the_word_drains_for_the_drain_wait_as_before() {
    let rig = busy("hook-drain-bound-old-agent", 1);
    let spy = Spy::new(&rig);
    *spy.previous_version.borrow_mut() = Some(Ok("js-agent 1.3.0\nstops: drain\n".to_owned()));
    let done = spy.prepare(&rig);
    assert_eq!(done.outcome, Outcome::Deferred);
    assert_eq!(done.report.reason, Some(Reason::DrainBound));
    assert_eq!(elapsed_secs(&rig), DRAIN_WAIT_SECS);
    assert!(!rig.record().unwrap().bounded_drain);
    assert!(spy.act_names().is_empty());
}
