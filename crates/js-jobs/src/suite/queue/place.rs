//! Where a job enters the queue ([`crate::QueueHint`]): a queue lead cut to the cap, a rerun
//! of a job the farm lost taking that job's place (once, and only soon after the loss), the
//! hints that change nothing, and the place kept through a return to the queue.

use std::time::Duration;

use js_state::conformance::Backend;
use js_state::{Store, StoreTime};

use crate::suite::{Rig, full_spec, host, job_id, rig, share, whole_host_spec};
use crate::{
    ClientName, Inserted, JobEnd, JobRecord, JobSpec, JobState, MAX_QUEUE_LEAD, NewJob, QueueHint,
    StartFailure,
};

/// Every check of this module, each on a store of its own: where a job enters the queue as its
/// hint asks, and that the hints change nothing they should not.
pub fn a_job_enters_the_queue_where_its_hint_places_it<B: Backend>(backend: &B)
where
    B::Store: 'static,
{
    a_lead_is_cut_to_the_cap_and_orders_by_it(backend);
    a_short_lead_is_kept_and_a_lead_past_the_origin_queues_from_the_origin(backend);
    a_rerun_of_a_lost_job_takes_its_place_and_a_second_rerun_keeps_it(backend);
    a_rerun_of_a_job_that_failed_to_start_takes_its_place_and_the_earlier_time_wins(backend);
    a_lost_job_hands_its_place_to_one_rerun_only(backend);
    a_rerun_long_after_the_loss_is_queued_at_its_own_submit(backend);
    a_rerun_that_loses_the_place_to_another_is_recorded_without_it(backend);
    a_rerun_of_a_job_that_cannot_hand_over_is_queued_at_its_own_submit(backend);
    a_resubmit_with_another_hint_answers_the_stored_record_unchanged(backend);
    a_job_sent_back_to_the_queue_keeps_its_place(backend);
    a_job_without_a_hint_has_no_place_of_its_own(backend);
}

/// Moves the clock on by `secs` seconds.
fn after<S: Store>(rig: &Rig<S>, secs: u64) {
    rig.clock.advance(Duration::from_secs(secs));
}

/// `time` moved back by `secs` seconds.
fn back(time: StoreTime, secs: u64) -> StoreTime {
    StoreTime::from_duration(time.as_duration() - Duration::from_secs(secs))
}

fn client(text: &str) -> ClientName {
    ClientName::parse(text).expect("a client name")
}

/// Records the job `text` of `who` with `spec` and `hint`, reading its id first as a caller
/// that has just looked it up does.
fn submit_spec<S: Store>(
    rig: &Rig<S>,
    text: &str,
    who: Option<&str>,
    spec: JobSpec,
    hint: &QueueHint,
) -> Inserted {
    let id = job_id(text);
    let stored = rig.jobs.get_job(&id).expect("reads");
    let new = NewJob {
        id: Some(id),
        spec,
        priority: 0,
        client: who.map(client),
    };
    rig.jobs
        .insert_queued_hinted(new, hint, stored)
        .expect("the job is recorded or answered")
}

fn submit<S: Store>(rig: &Rig<S>, text: &str, who: Option<&str>, hint: &QueueHint) -> Inserted {
    submit_spec(rig, text, who, full_spec(), hint)
}

/// A hint that names `earlier` as the job it reruns.
fn rerun_of(earlier: &str) -> QueueHint {
    QueueHint {
        rerun_of: Some(job_id(earlier)),
        ..QueueHint::default()
    }
}

/// A hint with a lead of `secs` seconds.
fn lead(secs: u64) -> QueueHint {
    QueueHint {
        lead: Duration::from_secs(secs),
        ..QueueHint::default()
    }
}

/// Places the job `text` and ends it as `end` says.
fn placed_and_ended<S: Store>(rig: &Rig<S>, text: &str, end: JobEnd) {
    let id = job_id(text);
    rig.jobs
        .place(&id, host("host-a"), share())
        .expect("a queued job is placed");
    rig.jobs.end_job(&id, end).expect("a placed job ends");
}

/// The ids of the queue, in order.
fn queue<S: Store>(rig: &Rig<S>) -> Vec<String> {
    rig.jobs
        .queued()
        .expect("the queue reads")
        .iter()
        .map(|job| job.id.to_string())
        .collect()
}

fn stored<S: Store>(rig: &Rig<S>, text: &str) -> JobRecord {
    rig.jobs
        .get_job(&job_id(text))
        .expect("reads")
        .expect("present")
}

