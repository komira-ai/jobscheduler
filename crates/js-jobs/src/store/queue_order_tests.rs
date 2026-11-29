//! The queue order of two jobs ([`super::queue_order`]) as the queue time and priority set it.

use std::cmp::Ordering;
use std::sync::Arc;
use std::time::Duration;

use js_state::fake::{Fake, Flaw};
use js_state::{ManualClock, StoreTime};

use super::queue_order;
use crate::suite::{full_spec, job_id};
use crate::{JobRecord, JobStore, NewJob, RandomIds};

/// A queued record of job `text` with `priority`, submitted at `submitted` seconds and queued
/// from `from` seconds when that is given: a record a store wrote, with those fields set.
fn record(text: &str, priority: i32, submitted: u64, from: Option<u64>) -> JobRecord {
    let at = |secs: u64| StoreTime::from_duration(Duration::from_secs(secs));
    let store = Arc::new(Fake::with_flaw(
        Arc::new(ManualClock::default()),
        Flaw::None,
    ));
    let jobs = JobStore::new(store, RandomIds).expect("the job store opens");
    let new = NewJob {
        id: Some(job_id(text)),
        spec: full_spec(),
        priority: 0,
        client: None,
    };
    let recorded = jobs.insert_queued(new).expect("queued").record;
    JobRecord {
        priority,
        submitted_at: at(submitted),
        queue_from: from.map(at),
        ..recorded
    }
}

/// Of equal priority, the job queued from the earlier time goes first, whether the time is
/// its submit or its `queue_from`, whatever its id; equal queue times fall to the lower id,
/// and a job is equal to itself.
#[test]
fn equal_priority_orders_by_queue_time_then_id() {
    let plain = record("z-plain", 0, 100, None);
    let led = record("y-led", 0, 150, Some(90));
    assert_eq!(
        queue_order(&led, &plain),
        Ordering::Less,
        "a job queued from 90 does not go before one queued from 100"
    );
    assert_eq!(queue_order(&plain, &led), Ordering::Greater);
    let tied = record("a-tied", 0, 95, Some(100));
    assert_eq!(
        queue_order(&tied, &plain),
        Ordering::Less,
        "equal queue times are not ordered by the lower id"
    );
    assert_eq!(queue_order(&plain, &plain), Ordering::Equal);
}

/// A higher priority goes first whatever the queue time: a job queued much later but at a
/// higher priority is ahead of an earlier one.
#[test]
fn a_higher_priority_goes_first_whatever_the_queue_time() {
    let early = record("a-early", 0, 10, Some(1));
    let urgent = record("z-urgent", 5, 1000, None);
    assert_eq!(
        queue_order(&urgent, &early),
        Ordering::Less,
        "a later job of higher priority is not first"
    );
    assert_eq!(queue_order(&early, &urgent), Ordering::Greater);
}
