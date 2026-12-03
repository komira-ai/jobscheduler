//! The job bound through the session and the worker: the welcome's `silence_limit_ms` `L`
//! sets the bound `A = L - stop grace - 70 s` at which the worker stops every job it holds,
//! counted from the last 200 welcome or 200 heartbeat answer (a 503 or a 409 does not move
//! it). A welcome without the limit clears it, one the stop grace leaves no bound in ends the
//! session, and `--silence-stop` above the bound is cut to it, never refused. The clock is
//! the test's; every wait on the worker is for an order done.

use std::time::Duration;

use js_agent::{Session, Step, Worker};
use serde_json::json;

use super::fake::FakeMachine;
use super::silence::{BOUND, DRAIN, silenced, stopped, takes_a_start, tick, tick_through, times};
use super::{STEP_NEVER, plan};
use crate::support::{
    POOL, Reply, SECRET, Scratch, Script, beat_ok, hello, lowest, refused, reply, welcome,
};

/// The limit of these tests, in milliseconds; with the stop grace of 1 s the job bound is
/// 529 000 ms.
const LIMIT_MS: u64 = 600_000;

/// The job bound the limit leaves, in milliseconds.
const A_MS: u64 = LIMIT_MS - 1_000 - 70_000;

/// A welcome of `epoch` that carries the silence limit `limit_ms`.
fn welcome_limited(epoch: u64, limit_ms: u64) -> Reply {
    reply(
        200,
        json!({
            "protocol": 1,
            "epoch": epoch,
            "heartbeat_interval_ms": 5_000,
            "grace_ms": 15_000,
            "pool": POOL,
            "session": SECRET,
            "silence_limit_ms": limit_ms,
        }),
    )
}

/// Asserts that the jobs are stopped at the bound counted from the last 200: the welcome and
/// one heartbeat are answered 200 (the last at 5 s), then every answer is a 503; with the
/// clock one millisecond short of 5 s plus the bound nothing is stopped, at it the running
/// job is stopped. It catches a bound counted from any answer (the 503s would move it), from
/// the welcome (it would stop 5 s early), or at the limit itself (it would stop late).
#[test]
fn the_jobs_are_stopped_at_the_bound_counted_from_the_last_200() {
    let dir = Scratch::new("jobs-bound-last-200");
    let machine = FakeMachine::new();
    let worker = silenced(&dir, &machine, BOUND, &["r1"]);
    let mut replies = vec![welcome_limited(1, LIMIT_MS), beat_ok()];
    replies.extend(times(8, || refused(503, "state-write-failed")));
    let (mut script, _) = Script::new(replies);
    let mut session = Session::new(hello("h1"), &mut script, lowest()).with_jobs(&worker, DRAIN);
    tick(&mut session);
    tick_through(&mut session, &machine, &worker, 1, 5_000);
    tick_through(&mut session, &machine, &worker, 5, 100_000);
    machine.clock.advance(A_MS - 500_000 - 1);
    assert!(worker.handle().settle());
    assert!(stopped(&machine).is_empty(), "{:?}", stopped(&machine));
    machine.clock.advance(1);
    assert!(worker.handle().settle());
    assert_eq!(stopped(&machine), ["stop r1"]);
}

/// Asserts that a later welcome without the limit clears it: after the first welcome told
/// one, a 409 and a welcome without it, ten times the limit passes and no job is stopped. It
/// catches a limit that outlives the welcome that no longer tells it.
#[test]
fn a_welcome_without_a_limit_clears_it() {
    let dir = Scratch::new("jobs-bound-cleared");
    let machine = FakeMachine::new();
    let worker = silenced(&dir, &machine, BOUND, &["r1"]);
    let replies = vec![
        welcome_limited(1, LIMIT_MS),
        beat_ok(),
        refused(409, "stale-epoch"),
        welcome(2),
        beat_ok(),
    ];
    let (mut script, _) = Script::new(replies);
    let mut session = Session::new(hello("h1"), &mut script, lowest()).with_jobs(&worker, DRAIN);
    tick(&mut session);
    tick_through(&mut session, &machine, &worker, 1, 5_000);
    tick_through(&mut session, &machine, &worker, 1, 50_000);
    tick(&mut session);
    tick_through(&mut session, &machine, &worker, 1, 5_000);
    machine.clock.advance(10 * LIMIT_MS);
    assert!(worker.handle().settle());
    assert!(stopped(&machine).is_empty(), "{:?}", stopped(&machine));
    assert!(worker.snapshot().running());
}

