//! A job's priority class: its names, its row byte, and how class and age order the queue.

use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::time::Duration;

use js_state::StoreTime;

use super::{CLASS_STEP, JOB_CLASSES, JobClass};
use crate::codec::Carried;
use crate::ids::JobId;
use crate::queue_order;
use crate::record::{JobRecord, JobState};
use crate::suite::full_spec;

fn at(secs: u64) -> StoreTime {
    StoreTime::from_duration(Duration::from_secs(secs))
}

/// A queued job `id` of `class` and priority 0 submitted at `secs` seconds.
fn job(id: &str, class: JobClass, secs: u64) -> JobRecord {
    JobRecord {
        id: JobId::parse(id).expect("an id"),
        spec: full_spec(),
        priority: 0,
        state: JobState::Queued,
        submitted_at: at(secs),
        placed_at: None,
        started_at: None,
        ended_at: None,
        host: None,
        cancel_requested: false,
        cancel_requested_at: None,
        result: None,
        start_failure_detail: None,
        lost_cause: None,
        retention_ends: None,
        deadline_floor: None,
        client: None,
        failed_prepares: 0,
        prepare_bars: BTreeMap::new(),
        held_refusals: Vec::new(),
        capacity_refusals: Vec::new(),
        queue: crate::QueueTrail::default(),
        attempt: crate::AttemptTrail::default(),
        retry_memory_bytes: None,
        class,
        carried: Carried::default(),
    }
}

// Catches a class written or read under another name, a name that parses to the wrong class, and
// a text no class has read as one.
#[test]
fn each_class_is_named_as_the_configuration_names_it() {
    let names: Vec<&str> = JOB_CLASSES.iter().map(|class| class.as_str()).collect();
    assert_eq!(names, ["default", "pr-check", "release"]);
    for class in JOB_CLASSES {
        assert_eq!(JobClass::parse(class.as_str()), Some(class));
    }
    for text in ["", "Release", "pr_check", "batch"] {
        assert_eq!(JobClass::parse(text), None, "{text:?}");
    }
    assert_eq!(JobClass::default(), JobClass::Default);
}

// Catches two classes sharing a byte, a byte that reads as another class, and a byte no class
// has read as one.
#[test]
fn each_class_has_a_byte_of_its_own() {
    let codes: Vec<u8> = JOB_CLASSES.iter().map(|class| class.code()).collect();
    assert_eq!(codes, [0, 1, 2]);
    for class in JOB_CLASSES {
        assert_eq!(JobClass::of_code(class.code()), Some(class));
    }
    assert_eq!(JobClass::of_code(3), None);
    assert_eq!(JobClass::of_code(u8::MAX), None);
}

// Catches a class that does not move a job ahead (release behind an older pull-request check of
// less than a step), a class that moves it ahead for ever (an old check must outrank new release
// work once it has waited a step longer), a step of another size, and a tie not broken by the id.
#[test]
fn a_class_goes_ahead_of_the_class_below_by_one_step_of_age_and_no_more() {
    assert_eq!(CLASS_STEP, Duration::from_secs(600));
    let check = job("a-check", JobClass::PrCheck, 1_000);
    let release_soon = job("z-release", JobClass::Release, 1_599);
    assert_eq!(queue_order(&release_soon, &check), Ordering::Less);
    let release_late = job("z-release", JobClass::Release, 1_601);
    assert_eq!(queue_order(&check, &release_late), Ordering::Less);
    let release_even = job("z-release", JobClass::Release, 1_600);
    assert_eq!(queue_order(&check, &release_even), Ordering::Less, "by id");
    let plain = job("a-plain", JobClass::Default, 1_000);
    let release_two = job("z-release", JobClass::Release, 2_199);
    assert_eq!(queue_order(&release_two, &plain), Ordering::Less);
    let release_past = job("z-release", JobClass::Release, 2_201);
    assert_eq!(queue_order(&plain, &release_past), Ordering::Less);
    let older = job("z-old", JobClass::Release, 900);
    assert_eq!(
        queue_order(&older, &release_soon),
        Ordering::Less,
        "submit order"
    );
}

// Catches a key that does not count the class (every class at its submit), counts it the wrong
// way, or loses it near the clock's origin (a key taken off the submit would saturate at zero).
#[test]
fn the_queue_key_is_the_submit_plus_a_step_per_class_below_release() {
    assert_eq!(job("r", JobClass::Release, 0).queue_key(), at(0));
    assert_eq!(job("p", JobClass::PrCheck, 0).queue_key(), at(600));
    assert_eq!(job("d", JobClass::Default, 0).queue_key(), at(1_200));
    assert_eq!(job("d", JobClass::Default, 50).queue_key(), at(1_250));
    let higher = JobRecord {
        priority: 1,
        ..job("z", JobClass::Default, 5_000)
    };
    let release = job("a", JobClass::Release, 0);
    assert_eq!(
        queue_order(&higher, &release),
        Ordering::Less,
        "priority first"
    );
}
