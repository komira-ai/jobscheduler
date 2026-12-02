//! What `prepare` makes of the unit the staged release carries and `cutover` does about it: a
//! unit identical to the installed one changes nothing; a different one is recorded by the keys
//! that differ, and `cutover` on systemd waits, after the stop, for the unit's cgroup to hold no
//! process before it starts the agent. A unit that differs only in keys the new agent takes up
//! at its start (the memory keys, and `ExecStart` only in `--supervisor-memory-min`) hands the
//! runs over by stop and start instead, never in place, with no wait for an empty cgroup:
//! `a_unit_that_differs_only_in_memory_min_and_the_supervisor_memory_min_flag_hands_the_runs_over`
//! and `a_rollback_of_a_safe_unit_change_hands_the_runs_back`; a layout or root change still
//! drains: `a_unit_that_differs_in_delegate_subgroup_still_drains` and
//! `an_exec_start_that_differs_in_state_root_still_drains` (the other keys and flags are in
//! `steps_unit_keys`). And the host certificate a first install needs.

use std::fs;

use js_agent::update_hook::{
    Class, INSTALLED_MISSING, Outcome, Reason, Record, UnitRestart, Units,
};
use js_client::HostIdentity;
use serde_json::json;

use super::step_rig::{
    DRAINS_NO_HANDOVER, HOST_CERT_PATH, HOST_KEY_PATH, RETRY_AFTER_SECS, Rig, SYSTEMD_255, Spy,
    UNIT, end_state, killable, line, marks, running,
};

const SHOW: &str = "/usr/bin/systemctl show --property=TasksCurrent --value js-agent-crun.service";

/// The `systemctl show` calls of the log, in order.
fn cgroup_reads(spy: &Spy<'_>) -> usize {
    spy.log()
        .iter()
        .filter(|call| *call == &format!("run({SHOW})"))
        .count()
}

fn changed(restart: Option<UnitRestart>) -> Vec<String> {
    restart.expect("a restart plan").changed
}

/// What an agent that hands its runs over, in place too, prints to `--version`.
pub(super) const HANDS_OVER: &str =
    "js-agent 1.4.0\nruntimes: docker crun\nstops: drain handover in-place\n";

/// The `[Service]` lines of the installed crun unit that every unit of these tests shares.
pub(super) const SERVICE: &str = "Type=simple\nSlice=jobscheduler.slice\nDelegate=yes\n\
     DelegateSubgroup=supervisor\nKillMode=process\nTimeoutStopSec=3900\nRestart=always\n";

/// The `ExecStart` of the installed crun unit, before the agent kept memory for itself.
pub(super) const EXEC_START: &str = "/usr/bin/js-agent --flags-file /etc/js-agent/flags \
     --drain-wait 3600 --stop-grace 120 --crun-bin /usr/bin/crun --job-user jsjob \
     --state-root /var/lib/js-agent/state --scratch-root /var/lib/js-agent/scratch/runs";

/// A crun unit whose service runs `exec_start` and has the lines `extra` besides [`SERVICE`].
pub(super) fn crun_unit(exec_start: &str, extra: &str) -> String {
    format!(
        "[Unit]\nDescription=jobscheduler agent (crun runtime)\nAfter=network-online.target\n\n\
         [Service]\n{SERVICE}ExecStart={exec_start}\n{extra}\n[Install]\nWantedBy=multi-user.target\n"
    )
}

/// The previous release of `rig` carries the unit `old` and the staged release `new`.
pub(super) fn units(rig: &Rig, old: &str, new: &str) {
    let previous = rig.params.previous_release.clone().unwrap();
    fs::write(rig.unit_file(&previous), old).unwrap();
    fs::write(rig.unit_file(&rig.params.staged_release), new).unwrap();
}

/// A spy whose previous and staged agents both hand over in place, on Ubuntu 24.04's systemd.
pub(super) fn handing_spy(rig: &Rig) -> Spy<'_> {
    let spy = Spy::new(rig);
    *spy.version.borrow_mut() = Ok(HANDS_OVER.to_owned());
    *spy.systemd.borrow_mut() = Ok(SYSTEMD_255.to_owned());
    spy
}

