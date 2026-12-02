//! A job's priority class: its names, its row byte, and how class and age order the queue.

use std::cmp::Ordering;
use std::collections::BTreeMap;
use std::time::Duration;

use js_state::StoreTime;

use super::{CLASS_STEP, JOB_CLASSES, JobClass, MAX_AGE, queue_order_at};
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
        input_refusals: Vec::new(),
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
    assert_eq!(names, ["default", "pr-check", "target", "release"]);
    for class in JOB_CLASSES {
        assert_eq!(JobClass::parse(class.as_str()), Some(class));
    }
    for text in ["", "Release", "pr_check", "Target", "batch"] {
        assert_eq!(JobClass::parse(text), None, "{text:?}");
    }
    assert_eq!(JobClass::default(), JobClass::Default);
}

// Catches two classes sharing a byte, a byte that reads as another class, and a byte no class
// has read as one.
#[test]
fn each_class_has_a_byte_of_its_own() {
    let codes: Vec<u8> = JOB_CLASSES.iter().map(|class| class.code()).collect();
    assert_eq!(codes, [0, 1, 3, 2]);
    for class in JOB_CLASSES {
        assert_eq!(JobClass::of_code(class.code()), Some(class));
    }
    assert_eq!(JobClass::of_code(3), Some(JobClass::Target));
    assert_eq!(JobClass::of_code(4), None);
    assert_eq!(JobClass::of_code(u8::MAX), None);
}

// Catches the target class ranked as the default (no step), as release (two steps), or ordered
// by the order the type derives instead of by rank: a target job and a check job submitted
// together are in submit order, and a release job is a step ahead of either.
#[test]
fn a_target_job_ranks_as_a_pull_request_check_does() {
    assert_eq!(JobClass::Target.as_str(), "target");
    let check = job("m-check", JobClass::PrCheck, 1_000);
    let target = job("m-target", JobClass::Target, 1_000);
    assert_eq!(check.queue_key(), target.queue_key());
    assert_eq!(target.queue_key(), at(2_800));
    assert_eq!(target.rank_at(at(600)), check.rank_at(at(600)));
    assert_eq!(target.rank_at(at(1_600)), Duration::from_secs(2_400));
    assert_eq!(queue_order(&check, &target), Ordering::Less, "by id");
    assert_eq!(queue_order(&target, &check), Ordering::Greater, "by id");
    let sooner = job("z-target", JobClass::Target, 999);
    assert_eq!(queue_order(&sooner, &check), Ordering::Less, "by submit");
    let later = job("m-later", JobClass::Target, 5_000);
    let plain = job("a-plain", JobClass::Default, 3_199);
    assert_eq!(queue_order(&plain, &later), Ordering::Less);
    let plain_late = job("a-plain", JobClass::Default, 3_201);
    assert_eq!(queue_order(&later, &plain_late), Ordering::Less);
    let release = job("a-release", JobClass::Release, 2_799);
    assert_eq!(queue_order(&release, &target), Ordering::Less);
    let release_late = job("a-release", JobClass::Release, 2_801);
    assert_eq!(queue_order(&target, &release_late), Ordering::Less);
}

// Catches a class that does not move a job ahead (release behind an older pull-request check of
// less than a step), a class that moves it ahead for ever (an old check must outrank new release
// work once it has waited a step longer), a step of another size, and a tie not broken by the
// submit.
#[test]
fn a_class_goes_ahead_of_the_class_below_by_one_step_of_age_and_no_more() {
    assert_eq!(CLASS_STEP, Duration::from_secs(1_800));
    let check = job("z-check", JobClass::PrCheck, 1_000);
    let release_soon = job("a-release", JobClass::Release, 2_799);
    assert_eq!(queue_order(&release_soon, &check), Ordering::Less);
    let release_late = job("a-release", JobClass::Release, 2_801);
    assert_eq!(queue_order(&check, &release_late), Ordering::Less);
    let release_even = job("a-release", JobClass::Release, 2_800);
    assert_eq!(
        queue_order(&check, &release_even),
        Ordering::Less,
        "by submit"
    );
    let plain = job("z-plain", JobClass::Default, 1_000);
    let release_two = job("a-release", JobClass::Release, 4_599);
    assert_eq!(queue_order(&release_two, &plain), Ordering::Less);
    let release_past = job("a-release", JobClass::Release, 4_601);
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
    assert_eq!(job("p", JobClass::PrCheck, 0).queue_key(), at(1_800));
    assert_eq!(job("d", JobClass::Default, 0).queue_key(), at(3_600));
    assert_eq!(job("d", JobClass::Default, 50).queue_key(), at(3_650));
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

// Catches an age that is not capped (a job's rank growing past an hour of waiting), a cap of
// another size, a class not counted in the rank, and an order at a time that disagrees with the
// tables' order while no job is past the cap: Slurm's `PriorityMaxAge`.
#[test]
fn the_rank_counts_the_age_up_to_an_hour_and_orders_the_queue_at_a_time() {
    assert_eq!(MAX_AGE, Duration::from_secs(3_600));
    let check = job("z-check", JobClass::PrCheck, 0);
    assert_eq!(check.rank_at(at(0)), Duration::from_secs(1_800));
    assert_eq!(check.rank_at(at(600)), Duration::from_secs(2_400));
    assert_eq!(check.rank_at(at(3_600)), Duration::from_secs(5_400));
    assert_eq!(
        check.rank_at(at(90_000)),
        Duration::from_secs(5_400),
        "capped"
    );
    let release = job("a-release", JobClass::Release, 0);
    assert_eq!(release.rank_at(at(90_000)), Duration::from_secs(7_200));
    // Below the cap, the order at any time is the tables' order.
    let plain = job("a-plain", JobClass::Default, 0);
    let later_check = job("z-check", JobClass::PrCheck, 2_000);
    for now in [2_000, 2_500, 3_600] {
        let ordered = queue_order_at(&plain, &later_check, at(now));
        assert_eq!(ordered, queue_order(&plain, &later_check), "{now}");
        assert_eq!(ordered, Ordering::Less, "{now}");
    }
    // Past it, both have waited the hour and the class decides.
    let ordered = queue_order_at(&later_check, &plain, at(10_000));
    assert_eq!(ordered, Ordering::Less);
    let twin = job("z-twin", JobClass::PrCheck, 2_000);
    assert_eq!(
        queue_order_at(&later_check, &twin, at(10_000)),
        Ordering::Less,
        "by id"
    );
    let sooner = job("z-sooner", JobClass::PrCheck, 1_000);
    assert_eq!(
        queue_order_at(&sooner, &twin, at(10_000)),
        Ordering::Less,
        "by submit"
    );
    let higher = JobRecord {
        priority: 1,
        ..plain.clone()
    };
    assert_eq!(
        queue_order_at(&higher, &release, at(90_000)),
        Ordering::Less
    );
}
