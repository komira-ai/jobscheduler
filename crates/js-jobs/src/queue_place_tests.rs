//! Where a new job enters the queue: the lead and its cap, and which earlier jobs hand their
//! place to a rerun.

use std::collections::BTreeMap;
use std::time::Duration;

use js_state::StoreTime;

use super::{Entry, MAX_QUEUE_LEAD, QueueHint, RERUN_WINDOW};
use crate::codec::Carried;
use crate::ids::{ClientName, JobId};
use crate::record::{JobRecord, JobState, StartFailure};
use crate::suite::full_spec;

fn at(secs: u64) -> StoreTime {
    StoreTime::from_duration(Duration::from_secs(secs))
}

fn client(name: &str) -> ClientName {
    ClientName::parse(name).expect("a client name")
}

/// A job of `client` submitted at 100 s and ended at 900 s, in `state`, queued from `from` when
/// that is given.
fn earlier(state: JobState, client: Option<ClientName>, from: Option<StoreTime>) -> JobRecord {
    JobRecord {
        id: JobId::parse("k1-7-1").expect("an id"),
        spec: full_spec(),
        priority: 0,
        state,
        submitted_at: at(100),
        placed_at: None,
        started_at: None,
        ended_at: Some(at(900)),
        host: None,
        cancel_requested: false,
        cancel_requested_at: None,
        result: None,
        start_failure_detail: None,
        lost_cause: None,
        retention_ends: None,
        deadline_floor: None,
        client,
        failed_prepares: 0,
        prepare_bars: BTreeMap::new(),
        held_refusals: Vec::new(),
        capacity_refusals: Vec::new(),
        queue: crate::QueueTrail::default(),
        attempt: crate::AttemptTrail::default(),
        retry_memory_bytes: None,
        queue_from: from,
        queue_lead_secs: 0,
        rerun_taken: false,
        carried: Carried::default(),
    }
}

fn lead(secs: u64) -> QueueHint {
    QueueHint {
        lead: Duration::from_secs(secs),
        rerun_of: None,
    }
}

// Catches a lead not taken off the submit, taken past the cap or past the clock's origin, kept to
// the millisecond instead of the whole second, or a job with no lead given a time of its own (its
// row would then differ from the bytes a build before the field wrote).
#[test]
fn a_lead_queues_the_job_that_much_earlier_up_to_the_cap() {
    let now = at(1_000);
    let none = Entry::of(&QueueHint::default(), None, None);
    assert_eq!((none.lead_secs, none.queue_from(now)), (0, None));
    let one = Entry::of(&lead(1), None, None);
    assert_eq!((one.lead_secs, one.queue_from(now)), (1, Some(at(999))));
    let capped = Entry::of(&lead(u64::from(u32::MAX) + 7), None, None);
    assert_eq!(capped.lead_secs, 600);
    assert_eq!(capped.queue_from(now), Some(at(400)));
    assert_eq!(MAX_QUEUE_LEAD, Duration::from_secs(600));
    let part = QueueHint {
        lead: Duration::from_millis(1_999),
        rerun_of: None,
    };
    assert_eq!(Entry::of(&part, None, None).lead_secs, 1);
    let below = QueueHint {
        lead: Duration::from_millis(999),
        rerun_of: None,
    };
    assert_eq!(Entry::of(&below, None, None).queue_from(now), None);
    assert_eq!(capped.queue_from(at(30)), Some(StoreTime::ZERO));
    assert_eq!(capped.queue_from(StoreTime::ZERO), None, "at the origin");
}

// Catches a rerun that does not take the place of a job the farm ended (lost, or each way of
// failing to start), takes the earlier job's submit instead of the place that job itself held,
// or takes a later place than its own lead gives it.
#[test]
fn a_rerun_of_a_job_the_farm_ended_takes_its_place() {
    let ci = Some(client("ci"));
    let hint = QueueHint {
        lead: Duration::ZERO,
        rerun_of: Some(JobId::parse("k1-7-1").expect("an id")),
    };
    let now = at(1_000);
    for state in [
        JobState::Lost,
        JobState::FailedToStart(StartFailure::NoCapacity),
        JobState::FailedToStart(StartFailure::StartTimeout),
        JobState::FailedToStart(StartFailure::AgentRefused),
    ] {
        let lost = earlier(state, ci.clone(), None);
        let entry = Entry::of(&hint, Some(&lost), ci.as_ref());
        assert_eq!(entry.queue_from(now), Some(at(100)), "{state:?}");
        let rerun_again = earlier(state, ci.clone(), Some(at(40)));
        let entry = Entry::of(&hint, Some(&rerun_again), ci.as_ref());
        assert_eq!(
            entry.queue_from(now),
            Some(at(40)),
            "{state:?}: its own place"
        );
    }
    let lost = earlier(JobState::Lost, ci.clone(), None);
    let led = QueueHint {
        lead: Duration::from_secs(600),
        ..hint.clone()
    };
    let entry = Entry::of(&led, Some(&lost), ci.as_ref());
    assert_eq!(
        entry.queue_from(now),
        Some(at(100)),
        "the earlier of the two"
    );
    assert_eq!(
        entry.queue_from(at(650)),
        Some(at(50)),
        "the lead is earlier"
    );
}

