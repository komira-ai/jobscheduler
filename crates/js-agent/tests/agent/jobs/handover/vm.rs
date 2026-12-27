//! The hand-over of an agent with the VM backend on: the next process does not adopt a VM but
//! destroys what it finds of one at its start, so a hand-over (in place, as the config hook asks
//! for, or at a stop) waits for every VM run to end, past `--drain-wait`, and the VM job ends
//! with its own result; a hand-over whose request asks for it, as an update of the agent's package
//! does, stops the VM runs instead (the server runs them again) and leaves the container runs; and
//! an agent that ends without a hand-over (a crash, or a second stop
//! request) leaves nothing of its VMs to the next process, which destroys them at its start and
//! holds no job for them. Every VM is the recording driver's (`FakeDriver`); the tests wait for
//! its calls and settle the worker, never for a time.

use std::sync::Arc;
use std::time::Duration;

use js_agent::lifecycle::handover;
use js_agent::vm::VmSettings;
use js_agent::{Delivery, Drain, Exit, Parked, Wake, Worker};
use js_agent_wire::{Command, HeartbeatReply, HeldState, JobStartSpec, StartKind};
use js_vm_lease::fake::{Call, FakeDriver};
use js_vm_lease::{ExecEnd, Step, VmName};
use serde_json::Value;

use super::{ANSWER, LONG, handed, phases, results, state};
use crate::jobs::fake::FakeMachine;
use crate::jobs::{STEP_NEVER, job_start, plan, starts};
use crate::support::{Reply, Scratch, beat_ok, refused, welcome};

/// A drain wait of three heartbeats (each 5 s, see `welcome`): the hand-over is held past it.
const SHORT: Drain = Drain {
    wait: Duration::from_secs(15),
    settle: Duration::from_secs(30),
};

/// How many waits the hand-over is held by the VM run before the run ends: twice the drain
/// wait's three heartbeats.
const HELD_WAITS: usize = 6;

/// The handover file of an update of the agent's package on a host with the VM backend on, as the
/// hook writes it: its last line asks the agent to stop its VM runs. An agent that does not know
/// the line reads the file as a plain request.
const STOPPING_VMS: &str = "the next stop of js-agent leaves its runs to the next process of the \
     agent instead of draining the host; the update hook writes this file and removes it\n\
     vm-runs: stop\n";

/// The VM name of the run `run_id`.
fn vm(run_id: &str) -> VmName {
    VmName::new(run_id).unwrap()
}

/// The VM settings over a driver binary and a store, both in `dir`: the backend is on.
fn settings(dir: &Scratch) -> VmSettings {
    let driver = dir.write("js-vmm", "#!/bin/sh\n", 0o755);
    let store = dir.path("vm-store");
    std::fs::create_dir_all(store.join("base")).unwrap();
    VmSettings::new(Some(&driver), Some(&store))
        .unwrap()
        .unwrap()
}

/// A worker over `machine` under `dir` with the VM backend on, whose VMs are `machine`'s.
fn start_vms(dir: &Scratch, machine: &FakeMachine) -> Worker {
    let mut plan = plan(dir, machine, STEP_NEVER);
    plan.vm = Some(settings(dir));
    match Worker::start(plan) {
        Ok(worker) => worker,
        Err(why) => panic!("the worker did not start: {why}"),
    }
}

/// The next process of the agent with the VM backend on: the first worker is gone and a second
/// one is started over the same machine (the same VMs) and state root.
fn next_process(dir: &Scratch, machine: &FakeMachine, first: Worker) -> Worker {
    drop(first);
    start_vms(dir, machine)
}

/// A reply that starts the VM job `id`.
fn vm_start(id: &str) -> HeartbeatReply {
    let spec = JobStartSpec {
        kind: StartKind::Vm,
        image: "guest@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
            .to_owned(),
        ..job_start(id)
    };
    HeartbeatReply {
        commands: vec![Command::JobStart(Box::new(spec))],
        ..HeartbeatReply::default()
    }
}

