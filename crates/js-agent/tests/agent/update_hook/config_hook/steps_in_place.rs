//! A flags change handed over in place on the fakes: when the agent the unit runs can take the
//! files so, `cutover` and `rollback` write the handover file in the agent's state root and send
//! the unit's main process SIGHUP instead of stopping the unit, and wait until the agent has
//! taken the request; when it cannot, they stop and start the unit and say why.

use std::fs;
use std::os::unix::fs::PermissionsExt;

use js_agent::update_hook::config::{
    Done, HELLO_WAIT_SECS, Reason, Record, RunningAgent, cutover, rollback, verify,
};
use js_agent::update_hook::{
    CUTOVER_MARGIN_SECS, Class, Outcome, ROLLBACK_MARGIN_SECS, START_WAIT_SECS,
};

use super::rig::{NO_CERTIFICATE, OnKill, Rig, Say, UNIT};

/// What `cutover` and `rollback` say when the agent took the files in place.
const IN_PLACE: &str = "the agent took the files in place: its jobs were handed over to its \
     program run again, and the unit was not stopped";

/// The bound of the wait for the request in `cutover`, from the rig's 600 s.
const CUTOVER_BOUND: u64 = 600 - START_WAIT_SECS - CUTOVER_MARGIN_SECS;

/// A rig whose agent hands over in place, with the host live in session 1000 on the server.
fn in_place(name: &str) -> Rig {
    let rig = Rig::new(name);
    rig.in_place();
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

/// The words of an agent's `stops:` line, from `words`.
fn words(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

/// Asserts the whole of a flags change handed over in place: the session is recorded, the
/// handover file is written and the unit's main process is signalled (and never stopped or
/// started), the agent takes the request, the record says the hand-over was in place and done,
/// and `verify` then waits for the new session as after a restart.
///
/// Catches a flags change that stops the unit (a stop drains the host for up to an hour), a
/// signal sent with no request written (the agent would ignore it), and a hand-over in place
/// that `verify` takes for no restart at all.
#[test]
fn a_flags_change_on_an_agent_that_hands_over_in_place_signals_it_and_never_stops_the_unit() {
    let rig = in_place("config-in-place-cutover");
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(done.report.detail.as_deref(), Some(IN_PLACE));
    assert_eq!(rig.calls(), ["kill"]);
    assert!(!rig.handover_file().exists());
    let record = rig.record().unwrap();
    assert!(record.in_place && record.restart_begun && record.restarted);
    assert_eq!(record.session_started_ms, Some(1000));
    assert_eq!(rig.agent_looks.get(), 1);

    rig.lease
        .say(&[Say::Host("live", Some(1000)), Say::Host("live", Some(2000))]);
    let done = rig.run(verify);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(rig.lease.looks.get(), 3);
}

/// Asserts that a host whose flags set an egress ceiling is handed over in place when both of
/// the agent's programs list `egress-handover`.
///
/// Catches an egress ceiling that keeps a hand-over in place from ever being made.
#[test]
fn an_egress_ceiling_is_handed_over_in_place_when_both_programs_keep_the_wiring() {
    let rig = in_place("config-in-place-egress");
    *rig.agent.borrow_mut() = Ok(RunningAgent {
        egress: true,
        ..rig.agent_in_place()
    });
    let done = rig.run(cutover);
    assert_eq!(detail(&done), IN_PLACE);
    assert_eq!(rig.calls(), ["kill"]);
}

/// Asserts that each condition of a hand-over in place, when it does not hold, has the unit
/// stopped and started with no request written and no signal sent, the record saying it was
/// not in place and the detail naming the condition: an agent that cannot be looked at, one on
/// another state root or none, one that does not run its jobs on crun, a running program that
/// does not list `handover`, `in-place`, (under an egress ceiling) `egress-handover` or (with
/// the VM backend on) `vm-handover`, and a program run again that does not list `in-place` or
/// (under an egress ceiling) `egress-handover`.
///
/// Catches a hand-over in place to an agent that would ignore the signal (the cutover would wait
/// out its bound), drain at it, lose the runs' network wiring, leave its VM runs to the program
/// run again (which destroys them), or never find the request.
#[test]
fn an_agent_that_cannot_take_the_files_in_place_has_its_unit_stopped_and_started() {
    type Case = fn(&mut RunningAgent, &Rig) -> String;
    let cases: &[(&str, Case)] = &[
        ("other root", |agent, rig| {
            agent.state_root = Some("/elsewhere/state".into());
            other_root(rig)
        }),
        ("no root", |agent, rig| {
            agent.state_root = None;
            other_root(rig)
        }),
        ("not crun", |agent, _| {
            agent.crun = false;
            "the agent does not run its jobs on crun".to_owned()
        }),
        ("no handover", |agent, _| {
            agent.running = words(&["drain", "in-place"]);
            format!("{RUNNING} `handover` on its `stops:` line")
        }),
        ("no in-place", |agent, _| {
            agent.running = words(&["drain", "handover"]);
            format!("{RUNNING} `in-place` on its `stops:` line")
        }),
        ("egress, running", |agent, _| {
            agent.egress = true;
            agent.running = words(&["handover", "in-place"]);
            format!("{RUNNING} `egress-handover` on its `stops:` line")
        }),
        ("vms, running", |agent, _| {
            agent.vms = true;
            format!("{RUNNING} `vm-handover` on its `stops:` line")
        }),
        ("next, in-place", |agent, _| {
            agent.next = words(&["drain", "handover", "egress-handover"]);
            format!("{NEXT} `in-place` on its `stops:` line")
        }),
        ("egress, next", |agent, _| {
            agent.egress = true;
            agent.next = words(&["in-place"]);
            format!("{NEXT} `egress-handover` on its `stops:` line")
        }),
    ];
    for (what, case) in cases {
        let rig = in_place("config-in-place-not");
        let mut agent = rig.agent_in_place();
        let said = case(&mut agent, &rig);
        *rig.agent.borrow_mut() = Ok(agent);
        assert_restarted(&rig, what, &said);
    }
    let rig = in_place("config-in-place-no-agent");
    *rig.agent.borrow_mut() = Err("the unit has no main process".to_owned());
    assert_restarted(&rig, "no agent", "the unit has no main process");
}

/// How the detail names a running program that lacks a word.
const RUNNING: &str = "the running agent does not list";

/// How the detail names a program run again that lacks a word.
const NEXT: &str = "the program the agent runs again does not list";

/// What the detail says of an agent on a state root other than the params'.
fn other_root(rig: &Rig) -> String {
    format!(
        "the agent does not run on the state root {} the params name",
        rig.params.state_root.display()
    )
}

/// Runs `cutover` on `rig` and asserts that it stopped and started the unit, wrote no request
/// and recorded no hand-over in place, and that its detail names `why`.
fn assert_restarted(rig: &Rig, what: &str, why: &str) {
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Success, "{what}: {done:?}");
    assert_eq!(
        detail(&done),
        format!("the unit was stopped and started (not in place: {why})"),
        "{what}"
    );
    assert_eq!(rig.calls(), ["stop", "start"], "{what}");
    assert!(!rig.handover_file().exists(), "{what}");
    let record = rig.record().unwrap();
    assert!(!record.in_place && record.restarted, "{what}");
}

/// Asserts that an agent's state root that is not a private directory (missing, or open to
/// others) has the unit stopped and started, the detail saying why.
///
/// Catches a request written where the agent's own check refuses it.
#[test]
fn a_state_root_that_is_not_a_private_directory_has_the_unit_stopped_and_started() {
    for open in [false, true] {
        let rig = in_place("config-in-place-root");
        if open {
            fs::set_permissions(&rig.params.state_root, fs::Permissions::from_mode(0o755)).unwrap();
        } else {
            fs::remove_dir(&rig.params.state_root).unwrap();
        }
        let done = rig.run(cutover);
        assert_eq!(done.outcome, Outcome::Success, "open {open}: {done:?}");
        let detail = detail(&done);
        assert!(
            detail.starts_with(
                "the unit was stopped and started (not in place: the agent's state root: --state-root"
            ),
            "open {open}: {detail}"
        );
        assert_eq!(rig.calls(), ["stop", "start"], "open {open}");
    }
}

/// Asserts that a signal the unit manager refuses while the unit is active fails `cutover`
/// (`stop_failed`, class environment, irreversible marks kept) with the request left and the
/// unit untouched, and that the rerun signals again, without looking at the agent again, and
/// succeeds once the agent takes the request.
///
/// Catches a refused signal taken for a hand-over, a rerun that stops the unit of a hand-over
/// in place begun, and a request removed while no agent has taken it.
#[test]
fn a_refused_signal_fails_the_cutover_with_the_request_left_and_the_rerun_signals_again() {
    let rig = in_place("config-in-place-refused");
    rig.on_kill.set(OnKill::Refused(&[]));
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Failure, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::StopFailed));
    assert_eq!(done.report.class, Class::Environment);
    assert_eq!(
        detail(&done),
        format!(
            "cannot signal {UNIT} to hand its jobs over in place: kill is down; the request is left \
             for it"
        )
    );
    assert!(rig.handover_file().is_file());
    let record = rig.record().unwrap();
    assert!(record.in_place && record.restart_begun && !record.restarted);

    rig.on_kill.set(OnKill::Takes);
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(rig.calls(), ["kill", "kill"]);
    assert_eq!(rig.agent_looks.get(), 1);
    assert!(rig.record().unwrap().restarted);
}