/// A busy host (two leases, the agent running) whose staged unit differs from the installed one
/// only in `MemoryMin=` and the `--supervisor-memory-min` flag, as the release that added them.
fn memory_min_unit(name: &str) -> Rig {
    let rig = Rig::new(name);
    units(
        &rig,
        &crun_unit(EXEC_START, ""),
        &crun_unit(
            &format!("{EXEC_START} --supervisor-memory-min 536870912"),
            "MemoryMin=512M\n",
        ),
    );
    rig.world.seed_unit(UNIT, "active", "running");
    rig.set_leases(2);
    rig
}

/// What a prepare that hands over by stop and start says when the unit changes only in keys the
/// new agent takes up at its start.
const SAFE_HANDOVER: &str = "the cutover hands the running jobs over to the new agent: no cordon \
     and no drain; the unit changes only in keys the new agent takes up at its start with the \
     jobs left running (Service.ExecStart, Service.MemoryMin): the cutover stops the unit and \
     starts it on the new one (not in place) and does not wait for its cgroup to empty";

const REQUEST: &str = "handover.request";
const WITHDRAW: &str = "handover.withdraw";

/// A unit identical to the installed one: nothing is recorded, prepare says nothing of it, and
/// cutover never asks about the cgroup.
///
/// Catches a restart plan recorded for an unchanged unit, and a cutover that waits on a cgroup it
/// has no reason to.
#[test]
fn an_identical_staged_unit_records_no_restart_and_cutover_makes_no_cgroup_read() {
    let rig = Rig::new("hook-unit-identical");
    rig.world.seed_unit(UNIT, "active", "running");
    let spy = Spy::new(&rig);
    let done = spy.prepare(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(done.report.detail.as_deref(), Some(DRAINS_NO_HANDOVER));
    assert_eq!(rig.record().unwrap().unit_restart, None);
    assert_eq!(cgroup_reads(&spy), 0);
    rig.kill.disarm();
    let spy = Spy::new(&rig);
    let done = spy.cutover(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(cgroup_reads(&spy), 0);
    assert!(spy.log().iter().all(|call| !call.contains("systemctl")));
    assert_eq!(rig.world.ticks(), 0, "nothing is waited for");
}

/// A different unit: the record holds the keys that differ, and the success of prepare says
/// them.
///
/// Catches a plan that names the file and not the keys, a detail that does not say them, and a
/// plan that is not in the record `cutover` reads.
#[test]
fn a_different_staged_unit_is_recorded_by_the_keys_that_differ_and_prepare_says_them() {
    let rig = Rig::new("hook-unit-differs");
    rig.stage_changed_unit();
    rig.world.seed_unit(UNIT, "active", "running");
    let done = Spy::new(&rig).prepare(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        done.report.detail.as_deref(),
        Some(
            "the unit changes (Service.DelegateSubgroup, Service.ExecStart): cutover starts the agent on the new unit"
        )
    );
    assert_eq!(
        changed(rig.record().unwrap().unit_restart),
        ["Service.DelegateSubgroup", "Service.ExecStart"]
    );
    // The plan is in the file the way the earlier hook can read around: one more key.
    let value: serde_json::Value = serde_json::from_slice(&rig.record_bytes().unwrap()).unwrap();
    assert_eq!(
        value["unit_restart"],
        json!({"changed": ["Service.DelegateSubgroup", "Service.ExecStart"]})
    );
    // A rerun of prepare says it again and keeps the plan.
    rig.kill.disarm();
    let again = Spy::new(&rig).prepare(&rig);
    assert_eq!(again.report.detail, done.report.detail);
}

/// A deferral is not a success: its detail is the drain's, not the plan's.
///
/// Catches a note about the unit written over the reason a prepare was deferred.
#[test]
fn a_deferred_prepare_keeps_its_own_detail_whatever_the_unit_does() {
    let rig = Rig::new("hook-unit-differs-deferred");
    rig.stage_changed_unit();
    rig.world.seed_unit(UNIT, "active", "running");
    rig.set_leases(1);
    let done = Spy::new(&rig).prepare(&rig);
    assert_eq!(done.outcome, Outcome::Deferred, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::DrainBound));
    assert!(
        done.report
            .detail
            .unwrap()
            .starts_with("the host still held")
    );
    assert!(rig.record().unwrap().unit_restart.is_some());
}

/// A previous release that carries no unit (the agent was installed some other way) is a change
/// named so; one whose unit cannot be read is the host's fault; neither changes anything.
///
/// Catches the first release under hostkeeper being taken for an unchanged unit.
#[test]
fn a_previous_release_without_a_unit_is_a_change_and_an_unreadable_one_is_state_invalid() {
    let rig = Rig::new("hook-unit-installed-missing");
    rig.world.seed_unit(UNIT, "active", "running");
    fs::remove_file(rig.unit_file(rig.params.previous_release.as_ref().unwrap())).unwrap();
    let done = Spy::new(&rig).prepare(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        changed(rig.record().unwrap().unit_restart),
        [INSTALLED_MISSING]
    );
    assert_eq!(
        done.report.detail.as_deref(),
        Some(
            "the unit changes ((installed unit missing)): cutover starts the agent on the new unit"
        )
    );

    let rig = Rig::new("hook-unit-installed-unreadable");
    let installed = rig.unit_file(rig.params.previous_release.as_ref().unwrap());
    fs::remove_file(&installed).unwrap();
    fs::create_dir(&installed).unwrap();
    let spy = Spy::new(&rig);
    let done = spy.prepare(&rig);
    assert_eq!(done.outcome, Outcome::Failure, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::StateInvalid));
    assert!(
        done.report
            .detail
            .unwrap()
            .starts_with("cannot read the installed unit ")
    );
    assert_eq!(rig.record_bytes(), None);
}