/// A lead longer than the cap is recorded as the cap: `queue_lead_secs` is
/// [`MAX_QUEUE_LEAD`] and `queue_from` is the submit time less that. The queue puts the led
/// job ahead of jobs of its priority submitted less than the cap before it, and behind one
/// submitted more than the cap before it.
fn a_lead_is_cut_to_the_cap_and_orders_by_it<B: Backend>(backend: &B) {
    let name = "a_lead_is_cut_to_the_cap_and_orders_by_it";
    let rig = rig(backend);
    after(&rig, 1000);
    submit(&rig, "lead-old", None, &QueueHint::default());
    after(&rig, 400);
    submit(&rig, "lead-mid", None, &QueueHint::default());
    after(&rig, 299);
    submit(&rig, "lead-near", None, &QueueHint::default());
    after(&rig, 1);
    let led = submit(&rig, "lead-led", None, &lead(900));
    assert!(led.created, "{name}: the led job was not recorded");
    assert_eq!(
        (led.record.queue_lead_secs, led.record.queue_from),
        (
            u32::try_from(MAX_QUEUE_LEAD.as_secs()).expect("fits"),
            Some(back(led.record.submitted_at, 600))
        ),
        "{name}: the lead was not cut to the cap, or queue_from is not the submit less it"
    );
    assert_eq!(
        stored(&rig, "lead-led"),
        led.record,
        "{name}: the store holds another record than the answer"
    );
    assert_eq!(
        queue(&rig),
        ["lead-old", "lead-led", "lead-mid", "lead-near"],
        "{name}: the led job is not behind the older job and ahead of the two within the cap"
    );
}

/// A lead shorter than the cap is kept as asked, and a lead that reaches back before the
/// store's clock began is kept in `queue_lead_secs` and queues the job from the clock's origin
/// (never before it, and never refused).
fn a_short_lead_is_kept_and_a_lead_past_the_origin_queues_from_the_origin<B: Backend>(backend: &B) {
    let name = "a_short_lead_is_kept_and_a_lead_past_the_origin_queues_from_the_origin";
    let young = rig(backend);
    let cut = submit(&young, "young-lead", None, &lead(300));
    assert_eq!(
        (cut.record.queue_lead_secs, cut.record.queued_since()),
        (300, StoreTime::ZERO),
        "{name}: a lead past the origin was not queued from the origin"
    );
    let rig = rig(backend);
    after(&rig, 1000);
    let short = submit(&rig, "short-lead", None, &lead(30));
    assert_eq!(
        (short.record.queue_lead_secs, short.record.queue_from),
        (30, Some(back(short.record.submitted_at, 30))),
        "{name}: a lead under the cap was not kept"
    );
}

/// A rerun of a job of its client that ended lost is queued from that job's submit: ahead of
/// a job submitted between the two, and a rerun of that rerun keeps the first job's place.
fn a_rerun_of_a_lost_job_takes_its_place_and_a_second_rerun_keeps_it<B: Backend>(backend: &B) {
    let name = "a_rerun_of_a_lost_job_takes_its_place_and_a_second_rerun_keeps_it";
    let rig = rig(backend);
    after(&rig, 1000);
    let first = submit(&rig, "rr-first", Some("ci"), &QueueHint::default());
    placed_and_ended(&rig, "rr-first", JobEnd::Lost);
    after(&rig, 10);
    submit(&rig, "rr-between", Some("ci"), &QueueHint::default());
    after(&rig, 10);
    let rerun = submit(&rig, "rr-again", Some("ci"), &rerun_of("rr-first"));
    assert_eq!(
        (rerun.record.queue_from, rerun.record.queue_lead_secs),
        (Some(first.record.submitted_at), 0),
        "{name}: the rerun is not queued from the lost job's submit"
    );
    assert_eq!(
        queue(&rig),
        ["rr-again", "rr-between"],
        "{name}: the rerun is not ahead of the job submitted between the two"
    );
    placed_and_ended(&rig, "rr-again", JobEnd::Lost);
    after(&rig, 10);
    submit(&rig, "rr-later", Some("ci"), &QueueHint::default());
    after(&rig, 10);
    let second = submit(&rig, "rr-third", Some("ci"), &rerun_of("rr-again"));
    assert_eq!(
        second.record.queue_from,
        Some(first.record.submitted_at),
        "{name}: a rerun of a rerun lost the first job's place"
    );
    assert_eq!(
        queue(&rig),
        ["rr-third", "rr-between", "rr-later"],
        "{name}: the second rerun is not first in the queue"
    );
}

