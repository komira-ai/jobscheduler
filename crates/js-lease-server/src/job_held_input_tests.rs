//! A start whose host's input provider did not mount a source of the job within the agent's wait
//! (`input-unavailable: provider-wait`), served through the per-job half of a heartbeat on the job
//! tables alone: the job goes back to the queue with no failure counted and the host barred for
//! [`INPUT_BAR`], at most [`MAX_INPUT_REQUEUES`] times, the refusal after that ending it naming
//! every host; an `input-unavailable` with any other detail (an input that is not there) and a
//! cancelled job's refusal end the job at once, as before.

use super::*;
use crate::job_held::{INPUT_BAR, MAX_INPUT_REQUEUES};

/// What an agent's provider wait answers: the code, the word, and the provider's last reason.
const WAITED: &str = "input-unavailable: provider-wait: connection refused";

/// A start refused `input-unavailable: provider-wait`, with the provider's reason after it and
/// without one, of a job placed on a share of the host, of the same job once it is starting, and
/// of a whole-host job once its host was ready, is answered `Accepted` and sends the job back to
/// the queue in one commit: no host and no placement time, the host in its input refusals alone
/// and barred for [`INPUT_BAR`] from the store's time, a `REQUEUED` event naming the host and the
/// job waiting again as it waited before it was placed, with the provider's wait in its detail;
/// its allocation is freed with `Refused`. No start failure is told, no failed prepare counted
/// and no start failure detail stored, the refused start is told once with its host and detail,
/// and the reply sends the host neither a stop nor a start of the job. Catches a provider's wait
/// that fails the job (as every `input-unavailable` did before), that counts it as a failure,
/// that leaves its allocation booking the host, that does not keep the job off the host, and that
/// is written as a held or a capacity refusal.
#[test]
fn a_start_refused_for_the_providers_wait_sends_the_job_back_to_the_queue() {
    let cases = [
        (
            "share-placed",
            spec(),
            BOOKED,
            false,
            QueueCode::WaitingForCapacity,
            WAITED,
        ),
        (
            "share-starting",
            spec(),
            BOOKED,
            true,
            QueueCode::WaitingForCapacity,
            "input-unavailable: provider-wait",
        ),
        (
            "whole-starting",
            whole_spec(),
            Booked::WholeHost,
            true,
            QueueCode::WaitingForWholeHost,
            WAITED,
        ),
    ];
    for (name, spec, booked, starting, waits, detail) in cases {
        let (store, jobs) = tables();
        let (placed_job, booking) = placed(&jobs, name, "host-a", spec, booked);
        if starting {
            jobs.transition(&placed_job.id, JobState::Placed, JobState::Starting)
                .unwrap();
        }
        let now = jobs.now().unwrap();
        let failures = Failures::default();
        let commits = store.commit_stats().txns;
        let reply = beat(&jobs, &booking, refusal(&booking, detail), &failures).unwrap();
        assert_eq!(
            store.commit_stats().txns,
            commits + 1,
            "{name}: the requeue took other than one commit"
        );
        assert_eq!(reply.job_acks[0].ack, Ack::Accepted, "{name}");
        assert_eq!(
            reply.commands,
            Vec::<Command>::new(),
            "{name}: a stop or a start"
        );
        let requeued = job(&jobs, &placed_job.id);
        assert_eq!(
            (requeued.state, requeued.host.clone(), requeued.placed_at),
            (JobState::Queued, None, None),
            "{name}: the job did not go back to the queue"
        );
        assert_eq!(
            (
                requeued.input_refusals.clone(),
                requeued.held_refusals.clone(),
                requeued.capacity_refusals.clone()
            ),
            (vec![host("host-a")], Vec::new(), Vec::new()),
            "{name}: the host is not in the input refusals alone"
        );
        assert_eq!(
            requeued.prepare_bars.get(&host("host-a")),
            Some(&Exclusion::Until(now.saturating_add(INPUT_BAR))),
            "{name}: the host is not barred for the input bar"
        );
        assert_eq!(
            (
                requeued.failed_prepares,
                requeued.start_failure_detail.clone()
            ),
            (0, None),
            "{name}: a failure was counted or a detail stored"
        );
        let event = requeued.queue.events().last().cloned().unwrap();
        assert_eq!(
            (event.kind, event.host, requeued.queue.code()),
            (JobEventKind::Requeued, Some(host("host-a")), waits),
            "{name}: the queue status does not say why the job waits again"
        );
        assert_eq!(
            requeued.queue.detail(),
            "the input provider of host host-a did not mount the job's input in time; the job is queued again",
            "{name}"
        );
        let freed = allocation(&jobs, &placed_job.id);
        assert_eq!(
            (freed.step, freed.end_reason),
            (AllocationStep::Freed, Some(EndReason::Refused)),
            "{name}: the allocation was not freed as refused"
        );
        assert_eq!(failures.told(), [], "{name}: a start failure was told");
        assert_eq!(
            failures.refused_told(),
            [("host-a".to_owned(), detail.to_owned())],
            "{name}: the refused start was not told once with its host and detail"
        );
    }
}