/// Asserts that a signal refused with the unit not active (no agent was there to take it) has
/// the unit started, and the step succeed once it is active.
///
/// Catches a hand-over that fails on a unit whose agent had just died, which the start brings
/// back on the files in place.
#[test]
fn a_refused_signal_with_the_unit_down_starts_the_unit() {
    let rig = in_place("config-in-place-refused-down");
    rig.on_kill.set(OnKill::Refused(&[("inactive", "dead")]));
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(rig.calls(), ["kill", "start"]);
    assert!(rig.record().unwrap().restarted);
}

/// Asserts that a request the agent does not take within the stop's bound fails `cutover`
/// (`stop_failed`, class environment) with the request left for the agent, and that the rerun
/// signals again and succeeds once it is taken.
///
/// Catches an endless wait on an agent that ignores the signal, and a request withdrawn while
/// the agent may still take it.
#[test]
fn a_request_not_taken_within_the_bound_fails_the_cutover_and_is_left_for_the_agent() {
    let rig = in_place("config-in-place-bound");
    rig.on_kill.set(OnKill::Ignores);
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Failure, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::StopFailed));
    assert_eq!(done.report.class, Class::Environment);
    assert_eq!(
        detail(&done),
        format!(
            "the agent of {UNIT} has not handed its jobs over in place in {CUTOVER_BOUND} s: the \
             request is left for it"
        )
    );
    assert!(rig.handover_file().is_file());

    rig.on_kill.set(OnKill::Takes);
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(rig.calls(), ["kill", "kill"]);
}