/// A worker with the VM backend on running the container jobs `containers` and, started after
/// them, the VM job `id`, whose command runs (held by `driver` until the test finishes it), with
/// the handover file written in its state root. A worker that is not closed answers a park
/// busy, VM run or not: only a hand-over closes it.
fn running_vm(
    dir: &Scratch,
    machine: &FakeMachine,
    driver: &FakeDriver,
    (containers, id): (&[&str], &str),
) -> Worker {
    let worker = start_vms(dir, machine);
    assert_eq!(worker.try_deliver(starts(containers)), Delivery::Delivered);
    assert_eq!(worker.try_deliver(vm_start(id)), Delivery::Delivered);
    assert!(worker.handle().settle());
    driver.wait_for(&vm(id), Step::Exec);
    let states: Vec<HeldState> = worker.snapshot().jobs.iter().map(|job| job.state).collect();
    assert_eq!(states, vec![HeldState::Running; containers.len() + 1]);
    assert_eq!(worker.park(ANSWER), Parked::Busy, "open");
    handover::write(&state(dir)).unwrap();
    worker
}

/// The welcome and enough accepted heartbeats for every test here.
fn replies() -> Vec<Reply> {
    let mut replies = vec![welcome(1)];
    replies.extend(std::iter::repeat_with(beat_ok).take(16));
    replies
}

/// The result of `job_id` in the last message of `sent` that carried one.
fn sent_result(sent: &[(String, Value)], job_id: &str) -> Value {
    let carried = sent.iter().rev().find_map(|(_, body)| {
        let jobs = body["jobs"].as_array()?;
        let job = jobs.iter().find(|job| job["job_id"] == job_id)?;
        job.get("result").cloned()
    });
    carried.unwrap_or_else(|| panic!("no result of {job_id} was sent: {sent:?}"))
}

/// Asserts that a hand-over in place (the config hook's: the handover file and a replace
/// request) on an agent with a container job and a VM job running waits for the VM job instead
/// of leaving it: the agent heartbeats `draining` for twice the drain wait with the VM still
/// running and both jobs listed running, stops nothing, and says once that it waits for the VM
/// run; when the VM job's command ends, the VM is collected, stopped and destroyed by this
/// process, the job's own result (succeeded, exit 0) is sent, and only then does the agent run
/// again (`Exit::Replaced`). The next process asks the driver nothing of the VM, keeps the VM
/// job's result until it is acknowledged, and adopts the container job still running. Catches a
/// hand-over that leaves a VM run to the next process, which destroys it (the job lost to a
/// config change), one that gives up on the VM at the drain wait, one that stops the VM, and
/// one that holds or stops the container jobs it can leave.
#[test]
fn a_handover_in_place_waits_for_a_vm_job_to_end_and_sends_its_result() {
    let dir = Scratch::new("jobs-handover-vm-in-place");
    let driver = Arc::new(
        FakeDriver::new()
            .holding()
            .answering(ExecEnd::Exited(0), "built", ""),
    );
    let machine = FakeMachine::new().with_vms(&driver);
    let worker = running_vm(&dir, &machine, &driver, (&["r1"], "v1"));
    let act = |n: usize| match n {
        0 => Wake::Replace,
        n if n < HELD_WAITS => {
            assert_eq!(driver.live(), 1, "the VM runs at wait {n}");
            Wake::Elapsed
        }
        HELD_WAITS => {
            driver.finish(&vm("v1"));
            driver.wait_for(&vm("v1"), Step::Stop);
            Wake::Elapsed
        }
        _ => Wake::Elapsed,
    };
    let (exit, log, sent) = handed(&dir, &worker, replies(), SHORT, act);

    assert_eq!(exit, Exit::Replaced, "{log}");
    let draining = phases(&sent).iter().filter(|p| *p == "draining").count();
    assert!(
        draining > HELD_WAITS,
        "{draining} draining heartbeats: {log}"
    );
    assert_eq!(sent[1].1["jobs"][0]["state"], "running");
    assert_eq!(sent[1].1["jobs"][1]["state"], "running");
    assert_eq!(results(&sent).first().map(String::as_str), Some("v1"));
    let result = sent_result(&sent, "v1");
    assert_eq!(result["outcome"], "succeeded", "{result}");
    assert_eq!(result["exit_code"], 0, "{result}");
    assert_eq!(
        log.matches(
            "js-agent: handing over: a VM run is waited for until it ends, however long that \
             takes: the next process cannot adopt it"
        )
        .count(),
        1,
        "{log}"
    );
    assert!(
        log.contains("js-agent: handed over: every run is left as it is to the next process"),
        "{log}"
    );
    let ran = [
        Step::Clone,
        Step::Boot,
        Step::Ready,
        Step::Exec,
        Step::Collect,
        Step::Stop,
        Step::Destroy,
    ];
    assert_eq!(driver.steps_of(&vm("v1")), ran);
    assert_eq!(driver.live(), 0);
    assert_eq!(machine.world.alive(), 1, "the container job runs on");

    let next = next_process(&dir, &machine, worker);
    assert_eq!(
        driver.steps_of(&vm("v1")),
        ran,
        "the next process destroys nothing"
    );
    let held = next.snapshot().jobs;
    let ends: Vec<(&str, Option<i32>)> = held
        .iter()
        .filter_map(|job| job.result.as_ref())
        .map(|result| (result.job_id.as_str(), result.exit_code))
        .collect();
    assert_eq!(
        ends,
        [("v1", Some(0))],
        "the result is kept until acknowledged"
    );
    let running: Vec<&str> = held
        .iter()
        .filter(|job| job.state == HeldState::Running)
        .map(|job| job.job_id.as_str())
        .collect();
    assert_eq!(running, ["r1"]);
    assert_eq!(machine.world.created(), ["r1"], "nothing is started twice");
}