/// A rerun of a job that failed to start inherits its place as one of a lost job does, and a
/// rerun that also asks for a lead takes the earlier of the two times.
fn a_rerun_of_a_job_that_failed_to_start_takes_its_place_and_the_earlier_time_wins<B: Backend>(
    backend: &B,
) {
    let name = "a_rerun_of_a_job_that_failed_to_start_takes_its_place_and_the_earlier_time_wins";
    let rig = rig(backend);
    after(&rig, 1000);
    let first = submit(&rig, "fs-first", Some("ci"), &QueueHint::default());
    let second = submit(&rig, "fs-second", Some("ci"), &QueueHint::default());
    let timeout = JobEnd::FailedToStart(StartFailure::StartTimeout);
    placed_and_ended(&rig, "fs-first", timeout.clone());
    placed_and_ended(&rig, "fs-second", timeout);
    after(&rig, 100);
    let rerun = submit(&rig, "fs-again", Some("ci"), &rerun_of("fs-first"));
    assert_eq!(
        rerun.record.queue_from,
        Some(first.record.submitted_at),
        "{name}: a job that failed to start did not hand over its place"
    );
    let both = QueueHint {
        lead: Duration::from_secs(60),
        rerun_of: Some(job_id("fs-second")),
    };
    let led = submit(&rig, "fs-both", Some("ci"), &both);
    assert_eq!(
        (led.record.queue_from, led.record.queue_lead_secs),
        (Some(second.record.submitted_at), 60),
        "{name}: the earlier of the lead's time and the lost job's was not taken"
    );
}

/// A lost job hands its place to the first rerun that names it, and the commit that records
/// that rerun marks the place taken: a second rerun naming the same job, with an id or a minted
/// one, is queued at its own submit, behind a job submitted between the two reruns. A rerun
/// with a minted id takes the place of another lost job as one with an id does.
fn a_lost_job_hands_its_place_to_one_rerun_only<B: Backend>(backend: &B) {
    let name = "a_lost_job_hands_its_place_to_one_rerun_only";
    let rig = rig(backend);
    after(&rig, 1000);
    let first = submit(&rig, "one-lost", Some("ci"), &QueueHint::default());
    let other = submit(&rig, "one-other", Some("ci"), &QueueHint::default());
    placed_and_ended(&rig, "one-lost", JobEnd::Lost);
    placed_and_ended(&rig, "one-other", JobEnd::Lost);
    after(&rig, 10);
    let taker = submit(&rig, "one-rerun", Some("ci"), &rerun_of("one-lost"));
    assert_eq!(
        taker.record.queue_from,
        Some(first.record.submitted_at),
        "{name}: the first rerun did not take the place"
    );
    assert!(
        stored(&rig, "one-lost").rerun_taken,
        "{name}: the place was not marked taken"
    );
    assert!(
        !stored(&rig, "one-rerun").rerun_taken,
        "{name}: the rerun's own place was marked taken"
    );
    after(&rig, 10);
    submit(&rig, "one-between", Some("ci"), &QueueHint::default());
    after(&rig, 10);
    let again = submit(&rig, "one-again", Some("ci"), &rerun_of("one-lost"));
    assert!(again.created, "{name}: the second rerun was refused");
    assert_eq!(
        again.record.queue_from, None,
        "{name}: a second rerun took the place again"
    );
    let minted = NewJob {
        id: None,
        spec: full_spec(),
        priority: 0,
        client: Some(client("ci")),
    };
    let minted_again = rig
        .jobs
        .insert_queued_hinted(minted.clone(), &rerun_of("one-lost"), None)
        .expect("recorded");
    assert_eq!(
        minted_again.record.queue_from, None,
        "{name}: a minted second rerun took the place again"
    );
    let minted_taker = rig
        .jobs
        .insert_queued_hinted(minted, &rerun_of("one-other"), None)
        .expect("recorded");
    assert_eq!(
        minted_taker.record.queue_from,
        Some(other.record.submitted_at),
        "{name}: a minted rerun did not take the place"
    );
    assert!(
        stored(&rig, "one-other").rerun_taken,
        "{name}: a minted rerun did not mark the place taken"
    );
    let order = queue(&rig);
    let at = |text: &str| order.iter().position(|id| id == text);
    assert!(
        at("one-rerun") < at("one-between") && at("one-between") < at("one-again"),
        "{name}: the queue is not rerun, then the job between, then the second rerun: {order:?}"
    );
}

