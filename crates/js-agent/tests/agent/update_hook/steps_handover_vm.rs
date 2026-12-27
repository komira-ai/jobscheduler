//! An update on a crun host whose flags turn the VM backend on. The agent never adopts a VM run,
//! and that matters only while one runs: with none, `prepare` hands the host's runs over as on a
//! host without the backend, whatever the previous agent does with a VM run. With one, it hands
//! over when the previous agent lists `vm-stop` (at a hand-over that asks for it, it stops its VM
//! runs and leaves the container runs), and drains the host otherwise. `cutover` and `rollback`
//! ask for that in the handover file. A VM run shows as its lease cgroup, `vm-<run id>`, in the
//! `actions` cgroup of the agent's unit, which these tests make as directories in the rig's tree.

use std::cell::RefCell;
use std::fs;
use std::path::PathBuf;
use std::rc::Rc;

use js_agent::lifecycle::handover::{HANDOVER_FILE, HANDOVER_TEXT};
use js_agent::update_hook::Outcome;

use super::step_rig::{NEW_UNIT_TEXT, OnSignal, Rig, SYSTEMD_258, Spy, UNIT, UNIT_CGROUP};

/// What an agent from before `vm-stop` prints: it waits for its VM runs at every hand-over.
const WAITS: &str = "js-agent 1.3.0\nruntimes: docker crun\nstops: drain handover \
     egress-handover in-place drain-bound vm-handover\n";

/// What an agent that stops its VM runs at a hand-over that asks for it prints.
const STOPS_VMS: &str = "js-agent 1.4.0\nruntimes: docker crun\nstops: drain handover \
     egress-handover in-place drain-bound vm-handover vm-stop\n";

/// What an agent that hands over only by being stopped, and knows nothing of VM runs, prints.
const STOP_START: &str = "js-agent 1.3.0\nruntimes: docker crun\nstops: drain handover\n";

/// What an agent that takes no hand-over prints.
const DRAINS: &str = "js-agent 1.3.0\nruntimes: docker crun\nstops: drain\n";

const IN_PLACE_NOTE: &str = "the cutover hands the running jobs over in place (the unit is not \
     stopped): no cordon and no drain";

const HANDOVER_NOTE: &str =
    "the cutover hands the running jobs over to the new agent: no cordon and no drain";

const VM_RUN: &str = "the cutover drains the host first: the host's flags turn the VM backend on \
     (`--vm-driver`), or its flags file cannot be read, and a VM run runs on it (or whether one \
     does cannot be told), which an agent never adopts and which the previous release's agent \
     does not stop at a hand-over (no `vm-stop` on its `stops:` line)";

/// The `actions` cgroup of the agent's unit in the rig's tree, where the agent makes its leases.
fn actions(rig: &Rig) -> PathBuf {
    let mount = rig.tmp.path().join("sys/fs/cgroup");
    mount
        .join(UNIT_CGROUP.trim_start_matches('/'))
        .join("actions")
}

/// Makes the lease cgroup `name` of the agent, as it is while its run runs.
fn lease(rig: &Rig, name: &str) {
    fs::create_dir_all(actions(rig).join(name)).unwrap();
}

/// A busy host whose agent runs.
fn busy(name: &str) -> Rig {
    let rig = Rig::new(name);
    rig.world.seed_unit(&rig.unit, "active", "running");
    rig.set_leases(2);
    rig
}

/// A spy over `rig` with the VM backend on, whose previous agent prints `previous` and whose
/// staged agent prints [`STOPS_VMS`].
fn with_vms<'a>(rig: &'a Rig, previous: &str) -> Spy<'a> {
    let spy = Spy::new(rig);
    *spy.version.borrow_mut() = Ok(STOPS_VMS.to_owned());
    *spy.previous_version.borrow_mut() = Some(Ok(previous.to_owned()));
    spy.vms.set(true);
    spy
}

