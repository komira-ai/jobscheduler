//! The fence of a job start, the job id with the allocation id: a start whose fence is
//! retired runs nothing and books nothing, the same job under a new allocation runs, and
//! the fences retired by a stop, or by a silence that ends a waiting start, are in the state
//! root before the end is reported and survive a restart. A stop that a stale listing of an
//! ended attempt brought retires no fence of the job's later attempt.

use std::fs;
use std::path::PathBuf;

use js_agent::lifecycle::Clock;
use js_agent_wire::{Command, Outcome, StopReason, refusal};
use serde_json::{Value, json};

use super::silence::{
    BOUND_MS, fenced, hold_pull, job_start, not_started, result_of, waiting_job_start,
};
use super::{Harness, names, reply_json};

/// The retired list's file.
fn retired_file(h: &Harness) -> PathBuf {
    h.dir.path("state").join("retired.json")
}

/// The retired list as its file says it.
fn retired_list(h: &Harness) -> Value {
    serde_json::from_str(&fs::read_to_string(retired_file(h)).unwrap()).unwrap()
}

/// Applies a reply that acknowledges the result of the job `job_id`.
fn ack_job(h: &mut Harness, job_id: &str) -> Vec<String> {
    let reply = reply_json(&json!({ "job_acks": [{ "job_id": job_id, "ack": "ACCEPTED" }] }));
    names(&h.life.apply(&reply))
}

/// The run ids of the containers created, in order.
fn created(h: &Harness) -> Vec<String> {
    h.fake.created().into_iter().map(|c| c.run_id).collect()
}

/// A harness in which the job `j1` ran under `a1`, ended and had its result acknowledged:
/// its fence is retired.
fn ended_job(name: &str) -> Harness {
    let mut h = Harness::new(name);
    h.apply(vec![job_start("j1", "a1")]);
    h.fake.exit("j1", 0);
    h.life.step();
    ack_job(&mut h, "j1");
    assert!(h.life.held_jobs().is_empty());
    h
}

/// Asserts that a job that ran and ended, its result acknowledged, is not run again by the
/// same start: the event is `FenceRetired`, the runtime is asked for nothing, and nothing
/// is booked (the whole offer is free, no slot is held, no scratch directory is made). It
/// catches a start of a finished job that runs it twice, and a fence check placed after
/// the admission, which would book the start before refusing it.
#[test]
fn a_start_with_a_retired_fence_is_refused() {
    let mut h = ended_job("fence-retired");
    let calls = h.log.borrow().len();
    let events = names(&h.apply(vec![job_start("j1", "a1")]));
    assert_eq!(events, ["skipped j1 FenceRetired"]);
    assert_eq!(created(&h), ["j1"]);
    assert_eq!(h.log.borrow().len(), calls, "no call to the runtime");
    assert_eq!(h.life.free(), h.config.capacity);
    assert!(h.life.busy_slots().is_empty());
    assert!(!h.scratch_of("j1").exists());
    assert!(h.life.held_jobs().is_empty());
}

/// Asserts that the same job under a new allocation is a new fence: after `j1` under `a1`
/// ended and was acknowledged, its start under `a2` runs, and the start under `a1` stays
/// refused beside it. It catches a retired set keyed by the job id alone, which would
/// refuse a job the server placed here again.
#[test]
fn the_same_job_with_a_new_allocation_is_accepted() {
    let mut h = ended_job("fence-new-allocation");
    let events = names(&h.apply(vec![job_start("j1", "a2")]));
    assert_eq!(events, ["started j1"]);
    assert_eq!(created(&h), ["j1", "j1"]);
    h.fake.exit("j1", 0);
    h.life.step();
    ack_job(&mut h, "j1");
    // One reply names a job once (the wire refuses a repeated job id), so each start comes
    // in a reply of its own, as the server resends them.
    for allocation in ["a1", "a2"] {
        let events = names(&h.apply(vec![job_start("j1", allocation)]));
        assert_eq!(events, ["skipped j1 FenceRetired"], "{allocation}");
    }
    assert_eq!(created(&h).len(), 2);
}

