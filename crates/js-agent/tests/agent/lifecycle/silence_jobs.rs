//! The job bound (`Lifecycle::stop_jobs_on_silence`, `Lifecycle::set_silence_limit`): when the
//! server's welcome carried a silence limit `L`, the agent stops every job it holds, together,
//! once the heard contact is `A = L - stop grace - 70 s` old, so none runs when the server
//! ends the jobs of its silent host. A welcome without a limit stops nothing. The clock and
//! the runtime are the fakes of this module; no test waits.

use std::cell::Cell;
use std::rc::Rc;
use std::time::Duration;

use js_agent::lifecycle::{Clock, Contact, detail};
use js_agent_wire::{HeldState, Outcome};
use serde_json::{Value, json};

use super::deferring::{Control, Deferring};
use super::fake::{NoUnixClock, UNIX_ORIGIN_MS};
use super::silence::{hold_pull, long_run, result_of, waiting_job_start};
use super::{GRACE, Harness, names};

/// The server's silence limit of these tests: 30 minutes.
const LIMIT: Duration = Duration::from_secs(1800);

/// The limit in milliseconds.
const LIMIT_MS: u64 = 1_800_000;

/// The job bound: the limit less the stop grace ([`GRACE`], 10 s) less the margin (70 s).
const JOB_BOUND_MS: u64 = LIMIT_MS - 10_000 - 70_000;

/// The result a job stopped for the silence has: killed, with the detail `silence-stop`.
fn silence_killed() -> (Outcome, Option<String>) {
    (Outcome::Killed, Some(detail::SILENCE_STOP.to_owned()))
}

/// Arms the job bound of `h`'s lifecycle on a new contact, tells it [`LIMIT`] as a welcome
/// would, and stamps the contact now. The contact is returned.
fn arm(h: &mut Harness) -> Contact {
    let heard = Contact::default();
    h.life.stop_jobs_on_silence(heard.clone());
    h.life
        .set_silence_limit(Some(LIMIT))
        .expect("the limit leaves a job bound");
    heard.heard(h.clock.now_ms());
    heard
}

/// The ids of the jobs listed as running.
fn running(h: &Harness) -> Vec<String> {
    let jobs = h.life.held_jobs().into_iter();
    jobs.filter(|job| job.state == HeldState::Running)
        .map(|job| job.job_id)
        .collect()
}

/// The ids the runtime was asked to stop, in order.
fn stopped(h: &Harness) -> Vec<String> {
    h.fake.stops().into_iter().map(|(id, _)| id).collect()
}

/// The record of the silence in the state root, as written; none when there is no file.
fn record(h: &Harness) -> Option<Value> {
    let text = std::fs::read_to_string(h.dir.path("state").join("silence.json")).ok()?;
    serde_json::from_str(&text).ok()
}

/// The retired list in the state root.
fn retired(h: &Harness) -> Value {
    let text = std::fs::read_to_string(h.dir.path("state").join("retired.json")).unwrap();
    serde_json::from_str(&text).unwrap()
}

/// A lifecycle over [`Deferring`] with the job bound armed, and the gate of its runtime.
fn deferred(name: &str) -> (Harness, Control) {
    let (mut h, gate) = Deferring::harness(name);
    arm(&mut h);
    (h, gate)
}