/// Asserts that `prepare` of `spy` succeeds handing over with the detail `note`: no cordon and
/// nothing waited for, with the host's jobs running on.
#[track_caller]
fn hands_over(rig: &Rig, spy: &Spy<'_>, note: &str) {
    let done = spy.prepare(rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(done.report.detail.as_deref(), Some(note));
    let record = rig.record().unwrap();
    assert!(record.handover && !record.cordon.placed && !record.bounded_drain);
    assert_eq!(rig.cordon_expiry(), None);
    assert_eq!(rig.host().leases, 2, "the jobs run on");
}

/// Asserts that `prepare` of `spy` succeeds draining the host, with the detail `note`.
#[track_caller]
fn drains(rig: &Rig, spy: &Spy<'_>, note: &str) {
    rig.set_leases(0);
    let done = spy.prepare(rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    assert_eq!(done.report.detail.as_deref(), Some(note));
    let record = rig.record().unwrap();
    assert!(!record.handover && record.cordon.placed);
}

/// Asserts that a host with the VM backend on and no VM run hands over, for a previous agent
/// without `vm-stop`: in place where both agents list it and by stop and start where they do
/// not, and whatever the agent's cgroup shows of no VM run: no `actions` cgroup, an empty one,
/// one that holds only container leases, a file whose name begins as a VM lease's (a cgroup is a
/// directory), and a unit that has no cgroup. Catches an update that drains every host whose
/// flags turn the backend on, and one whose first release with the word still drains.
#[test]
fn a_host_with_the_vm_backend_on_and_no_vm_run_hands_over() {
    for (name, previous, note) in [
        ("in-place", WAITS, IN_PLACE_NOTE),
        ("stop-start", STOP_START, HANDOVER_NOTE),
    ] {
        let rig = busy(&format!("hook-vm-none-{name}-no-actions"));
        hands_over(&rig, &with_vms(&rig, previous), note);

        let rig = busy(&format!("hook-vm-none-{name}-empty"));
        fs::create_dir_all(actions(&rig)).unwrap();
        hands_over(&rig, &with_vms(&rig, previous), note);

        let rig = busy(&format!("hook-vm-none-{name}-containers"));
        lease(&rig, "js-h1-r1");
        lease(&rig, "js-h1-vm-r2");
        fs::write(actions(&rig).join("vm-file"), "").unwrap();
        hands_over(&rig, &with_vms(&rig, previous), note);

        let rig = busy(&format!("hook-vm-none-{name}-no-cgroup"));
        lease(&rig, "vm-v1");
        let spy = with_vms(&rig, previous);
        *spy.control_group.borrow_mut() = Ok("\n".to_owned());
        hands_over(&rig, &spy, note);
    }
}

/// Asserts that a host with a VM run beside its container runs hands over when the previous
/// agent lists `vm-stop`, without asking for the unit's cgroup, and drains, with the cause in
/// full, when it does not. Catches a VM run handed to an agent that destroys it with no result,
/// and a VM run that costs the host's container jobs where the agent can stop it alone.
#[test]
fn a_live_vm_run_drains_the_host_only_when_the_previous_agent_does_not_stop_it() {
    let rig = busy("hook-vm-live-stops");
    lease(&rig, "js-h1-r1");
    lease(&rig, "vm-v1");
    let spy = with_vms(&rig, STOPS_VMS);
    hands_over(&rig, &spy, IN_PLACE_NOTE);
    let asked = spy
        .log()
        .iter()
        .any(|call| call.contains("--property=ControlGroup"));
    assert!(!asked, "{:?}", spy.log());

    for (name, previous) in [("in-place", WAITS), ("stop-start", STOP_START)] {
        let rig = busy(&format!("hook-vm-live-{name}"));
        lease(&rig, "js-h1-r1");
        lease(&rig, "vm-v1");
        drains(&rig, &with_vms(&rig, previous), VM_RUN);
    }
}

/// Asserts that whether a VM run runs is taken as yes when it cannot be told: `systemctl` does
/// not answer, it prints something that is no cgroup path, or the `actions` cgroup cannot be
/// listed. An agent that lists `vm-stop` hands over all the same. Catches a VM run handed to an
/// agent that destroys it because a reading failed.
#[test]
fn a_vm_run_that_cannot_be_ruled_out_counts_as_one() {
    let broken: [(&str, Result<&str, &str>); 2] = [
        ("no-answer", Err("systemctl is down")),
        ("no-path", Ok("[not set]\n")),
    ];
    for (name, answer) in broken {
        for (previous, note) in [(WAITS, None), (STOPS_VMS, Some(IN_PLACE_NOTE))] {
            let rig = busy(&format!("hook-vm-unknown-{name}-{}", note.is_some()));
            let spy = with_vms(&rig, previous);
            *spy.control_group.borrow_mut() = answer.map(str::to_owned).map_err(str::to_owned);
            match note {
                Some(note) => hands_over(&rig, &spy, note),
                None => drains(&rig, &spy, VM_RUN),
            }
        }
    }

    let rig = busy("hook-vm-unknown-unlisted");
    fs::create_dir_all(actions(&rig).parent().unwrap()).unwrap();
    fs::write(actions(&rig), "not a directory").unwrap();
    drains(&rig, &with_vms(&rig, WAITS), VM_RUN);
}

/// Asserts that the other conditions of a hand-over hold on a host with the VM backend on as on
/// one without, with no VM run and with one, and that the detail names them: a unit changed in a
/// key a start does not take up, a previous agent without `handover`, one without
/// `egress-handover` under an egress ceiling, and a systemd 258 with agents that do not both hand
/// over in place. Catches a VM backend that hides or lifts another cause.
#[test]
fn the_other_conditions_of_a_handover_hold_with_the_vm_backend_on() {
    for vm_run in [false, true] {
        let host = |name: &str| {
            let rig = busy(&format!("hook-vm-other-{name}-{vm_run}"));
            if vm_run {
                lease(&rig, "vm-v1");
            }
            rig
        };
        let rig = host("unit");
        fs::write(rig.unit_file(&rig.params.staged_release), NEW_UNIT_TEXT).unwrap();
        cause(&rig, &with_vms(&rig, STOPS_VMS), "the unit changes (");

        let rig = host("no-handover");
        cause(
            &rig,
            &with_vms(&rig, DRAINS),
            "the cutover drains the host first: the previous release's agent does not hand its jobs over",
        );

        let rig = host("egress");
        let spy = with_vms(&rig, "js-agent 1.3.0\nstops: drain handover vm-stop\n");
        spy.egress.set(true);
        cause(
            &rig,
            &spy,
            "the cutover drains the host first: the host has an egress ceiling",
        );

        let rig = host("systemd");
        let spy = with_vms(&rig, "js-agent 1.3.0\nstops: drain handover vm-stop\n");
        *spy.systemd.borrow_mut() = Ok(SYSTEMD_258.to_owned());
        cause(
            &rig,
            &spy,
            "the cutover drains the host first: the host's systemd starts a service's first",
        );
    }
}

/// Asserts that `prepare` of `spy` drains, with a detail that begins with `why`.
#[track_caller]
fn cause(rig: &Rig, spy: &Spy<'_>, why: &str) {
    rig.set_leases(0);
    let done = spy.prepare(rig);
    assert_eq!(done.outcome, Outcome::Success, "{done:?}");
    let detail = done.report.detail.unwrap();
    assert!(detail.starts_with(why), "{detail}");
    assert!(!rig.record().unwrap().handover);
}

/// Asserts that a host whose flags do not turn the VM backend on is not asked for its cgroup:
/// it hands over with a directory named as a VM lease in the unit's `actions` cgroup.
#[test]
fn a_host_without_the_vm_backend_is_not_looked_at_for_vm_runs() {
    let rig = busy("hook-vm-off");
    lease(&rig, "vm-v1");
    let spy = with_vms(&rig, WAITS);
    spy.vms.set(false);
    hands_over(&rig, &spy, IN_PLACE_NOTE);
    let log = spy.log();
    assert!(!log.iter().any(|call| call.contains("ControlGroup")));
}

/// Asserts what the agent finds in its state root when the request reaches it, at the cutover
/// and at the rollback after it, in place and by stop and start: with the VM backend on, the
/// text of every request and a last line that asks for the VM runs to be stopped; with it off,
/// the plain request. Catches an agent that is never asked, and so waits for a VM job for as
/// long as it runs.
#[test]
fn the_request_asks_for_the_vm_runs_to_be_stopped_when_the_vm_backend_is_on() {
    let stopping = format!("{HANDOVER_TEXT}vm-runs: stop\n");
    for (way, words) in [("in-place", STOPS_VMS), ("stop-start", STOP_START)] {
        for (vms, text) in [(true, stopping.as_str()), (false, HANDOVER_TEXT)] {
            let rig = busy(&format!("hook-vm-request-{way}-{vms}"));
            let spy = || {
                let spy = with_vms(&rig, words);
                // The staged agent takes the hand-over as the previous one does, and is the target.
                *spy.version.borrow_mut() = Ok(words.replace("1.3.0", "1.4.0"));
                spy.vms.set(vms);
                spy
            };
            let done = spy().prepare(&rig);
            assert_eq!(done.outcome, Outcome::Success, "{way} prepare: {done:?}");
            for step in ["cutover", "rollback"] {
                let spy = spy();
                let read = reading(&rig, &spy);
                let done = match step {
                    "cutover" => spy.cutover(&rig),
                    _ => spy.rollback(&rig),
                };
                assert_eq!(done.outcome, Outcome::Success, "{way} {step}: {done:?}");
                assert_eq!(read(), [text], "{way} {step} {vms}");
            }
        }
    }
}

/// Makes the agent of `rig` take a request, in place or at a stop, one pause after it was made,
/// and returns what tells the texts of the requests it found.
fn reading<'a>(rig: &'a Rig, spy: &Spy<'a>) -> impl Fn() -> Vec<String> + use<'a> {
    let texts = Rc::new(RefCell::new(Vec::new()));
    let seen = Rc::clone(&texts);
    let file = rig.state_root().path().join(HANDOVER_FILE);
    spy.on_signal.set(OnSignal::Ignores);
    *spy.stop_leaves.borrow_mut() = Some(("deactivating", "stop-sigterm"));
    spy.on_pause(move |spy, _| {
        let Ok(text) = fs::read_to_string(&file) else {
            return;
        };
        if !seen.borrow().is_empty() {
            return;
        }
        seen.borrow_mut().push(text);
        let in_place = spy.act_names().iter().any(|act| act.contains("SIGHUP"));
        if in_place {
            fs::remove_file(&file).unwrap();
            spy.world.hello_again().unwrap();
        } else {
            spy.world.seed_unit(UNIT, "inactive", "dead");
        }
    });
    move || texts.borrow().clone()
}