/// What the unit goes through at its next looks: `(active, sub)` states.
type Script = &'static [(&'static str, &'static str)];

/// Asserts that a unit found not active once the agent took the request is brought up: one
/// that is down is started, one that is stopping is waited for and started, and one on its way
/// up is waited for and not started again; each step succeeds once the unit is active.
///
/// Catches an agent that ended instead of running again (or a program run again that died)
/// taken for a hand-over, and a start issued to a unit already starting.
#[test]
fn a_unit_not_active_after_the_signal_is_brought_up() {
    let cases: [(&str, Script, &[&str]); 3] = [
        ("down", &[("inactive", "dead")], &["kill", "start"]),
        (
            "stopping",
            &[("deactivating", "stop-sigterm"), ("inactive", "dead")],
            &["kill", "start"],
        ),
        (
            "starting",
            &[("activating", "start"), ("active", "running")],
            &["kill"],
        ),
    ];
    for (what, script, calls) in cases {
        let rig = in_place("config-in-place-bring-up");
        rig.on_kill.set(OnKill::Leaves(script));
        let done = rig.run(cutover);
        assert_eq!(done.outcome, Outcome::Success, "{what}: {done:?}");
        assert_eq!(rig.calls(), calls, "{what}");
        assert!(rig.record().unwrap().restarted, "{what}");
    }
}