/// A start refused `input-unavailable` with no word after it (a host path that is missing, is
/// not a directory or cannot be read: the input is not there), or with text after it that is
/// not the provider's wait, still ends the job at once, failed to start for its input with the
/// agent's detail whole, told once as a start failure and as a refused start: it is not requeued,
/// names no host and bars none. So does `provider-wait` without the code before it. Catches a
/// requeue that takes in every `input-unavailable` (a job whose input is not there kept waiting
/// on host after host), one that reads the word anywhere in the detail, and a detail that loses
/// its text.
#[test]
fn an_input_that_is_not_there_still_fails_the_job_at_once() {
    let cases = [
        ("input-unavailable", StartFailure::InputUnavailable),
        (
            "input-unavailable: provider-waiting",
            StartFailure::InputUnavailable,
        ),
        (
            "input-unavailable:provider-wait",
            StartFailure::InputUnavailable,
        ),
        (
            "input-unavailable: no such file: provider-wait",
            StartFailure::InputUnavailable,
        ),
        ("provider-wait", StartFailure::AgentRefused),
        ("provider-failed: provider-wait", StartFailure::AgentRefused),
    ];
    for (detail, failure) in cases {
        let (_store, jobs) = tables();
        let failures = Failures::default();
        // One attempt: a job with no policy would be requeued by the farm's requeue after a refusal of
        // the host's cause, and this test reads how the job ends.
        let (refused_job, booking) = placed(&jobs, "absent", "host-a", spec_once(), BOOKED);
        assert_eq!(refused(&jobs, &booking, detail, &failures), Ack::Accepted);
        let ended = job(&jobs, &refused_job.id);
        assert_eq!(
            (ended.state, ended.start_failure_detail.as_deref()),
            (JobState::FailedToStart(failure), Some(detail)),
            "{detail}: the job did not fail with the agent's detail"
        );
        assert_eq!(ended.input_refusals, [], "{detail}: a host was named");
        assert_eq!(
            ended.prepare_bars.get(&host("host-a")),
            None,
            "{detail}: a host was barred"
        );
        assert_eq!(failures.told(), [failure], "{detail}");
        assert_eq!(
            failures.refused_told(),
            [("host-a".to_owned(), detail.to_owned())],
            "{detail}"
        );
    }
}

/// A job refused for its provider's wait [`MAX_INPUT_REQUEUES`] times, on three hosts, goes back
/// to the queue each time; the next such refusal, on a fourth host, ends it failed to start for
/// its input, its detail the code and the word and then every host that refused it so, in order,
/// told once as a start failure. Catches a provider's wait that keeps a job in the queue for
/// ever, an end read as the agent's refusal rather than the input's, and a detail that loses the
/// hosts or the word a client reads.
#[test]
fn the_refusal_after_the_last_input_requeue_ends_the_job_naming_every_host() {
    let (_store, jobs) = tables();
    let failures = Failures::default();
    // One attempt: a job with no policy would be requeued by the farm's requeue after a refusal of
    // the host's cause, and this test reads how the job ends.
    let (waited, mut booking) = placed(&jobs, "waited", "host-a", spec_once(), BOOKED);
    for next in ["host-b", "host-c", "host-d"] {
        booking = refused_then_placed(&jobs, &booking, WAITED, next, &failures);
    }
    assert_eq!(
        job(&jobs, &waited.id).input_refusals,
        [host("host-a"), host("host-b"), host("host-c")]
    );
    assert_eq!(failures.told(), [], "a requeue was told as a failure");
    assert_eq!(refused(&jobs, &booking, WAITED, &failures), Ack::Accepted);
    let ended = job(&jobs, &waited.id);
    assert_eq!(
        (ended.state, ended.start_failure_detail.as_deref()),
        (
            JobState::FailedToStart(StartFailure::InputUnavailable),
            Some("input-unavailable: provider-wait: host-a, host-b, host-c, host-d")
        )
    );
    assert_eq!(failures.told(), [StartFailure::InputUnavailable]);
}