/// Asserts that three running jobs that ignore SIGTERM are stopped in one batch with one
/// grace when the job bound is reached, and not before: a step one millisecond short of it
/// asks nothing, the step at it hands the runtime every container in a single `stop_all`
/// with the stop grace (and asks none again by itself), a `silence-stop` finding is made for
/// each, and once the containers are gone (the runtime's kill sweep) each result is `killed`
/// with the detail `silence-stop`. It catches jobs stopped one after another (each taking its
/// grace, so the last would outlive the server's limit), a job missed by the batch, and a
/// stop made again for a job already asked.
#[test]
fn every_job_is_stopped_in_one_batch_at_the_job_bound() {
    let (mut h, gate) = deferred("jobbound-together");
    h.fake.stop_exits(false);
    for id in ["r1", "r2", "r3"] {
        h.start(long_run(id));
    }
    h.clock.advance(JOB_BOUND_MS - 1);
    let events = names(&h.life.step());
    assert!(events.is_empty(), "{events:?}");
    assert!(gate.stop_batches().is_empty());

    h.clock.advance(1);
    let events = names(&h.life.step());
    for id in ["r1", "r2", "r3"] {
        let finding = format!("finding {id} silence-stop");
        assert!(events.contains(&finding), "{events:?}");
    }
    let batches = gate.stop_batches();
    assert_eq!(batches.len(), 1, "{batches:?}");
    assert_eq!(batches[0].0.len(), 3, "every container is in the batch");
    assert_eq!(batches[0].1, GRACE, "one stop grace for all");
    assert_eq!(
        stopped(&h),
        batches[0].0,
        "each was asked once, by the batch"
    );
    assert_eq!(running(&h), ["r1", "r2", "r3"], "they ignored SIGTERM");

    for id in ["r1", "r2", "r3"] {
        h.fake.exit(id, 137);
    }
    h.life.step();
    for id in ["r1", "r2", "r3"] {
        assert_eq!(result_of(&h, id), silence_killed(), "{id}");
    }
    assert_eq!(h.fake.stops().len(), 3, "no job was stopped again");
    assert_eq!(gate.stop_batches().len(), 1);
}

/// Asserts that a running job is untouched one millisecond before the job bound and killed at
/// it, with the detail `silence-stop`, and that its fence is already in the retired list on
/// disk at the moment the runtime is asked to stop it. It catches a bound that is off by a
/// millisecond either way, and a stop made before the fence is written (a restart between
/// them would start the job again).
#[test]
fn a_running_job_is_killed_at_the_job_bound_with_its_fence_on_disk_first() {
    let (mut h, gate) = deferred("jobbound-edge");
    gate.watch_at_stop(h.dir.path("state").join("retired.json"));
    h.start(long_run("r1"));
    h.clock.advance(JOB_BOUND_MS - 1);
    assert!(names(&h.life.step()).is_empty());
    assert_eq!(running(&h), ["r1"]);
    assert!(h.fake.stops().is_empty());

    h.clock.advance(1);
    let events = names(&h.life.step());
    assert!(
        events.contains(&"finding r1 silence-stop".to_owned()),
        "{events:?}"
    );
    assert!(events.contains(&"result r1".to_owned()), "{events:?}");
    assert_eq!(result_of(&h, "r1"), silence_killed());
    let fence = json!({ "retired": [{ "job_id": "r1", "allocation_id": "lease-r1" }] });
    let at_stop = gate.watched_at_stop();
    assert_eq!(at_stop.len(), 1, "{at_stop:?}");
    let text = at_stop[0].as_deref().expect("the list was on disk");
    assert_eq!(serde_json::from_str::<Value>(text).unwrap(), fence);
    assert_eq!(retired(&h), fence);
}

/// Asserts that at the job bound a job that waits for its image ends `failed_to_start` with
/// the detail `silence-stop` and makes no container, a job whose create is under way is
/// marked and, the moment its create answers, is stopped and ends `killed` with the same
/// detail (the batch holds only the container that already runs), and a running job beside
/// them is killed. It catches a create that is left to run past the bound, a waiting job that
/// goes on to start, and a batch that names a container that does not exist yet.
#[test]
fn waiting_and_creating_jobs_are_ended_at_the_job_bound_beside_a_running_one() {
    let (mut h, gate) = deferred("jobbound-states");
    hold_pull(&h);
    gate.hold("r2");
    h.start(long_run("r1"));
    h.apply(vec![waiting_job_start("w1", "aw")]);
    assert!(
        h.start(long_run("r2")).is_empty(),
        "the create is under way"
    );
    h.clock.advance(JOB_BOUND_MS);
    let events = names(&h.life.step());
    for id in ["r1", "r2", "w1"] {
        let finding = format!("finding {id} silence-stop");
        assert!(events.contains(&finding), "{events:?}");
    }
    assert_eq!(
        result_of(&h, "w1"),
        (
            Outcome::FailedToStart,
            Some(detail::SILENCE_STOP.to_owned())
        )
    );
    assert_eq!(result_of(&h, "r1"), silence_killed());
    assert!(super::results(&h.life).iter().all(|r| r.run_id != "r2"));
    let batches = gate.stop_batches();
    assert_eq!(batches.len(), 1);
    assert_eq!(batches[0].0.len(), 1, "only the container that runs");
    let created: Vec<String> = h.fake.created().into_iter().map(|c| c.run_id).collect();
    assert_eq!(created, ["r1"], "the waiting job made no container");

    gate.release("r2");
    let events = names(&h.life.step());
    assert!(events.contains(&"result r2".to_owned()), "{events:?}");
    assert_eq!(result_of(&h, "r2"), silence_killed());
    assert_eq!(
        h.fake.stops().len(),
        2,
        "the create's container was stopped"
    );
    assert!(running(&h).is_empty());
}