/// Asserts that a stop retires the fence so that a late start never runs: a stop of a job
/// the agent does not hold, then its start, runs nothing (`FenceRetired`); a stop of a job
/// it holds puts the job with its allocation in the retired list on disk in the same call,
/// before the step that reports the stop; and a waiting job a silence ended, once contact
/// is back and its result acknowledged, is not run by its start sent again. It catches a
/// stop that is forgotten when its start comes later, a fence written only once the job
/// leaves the listing (a restart before that would run it again), and a silence's end of a
/// start that does not retire.
#[test]
fn a_stopped_job_retires_its_fence_so_a_late_start_never_runs() {
    let (mut h, contact) = fenced("fence-stopped");
    h.apply(vec![Command::JobStop {
        job_id: "j1".to_owned(),
        reason: None,
    }]);
    assert_eq!(
        names(&h.apply(vec![job_start("j1", "a1")])),
        ["skipped j1 FenceRetired"]
    );
    assert!(created(&h).is_empty());
    assert!(!h.scratch_of("j1").exists());

    h.apply(vec![job_start("j2", "a2")]);
    h.apply(vec![Command::JobStop {
        job_id: "j2".to_owned(),
        reason: None,
    }]);
    assert_eq!(
        retired_list(&h),
        json!({ "retired": [{ "job_id": "j1" }, { "job_id": "j2", "allocation_id": "a2" }] })
    );
    assert!(h.life.held_jobs()[0].result.is_none(), "not reported yet");
    h.life.step();
    assert_eq!(result_of(&h, "j2"), (Outcome::Killed, None));

    contact.heard(h.clock.now_ms());
    hold_pull(&h);
    h.apply(vec![waiting_job_start("j3", "a3")]);
    h.clock.advance(BOUND_MS);
    h.life.step();
    assert_eq!(result_of(&h, "j3"), not_started());
    contact.heard(h.clock.now_ms());
    ack_job(&mut h, "j2");
    ack_job(&mut h, "j3");
    let events = names(&h.apply(vec![job_start("j2", "a2"), job_start("j3", "a3")]));
    assert_eq!(
        events,
        ["skipped j2 FenceRetired", "skipped j3 FenceRetired"]
    );
    assert_eq!(created(&h), ["j2"]);
}

/// Asserts that the fences survive a restart: a second lifecycle over the same state root
/// refuses the fence of a job that ended, of one the server stopped while it ran, and of
/// a waiting one a silence ended (its fence on disk in the step that made its result, before
/// any heartbeat could carry it), once each result is acknowledged; and takes the last
/// job under a new allocation. It catches a fence kept in memory only, and one written
/// after its stop was reported.
#[test]
fn retired_fences_survive_an_agent_restart() {
    let (mut h, _contact) = fenced("fence-restart");
    h.apply(vec![job_start("j1", "a1")]);
    h.fake.exit("j1", 0);
    h.life.step();
    ack_job(&mut h, "j1");
    hold_pull(&h);
    h.apply(vec![job_start("j2", "a2"), waiting_job_start("j3", "a3")]);
    h.apply(vec![Command::JobStop {
        job_id: "j2".to_owned(),
        reason: None,
    }]);
    h.clock.advance(BOUND_MS);
    h.life.step();
    assert_eq!(h.life.held_jobs().len(), 2);
    assert!(h.life.held_jobs().iter().all(|job| job.result.is_some()));
    assert_eq!(
        retired_list(&h),
        json!({ "retired": [
            { "job_id": "j1", "allocation_id": "a1" },
            { "job_id": "j2", "allocation_id": "a2" },
            { "job_id": "j3", "allocation_id": "a3" },
        ] })
    );

    h.restart().unwrap();
    ack_job(&mut h, "j2");
    ack_job(&mut h, "j3");
    assert!(h.life.held_jobs().is_empty());
    let starts = vec![
        job_start("j1", "a1"),
        job_start("j2", "a2"),
        job_start("j3", "a3"),
    ];
    let events = names(&h.apply(starts));
    assert_eq!(
        events,
        [
            "skipped j1 FenceRetired",
            "skipped j2 FenceRetired",
            "skipped j3 FenceRetired",
        ]
    );
    assert_eq!(created(&h), ["j1", "j2"]);
    assert_eq!(names(&h.apply(vec![job_start("j3", "a4")])), ["started j3"]);
}

