//! An update's drain bound: a stop request that finds the drain bound file in the state root
//! (the update hook writes it before it stops an agent whose update drains the host) stops the
//! runs still running once its bound has passed, or the drain wait when that is shorter; a stop
//! that finds none, or finds a file not of its form, waits the drain wait as before. The worker
//! is a real thread; the sleeper settles it around each action, and time is the waits the loop
//! asks for, never the clock.

use std::cell::RefCell;
use std::fs::{self, Permissions};
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::time::Duration;

use js_agent::lifecycle::drain_bound::{self, DRAIN_BOUND_FILE};
use js_agent::{Delivery, Drain, Exit, Handle, Session, Sleeper, Wake, Worker, drive};
use serde_json::{Value, json};

use super::fake::FakeMachine;
use super::{start, starts};
use crate::bounds::{Capped, WakeBudget};
use crate::support::{Reply, Scratch, Script, beat_ok, hello, lowest, reply, welcome};

/// What the sleeper does at its `n`th wait (counting from 0): the wake it reports.
type Act<'a> = Box<dyn FnMut(usize) -> Wake + 'a>;

/// A sleeper that settles the worker around each action.
struct Settling<'a> {
    handle: Handle,
    calls: usize,
    act: Act<'a>,
    budget: WakeBudget,
}

impl Sleeper for Settling<'_> {
    fn sleep(&mut self, _duration: Duration) -> Wake {
        self.budget.spend();
        self.handle.settle();
        let n = self.calls;
        self.calls += 1;
        let wake = (self.act)(n);
        self.handle.settle();
        wake
    }
}

/// The drain of an agent run with `--drain-wait 3600`.
const LONG: Drain = Drain {
    wait: Duration::from_secs(3600),
    settle: Duration::from_secs(30),
};

/// The state root the jobs of `dir` keep their records in (see `super::plan`).
fn state(dir: &Scratch) -> PathBuf {
    dir.path("state")
}

/// The reply that acknowledges the result of the job `job`.
fn ack_of(job: &str) -> Reply {
    reply(
        200,
        json!({ "commands": [], "job_acks": [{ "job_id": job, "ack": "ACCEPTED" }] }),
    )
}

/// A worker over `machine` running the job `r1`, which ends only when it is stopped.
fn running(dir: &Scratch, machine: &FakeMachine) -> Worker {
    let worker = start(dir, machine);
    assert_eq!(worker.try_deliver(starts(&["r1"])), Delivery::Delivered);
    assert!(worker.handle().settle());
    worker
}

/// Drives a session that looks in the state root of `dir` over `replies`, draining by `drain`,
/// with the sleeper `act`; returns how it ended, what it logged and what it sent.
fn drained(
    dir: &Scratch,
    worker: &Worker,
    drain: Drain,
    replies: Vec<Reply>,
    act: impl FnMut(usize) -> Wake,
) -> (Exit, String, Vec<(String, Value)>) {
    let root = state(dir);
    let (mut script, sent) = Script::new(replies);
    let mut session = Session::new(hello("h1"), &mut script, lowest())
        .with_jobs(worker, drain)
        .with_handover(Some(&root));
    let mut sleeper = Settling {
        handle: worker.handle(),
        calls: 0,
        act: Box::new(act),
        budget: WakeBudget::new(),
    };
    let mut log = Capped::new();
    let exit = drive(&mut session, &mut sleeper, &mut log);
    let sent = sent.borrow().clone();
    (exit, log.text(), sent)
}

/// Runs a drain of `r1` by `drain` in `worker`, with the stop request at the first wait, and
/// returns how it ended, what it logged, what it sent, and at each wait whether `r1` had been
/// stopped.
fn stop_and_watch(
    dir: &Scratch,
    machine: &FakeMachine,
    worker: &Worker,
    drain: Drain,
) -> (Exit, String, Vec<(String, Value)>, Vec<bool>) {
    let replies = vec![welcome(1), beat_ok(), beat_ok(), ack_of("r1"), beat_ok()];
    let world = machine.world.clone();
    let stopped = RefCell::new(Vec::new());
    let act = |n: usize| {
        let seen = world.log().contains(&"stop r1".to_owned());
        stopped.borrow_mut().push(seen);
        if n == 0 { Wake::Stop } else { Wake::Elapsed }
    };
    let (exit, log, sent) = drained(dir, worker, drain, replies, act);
    (exit, log, sent, stopped.into_inner())
}