/// Asserts that a job that exited by itself before the job bound keeps its own end (no
/// finding, no second result), and that one that exits between the last step and the bound
/// step is not stopped either and ends as it exited (`failed`, exit 3), while the job that
/// still runs is stopped. It catches a bound that rewrites a job's own exit as a kill.
#[test]
fn a_job_that_ended_by_itself_keeps_its_own_end_at_the_job_bound() {
    let (mut h, _gate) = deferred("jobbound-own-end");
    for id in ["r1", "r2", "r3"] {
        h.start(long_run(id));
    }
    h.fake.exit("r1", 0);
    h.life.step();
    h.clock.advance(JOB_BOUND_MS);
    h.fake.exit("r3", 3);
    let events = names(&h.life.step());
    assert!(
        !events.contains(&"finding r1 silence-stop".to_owned()),
        "{events:?}"
    );
    assert!(
        events.contains(&"finding r2 silence-stop".to_owned()),
        "{events:?}"
    );
    assert_eq!(result_of(&h, "r1"), (Outcome::Succeeded, None));
    assert_eq!(result_of(&h, "r2"), silence_killed());
    assert_eq!(result_of(&h, "r3"), (Outcome::Failed, None));
    assert_eq!(h.fake.stops().len(), 1, "only the job that ran was stopped");
}

/// Asserts that when the runtime cannot say how a container stands at the bound (the poll
/// fails once) the batch leaves it out and the step's own watch of the job stops it alone, so
/// the job still ends `killed` with `silence-stop`, and `stop_all` is never called for an empty
/// batch. It catches a job left running because the batch could not name its state.
#[test]
fn a_poll_that_fails_at_the_job_bound_leaves_the_stop_to_the_job_alone() {
    let (mut h, gate) = deferred("jobbound-poll");
    h.start(long_run("r1"));
    h.clock.advance(JOB_BOUND_MS);
    h.fake.fail("poll", 1);
    h.life.step();
    assert!(gate.stop_batches().is_empty());
    assert_eq!(h.fake.stops().len(), 1);
    assert_eq!(result_of(&h, "r1"), silence_killed());
}

/// Asserts that a run whose end the runtime holds (it has exited and its inputs are being
/// checked) is not stopped for the silence: nothing is asked of the runtime. It catches a
/// stop of a job that already ended by itself, whose failure the check is about to tell.
#[test]
fn a_run_whose_end_is_held_is_not_stopped_at_the_job_bound() {
    let (mut h, gate) = deferred("jobbound-held-end");
    h.start(long_run("r1"));
    h.fake.hold_end("r1", true);
    h.fake.exit("r1", 1);
    h.clock.advance(JOB_BOUND_MS);
    h.life.step();
    assert!(gate.stop_batches().is_empty());
    assert!(h.fake.stops().is_empty());
}

/// Asserts that a stop the runtime fails for one container of the batch is noted
/// (`stop-failed`) and that job is stopped alone by the same step, so both jobs end `killed`
/// with `silence-stop` and the batch was made once. It catches a failed stop that leaves a job
/// running past the server's limit, and one that is not retried.
#[test]
fn a_stop_that_fails_in_the_batch_is_made_again_for_that_job_alone() {
    let (mut h, gate) = deferred("jobbound-stop-fails");
    h.start(long_run("r1"));
    h.start(long_run("r2"));
    h.clock.advance(JOB_BOUND_MS);
    h.fake.fail("stop", 1);
    let events = names(&h.life.step());
    assert!(
        events.contains(&"finding r1 stop-failed".to_owned()),
        "{events:?}"
    );
    assert_eq!(gate.stop_batches().len(), 1);
    assert_eq!(gate.stop_batches()[0].0.len(), 2);
    assert_eq!(h.fake.stops().len(), 2, "r2 by the batch, r1 alone");
    assert_eq!(result_of(&h, "r1"), silence_killed());
    assert_eq!(result_of(&h, "r2"), silence_killed());
}