/// Asserts that a hand-over whose request asks for the VM runs to be stopped, in place and at a
/// stop alike, on an agent with a container job and a VM job running, stops the VM run alone and
/// at once: the VM's command is killed by the first wait of the hand-over and the VM destroyed by
/// this process, the VM job's result (killed, `host-stop`, which the server runs again) is sent,
/// the log says so once, and the agent ends with the container job never stopped. The next
/// process adopts the container job, holds the VM job's result until it is acknowledged and finds
/// no VM to destroy. Catches an update held by a VM job for as long as that job runs, one that
/// stops the container jobs with the VM run, and a VM run left to be destroyed with no result.
#[test]
fn a_handover_asked_to_stop_the_vm_runs_stops_them_and_leaves_the_container_jobs() {
    for (name, asked, ends) in [
        ("in-place", Wake::Replace, Exit::Replaced),
        ("stop", Wake::Stop, Exit::Stopped),
    ] {
        let dir = Scratch::new(&format!("jobs-handover-vm-stopped-{name}"));
        let driver = Arc::new(FakeDriver::new().holding());
        let machine = FakeMachine::new().with_vms(&driver);
        let worker = running_vm(&dir, &machine, &driver, (&["r1"], "v1"));
        std::fs::write(state(&dir).join(handover::HANDOVER_FILE), STOPPING_VMS).unwrap();
        let act = |n: usize| match n {
            0 => asked,
            1 => {
                let killed = driver.calls().contains(&Call::Kill(vm("v1")));
                assert!(killed, "{name}: the VM run is stopped at once");
                driver.wait_for(&vm("v1"), Step::Destroy);
                Wake::Elapsed
            }
            _ => Wake::Elapsed,
        };
        let (exit, log, sent) = handed(&dir, &worker, replies(), LONG, act);

        assert_eq!(exit, ends, "{name}: {log}");
        assert_eq!(results(&sent).first().map(String::as_str), Some("v1"));
        let result = sent_result(&sent, "v1");
        assert_eq!(result["outcome"], "killed", "{name}: {result}");
        assert_eq!(result["detail"], "host-stop", "{name}: {result}");
        let told = "js-agent: handing over: the VM runs are stopped (killed, host-stop) and the \
                    server runs them again: the next process cannot adopt them";
        assert_eq!(log.matches(told).count(), 1, "{name}: {log}");
        assert!(!log.contains("a VM run is waited for"), "{name}: {log}");
        assert!(
            log.contains("js-agent: handed over: every run is left as it is to the next process"),
            "{name}: {log}"
        );
        assert_eq!(driver.live(), 0, "{name}");
        assert_eq!(machine.world.alive(), 1, "{name}: the container job runs");
        let calls = machine.world.log();
        let stopped = calls.iter().any(|call| call.starts_with("stop "));
        assert!(!stopped, "{name}: {calls:?}");

        let steps = driver.steps_of(&vm("v1"));
        let next = next_process(&dir, &machine, worker);
        assert_eq!(driver.steps_of(&vm("v1")), steps, "{name}: nothing is left");
        let held = next.snapshot().jobs;
        let ends: Vec<&str> = held
            .iter()
            .filter_map(|job| job.result.as_ref())
            .map(|result| result.job_id.as_str())
            .collect();
        assert_eq!(ends, ["v1"], "{name}: kept until acknowledged");
        let running: Vec<&str> = held
            .iter()
            .filter(|job| job.state == HeldState::Running)
            .map(|job| job.job_id.as_str())
            .collect();
        assert_eq!(running, ["r1"], "{name}");
        assert_eq!(machine.world.created(), ["r1"], "{name}: no second start");
    }
}