/// Asserts that a unit that stays stopping after the signal for the stop's bound fails the
/// step as a stop does, and one that dies at its start fails it as a start does.
///
/// Catches a bring-up that waits on a unit with no end, or that takes a crash for a start.
#[test]
fn a_unit_brought_up_after_the_signal_is_judged_as_a_stop_and_a_start_are() {
    let rig = in_place("config-in-place-stuck");
    rig.on_kill
        .set(OnKill::Leaves(&[("deactivating", "stop-sigterm")]));
    let done = rig.run(cutover);
    assert_eq!(done.report.reason, Some(Reason::StopFailed), "{done:?}");
    assert_eq!(
        detail(&done),
        format!("{UNIT} is still deactivating after {CUTOVER_BOUND} s")
    );

    let rig = in_place("config-in-place-dies");
    rig.on_kill.set(OnKill::Leaves(&[("inactive", "dead")]));
    *rig.units.on_start.borrow_mut() = vec![("failed", "failed")];
    let done = rig.run(cutover);
    assert_eq!(done.report.reason, Some(Reason::StartFailed), "{done:?}");
    assert_eq!(rig.calls(), ["kill", "start"]);
}

/// Asserts that a cutover run again after the agent took the request (a run killed before it
/// marked the hand-over done) signals nothing and succeeds with the unit active, and that one
/// whose agent's state root can no longer be opened fails (`stop_failed`, class environment)
/// without stopping the unit.
///
/// Catches a rerun that hands the runs over a second time, and one that falls back to a stop
/// of a unit whose hand-over in place is begun.
#[test]
fn a_cutover_run_again_carries_on_with_the_hand_over_it_began() {
    let rig = in_place("config-in-place-rerun");
    rig.put(&Record {
        session_read: true,
        session_started_ms: Some(1000),
        restart_begun: true,
        in_place: true,
        ..rig.fresh()
    });
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(detail(&done), IN_PLACE);
    assert!(rig.calls().is_empty());
    assert_eq!(rig.agent_looks.get(), 0);
    assert!(rig.record().unwrap().restarted);

    let rig = in_place("config-in-place-rerun-root");
    rig.put(&Record {
        session_read: true,
        restart_begun: true,
        in_place: true,
        ..rig.fresh()
    });
    fs::remove_dir(&rig.params.state_root).unwrap();
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Failure, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::StopFailed));
    assert_eq!(done.report.class, Class::Environment);
    assert!(
        detail(&done).starts_with(
            "the hand-over in place is begun and the agent's state root cannot be opened: \
             --state-root"
        ),
        "{done:?}"
    );
    assert!(rig.calls().is_empty());
}

/// Asserts that a cutover run again after a run that began by stopping the unit stops and
/// starts it, without looking at the agent.
///
/// Catches a rerun that signals an agent whose unit a first run stopped.
#[test]
fn a_cutover_run_again_after_a_restart_began_restarts() {
    let rig = in_place("config-in-place-rerun-restart");
    rig.put(&Record {
        session_read: true,
        restart_begun: true,
        ..rig.fresh()
    });
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(detail(&done), "the unit was stopped and started");
    assert_eq!(rig.calls(), ["stop", "start"]);
    assert_eq!(rig.agent_looks.get(), 0);
}