/// Asserts that a job the server already asked to stop, whose container ignored it, is not
/// handed to the batch again and keeps the server's reason: the bound notes its finding but
/// asks the runtime for nothing more, and the job ends `killed` with no detail. It catches a
/// second stop of a job already asked, and a reason rewritten after the server's.
#[test]
fn a_job_the_server_already_stopped_is_not_stopped_again_at_the_job_bound() {
    let (mut h, gate) = deferred("jobbound-stopped-already");
    h.fake.stop_exits(false);
    h.start(long_run("r1"));
    h.stop("r1");
    h.life.step();
    assert_eq!(h.fake.stops().len(), 1);
    h.clock.advance(JOB_BOUND_MS);
    let events = names(&h.life.step());
    assert!(
        events.contains(&"finding r1 silence-stop".to_owned()),
        "{events:?}"
    );
    assert!(gate.stop_batches().is_empty());
    assert_eq!(h.fake.stops().len(), 1);
    h.fake.exit("r1", 137);
    h.life.step();
    assert_eq!(result_of(&h, "r1"), (Outcome::Killed, None));
}

/// Asserts that with the default `stop_all` of a runtime (the fake does not override it) every
/// container is asked to stop with the stop grace, in order. It catches a default that skips
/// a container or gives it another grace.
#[test]
fn a_runtime_without_its_own_stop_all_is_stopped_one_after_another() {
    let mut h = Harness::new("jobbound-default");
    arm(&mut h);
    h.start(long_run("r1"));
    h.start(long_run("r2"));
    h.clock.advance(JOB_BOUND_MS);
    h.life.step();
    assert_eq!(h.fake.stops().len(), 2);
    assert!(h.fake.stops().iter().all(|(_, grace)| *grace == GRACE));
    assert_eq!(result_of(&h, "r1"), silence_killed());
    assert_eq!(result_of(&h, "r2"), silence_killed());
}

/// Asserts that without a limit nothing is stopped however long the silence lasts: a limit
/// cleared by a welcome that carried none, a bound armed that was never told a limit, and a
/// limit told to a lifecycle whose bound was never armed each leave the job running at ten
/// times the limit, with no finding and no stop. It catches a bound that stops jobs the
/// server will never end (the work is lost for nothing).
#[test]
fn without_a_limit_no_job_is_stopped_at_ten_times_the_bound() {
    let mut cleared = Harness::new("jobbound-cleared");
    arm(&mut cleared);
    cleared.life.set_silence_limit(None).unwrap();

    let mut never_told = Harness::new("jobbound-never-told");
    never_told.life.stop_jobs_on_silence(Contact::default());

    let mut unarmed = Harness::new("jobbound-unarmed");
    unarmed.life.set_silence_limit(Some(LIMIT)).unwrap();

    for h in [&mut cleared, &mut never_told, &mut unarmed] {
        h.start(long_run("r1"));
        h.clock.advance(10 * LIMIT_MS);
        let events = names(&h.life.step());
        assert!(events.is_empty(), "{events:?}");
        assert_eq!(running(h), ["r1"]);
        assert!(h.fake.stops().is_empty());
    }
}

/// Asserts that a limit the stop grace leaves no job bound in is refused naming
/// `--stop-grace` and the numbers, and not taken (the limit before it stays in force): with a
/// stop grace of 10 s a limit of 80 s is refused (10 s and the 70 s margin are all of it), one
/// millisecond more is taken, and none is always taken. It catches a limit accepted with no
/// time to stop in (every job would be stopped at once) and one refused a millisecond early.
#[test]
fn a_limit_the_stop_grace_leaves_no_bound_in_is_refused_and_not_taken() {
    let mut h = Harness::new("jobbound-refused");
    arm(&mut h);
    h.start(long_run("r1"));
    let refused = h
        .life
        .set_silence_limit(Some(Duration::from_millis(80_000)));
    assert_eq!(
        refused,
        Err(
            "--stop-grace: 10000 ms plus the margin of 70000 ms is not below the server's \
             silence limit of 80000 ms, so the agent could not stop its jobs before the \
             server ends them; give a shorter stop grace"
                .to_owned()
        )
    );
    assert_eq!(h.life.set_silence_limit(None), Ok(()));
    assert_eq!(
        h.life
            .set_silence_limit(Some(Duration::from_millis(80_001))),
        Ok(())
    );
    assert_eq!(h.life.set_silence_limit(Some(LIMIT)), Ok(()));
    let again = h
        .life
        .set_silence_limit(Some(Duration::from_millis(80_000)));
    assert!(again.is_err());
    h.clock.advance(JOB_BOUND_MS);
    h.life.step();
    assert_eq!(
        result_of(&h, "r1"),
        silence_killed(),
        "the limit before it stood"
    );
}