/// Asserts that a hand-over that stops its VM runs is bounded by the drain wait even while a VM
/// run holds it: with a wait of one heartbeat the agent asks for the stop, finds the wait passed
/// at the same look, and ends (`Exit::Replaced`), saying that the VM run is left to be destroyed.
/// Catches a VM run whose stop never succeeds holding an update for ever, as one that is waited
/// for may.
#[test]
fn a_handover_that_stops_its_vm_runs_ends_at_the_drain_wait() {
    let dir = Scratch::new("jobs-handover-vm-stop-bound");
    let driver = Arc::new(FakeDriver::new().holding());
    let machine = FakeMachine::new().with_vms(&driver);
    let worker = running_vm(&dir, &machine, &driver, (&["r1"], "v1"));
    handover::write_stopping_vms(&state(&dir)).unwrap();
    let one_beat = Drain {
        wait: Duration::from_secs(5),
        settle: Duration::from_secs(30),
    };
    let (exit, log, _) = handed(&dir, &worker, replies(), one_beat, |_| Wake::Replace);

    assert_eq!(exit, Exit::Replaced, "{log}");
    assert!(
        log.contains(
            "js-agent: handing over: a VM run still runs; the next process cannot adopt it, and \
             destroys it at its start"
        ),
        "{log}"
    );
    assert_eq!(machine.world.alive(), 1, "the container job runs on");
}

/// Asserts that a second stop request ends a hand-over the VM run holds (`Exit::Stopped`, the
/// operator's way out), saying that the VM run is left to be destroyed, and that the next
/// process then destroys that VM at its start (stopped, then destroyed: no VMM left) and holds
/// no job for it, so the server ends the job's lease. Catches a hand-over held by a VM run that
/// no stop can end, and a next process that leaves the VM of a run it cannot adopt running.
#[test]
fn a_second_stop_ends_a_handover_held_by_a_vm_run_and_the_next_process_destroys_the_vm() {
    let dir = Scratch::new("jobs-handover-vm-stop");
    let driver = Arc::new(FakeDriver::new().holding());
    let machine = FakeMachine::new().with_vms(&driver);
    let worker = running_vm(&dir, &machine, &driver, (&[], "v1"));
    let act = |n: usize| match n {
        0 | 3 => Wake::Stop,
        _ => Wake::Elapsed,
    };
    let (exit, log, sent) = handed(&dir, &worker, replies(), SHORT, act);

    assert_eq!(exit, Exit::Stopped, "{log}");
    assert!(results(&sent).is_empty());
    assert!(
        log.contains(
            "js-agent: handing over: a VM run still runs; the next process cannot adopt it, and \
             destroys it at its start"
        ),
        "{log}"
    );
    assert_eq!(driver.live(), 1, "this process stops nothing");

    let next = next_process(&dir, &machine, worker);
    assert_restarted_clean(&driver, &next, "v1");
}