/// Asserts that a request that cannot be written fails `cutover` (`stop_failed`, class
/// environment) with nothing signalled, stopped or recorded, and that the rerun once it can be
/// written writes it and signals; and that a request that cannot be looked at after the signal
/// fails the step with the unit not stopped.
///
/// Catches a signal sent with no request on disk, a rerun that takes a request never written for
/// one the agent took, and a request taken for gone because it could not be looked at.
#[test]
fn a_request_that_cannot_be_written_or_looked_at_fails_the_cutover() {
    let rig = in_place("config-in-place-unwritable");
    fs::create_dir(rig.params.state_root.join("handover.tmp")).unwrap();
    fs::write(rig.params.state_root.join("handover.tmp/x"), "").unwrap();
    let done = rig.run(cutover);
    assert_eq!(done.report.reason, Some(Reason::StopFailed), "{done:?}");
    assert_eq!(done.report.class, Class::Environment);
    assert!(
        detail(&done).starts_with(&format!(
            "cannot ask the agent of {UNIT} to hand its jobs over in place: "
        )),
        "{done:?}"
    );
    assert!(rig.calls().is_empty());
    assert!(rig.record().is_none());
    fs::remove_dir_all(rig.params.state_root.join("handover.tmp")).unwrap();
    rig.on_kill.set(OnKill::Ignores);
    let done = rig.run(cutover);
    assert_eq!(done.report.reason, Some(Reason::StopFailed), "{done:?}");
    assert_eq!(rig.calls(), ["kill"]);
    assert!(rig.handover_file().is_file());
    assert!(rig.record().unwrap().in_place);

    let rig = in_place("config-in-place-unreadable");
    rig.on_kill.set(OnKill::Breaks);
    let done = rig.run(cutover);
    assert_eq!(done.report.reason, Some(Reason::StopFailed), "{done:?}");
    assert_eq!(done.report.class, Class::Environment);
    assert!(
        detail(&done).starts_with(&format!(
            "cannot look at the request that the agent of {UNIT} hands its jobs over: "
        )),
        "{done:?}"
    );
    assert_eq!(rig.calls(), ["kill"]);
}

/// Asserts the whole of a rollback in place: the files are handed over by the signal, the unit
/// is never stopped, and the detail says so. The flags file names no host certificate, so no
/// hello is waited for.
///
/// Catches a rollback that drains the host to put the previous flags back.
#[test]
fn a_rollback_hands_the_previous_files_over_in_place() {
    let rig = in_place("config-in-place-rollback");
    rig.without_a_host_certificate();
    rig.put(&Record {
        session_read: true,
        restart_begun: true,
        restarted: true,
        in_place: true,
        ..rig.fresh()
    });
    let done = rig.run(rollback);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        detail(&done),
        format!("{IN_PLACE}; not waiting for a hello: {NO_CERTIFICATE}")
    );
    assert_eq!(rig.calls(), ["kill"]);
    assert!(rig.record().is_none());
}

/// Asserts that a rollback that cannot hand over in place after a cutover in place removes the
/// request the cutover left before it stops and starts the unit, and that a request it cannot
/// remove fails it (`stop_failed`, class environment) with the unit untouched and the record
/// kept.
///
/// Catches a stop that finds the request and hands the runs over instead of draining, which a
/// unit started with the runs still in its cgroup can refuse.
#[test]
fn a_rollback_that_cannot_hand_over_in_place_removes_the_request_before_the_stop() {
    let record = |rig: &Rig| Record {
        session_read: true,
        restart_begun: true,
        in_place: true,
        ..rig.fresh()
    };
    let rig = in_place("config-in-place-rollback-withdraw");
    rig.without_a_host_certificate();
    rig.put(&record(&rig));
    fs::write(rig.handover_file(), "left by the cutover\n").unwrap();
    *rig.agent.borrow_mut() = Err("the unit has no main process".to_owned());
    let done = rig.run(rollback);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        detail(&done),
        format!(
            "the unit was stopped and started (not in place: the unit has no main process); not \
             waiting for a hello: {NO_CERTIFICATE}"
        )
    );
    assert_eq!(rig.calls(), ["stop", "start"]);
    assert!(!rig.handover_file().exists());

    let rig = in_place("config-in-place-rollback-stuck");
    rig.put(&record(&rig));
    fs::create_dir(rig.handover_file()).unwrap();
    fs::write(rig.handover_file().join("x"), "").unwrap();
    *rig.agent.borrow_mut() = Err("the unit has no main process".to_owned());
    let done = rig.run(rollback);
    assert_eq!(done.outcome, Outcome::Failure, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::StopFailed));
    assert_eq!(done.report.class, Class::Environment);
    assert!(
        detail(&done).starts_with(
            "cannot remove the request that the agent hands its jobs over in place, so a stop \
             would not drain: "
        ),
        "{done:?}"
    );
    assert!(rig.calls().is_empty());
    assert!(rig.record().is_some());
}