/// A lost job hands its place to a rerun recorded up to ten minutes after it ended, and to none
/// recorded later: those are queued at their own submit.
fn a_rerun_long_after_the_loss_is_queued_at_its_own_submit<B: Backend>(backend: &B) {
    let name = "a_rerun_long_after_the_loss_is_queued_at_its_own_submit";
    let rig = rig(backend);
    after(&rig, 1000);
    let first = submit(&rig, "old-in", Some("ci"), &QueueHint::default());
    submit(&rig, "old-out", Some("ci"), &QueueHint::default());
    placed_and_ended(&rig, "old-in", JobEnd::Lost);
    placed_and_ended(&rig, "old-out", JobEnd::Lost);
    after(&rig, 600);
    let inside = submit(&rig, "old-in-rerun", Some("ci"), &rerun_of("old-in"));
    assert_eq!(
        inside.record.queue_from,
        Some(first.record.submitted_at),
        "{name}: a rerun at the window's end did not take the place"
    );
    after(&rig, 1);
    let outside = submit(&rig, "old-out-rerun", Some("ci"), &rerun_of("old-out"));
    assert!(outside.created, "{name}: a late rerun was refused");
    assert_eq!(
        outside.record.queue_from, None,
        "{name}: a rerun past the window took the place"
    );
    assert!(
        !stored(&rig, "old-out").rerun_taken,
        "{name}: a place no rerun took was marked taken"
    );
}

/// A rerun whose earlier job's place another rerun takes between its read and its commit is
/// recorded, with an id or a minted one, at its own submit, and the place stays the other's.
fn a_rerun_that_loses_the_place_to_another_is_recorded_without_it<B: Backend>(backend: &B)
where
    B::Store: 'static,
{
    let name = "a_rerun_that_loses_the_place_to_another_is_recorded_without_it";
    let rig = rig(backend);
    after(&rig, 1000);
    for lost in ["race-named", "race-minted"] {
        submit(&rig, lost, Some("ci"), &QueueHint::default());
        placed_and_ended(&rig, lost, JobEnd::Lost);
    }
    after(&rig, 10);
    for (lost, id) in [
        ("race-named", Some(job_id("race-loser"))),
        ("race-minted", None),
    ] {
        let other = rig.other();
        let winner = format!("{lost}-winner");
        let hint = rerun_of(lost);
        let raced = hint.clone();
        let won = winner.clone();
        rig.store.before_next(move || {
            let new = NewJob {
                id: Some(job_id(&won)),
                spec: full_spec(),
                priority: 0,
                client: Some(client("ci")),
            };
            other
                .insert_queued_hinted(new, &raced, None)
                .expect("the other rerun is recorded");
        });
        let new = NewJob {
            id,
            spec: full_spec(),
            priority: 0,
            client: Some(client("ci")),
        };
        let loser = rig
            .jobs
            .insert_queued_hinted(new, &hint, None)
            .expect("the rerun that lost the race is recorded");
        assert!(loser.created, "{name}: {lost}: the rerun was not recorded");
        assert_eq!(
            loser.record.queue_from, None,
            "{name}: {lost}: the rerun that lost the race took the place"
        );
        assert!(
            stored(&rig, &winner).queue_from.is_some(),
            "{name}: {lost}: the rerun that won the race lost the place"
        );
    }
}

/// A `rerun_of` that does not name a job of the same client that the farm ended is not
/// refused: the job is recorded and queued at its own submit (`queue_from` unset). That is an
/// unknown id, another client's lost job, a job still queued, and a job that succeeded,
/// failed or was cancelled.
fn a_rerun_of_a_job_that_cannot_hand_over_is_queued_at_its_own_submit<B: Backend>(backend: &B) {
    let name = "a_rerun_of_a_job_that_cannot_hand_over_is_queued_at_its_own_submit";
    let rig = rig(backend);
    after(&rig, 1000);
    submit(&rig, "no-other", Some("other"), &QueueHint::default());
    placed_and_ended(&rig, "no-other", JobEnd::Lost);
    submit(&rig, "no-queued", Some("ci"), &QueueHint::default());
    for (text, end) in [
        ("no-ok", crate::suite::exited(0)),
        ("no-bad", crate::suite::exited(1)),
        ("no-cancel", crate::suite::cancelled()),
    ] {
        submit(&rig, text, Some("ci"), &QueueHint::default());
        let id = job_id(text);
        rig.jobs
            .place(&id, host("host-a"), share())
            .expect("placed");
        rig.jobs
            .transition(&id, JobState::Placed, JobState::Starting)
            .expect("starting");
        rig.jobs
            .transition(&id, JobState::Starting, JobState::Running)
            .expect("running");
        rig.jobs.end_job(&id, end).expect("ends");
    }
    after(&rig, 10);
    let named = [
        "no-unknown",
        "no-other",
        "no-queued",
        "no-ok",
        "no-bad",
        "no-cancel",
    ];
    for (n, earlier) in named.into_iter().enumerate() {
        let text = format!("no-rerun-{n}");
        let rerun = submit(&rig, &text, Some("ci"), &rerun_of(earlier));
        assert!(rerun.created, "{name}: the rerun of {earlier} was refused");
        assert_eq!(
            (rerun.record.queue_from, rerun.record.queue_lead_secs),
            (None, 0),
            "{name}: the rerun of {earlier} was given a place"
        );
    }
}