/// Asserts that a server's refusal for good of an agent with a VM job running ends the agent
/// (`Exit::Fatal`) once the drain wait has passed, as with any work it cannot leave, saying that
/// the VM run is left to be destroyed and stopping nothing; the next process destroys the VM.
/// Catches an agent refused for good that never ends because a VM job runs, and one that takes
/// the VM job for a run it has handed over.
#[test]
fn a_refusal_for_good_with_a_vm_run_ends_the_agent_at_the_drain_wait() {
    let dir = Scratch::new("jobs-handover-vm-refused");
    let driver = Arc::new(FakeDriver::new().holding());
    let machine = FakeMachine::new().with_vms(&driver);
    let worker = running_vm(&dir, &machine, &driver, (&[], "v1"));
    let replies = vec![welcome(1), refused(401, "unauthorised")];
    let (exit, log, _) = handed(&dir, &worker, replies, SHORT, |_| Wake::Elapsed);

    let Exit::Fatal(fatal) = exit else {
        panic!("the server refused the agent: {exit:?}");
    };
    assert_eq!(fatal.status, 401);
    assert!(
        log.contains(
            "js-agent: handing over: a VM run still runs; the next process cannot adopt it, and \
             destroys it at its start"
        ),
        "{log}"
    );
    assert_eq!(driver.live(), 1, "this process stops nothing");

    let next = next_process(&dir, &machine, worker);
    assert_restarted_clean(&driver, &next, "v1");
}

/// Asserts that an agent that ends with a VM job running and no hand-over at all (a crash: the
/// worker is gone with its VM's command still held) leaves nothing behind once it starts again:
/// the next process stops and destroys the VM at its start, before its first heartbeat, and holds
/// no job for it. Catches a restart that leaves a VMM running or its run listed as held.
#[test]
fn a_restart_without_a_handover_leaves_no_vm_and_no_job_behind() {
    let dir = Scratch::new("jobs-restart-vm");
    let driver = Arc::new(FakeDriver::new().holding());
    let machine = FakeMachine::new().with_vms(&driver);
    let worker = start_vms(&dir, &machine);
    assert_eq!(worker.try_deliver(vm_start("v1")), Delivery::Delivered);
    assert!(worker.handle().settle());
    driver.wait_for(&vm("v1"), Step::Exec);

    let next = next_process(&dir, &machine, worker);
    assert_restarted_clean(&driver, &next, "v1");
}

/// Asserts what the next process `next` leaves of the VM of `id` that its earlier process left
/// running: the first call after the command began is the next process's stop, a destroy
/// follows, no VM runs and none is cloned, and it lists no job. (The earlier process's thread of
/// the VM, which a real process takes with it, wakes at that stop and stops and destroys the VM
/// too, in an order of its own.)
fn assert_restarted_clean(driver: &FakeDriver, next: &Worker, id: &str) {
    let steps = driver.steps_of(&vm(id));
    let exec = steps.iter().position(|step| *step == Step::Exec).unwrap();
    assert_eq!(steps.get(exec + 1), Some(&Step::Stop), "{steps:?}");
    assert!(steps[exec + 2..].contains(&Step::Destroy), "{steps:?}");
    assert_eq!(driver.live(), 0);
    assert!(driver.clones().is_empty(), "{:?}", driver.clones());
    assert!(
        next.snapshot().jobs.is_empty(),
        "{:?}",
        next.snapshot().jobs
    );
}