/// A release that does not carry the unit it is to run is no artifact, for an update, for a
/// first install and on a Mac, and nothing is changed.
///
/// Catches a release without its unit let through to a cutover that restarts on nothing.
#[test]
fn a_staged_release_without_its_unit_is_a_bad_artifact_and_nothing_is_changed() {
    for (n, rig) in [
        Rig::new("hook-unit-staged-missing-update"),
        Rig::first_install("hook-unit-staged-missing-first"),
        Rig::mac("hook-unit-staged-missing-mac"),
    ]
    .into_iter()
    .enumerate()
    {
        fs::remove_file(rig.unit_file(&rig.params.staged_release)).unwrap();
        let spy = Spy::new(&rig);
        *spy.version.borrow_mut() = Ok("js-agent 1.4.0\n".to_owned());
        let done = spy.prepare(&rig);
        assert_eq!(done.outcome, Outcome::Failure, "{n}: {done:?}");
        assert_eq!(done.report.reason, Some(Reason::BadArtifact), "{n}");
        assert!(done.report.reversible, "{n}");
        assert!(
            done.report
                .detail
                .unwrap()
                .starts_with("the staged release carries no readable unit "),
            "{n}"
        );
        assert_eq!(rig.record_bytes(), None, "{n}");
        assert_eq!(rig.world.ticks(), 0, "{n}");
        assert_eq!(rig.cordon_expiry(), None, "{n}");
    }
}

/// A record the earlier hook wrote has no plan; this hook reads it, and a prepare that finds it
/// does not add a plan to it.
///
/// Catches a record of the current release that this one refuses.
#[test]
fn a_record_written_without_a_plan_is_read_and_stays_without_one() {
    let rig = Rig::new("hook-unit-old-record");
    rig.stage_changed_unit();
    rig.world.seed_unit(UNIT, "active", "running");
    let mut value = serde_json::to_value(rig.fresh_record()).unwrap();
    assert!(value.get("unit_restart").is_none());
    value["cordon"] = json!({"placed": false, "first_ms": 0, "expires_ms": 0});
    let record: Record = serde_json::from_value(value).unwrap();
    rig.put_record(&record);
    let done = Spy::new(&rig).prepare(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        done.report.detail.as_deref(),
        Some("the cutover drains the host first: the unit changes"),
        "the staged unit differs from the installed one now, which the old record never planned"
    );
    assert_eq!(rig.record().unwrap().unit_restart, None);
}