/// Asserts that `--silence-stop` above the job bound is cut, not refused: with a flag of two
/// hours and the limit of 30 minutes a start one millisecond short of the bound less a second
/// is taken and one at it is refused `silence-stop`, the cut is said once in a finding (no
/// second one at the next step), and a flag below the bound says nothing. It catches a flag
/// that keeps a host taking work it cannot finish before its jobs are stopped, one refused
/// outright, and a finding at every step.
#[test]
fn a_silence_stop_above_the_job_bound_is_cut_and_said_once() {
    let mut h = Harness::new("jobbound-clamp");
    let alive = Contact::default();
    h.life
        .stop_on_silence(Duration::from_secs(7200), alive.clone());
    arm(&mut h);
    alive.heard(h.clock.now_ms());
    let events = names(&h.life.step());
    assert_eq!(events, ["finding - silence-stop-clamped"]);
    assert!(h.life.step().is_empty(), "said once");
    h.clock.advance(JOB_BOUND_MS - 1_001);
    assert_eq!(names(&h.start(long_run("r1"))), ["started r1"]);
    h.clock.advance(1);
    assert_eq!(names(&h.start(long_run("r2"))), ["refused r2 silence-stop"]);

    let mut low = Harness::new("jobbound-no-clamp");
    let alive = Contact::default();
    low.life
        .stop_on_silence(Duration::from_secs(300), alive.clone());
    arm(&mut low);
    alive.heard(low.clock.now_ms());
    assert!(low.life.step().is_empty());
}

/// Asserts that the record of the silence is kept in the state root as the stamp advances and
/// the limit changes: the heard Unix time and the limit after the first step, the later
/// Unix time after a later stamp, an empty record once a welcome clears the limit, and no
/// file at all for a lifecycle that was never told a limit. It catches a heard time that is
/// not written (a restart would reset the count), one that is written for a server that sets
/// no limit (a synced write for every beat for nothing), and a limit that outlives its
/// clearing.
#[test]
fn the_record_of_the_silence_follows_the_stamp_and_the_limit() {
    let mut h = Harness::new("jobbound-record");
    let heard = arm(&mut h);
    h.life.step();
    assert_eq!(
        record(&h),
        Some(json!({ "heard_unix_ms": UNIX_ORIGIN_MS, "limit_ms": LIMIT_MS }))
    );
    h.clock.advance(5_000);
    heard.heard(h.clock.now_ms());
    h.life.step();
    assert_eq!(
        record(&h),
        Some(json!({ "heard_unix_ms": UNIX_ORIGIN_MS + 5_000, "limit_ms": LIMIT_MS }))
    );
    h.life.set_silence_limit(None).unwrap();
    h.life.step();
    assert_eq!(record(&h), Some(json!({})));

    let mut plain = Harness::new("jobbound-no-record");
    plain.life.stop_jobs_on_silence(Contact::default());
    plain.life.step();
    assert_eq!(record(&plain), None);
}

/// Asserts that a record that cannot be written is said once (`silence-record-failed`), tried
/// again at every step, and written once the cause is gone, with no finding then. A directory
/// stands where the temporary file goes. It catches a failure that is silent (a restart would
/// reset the count unnoticed), one said at every step, and one never tried again.
#[test]
fn a_record_that_cannot_be_written_is_said_once_and_tried_again() {
    let mut h = Harness::new("jobbound-record-fails");
    let blocker = h.dir.path("state").join("silence.json.tmp");
    std::fs::create_dir(&blocker).unwrap();
    arm(&mut h);
    let events = names(&h.life.step());
    assert_eq!(events, ["finding - silence-record-failed"]);
    assert!(h.life.step().is_empty(), "said once");
    assert_eq!(record(&h), None);
    std::fs::remove_dir(&blocker).unwrap();
    assert!(h.life.step().is_empty());
    assert!(record(&h).is_some());
}