/// Asserts that a stop that finds the update's bound of 10 s, in an agent whose drain wait is an
/// hour, stops the run once 10 s of heartbeats have passed: the first two heartbeats of the drain
/// say `draining` and list the run running, the stop comes at the second, the third carries the
/// result `killed` with the detail `host-stop` (which the server runs again elsewhere), and the
/// agent ends once it is acknowledged; the log says the update's bound is used. Catches an
/// update's stop that waits the whole drain wait for a run that never ends.
#[test]
fn a_stop_with_the_update_request_stops_the_runs_at_its_bound_not_the_drain_wait() {
    let dir = Scratch::new("jobs-drain-bound");
    let machine = FakeMachine::new();
    let worker = running(&dir, &machine);
    drain_bound::write(&state(&dir), 10).unwrap();
    let (exit, log, sent, stopped) = stop_and_watch(&dir, &machine, &worker, LONG);

    assert_eq!(exit, Exit::Stopped);
    assert_eq!(sent[1].1["phase"], "draining");
    assert_eq!(sent[1].1["jobs"][0]["state"], "running");
    assert_eq!(sent[3].1["jobs"][0]["result"]["outcome"], "killed");
    assert_eq!(sent[3].1["jobs"][0]["result"]["detail"], "host-stop");
    assert!(sent[4].1.get("jobs").is_none(), "{}", sent[4].1);
    assert_eq!(stopped, [false, false, true, true]);
    assert!(
        log.contains(
            "js-agent: an update drains the agent: the runs still running after 10 s are \
             stopped (killed, host-stop) and the server runs them again"
        ),
        "{log}"
    );
    assert!(
        state(&dir).join(DRAIN_BOUND_FILE).exists(),
        "the hook removes it, and the next start"
    );
}

/// Asserts that a bound longer than the agent's drain wait does not lengthen it: with the bound
/// an hour and the drain wait 10 s, the run is stopped at the second heartbeat of the drain, and
/// the log names the 10 s used. Catches a bound that outlasts the unit's stop timeout, which is
/// sized for the drain wait.
#[test]
fn a_bound_longer_than_the_drain_wait_keeps_the_drain_wait() {
    let dir = Scratch::new("jobs-drain-bound-long");
    let machine = FakeMachine::new();
    let worker = running(&dir, &machine);
    drain_bound::write(&state(&dir), 3600).unwrap();
    let short = Drain {
        wait: Duration::from_secs(10),
        settle: Duration::from_secs(30),
    };
    let (exit, log, sent, stopped) = stop_and_watch(&dir, &machine, &worker, short);

    assert_eq!(exit, Exit::Stopped);
    assert_eq!(sent[3].1["jobs"][0]["result"]["detail"], "host-stop");
    assert_eq!(stopped, [false, false, true, true]);
    assert!(log.contains("the runs still running after 10 s"), "{log}");
}

/// Drives a drain of `r1` in `worker` with an hour's drain wait through four heartbeats, the
/// second stop request at the fifth wait; returns how it ended, what it logged and whether `r1`
/// was ever stopped.
fn second_stop_ends(dir: &Scratch, machine: &FakeMachine, worker: &Worker) -> (Exit, String, bool) {
    let replies = vec![welcome(1), beat_ok(), beat_ok(), beat_ok(), beat_ok()];
    let act = |n: usize| match n {
        0 | 4 => Wake::Stop,
        _ => Wake::Elapsed,
    };
    let (exit, log, _) = drained(dir, worker, LONG, replies, act);
    let stopped = machine.world.log().contains(&"stop r1".to_owned());
    (exit, log, stopped)
}

/// Asserts that a stop with no drain bound file (an operator's, a reboot's) waits the drain
/// wait: 20 s of heartbeats into an hour's drain wait the run is still running and nothing has
/// been stopped, until a second stop request ends the drain, and the log says nothing of a bound.
/// Catches a plain stop cut short as an update's is.
#[test]
fn a_stop_without_the_update_request_still_waits_the_drain_wait() {
    let dir = Scratch::new("jobs-drain-bound-absent");
    let machine = FakeMachine::new();
    let worker = running(&dir, &machine);
    let (exit, log, stopped) = second_stop_ends(&dir, &machine, &worker);

    assert_eq!(exit, Exit::Stopped);
    assert!(!stopped, "{:?}", machine.world.log());
    assert_eq!(machine.world.alive(), 1);
    assert!(!log.contains("drain bound"), "{log}");
    assert!(!log.contains("an update drains"), "{log}");
}

/// Asserts that a drain bound file that is not of its form is no request: the drain waits its
/// whole drain wait as without one, and the log says why the file is not used. Catches a bound
/// that another user could plant to cut a drain short.
#[test]
fn a_drain_bound_file_not_of_its_form_is_no_request_and_the_log_says_why() {
    let dir = Scratch::new("jobs-drain-bound-form");
    let machine = FakeMachine::new();
    let worker = running(&dir, &machine);
    let file = state(&dir).join(DRAIN_BOUND_FILE);
    fs::write(&file, "10\n").unwrap();
    fs::set_permissions(&file, Permissions::from_mode(0o640)).unwrap();
    let (exit, log, stopped) = second_stop_ends(&dir, &machine, &worker);

    assert_eq!(exit, Exit::Stopped);
    assert!(!stopped, "{:?}", machine.world.log());
    assert!(
        log.contains(
            "js-agent: the drain bound file is not used (group or others have permission on it \
             (mode 0640)): the runs still running after the drain wait of 3600 s are stopped"
        ),
        "{log}"
    );
}
