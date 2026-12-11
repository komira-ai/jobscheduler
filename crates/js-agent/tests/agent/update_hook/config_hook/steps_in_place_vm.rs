//! A flags change handed over in place on a host whose flags turn the VM backend on
//! (`--vm-driver`), on the fakes: the agent's hand-over waits for every VM run to end (the
//! program run again would destroy it), so `cutover` hands over in place only to an agent that
//! lists `vm-handover`, and a request not taken within its bound defers the step (the agent may
//! be waiting for a long VM job) where it fails it on any other host.

use js_agent::update_hook::config::{CUTOVER_RETRY_SECS, Done, Reason, RunningAgent, cutover};
use js_agent::update_hook::{CUTOVER_MARGIN_SECS, Class, Outcome, START_WAIT_SECS};

use super::rig::{OnKill, Rig, Say, UNIT};

/// The bound of the wait for the request in `cutover`, from the rig's 600 s.
const CUTOVER_BOUND: u64 = 600 - START_WAIT_SECS - CUTOVER_MARGIN_SECS;

/// A rig whose agent has the VM backend on and lists `vm-handover` beside the words of a
/// hand-over in place, with the host live in session 1000 on the server.
fn vm_host(name: &str) -> Rig {
    let rig = Rig::new(name);
    rig.in_place();
    let agent = rig.agent_in_place();
    let mut running = agent.running.clone();
    running.push("vm-handover".to_owned());
    *rig.agent.borrow_mut() = Ok(RunningAgent {
        running,
        vms: true,
        ..agent
    });
    rig.lease.say(&[Say::Host("live", Some(1000))]);
    rig
}

/// The detail of `done`, which must have one.
fn detail(done: &Done) -> String {
    done.report
        .detail
        .clone()
        .unwrap_or_else(|| panic!("no detail: {done:?}"))
}

/// Asserts that a host with the VM backend on is handed over in place when the running agent
/// lists `vm-handover`: the signal is sent, the unit is never stopped, and the request is taken.
///
/// Catches a VM host whose config change stops the unit (the stop's drain would stop the VM
/// jobs at the end of `--drain-wait`) when the agent can take it in place.
#[test]
fn a_vm_host_is_handed_over_in_place_when_the_agent_waits_for_its_vm_runs() {
    let rig = vm_host("config-in-place-vm");
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(rig.calls(), ["kill"]);
    assert!(!rig.handover_file().exists());
    let record = rig.record().unwrap();
    assert!(record.in_place && record.restarted);
}

/// Asserts that on a host with the VM backend on, a request the agent has not taken within the
/// bound defers `cutover` (`stop_failed`, class environment, retried after
/// [`CUTOVER_RETRY_SECS`]) with the request left and the record saying the hand-over in place
/// is begun, so nothing is stopped; that the rerun signals again and waits again; and that it
/// succeeds once the agent has taken the request, with no stop or start.
///
/// Catches a config change failed (and rolled back) because a VM job outlasts the hook's bound,
/// and a rerun that gives up on the hand-over in place and stops the unit, ending the VM jobs.
#[test]
fn a_hand_over_in_place_held_by_vm_runs_past_the_bound_defers_the_cutover() {
    let rig = vm_host("config-in-place-vm-bound");
    rig.on_kill.set(OnKill::Ignores);
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Deferred, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::StopFailed));
    assert_eq!(done.report.class, Class::Environment);
    assert_eq!(done.report.retry_after_secs, Some(CUTOVER_RETRY_SECS));
    assert_eq!(
        detail(&done),
        format!(
            "the agent of {UNIT} has not handed its jobs over in place in {CUTOVER_BOUND} s: it \
             runs VM jobs, and its hand-over waits for them to end; the request is left for it"
        )
    );
    assert!(rig.handover_file().is_file());
    let record = rig.record().unwrap();
    assert!(record.in_place && record.restart_begun && !record.restarted);

    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Deferred, "{done:?}");
    assert_eq!(rig.calls(), ["kill", "kill"]);

    rig.on_kill.set(OnKill::Takes);
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(rig.calls(), ["kill", "kill", "kill"]);
    assert!(!rig.handover_file().exists());
    assert!(rig.record().unwrap().restarted);
}

/// Asserts that a bound that passes while the agent can no longer be looked at fails `cutover`
/// as on a host without VMs: a deferral needs the agent seen to run VMs.
///
/// Catches a cutover deferred for ever on a unit whose agent is gone.
#[test]
fn a_hand_over_past_the_bound_with_the_agent_gone_fails_the_cutover() {
    let rig = vm_host("config-in-place-vm-gone");
    rig.on_kill.set(OnKill::Ignores);
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Deferred, "{done:?}");

    *rig.agent.borrow_mut() = Err("the unit has no main process".to_owned());
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Failure, "{done:?}");
    assert_eq!(
        detail(&done),
        format!(
            "the agent of {UNIT} has not handed its jobs over in place in {CUTOVER_BOUND} s: the \
             request is left for it"
        )
    );
    assert!(rig.handover_file().is_file());
}