/// With a plan on systemd, cutover stops the unit and then reads the unit's task count until it
/// is zero (or `[not set]`), pausing a poll between reads, and only then starts.
///
/// Catches a start into a cgroup that still holds strays (the new `Delegate` layout needs an empty
/// one), and a wait that does not look again.
#[test]
fn cutover_with_a_changed_unit_waits_after_the_stop_for_an_empty_cgroup_before_it_starts() {
    let rig = Rig::new("hook-unit-cutover-waits");
    rig.stage_changed_unit();
    let rig = running(rig);
    let spy = Spy::new(&rig);
    spy.tasks.borrow_mut().extend([
        Ok("3\n".to_owned()),
        Ok("1\n".to_owned()),
        Ok("[not set]\n".to_owned()),
    ]);
    let done = spy.cutover(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(cgroup_reads(&spy), 3);
    assert_eq!(rig.world.ticks(), 2, "a poll between the reads");
    let log = spy.log();
    let at = |what: &str| log.iter().position(|call| call.contains(what)).unwrap();
    assert!(at("units.stop") < at("systemctl"), "{log:?}");
    assert!(at("systemctl") < at("units.start"), "{log:?}");
    assert_eq!(
        spy.act_names(),
        [
            format!("units.stop({UNIT})"),
            format!("units.start({UNIT})")
        ]
    );
}

/// A cgroup that is still busy at the stop's bound fails the cutover `unit_not_empty`, class
/// environment, irreversibly (the stop is the commit), with the count and the changed keys in
/// the words, nothing started; the rerun starts when the cgroup is empty and stops nothing.
///
/// Catches a cutover that starts into a busy cgroup, one that waits for ever, and one that
/// blames the release.
#[test]
fn a_cgroup_that_stays_busy_fails_unit_not_empty_at_the_bound_and_a_rerun_goes_on() {
    let rig = Rig::new("hook-unit-cutover-busy");
    rig.stage_changed_unit();
    let rig = running(rig);
    let spy = Spy::new(&rig);
    spy.tasks
        .borrow_mut()
        .extend(std::iter::repeat_n(Ok("5\n".to_owned()), 600));
    let done = spy.cutover(&rig);
    assert_eq!(done.outcome, Outcome::Failure, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::UnitNotEmpty));
    assert_eq!(done.report.class, Class::Environment);
    assert_eq!(line(&done)["reversible"], json!(false));
    let said = done.report.detail.as_deref().unwrap();
    assert!(said.contains("holds 5 process(es) after 4140 s"), "{said}");
    assert!(
        said.contains("Service.DelegateSubgroup, Service.ExecStart"),
        "{said}"
    );
    // The declared bound of cutover (4320 s) less the start wait (120 s) and a margin (60 s).
    assert_eq!(rig.world.ticks(), 414);
    assert_eq!(spy.act_names(), [format!("units.stop({UNIT})")]);
    assert_eq!(marks(&rig), [true, false, false]);
    let rerun = Spy::new(&rig);
    let done = rerun.cutover(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(rerun.act_names(), [format!("units.start({UNIT})")]);
}

/// A `systemctl` that fails or prints what is no count is the host's fault, said so, and the
/// start waits.
///
/// Catches a read that fails taken for an empty cgroup.
#[test]
fn a_cgroup_that_cannot_be_read_fails_the_cutover_as_an_environment_matter() {
    for (n, (printed, said)) in [
        (
            Err("no systemctl".to_owned()),
            "cannot read the tasks of js-agent-crun.service: no systemctl",
        ),
        (
            Ok("many\n".to_owned()),
            "cannot read the tasks of js-agent-crun.service: systemctl printed \"many\"",
        ),
        (
            Ok("-1\n".to_owned()),
            "cannot read the tasks of js-agent-crun.service: systemctl printed \"-1\"",
        ),
    ]
    .into_iter()
    .enumerate()
    {
        let rig = Rig::new(&format!("hook-unit-cutover-unreadable-{n}"));
        rig.stage_changed_unit();
        let rig = running(rig);
        let spy = Spy::new(&rig);
        spy.tasks.borrow_mut().push_back(printed);
        let done = spy.cutover(&rig);
        assert_eq!(done.outcome, Outcome::Failure, "{n}: {done:?}");
        assert_eq!(done.report.reason, Some(Reason::StopFailed), "{n}");
        assert_eq!(done.report.class, Class::Environment, "{n}");
        assert_eq!(done.report.detail.as_deref(), Some(said), "{n}");
        assert_eq!(spy.act_names(), [format!("units.stop({UNIT})")], "{n}");
    }
}

/// Once the start is issued the agent that runs is the new one, and a rerun does not wait for an
/// empty cgroup it is in: a changed unit's cutover run twice does nothing the second time.
///
/// Catches a rerun that waits for ever on the cgroup of the agent it started.
#[test]
fn a_rerun_after_the_start_does_not_read_the_cgroup_of_the_agent_it_started() {
    let rig = Rig::new("hook-unit-cutover-twice");
    rig.stage_changed_unit();
    let rig = running(rig);
    assert_eq!(Spy::new(&rig).cutover(&rig).outcome, Outcome::Success);
    let before = end_state(&rig);
    let spy = Spy::new(&rig);
    spy.tasks.borrow_mut().push_back(Ok("9\n".to_owned()));
    assert_eq!(spy.cutover(&rig).outcome, Outcome::Success);
    assert_eq!(cgroup_reads(&spy), 0);
    assert_eq!(spy.act_names(), Vec::<String>::new());
    assert_eq!(end_state(&rig), before);
}

/// A cutover with a plan killed at every kill point and run again ends as an uninterrupted one.
///
/// Catches a wait whose state is in the process and not the record: a kill in or after it must
/// lead to the same end.
#[test]
fn a_cutover_with_a_plan_killed_at_any_point_and_run_again_ends_as_an_uninterrupted_one() {
    let build = |name: &str| {
        let rig = Rig::new(name);
        rig.stage_changed_unit();
        running(rig)
    };
    let baseline = build("hook-unit-sweep-base");
    assert_eq!(
        Spy::new(&baseline).cutover(&baseline).outcome,
        Outcome::Success
    );
    let points = baseline.kill.points();
    let end = end_state(&baseline);
    for k in 1..=points {
        let rig = build(&format!("hook-unit-sweep-{k}"));
        rig.kill.arm(k);
        assert!(killable(|| Spy::new(&rig).cutover(&rig)).is_none(), "{k}");
        rig.kill.disarm();
        let done = Spy::new(&rig).cutover(&rig);
        assert_eq!(done.outcome, Outcome::Success, "killed at {k}: {done:?}");
        assert_eq!(end_state(&rig), end, "killed at {k}");
    }
}

/// On a Mac the plan is recorded and reported and nothing more: `bootout` empties the job, so
/// cutover reads no cgroup. A changed plist is named by its file.
///
/// Catches `systemctl` run on a Mac, and a plist change that goes unrecorded.
#[test]
fn on_a_mac_a_changed_plist_is_recorded_and_reported_and_cutover_reads_no_cgroup() {
    let rig = Rig::mac("hook-unit-mac");
    rig.stage_changed_unit();
    rig.world
        .seed_unit(super::step_rig::MAC_UNIT, "active", "running");
    let spy = Spy::new(&rig);
    *spy.version.borrow_mut() = Ok("js-agent 1.4.0\nruntimes: native\n".to_owned());
    let done = spy.prepare(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        done.report.detail.as_deref(),
        Some("the unit changes (js-agent.plist): cutover starts the agent on the new unit")
    );
    assert_eq!(
        changed(rig.record().unwrap().unit_restart),
        ["js-agent.plist"]
    );
    rig.kill.disarm();
    let spy = Spy::new(&rig);
    let done = spy.cutover(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert!(spy.log().iter().all(|call| !call.contains("systemctl")));
}

/// A unit that differs from the installed one only in `MemoryMin=` and the ExecStart flag
/// `--supervisor-memory-min`, on systemd 255 with crun and two agents that both hand over (in
/// place too): `prepare` places no cordon, records the hand-over by stop and start (not in place:
/// a program that runs again in place keeps its old command line) with the changed keys, and says
/// so with the keys; a rerun keeps it. `cutover` writes the handover file, stops the unit, removes
/// the file and starts the unit, with the jobs still running and no wait: it never reads the
/// unit's cgroup, which the runs a hand-over leaves keep busy.
///
/// Catches an update whose unit gains only a memory setting cordoning every node and draining it
/// for up to an hour, one that hands over in place (the new flag would never apply), and a
/// cutover that waits for an empty cgroup the runs it left keep busy.
#[test]
fn a_unit_that_differs_only_in_memory_min_and_the_supervisor_memory_min_flag_hands_the_runs_over() {
    let rig = memory_min_unit("hook-unit-memory-min-hands-over");
    let spy = handing_spy(&rig);
    let done = spy.prepare(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(done.report.detail.as_deref(), Some(SAFE_HANDOVER));
    assert_eq!(rig.cordon_expiry(), None, "no cordon");
    assert!(spy.log().iter().all(|call| !call.starts_with("cordon(")));
    let record = rig.record().unwrap();
    assert!(record.handover);
    assert!(!record.in_place);
    assert!(!record.cordon.placed);
    assert_eq!(
        changed(record.unit_restart.clone()),
        ["Service.ExecStart", "Service.MemoryMin"]
    );
    assert_eq!(rig.world.ticks(), 0, "nothing is waited for");
    let again = handing_spy(&rig).prepare(&rig);
    assert_eq!(again.report.detail.as_deref(), Some(SAFE_HANDOVER));
    assert_eq!(rig.record().unwrap(), record);
    rig.kill.disarm();

    let spy = Spy::new(&rig);
    spy.tasks
        .borrow_mut()
        .extend(std::iter::repeat_n(Ok("4\n".to_owned()), 600));
    let done = spy.cutover(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(line(&done)["reversible"], json!(false));
    assert_eq!(
        spy.act_names(),
        [
            REQUEST.to_owned(),
            format!("units.stop({UNIT})"),
            WITHDRAW.to_owned(),
            format!("units.start({UNIT})"),
        ]
    );
    assert_eq!(cgroup_reads(&spy), 0, "no wait for an empty cgroup");
    assert_eq!(rig.world.ticks(), 0, "nothing is waited for");
    assert_eq!(rig.cordon_expiry(), None);
    assert_eq!(rig.host().leases, 2, "the jobs run on");
    assert_eq!(marks(&rig), [true, true, true]);
}

/// A unit that differs in `DelegateSubgroup=` alone moves the agent's cgroup: it drains whatever
/// the agents list, and says the key.
///
/// Catches a layout change let through as a hand-over, whose start would find the runs in a
/// cgroup the new layout does not have.
#[test]
fn a_unit_that_differs_in_delegate_subgroup_still_drains() {
    let rig = Rig::new("hook-unit-delegate-subgroup-drains");
    units(
        &rig,
        &crun_unit(EXEC_START, ""),
        &crun_unit(EXEC_START, "").replace("DelegateSubgroup=supervisor", "DelegateSubgroup=agent"),
    );
    rig.world.seed_unit(UNIT, "active", "running");
    let done = handing_spy(&rig).prepare(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        done.report.detail.as_deref(),
        Some(
            "the unit changes (Service.DelegateSubgroup): cutover starts the agent on the new unit"
        )
    );
    let record = rig.record().unwrap();
    assert!(!record.handover);
    assert!(!record.in_place);
    assert!(record.cordon.placed);
    assert!(rig.cordon_expiry().is_some());
}

/// An `ExecStart` that differs in the state root (a root the next agent adopts runs from) drains
/// whatever the agents list, and says the key.
///
/// Catches an `ExecStart` change let through because it is only a flag, whose new agent would look
/// for the runs under another root and lose them.
#[test]
fn an_exec_start_that_differs_in_state_root_still_drains() {
    let rig = Rig::new("hook-unit-state-root-drains");
    units(
        &rig,
        &crun_unit(EXEC_START, ""),
        &crun_unit(
            &EXEC_START.replace("/var/lib/js-agent/state ", "/var/lib/js-agent/state2 "),
            "",
        ),
    );
    rig.world.seed_unit(UNIT, "active", "running");
    let done = handing_spy(&rig).prepare(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        done.report.detail.as_deref(),
        Some("the unit changes (Service.ExecStart): cutover starts the agent on the new unit")
    );
    let record = rig.record().unwrap();
    assert!(!record.handover);
    assert!(record.cordon.placed);
    assert!(rig.cordon_expiry().is_some());
}

/// The rollback of an update whose unit changed only in safe keys, verified with the jobs still
/// running: the new agent is asked to hand over and stopped (no drain, no cordon, no lease
/// waited for, no cgroup read), the request is removed once it is down, and the previous agent
/// is started and says hello.
///
/// Catches a rollback of such an update that drains the node, or stops the new agent with no
/// request, which would cut the jobs it adopted.
#[test]
fn a_rollback_of_a_safe_unit_change_hands_the_runs_back() {
    let rig = memory_min_unit("hook-unit-memory-min-rollback");
    assert_eq!(handing_spy(&rig).prepare(&rig).outcome, Outcome::Success);
    rig.kill.disarm();
    assert_eq!(Spy::new(&rig).cutover(&rig).outcome, Outcome::Success);
    assert_eq!(Spy::new(&rig).verify(&rig).outcome, Outcome::Success);
    let new_session = rig.host().session_started_ms;
    let ticks = rig.world.ticks();
    let spy = Spy::new(&rig);
    spy.tasks
        .borrow_mut()
        .extend(std::iter::repeat_n(Ok("4\n".to_owned()), 600));
    let done = spy.rollback(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        spy.act_names(),
        [
            REQUEST.to_owned(),
            format!("units.stop({UNIT})"),
            WITHDRAW.to_owned(),
            format!("units.start({UNIT})"),
        ]
    );
    assert!(spy.log().iter().all(|call| !call.starts_with("cordon(")));
    assert_eq!(cgroup_reads(&spy), 0);
    assert_eq!(rig.world.ticks(), ticks, "nothing is waited for");
    assert_eq!(rig.host().leases, 2, "the jobs run on");
    assert_ne!(rig.host().session_started_ms, new_session);
    assert_eq!(rig.host().agent_version.as_deref(), Some("1.3.0"));
    assert!(rig.record().is_none(), "the rollback finished");
}

// The host certificate a first install needs.

/// A first install whose flags file names no host certificate and key defers (75,
/// `join_token_missing`, a reason name kept as a shipped wire value, retry in
/// `defer_retry_secs`) and changes nothing: it says the flags file and what it must name, and
/// the install goes on once the flags file names them.
///
/// Catches an install that goes on without an identity (the agent would not start), and a
/// deferral that writes anything.
#[test]
fn a_first_install_whose_flags_file_names_no_host_certificate_defers_and_changes_nothing() {
    let rig = Rig::first_install("hook-identity-missing");
    let mut spy = Spy::new(&rig);
    spy.host_identity = None;
    let done = spy.prepare(&rig);
    assert_eq!(done.outcome, Outcome::Deferred, "{done:?}");
    assert_eq!(done.outcome.code(), 75);
    assert_eq!(done.report.reason, Some(Reason::JoinTokenMissing));
    assert_eq!(done.report.class, Class::Environment);
    assert_eq!(done.report.retry_after_secs, Some(RETRY_AFTER_SECS));
    assert!(done.report.reversible);
    assert_eq!(
        done.report.detail,
        Some(format!(
            "the flags file {} names no --host-cert and --host-key: a host is identified by \
             its certificate; name them to install the agent",
            rig.params.flags_file.display()
        ))
    );
    assert_eq!(rig.record_bytes(), None, "nothing is written");
    assert_eq!(rig.world.ticks(), 0);
    assert_eq!(rig.cordon_expiry(), None);
    assert!(
        spy.log().iter().all(|call| call.starts_with("run(")),
        "nothing is asked of the host"
    );
    // The flags file names them after a deferral: the next prepare goes on.
    spy.host_identity = Some(HostIdentity::new(HOST_CERT_PATH, HOST_KEY_PATH));
    let done = spy.prepare(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert!(rig.record().is_some());
}

/// Only a first install needs the host certificate: an update's host has an agent that runs,
/// and its identity is the agent's business.
///
/// Catches the check applied to an update, which would hold every update on a host whose flags
/// file cannot be read.
#[test]
fn an_update_does_not_look_for_the_host_certificate() {
    let rig = Rig::new("hook-identity-update");
    rig.world.seed_unit(UNIT, "active", "running");
    let mut spy = Spy::new(&rig);
    spy.host_identity = None;
    assert_eq!(spy.prepare(&rig).outcome, Outcome::Success);
    // The stop is the one thing nothing here reads: the unit is untouched.
    assert_eq!(
        rig.world.show(UNIT).unwrap().active,
        "active",
        "prepare stops nothing"
    );
}

/// Gives the staged release of `rig` the native package layout: its unit moves from `units/` to
/// `tree/usr/lib/systemd/system/` and its agent from `bin/` to `tree/usr/bin/`.
fn make_staged_native(rig: &Rig) {
    let staged = &rig.params.staged_release;
    let archive_unit = rig.unit_file(staged);
    let archive_agent = staged.join("bin/js-agent");
    let tree = staged.join("tree");
    fs::create_dir_all(tree.join("usr/bin")).unwrap();
    fs::create_dir_all(tree.join("usr/lib/systemd/system")).unwrap();
    fs::rename(&archive_unit, rig.unit_file(staged)).unwrap();
    fs::rename(&archive_agent, tree.join("usr/bin/js-agent")).unwrap();
}

/// A staged release that holds `tree/` is read in the native layout: the version check runs
/// `tree/usr/bin/js-agent` and its unit is `tree/usr/lib/systemd/system/<unit>`, compared with the
/// archive release that runs now (the first native update of a host that ran the archive).
///
/// Catches a native release read at the archive paths, which finds no agent and no unit, and a
/// comparison that does not read the previous release in its own layout.
#[test]
fn a_native_staged_release_is_read_from_its_tree_and_compared_with_an_archive_previous() {
    let rig = Rig::new("hook-unit-native-staged");
    // The archive unit is read before `tree/` exists, so the move below finds it.
    make_staged_native(&rig);
    let staged = rig.params.staged_release.clone();
    assert_eq!(
        rig.unit_file(&staged),
        staged.join("tree/usr/lib/systemd/system").join(UNIT)
    );
    let spy = Spy::new(&rig);
    let done = spy.prepare(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        spy.log()[0],
        format!("run({}/tree/usr/bin/js-agent --version)", staged.display())
    );
    assert_eq!(rig.record().unwrap().unit_restart, None);

    let rig = Rig::new("hook-unit-native-staged-changed");
    make_staged_native(&rig);
    rig.stage_changed_unit();
    let done = Spy::new(&rig).prepare(&rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(
        changed(rig.record().unwrap().unit_restart),
        ["Service.DelegateSubgroup", "Service.ExecStart"]
    );
}

/// A native staged release with no unit below `tree/` is refused as a release that carries no
/// unit, though an archive-style `units/` directory is beside it.
///
/// Catches a native release that falls back to the archive paths for its unit.
#[test]
fn a_native_staged_release_without_its_unit_in_the_tree_is_refused() {
    let rig = Rig::new("hook-unit-native-no-unit");
    let staged = rig.params.staged_release.clone();
    fs::create_dir_all(staged.join("tree/usr/bin")).unwrap();
    fs::rename(
        staged.join("bin/js-agent"),
        staged.join("tree/usr/bin/js-agent"),
    )
    .unwrap();
    let done = Spy::new(&rig).prepare(&rig);
    assert_eq!(done.outcome, Outcome::Failure, "{done:?}");
    assert_eq!(done.report.reason, Some(Reason::BadArtifact));
}