// Catches a place handed over by a job the farm did not end (one still queued or running, one
// that ran to its end, one cancelled), by another client's job (with a client or without), or
// to a job of no client from a client's; each such rerun is queued as though it named none.
#[test]
fn a_rerun_of_any_other_job_is_queued_at_its_own_time() {
    let ci = Some(client("ci"));
    let hint = QueueHint {
        lead: Duration::ZERO,
        rerun_of: Some(JobId::parse("k1-7-1").expect("an id")),
    };
    let now = at(1_000);
    for state in [
        JobState::Queued,
        JobState::Running,
        JobState::Succeeded,
        JobState::Failed,
        JobState::Cancelled,
    ] {
        let other = earlier(state, ci.clone(), None);
        let entry = Entry::of(&hint, Some(&other), ci.as_ref());
        assert_eq!(entry, Entry::default(), "{state:?}");
        assert_eq!(entry.queue_from(now), None, "{state:?}");
    }
    for (theirs, ours) in [
        (Some(client("other")), ci.clone()),
        (None, ci.clone()),
        (ci.clone(), None),
    ] {
        let lost = earlier(JobState::Lost, theirs.clone(), None);
        let entry = Entry::of(&hint, Some(&lost), ours.as_ref());
        assert_eq!(entry.queue_from(now), None, "{theirs:?} to {ours:?}");
    }
    let unclaimed = earlier(JobState::Lost, None, None);
    let entry = Entry::of(&hint, Some(&unclaimed), None);
    assert_eq!(entry.queue_from(now), Some(at(100)), "both of no client");
    assert_eq!(Entry::of(&hint, None, ci.as_ref()).queue_from(now), None);
}

// Catches a rerun that takes the place of a job lost longer ago than the window (an old loss
// would put new work ahead of everything queued since), one that does not take it at the
// window's end, one that takes the place of a job whose place a rerun already took or that has
// no end time, and an entry without its rerun that keeps the earlier job's place.
#[test]
fn a_rerun_takes_a_place_only_once_and_only_within_the_window_after_the_loss() {
    let ci = Some(client("ci"));
    let hint = QueueHint {
        lead: Duration::ZERO,
        rerun_of: Some(JobId::parse("k1-7-1").expect("an id")),
    };
    assert_eq!(RERUN_WINDOW, Duration::from_secs(600));
    let lost = earlier(JobState::Lost, ci.clone(), None);
    let entry = Entry::of(&hint, Some(&lost), ci.as_ref());
    assert_eq!(entry.taken(at(1_500)), Some(at(100)), "at the window's end");
    assert_eq!(entry.queue_from(at(1_500)), Some(at(100)));
    assert_eq!(entry.taken(at(1_501)), None, "past the window");
    assert_eq!(entry.queue_from(at(1_501)), None, "past the window");
    let led = QueueHint {
        lead: Duration::from_secs(60),
        ..hint.clone()
    };
    let led = Entry::of(&led, Some(&lost), ci.as_ref());
    assert_eq!(led.queue_from(at(2_000)), Some(at(1_940)), "the lead alone");
    assert_eq!(
        led.without_rerun().queue_from(at(1_000)),
        Some(at(940)),
        "without its rerun"
    );
    assert_eq!(led.without_rerun().taken(at(1_000)), None);
    let taken = JobRecord {
        rerun_taken: true,
        ..lost.clone()
    };
    let entry = Entry::of(&hint, Some(&taken), ci.as_ref());
    assert_eq!(entry, Entry::default(), "a place handed over twice");
    let unended = JobRecord {
        ended_at: None,
        ..lost
    };
    let entry = Entry::of(&hint, Some(&unended), ci.as_ref());
    assert_eq!(entry, Entry::default(), "a job with no end time");
}
