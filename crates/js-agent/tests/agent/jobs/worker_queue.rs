//! What a start waits for in the worker: the post-job checks read the host off the worker, so
//! a start that arrives while a finished job's check reads it is taken at once, and the
//! orders that wait in the queue are taken together before one step. The worker runs on its
//! own thread over the fake world; every wait for it is a hang guard, never a time the test
//! expects.

use js_agent::{Delivery, Worker};
use js_agent_wire::HeartbeatReply;

use super::fake::{FakeMachine, HANG_GUARD};
use super::{STEP_NEVER, plan, start, starts};
use crate::support::Scratch;

/// Asserts that a start delivered while a finished job's post-job check is inside its read of
/// the host's process table is taken, made and listed before the read ends, and that the
/// check passes once the read is let go: the read is on the checks' own thread, not on the
/// worker. Catches a check that reads the host on the worker, which holds every order and
/// step of the host for as long as the read of `/proc` takes.
#[test]
fn a_start_delivered_while_a_check_reads_the_host_is_taken_before_the_read_ends() {
    let dir = Scratch::new("jobs-worker-queue-start-during-check");
    let machine = FakeMachine::new();
    // The agent's plan: the cleanup off the worker, and the checks' reads with it.
    let mut planned = plan(&dir, &machine, STEP_NEVER);
    planned.cleanup_threads = 4;
    let worker = Worker::start(planned).unwrap();
    assert_eq!(worker.try_deliver(starts(&["r1"])), Delivery::Delivered);
    assert!(worker.handle().settle());
    machine.world.hold_checks();
    machine.world.exit("r1", 0);
    // An order brings a step, whose cleanup of r1 asks for its checks.
    let wake = HeartbeatReply::default();
    assert_eq!(worker.try_deliver(wake), Delivery::Delivered);
    machine.world.wait_checking(1);

    assert_eq!(worker.try_deliver(starts(&["r2"])), Delivery::Delivered);
    let listed = |snapshot: &js_agent::Snapshot| snapshot.jobs.iter().any(|j| j.job_id == "r2");
    assert!(
        worker.handle().wait_until(&listed, HANG_GUARD),
        "r2 is listed while r1's check reads the host"
    );
    assert_eq!(machine.world.created(), ["r1", "r2"]);
    assert_eq!(machine.world.checked(), 1, "the read is still held");

    machine.world.release();
    assert!(worker.handle().settle());
}

/// Asserts that the orders queued while the worker is inside an order are taken together
/// before one step: once the held create of r2 returns, the step of its order, one step for
/// the three replies queued behind it, and at most one more for the settle sent after the
/// create was let go (it is taken with the replies when it comes in time) are all the steps
/// made, three at most where one step for each order makes five. Each of the two running
/// containers is polled once a step, which is how the steps are counted. Catches a worker
/// that steps after every order, which makes a reply at the back of a queue wait for a full
/// step of every job of the host once for each order ahead of it.
#[test]
fn the_orders_queued_behind_an_order_are_taken_before_one_step() {
    let dir = Scratch::new("jobs-worker-queue-one-step");
    let machine = FakeMachine::new();
    let worker = start(&dir, &machine);
    assert_eq!(worker.try_deliver(starts(&["r1"])), Delivery::Delivered);
    assert!(worker.handle().settle());
    machine.world.hold_creates();
    assert_eq!(worker.try_deliver(starts(&["r2"])), Delivery::Delivered);
    machine.world.wait_entered(1);
    for _ in 0..3 {
        // A start resent while its create runs: the worker skips it once r2 is listed.
        assert_eq!(worker.try_deliver(starts(&["r2"])), Delivery::Delivered);
    }
    let polled = machine.world.polls();
    machine.world.release();
    assert!(worker.handle().settle());
    assert_eq!(machine.world.created(), ["r1", "r2"]);
    let steps = (machine.world.polls() - polled) / 2;
    assert!((2..=3).contains(&steps), "{steps} steps after the create");
}