/// Asserts what a job cancelled while the host could not hear the server does: job A runs
/// and can make its one write (the fake lets a write through only while the container
/// runs); the server is silent past the bound (it cancelled A meanwhile, which it records
/// and does not act on until the host reports), and A still runs and can write; when
/// contact is back the server's stop of A ends it and retires its fence, A's old start, sent
/// again once its result is acknowledged, runs nothing, and B's start runs and can write.
/// It catches a silence that kills a running job the server never gave away, a stop after
/// the silence that does not retire the fence, and a fence of A that blocks B.
#[test]
fn a_job_cancelled_during_a_silence_ends_when_the_server_is_heard() {
    let (mut h, contact) = fenced("fence-reassigned");
    contact.heard(h.clock.now_ms());
    h.apply(vec![job_start("ja", "alloc-a")]);
    assert!(h.fake.running("ja"), "A can write while it runs");

    h.clock.advance(BOUND_MS);
    h.life.step();
    assert!(h.fake.running("ja"), "A runs on through the silence");

    contact.heard(h.clock.now_ms());
    h.apply(vec![Command::JobStop {
        job_id: "ja".to_owned(),
        reason: None,
    }]);
    h.life.step();
    assert!(!h.fake.running("ja"), "A's write fails once it is stopped");
    assert_eq!(result_of(&h, "ja"), (Outcome::Killed, None));
    ack_job(&mut h, "ja");
    let events = names(&h.apply(vec![job_start("ja", "alloc-a"), job_start("jb", "alloc-b")]));
    assert_eq!(events, ["skipped ja FenceRetired", "started jb"]);
    assert!(h.fake.running("jb"), "B runs and can write");
    assert!(!h.fake.running("ja"), "A cannot write while B runs");
    assert_eq!(created(&h), ["ja", "jb"]);
}

/// Applies a reply that acknowledges the result of `job_id` with `ack` and carries `commands`.
fn reply_with(h: &mut Harness, job_id: &str, ack: &str, commands: &[Command]) -> Vec<String> {
    let reply = reply_json(&json!({
        "commands": commands,
        "job_acks": [{ "job_id": job_id, "ack": ack }],
    }));
    names(&h.life.apply(&reply))
}

/// A stop of `job_id` that says the server holds its attempt here as replaced.
fn replaced(job_id: &str) -> Command {
    Command::JobStop {
        job_id: job_id.to_owned(),
        reason: Some(StopReason::Replaced),
    }
}

/// How the replies of the bundle-pending race reach the agent.
#[derive(Clone, Copy, Debug)]
enum Order {
    /// The reply that requeued the job (its result `ACCEPTED`), then the one the server built
    /// from the stale listing (a `replaced` stop, the result `STALE`): the job is dropped
    /// before its stop comes.
    AckFirst,
    /// The stale listing's reply first: the stop finds the refused job still held.
    StopFirst,
    /// As `AckFirst`, with the agent restarted between the two replies: the fence of the
    /// refused attempt is read back from the state root.
    AckRestartStop,
}

/// The race of komira-ai/jobscheduler#1295 on a Mac, in each order its replies can come in:
/// `j1` is placed under `a1` and its start refused `bundle-pending` (the bundle is fetched);
/// the server requeues it and acknowledges the refusal, and answers a second heartbeat, read
/// from the listing before the agent applied that acknowledgement, with a `replaced` stop of
/// the job and a stale verdict. The late start of `a1` stays fenced and makes nothing; the
/// agent lists `j1` in `retired_jobs` until the server acknowledges it, so the server's stop
/// is answered; and once the bundle is held, `j1` placed again under `a2` starts, runs and
/// ends, after which neither allocation starts again. It catches a stop of a job the agent
/// no longer holds that retires every fence of the job when only its ended attempt was
/// meant, which leaves the job placed forever (`Skipped FenceRetired` at every delivery).
#[test]
fn a_job_placed_again_after_a_bundle_pending_refusal_starts_despite_a_stale_stop() {
    for order in [Order::AckFirst, Order::StopFirst, Order::AckRestartStop] {
        let mut h = Harness::new(&format!("fence-bundle-pending-{order:?}"));
        let fetching = (refusal::BUNDLE_PENDING, "the bundle is being fetched");
        h.fake.refuse_images(Some(fetching));
        assert_eq!(
            names(&h.apply(vec![job_start("j1", "a1")])),
            ["refused j1 bundle-pending"],
            "{order:?}"
        );
        assert_eq!(
            result_of(&h, "j1"),
            (
                Outcome::FailedToStart,
                Some(refusal::BUNDLE_PENDING.to_owned())
            ),
            "{order:?}"
        );
        let stale_stop = [replaced("j1")];
        let told = match order {
            Order::AckFirst => {
                reply_with(&mut h, "j1", "ACCEPTED", &[]);
                reply_with(&mut h, "j1", "STALE", &stale_stop)
            }
            Order::StopFirst => {
                let told = reply_with(&mut h, "j1", "STALE", &stale_stop);
                reply_with(&mut h, "j1", "ACCEPTED", &[]);
                told
            }
            Order::AckRestartStop => {
                reply_with(&mut h, "j1", "ACCEPTED", &[]);
                h.restart().unwrap();
                reply_with(&mut h, "j1", "STALE", &stale_stop)
            }
        };
        // A stop that finds the refused job held has nothing to stop and is not reported; one
        // that comes after the job was dropped is answered in `retired_jobs`.
        let (reported, answered): (&[&str], &[&str]) = match order {
            Order::StopFirst => (&[], &[]),
            Order::AckFirst | Order::AckRestartStop => (&["stopped j1 Replaced"], &["j1"]),
        };
        assert_eq!(told, reported, "{order:?}");
        assert!(h.life.held_jobs().is_empty(), "{order:?}");
        assert_eq!(h.life.retired_jobs(), answered, "{order:?}");
        let retired_acks = reply_json(&json!({ "retired_acks": ["j1"] }));
        h.life.apply(&retired_acks);
        assert!(h.life.retired_jobs().is_empty(), "{order:?}");

        assert_eq!(
            names(&h.apply(vec![job_start("j1", "a1")])),
            ["skipped j1 FenceRetired"],
            "{order:?}: the late start of the refused attempt"
        );
        assert!(created(&h).is_empty(), "{order:?}");

        h.fake.refuse_images(None);
        assert_eq!(
            names(&h.apply(vec![job_start("j1", "a2")])),
            ["started j1"],
            "{order:?}: the job placed again"
        );
        h.fake.exit("j1", 0);
        h.life.step();
        assert_eq!(result_of(&h, "j1"), (Outcome::Succeeded, None), "{order:?}");
        ack_job(&mut h, "j1");
        for allocation in ["a1", "a2"] {
            let events = names(&h.apply(vec![job_start("j1", allocation)]));
            assert_eq!(
                events,
                ["skipped j1 FenceRetired"],
                "{order:?} {allocation}"
            );
        }
        assert_eq!(created(&h), ["j1"], "{order:?}");
    }
}