/// Asserts that a process that starts during a silence applies the record before any hello:
/// the old process heard the server at 0 and was told [`LIMIT`]; a new one, started at ten
/// seconds before the job bound with a contact that has no stamp and told no limit, adopts the
/// running job, leaves it running until one millisecond before the bound counted from the
/// original stamp, and stops it at the bound. It catches a restart that resets the count (the
/// job would run another bound past the server's limit) and a recorded limit that is not
/// applied before a welcome.
#[test]
fn a_restart_during_the_silence_stops_an_adopted_run_at_the_original_bound() {
    let mut h = Harness::new("jobbound-restart");
    arm(&mut h);
    h.start(long_run("r1"));
    h.life.step();
    h.clock.advance(JOB_BOUND_MS - 10_000);
    h.restart().unwrap();
    h.life.stop_jobs_on_silence(Contact::default());
    assert!(names(&h.life.step()).is_empty());
    assert_eq!(running(&h), ["r1"]);
    h.clock.advance(9_999);
    assert!(names(&h.life.step()).is_empty());
    assert!(h.fake.stops().is_empty());
    h.clock.advance(1);
    let events = names(&h.life.step());
    assert!(
        events.contains(&"finding r1 silence-stop".to_owned()),
        "{events:?}"
    );
    assert_eq!(result_of(&h, "r1"), silence_killed());
}

/// Asserts that a process that starts after the job bound has passed stops an adopted run at
/// its first step, and that a welcome which tells another limit replaces the recorded one:
/// with the record of the first test's kind and a new limit of an hour told before the first
/// step, the run past the old bound is left running, and the record then holds the hour.
/// It catches a recorded limit that a welcome cannot replace, and a run left to outlive the
/// server's limit because the agent was down.
#[test]
fn a_restart_past_the_bound_stops_at_the_first_step_unless_a_welcome_tells_another_limit() {
    let mut h = Harness::new("jobbound-restart-late");
    arm(&mut h);
    h.start(long_run("r1"));
    h.life.step();
    h.clock.advance(JOB_BOUND_MS + 5_000);
    h.restart().unwrap();
    h.life.stop_jobs_on_silence(Contact::default());
    let events = names(&h.life.step());
    assert!(
        events.contains(&"finding r1 silence-stop".to_owned()),
        "{events:?}"
    );
    assert_eq!(result_of(&h, "r1"), silence_killed());

    let mut told = Harness::new("jobbound-restart-told");
    arm(&mut told);
    told.start(long_run("r1"));
    told.life.step();
    told.clock.advance(JOB_BOUND_MS + 5_000);
    told.restart().unwrap();
    told.life.set_silence_limit(Some(2 * LIMIT)).unwrap();
    told.life.stop_jobs_on_silence(Contact::default());
    assert!(names(&told.life.step()).is_empty());
    assert_eq!(running(&told), ["r1"]);
    assert_eq!(
        record(&told).and_then(|r| r["limit_ms"].as_u64()),
        Some(2 * LIMIT_MS)
    );
}

/// Asserts that a record that is missing or cannot be read is no record: a new process told
/// the limit by its first welcome counts from the moment it armed the bound, so a run it
/// adopted is left until one millisecond before that moment plus the bound and stopped at it.
/// Both a file of garbage and no file are tried. It catches a count that starts from nothing
/// (the run stopped at once) or from a time the process cannot know.
#[test]
fn a_missing_or_unreadable_record_counts_from_the_arming() {
    for contents in [None, Some("{ not json")] {
        let mut h = Harness::new("jobbound-no-record-restart");
        h.start(long_run("r1"));
        if let Some(text) = contents {
            std::fs::write(h.dir.path("state").join("silence.json"), text).unwrap();
        }
        h.clock.advance(7_000);
        h.restart().unwrap();
        h.life.stop_jobs_on_silence(Contact::default());
        h.life.set_silence_limit(Some(LIMIT)).unwrap();
        assert!(names(&h.life.step()).is_empty());
        h.clock.advance(JOB_BOUND_MS - 1);
        assert!(names(&h.life.step()).is_empty(), "{contents:?}");
        h.clock.advance(1);
        let events = names(&h.life.step());
        assert!(
            events.contains(&"finding r1 silence-stop".to_owned()),
            "{events:?}"
        );
    }
}