/// Asserts that a rollback in place that the agent does not take within its bound fails as a
/// cutover's does, with the bound of the rollback (less the start and hello waits and its
/// margin).
///
/// Catches a rollback whose wait for the request is not bounded by its own timeout.
#[test]
fn a_rollback_in_place_not_taken_within_its_bound_fails() {
    let rig = in_place("config-in-place-rollback-bound");
    rig.put(&Record {
        session_read: true,
        restart_begun: true,
        ..rig.fresh()
    });
    rig.on_kill.set(OnKill::Ignores);
    let done = rig.run(rollback);
    let bound = 600 - START_WAIT_SECS - HELLO_WAIT_SECS - ROLLBACK_MARGIN_SECS;
    assert_eq!(done.report.reason, Some(Reason::StopFailed), "{done:?}");
    assert_eq!(
        detail(&done),
        format!(
            "the agent of {UNIT} has not handed its jobs over in place in {bound} s: the request \
             is left for it"
        )
    );
}

/// Asserts that a `cutover` that does not hand over in place removes a request a killed run
/// left before it stops the unit, and that one it cannot remove fails it (`stop_failed`, class
/// environment) with nothing stopped or recorded.
///
/// Catches a stop that finds a stale request and hands the runs over instead of draining.
#[test]
fn a_cutover_that_restarts_removes_a_request_left_before_the_stop() {
    let rig = in_place("config-in-place-stale");
    fs::write(rig.handover_file(), "left by a killed run\n").unwrap();
    *rig.agent.borrow_mut() = Err("the unit has no main process".to_owned());
    let done = rig.run(cutover);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(rig.calls(), ["stop", "start"]);
    assert!(!rig.handover_file().exists());

    let rig = in_place("config-in-place-stale-stuck");
    fs::create_dir(rig.handover_file()).unwrap();
    fs::write(rig.handover_file().join("x"), "").unwrap();
    *rig.agent.borrow_mut() = Err("the unit has no main process".to_owned());
    let done = rig.run(cutover);
    assert_eq!(done.report.reason, Some(Reason::StopFailed), "{done:?}");
    assert_eq!(done.report.class, Class::Environment);
    assert!(rig.calls().is_empty());
    assert!(rig.record().is_none());
}

/// Asserts that a unit whose state cannot be read after the signal fails the step as a read
/// of the unit does (`stop_failed`, class environment), whether the signal was sent or refused.
///
/// Catches a hand-over taken for done with the unit's state unknown.
#[test]
fn a_unit_that_cannot_be_read_after_the_signal_fails_the_cutover() {
    for on_kill in [OnKill::Takes, OnKill::Refused(&[])] {
        let rig = in_place("config-in-place-no-show");
        rig.on_kill.set(on_kill);
        rig.units.fail.borrow_mut().push("show");
        let done = rig.run(cutover);
        assert_eq!(
            done.report.reason,
            Some(Reason::StopFailed),
            "{on_kill:?}: {done:?}"
        );
        assert_eq!(done.report.class, Class::Environment, "{on_kill:?}");
        assert_eq!(
            detail(&done),
            format!("cannot read the state of {UNIT}: show failed"),
            "{on_kill:?}"
        );
        assert_eq!(rig.calls(), ["kill"], "{on_kill:?}");
    }
}