/// A stop of a job the agent does not hold retires every fence of it unless it is a
/// `replaced` stop of a job with a fence retired under an allocation it names. With the
/// ended attempt `(j1, a1)` fenced: a cancel, an end, a stop with no reason and one of a reason
/// this version does not know each fence `j1` under `a2` (a cancel that overtook the start of
/// the job placed here again runs nothing); a `replaced` stop of `j` and of `j2`, which the
/// agent never held, fences them under every allocation; and the retired list on disk holds
/// what each stop retired. It catches a stop judged by its job's ended attempt alone, which
/// would let a cancelled job's next attempt run, one judged by any retired fence rather than
/// one of the stopped job, and a job id matched by prefix (`j` against `j1`).
#[test]
fn a_stop_fences_every_allocation_unless_it_replaces_an_ended_attempt() {
    let reasons = [
        Some(StopReason::Cancelled),
        Some(StopReason::Ended),
        Some(StopReason::Unknown),
        None,
    ];
    for (n, reason) in reasons.into_iter().enumerate() {
        let mut h = ended_job(&format!("fence-stop-{n}"));
        let stop = Command::JobStop {
            job_id: "j1".to_owned(),
            reason,
        };
        h.apply(vec![stop]);
        assert_eq!(h.life.retired_jobs(), ["j1"], "{reason:?}");
        assert_eq!(
            names(&h.apply(vec![job_start("j1", "a2")])),
            ["skipped j1 FenceRetired"],
            "{reason:?}"
        );
        assert_eq!(created(&h), ["j1"], "{reason:?}");
    }

    let mut h = ended_job("fence-never-held");
    assert_eq!(
        names(&h.apply(vec![replaced("j"), replaced("j2")])),
        ["stopped j Replaced", "stopped j2 Replaced"]
    );
    assert_eq!(h.life.retired_jobs(), ["j", "j2"]);
    for (job, allocation) in [("j", "a1"), ("j2", "a1"), ("j2", "b7")] {
        let events = names(&h.apply(vec![job_start(job, allocation)]));
        assert_eq!(
            events,
            [format!("skipped {job} FenceRetired")],
            "{job} {allocation}"
        );
    }
    assert_eq!(
        names(&h.apply(vec![replaced("j1")])),
        ["stopped j1 Replaced"]
    );
    assert_eq!(names(&h.apply(vec![job_start("j1", "a2")])), ["started j1"]);
    assert_eq!(created(&h), ["j1", "j1"]);
    assert_eq!(
        retired_list(&h),
        json!({ "retired": [
            { "job_id": "j1", "allocation_id": "a1" },
            { "job_id": "j" },
            { "job_id": "j2" },
        ] })
    );
}