/// Asserts that a stamp the contact already held when the bound was armed is counted from:
/// stamped at 0 and armed a second later, the job is untouched one millisecond before the
/// bound and stopped at it, counted from the stamp. It catches a count from the arming that
/// ignores the contact.
#[test]
fn a_stamp_held_before_the_arming_is_counted_from() {
    let mut h = Harness::new("jobbound-early-stamp");
    let heard = Contact::default();
    heard.heard(0);
    h.clock.advance(1_000);
    h.life.stop_jobs_on_silence(heard);
    h.life.set_silence_limit(Some(LIMIT)).unwrap();
    h.start(long_run("r1"));
    h.clock.advance(JOB_BOUND_MS - 1_001);
    assert!(names(&h.life.step()).is_empty());
    h.clock.advance(1);
    let events = names(&h.life.step());
    assert!(
        events.contains(&"finding r1 silence-stop".to_owned()),
        "{events:?}"
    );
}

/// A clock whose own reading and Unix time a test moves apart.
#[derive(Clone, Default)]
struct Skewed {
    own: Rc<Cell<u64>>,
    unix: Rc<Cell<u64>>,
}

impl Clock for Skewed {
    fn now_ms(&self) -> u64 {
        self.own.get()
    }

    fn unix_ms(&self) -> Option<u64> {
        Some(self.unix.get())
    }
}

/// Asserts that the age of the silence is the larger of the age on the lifecycle's own clock
/// and the age by the Unix time: with the own clock standing still (a suspended machine) and
/// the Unix time moved on to one millisecond before the bound the job runs, and at the bound
/// it is stopped. It catches a count that only the lifecycle's own clock moves (a machine
/// that sleeps would keep its jobs past the server's limit).
#[test]
fn a_wall_clock_that_runs_ahead_of_a_stopped_clock_stops_the_jobs_at_the_wall_age() {
    let mut h = Harness::new("jobbound-skew");
    let clock = Skewed::default();
    clock.unix.set(UNIX_ORIGIN_MS);
    h.restart_with_clock(Box::new(clock.clone())).unwrap();
    let heard = Contact::default();
    h.life.stop_jobs_on_silence(heard.clone());
    h.life.set_silence_limit(Some(LIMIT)).unwrap();
    heard.heard(clock.now_ms());
    h.start(long_run("r1"));
    h.life.step();
    clock.unix.set(UNIX_ORIGIN_MS + JOB_BOUND_MS - 1);
    assert!(names(&h.life.step()).is_empty());
    clock.unix.set(UNIX_ORIGIN_MS + JOB_BOUND_MS);
    let events = names(&h.life.step());
    assert!(
        events.contains(&"finding r1 silence-stop".to_owned()),
        "{events:?}"
    );
    assert_eq!(result_of(&h, "r1"), silence_killed());
}

/// Asserts that a clock with no Unix time counts the age on the lifecycle's own clock alone:
/// the job runs one millisecond before the bound and is stopped at it, and a record in the
/// state root that names an old heard time is not read as an age. It catches a count that
/// needs a Unix time and so never stops anything.
#[test]
fn a_clock_with_no_unix_time_counts_the_age_on_its_own_clock() {
    let mut h = Harness::new("jobbound-no-unix");
    std::fs::write(
        h.dir.path("state").join("silence.json"),
        json!({ "heard_unix_ms": 1, "limit_ms": LIMIT_MS }).to_string(),
    )
    .unwrap();
    h.restart_with_clock(Box::new(NoUnixClock(h.clock.clone())))
        .unwrap();
    let heard = Contact::default();
    h.life.stop_jobs_on_silence(heard.clone());
    heard.heard(h.clock.now_ms());
    h.start(long_run("r1"));
    h.clock.advance(JOB_BOUND_MS - 1);
    assert!(names(&h.life.step()).is_empty());
    h.clock.advance(1);
    let events = names(&h.life.step());
    assert!(
        events.contains(&"finding r1 silence-stop".to_owned()),
        "{events:?}"
    );
}