/// A resubmit of a stored id with another hint answers the stored record as it was recorded:
/// not created, its place unchanged, whether the first submit had a place or not.
fn a_resubmit_with_another_hint_answers_the_stored_record_unchanged<B: Backend>(backend: &B) {
    let name = "a_resubmit_with_another_hint_answers_the_stored_record_unchanged";
    let rig = rig(backend);
    after(&rig, 1000);
    submit(&rig, "re-lost", Some("ci"), &QueueHint::default());
    placed_and_ended(&rig, "re-lost", JobEnd::Lost);
    after(&rig, 100);
    let led = submit(&rig, "re-led", Some("ci"), &lead(300));
    let plain = submit(&rig, "re-plain", Some("ci"), &QueueHint::default());
    let again = submit(&rig, "re-led", Some("ci"), &rerun_of("re-lost"));
    assert!(!again.created, "{name}: a resubmit recorded a job");
    assert_eq!(
        again.record, led.record,
        "{name}: the answer is not the record first stored"
    );
    let moved = submit(&rig, "re-plain", Some("ci"), &lead(600));
    assert_eq!(
        (moved.created, moved.record.queue_from),
        (false, None),
        "{name}: a resubmit gave an unplaced job a place"
    );
    assert_eq!(
        stored(&rig, "re-plain"),
        plain.record,
        "{name}: the stored job changed"
    );
}

/// A job placed and sent back to the queue keeps its place: after a failed prepare requeues
/// it, its `queue_from` and `queue_lead_secs` are those it was recorded with, and the queue
/// still puts it ahead of a job submitted within its lead.
fn a_job_sent_back_to_the_queue_keeps_its_place<B: Backend>(backend: &B) {
    let name = "a_job_sent_back_to_the_queue_keeps_its_place";
    let rig = rig(backend);
    after(&rig, 1000);
    let led = submit_spec(&rig, "back-led", None, whole_host_spec(), &lead(300));
    after(&rig, 100);
    let plain = QueueHint::default();
    submit_spec(&rig, "back-other", None, whole_host_spec(), &plain);
    let id = job_id("back-led");
    rig.jobs
        .place(&id, host("host-a"), crate::Booked::WholeHost)
        .expect("placed");
    after(&rig, 1);
    let (back, _) = rig
        .jobs
        .requeue_failed_prepare(&id)
        .expect("a failed prepare requeues");
    assert_eq!(
        (back.state, back.queue_from, back.queue_lead_secs),
        (JobState::Queued, led.record.queue_from, 300),
        "{name}: the requeue changed the job's place"
    );
    assert_eq!(
        stored(&rig, "back-led").queue_from,
        led.record.queue_from,
        "{name}: the stored row lost its place"
    );
    assert_eq!(
        queue(&rig),
        ["back-led", "back-other"],
        "{name}: the requeued job is not ahead of the job submitted within its lead"
    );
}

/// A job submitted with no hint has no `queue_from` and a lead of 0, and `queue_from` is also
/// unset for a lead of nothing.
fn a_job_without_a_hint_has_no_place_of_its_own<B: Backend>(backend: &B) {
    let name = "a_job_without_a_hint_has_no_place_of_its_own";
    let rig = rig(backend);
    after(&rig, 1000);
    let plain = submit(&rig, "nh-plain", None, &QueueHint::default());
    let zero = submit(&rig, "nh-zero", None, &lead(0));
    for (text, job) in [("nh-plain", plain), ("nh-zero", zero)] {
        assert_eq!(
            (job.record.queue_from, job.record.queue_lead_secs),
            (None, 0),
            "{name}: {text} was given a place"
        );
        assert_eq!(
            stored(&rig, text).queued_since(),
            job.record.submitted_at,
            "{name}: {text} is not queued at its submit"
        );
    }
    let again = NewJob {
        id: Some(job_id("nh-plain")),
        spec: full_spec(),
        priority: 0,
        client: None,
    };
    let answer = rig
        .jobs
        .insert_queued(again)
        .expect("answers the stored job");
    assert!(!answer.created, "{name}: a plain resubmit recorded a job");
}