/// Asserts that a welcome whose limit the stop grace leaves no bound in ends the session:
/// with a stop grace of 530 s a limit of 600 s (530 s plus the 70 s margin is not below it)
/// is `Failed` with the text naming `--stop-grace`, and nothing but the hello is sent; one
/// millisecond more of limit is taken. It catches a limit taken without the check, and a
/// check one millisecond off.
#[test]
fn a_limit_the_stop_grace_leaves_no_bound_in_ends_the_session() {
    let message = "--stop-grace: 530000 ms plus the margin of 70000 ms is not below the server's \
                   silence limit of 600000 ms, so the agent could not stop its jobs before the \
                   server ends them; give a shorter stop grace";
    for (limit_ms, ends) in [(LIMIT_MS, true), (LIMIT_MS + 1, false)] {
        let dir = Scratch::new("jobs-bound-grace");
        let machine = FakeMachine::new();
        let mut wanted = plan(&dir, &machine, STEP_NEVER);
        wanted.silence_stop = Some(Duration::from_secs(7_200));
        wanted.config.stop_grace = Duration::from_secs(530);
        let worker = Worker::start(wanted).expect("the worker starts");
        let (mut script, sent) = Script::new(vec![welcome_limited(1, limit_ms)]);
        let mut session =
            Session::new(hello("h1"), &mut script, lowest()).with_jobs(&worker, DRAIN);
        match (session.tick(), ends) {
            (Step::Failed(why), true) => {
                assert_eq!(why, message);
                assert_eq!(sent.borrow().len(), 1, "only the hello was sent");
            }
            (Step::Wait { .. }, false) => {}
            (other, _) => panic!("{limit_ms}: {other:?}"),
        }
    }
}

/// Asserts that `--silence-stop` above the bound is cut to the bound less a second and not
/// refused: with the flag at 7200 s and a limit of 600 s, a start one millisecond short of
/// the welcome plus 528 999 ms is taken, one at 528 000 ms is refused, and the running job
/// is stopped at 529 000 ms. It catches an intake bound the job bound does not cut (starts
/// would be taken until the jobs were already stopped), and a flag that is refused.
#[test]
fn a_silence_stop_above_the_job_bound_is_cut_to_it_and_not_refused() {
    let dir = Scratch::new("jobs-bound-clamp");
    let machine = FakeMachine::new();
    let worker = silenced(&dir, &machine, Duration::from_secs(7_200), &["r1"]);
    let (mut script, _) = Script::new(vec![welcome_limited(1, LIMIT_MS)]);
    let mut session = Session::new(hello("h1"), &mut script, lowest()).with_jobs(&worker, DRAIN);
    assert!(matches!(
        tick(&mut session),
        Some(js_agent::Note::Registered { .. })
    ));
    machine.clock.advance(A_MS - 1_000 - 1);
    assert!(worker.handle().settle());
    assert!(takes_a_start(&worker, "p1"));
    machine.clock.advance(1);
    assert!(!takes_a_start(&worker, "p2"));
    assert!(stopped(&machine).is_empty(), "{:?}", stopped(&machine));
    machine.clock.advance(1_000);
    assert!(worker.handle().settle());
    assert_eq!(stopped(&machine).len(), 2, "{:?}", stopped(&machine));
}