/// Input refusals are counted apart from held and capacity ones: a job that used up its held and
/// its capacity requeues is still sent back by a provider's wait, and one that used up its input
/// requeues is still sent back by a held refusal, whose bound then ends it naming only the hosts
/// held. Catches an input refusal counted against another bound, or another refusal against the
/// input bound.
#[test]
fn input_refusals_are_counted_apart_from_held_and_capacity_ones() {
    let failures = Failures::default();

    let (_store, jobs) = tables();
    // One attempt: a job with no policy would be requeued by the farm's requeue after a refusal of
    // the host's cause, and this test reads how the job ends.
    let (used_up, mut booking) = placed(&jobs, "others-used", "host-a", spec_once(), BOOKED);
    for _ in 0..MAX_CAPACITY_REQUEUES {
        booking = refused_then_placed(&jobs, &booking, "no-capacity", "host-a", &failures);
    }
    for next in ["host-b", "host-c", "host-d"] {
        booking = refused_then_placed(&jobs, &booking, "host-held", next, &failures);
    }
    booking = refused_then_placed(&jobs, &booking, WAITED, "host-e", &failures);
    let still = job(&jobs, &used_up.id);
    assert_eq!(
        (still.state, still.input_refusals),
        (JobState::Placed, vec![host("host-d")]),
        "the held or the capacity bound ended a provider's wait"
    );
    assert_eq!(
        refused(&jobs, &booking, "host-held", &failures),
        Ack::Accepted
    );
    assert_eq!(
        job(&jobs, &used_up.id).start_failure_detail.as_deref(),
        Some("host-held: host-a, host-b, host-c, host-e"),
    );

    let (_store, jobs) = tables();
    // One attempt: a job with no policy would be requeued by the farm's requeue after a refusal of
    // the host's cause, and this test reads how the job ends.
    let (inputs_used, mut booking) = placed(&jobs, "inputs-used", "host-a", spec_once(), BOOKED);
    for next in ["host-b", "host-c", "host-d"] {
        booking = refused_then_placed(&jobs, &booking, WAITED, next, &failures);
    }
    booking = refused_then_placed(&jobs, &booking, "host-held", "host-e", &failures);
    let still = job(&jobs, &inputs_used.id);
    assert_eq!(
        (still.state, still.held_refusals, still.input_refusals.len()),
        (JobState::Placed, vec![host("host-d")], MAX_INPUT_REQUEUES),
        "the input bound ended a held refusal"
    );
    assert_eq!(refused(&jobs, &booking, WAITED, &failures), Ack::Accepted);
    assert_eq!(
        job(&jobs, &inputs_used.id).start_failure_detail.as_deref(),
        Some("input-unavailable: provider-wait: host-a, host-b, host-c, host-e"),
    );
}

/// A start refused for its provider's wait of a job whose cancel was asked for ends it as before
/// (failed to start for its input, with the agent's detail, told once), names no host and bars
/// none. Catches a cancelled job sent back to the queue.
#[test]
fn a_providers_wait_of_a_cancelled_job_ends_it_as_before() {
    let (_store, jobs) = tables();
    let failures = Failures::default();
    let (cancelled, booking) = placed(&jobs, "cancelled", "host-a", spec(), BOOKED);
    jobs.request_cancel(&cancelled.id).unwrap();
    assert_eq!(refused(&jobs, &booking, WAITED, &failures), Ack::Accepted);
    let ended = job(&jobs, &cancelled.id);
    assert_eq!(
        (ended.state, ended.start_failure_detail.as_deref()),
        (
            JobState::FailedToStart(StartFailure::InputUnavailable),
            Some(WAITED)
        )
    );
    assert_eq!(ended.prepare_bars.get(&host("host-a")), None);
    assert_eq!(ended.input_refusals, []);
    assert_eq!(failures.told(), [StartFailure::InputUnavailable]);
}
