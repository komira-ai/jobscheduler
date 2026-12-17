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
    assert_eq!(
        names,
        ["default", "pr-check", "target", "release", "merge-queue"]
    );
    for class in JOB_CLASSES {
        assert_eq!(JobClass::parse(class.as_str()), Some(class));
    }
    for text in [
        "",
        "Release",
        "pr_check",
        "Target",
        "batch",
        "merge_queue",
        "MergeQueue",
        "merge-queue ",
    ] {
        assert_eq!(JobClass::parse(text), None, "{text:?}");
    }
    assert_eq!(JobClass::default(), JobClass::Default);
}

// Catches two classes sharing a byte, a byte that reads as another class, and a byte no class
// has read as one.
#[test]
fn each_class_has_a_byte_of_its_own() {
    let codes: Vec<u8> = JOB_CLASSES.iter().map(|class| class.code()).collect();
    assert_eq!(codes, [0, 1, 3, 2, 4]);
    for class in JOB_CLASSES {
        assert_eq!(JobClass::of_code(class.code()), Some(class));
    }
    assert_eq!(JobClass::of_code(3), Some(JobClass::Target));
    assert_eq!(JobClass::of_code(4), Some(JobClass::MergeQueue));
    assert_eq!(JobClass::of_code(5), None);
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
    assert_eq!(target.queue_key(), at(4_600));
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
fn the_queue_key_is_the_submit_plus_a_step_per_class_below_merge_queue() {
    assert_eq!(job("m", JobClass::MergeQueue, 0).queue_key(), at(0));
    assert_eq!(job("r", JobClass::Release, 0).queue_key(), at(1_800));
    assert_eq!(job("p", JobClass::PrCheck, 0).queue_key(), at(3_600));
    assert_eq!(job("t", JobClass::Target, 0).queue_key(), at(3_600));
    assert_eq!(job("d", JobClass::Default, 0).queue_key(), at(5_400));
    assert_eq!(job("d", JobClass::Default, 50).queue_key(), at(5_450));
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

/// The time the merge-queue tests below look at the queue: a fresh merge-queue job is submitted
/// then, and each other job `age` seconds before it.
const NOW: u64 = 20_000;

/// A fresh merge-queue job, submitted at [`NOW`], whose id sorts after every other job's here,
/// so an order that falls through to the id would put it last.
fn merge_queue() -> JobRecord {
    job("z-merge", JobClass::MergeQueue, NOW)
}

/// A job of `class` that has waited `age` seconds at [`NOW`], whose id sorts before the
/// merge-queue job's.
fn aged(class: JobClass, age: u64) -> JobRecord {
    job("a-aged", class, NOW - age)
}

/// Asserts that `first` goes ahead of `second` in the tables' order and in the order at [`NOW`],
/// and that the two orders agree, both ways round.
fn ahead_in_both(first: &JobRecord, second: &JobRecord, what: &str) {
    assert_eq!(queue_order(first, second), Ordering::Less, "{what}");
    assert_eq!(queue_order(second, first), Ordering::Greater, "{what}");
    assert_eq!(
        queue_order_at(first, second, at(NOW)),
        Ordering::Less,
        "{what}: at"
    );
    assert_eq!(
        queue_order_at(second, first, at(NOW)),
        Ordering::Greater,
        "{what}: at"
    );
}

// Catches the merge-queue class ranked at or below release (a default job that waited long
// enough would then pass it, or a release job submitted with it would), a class with no step
// over the default, and a fresh merge-queue job that a default job aged past the cap still
// passes at a pass's time: three steps over the default is 90 minutes, and a default job counts
// at most 60.
#[test]
fn a_fresh_merge_queue_job_goes_ahead_of_every_default_job() {
    let fresh = merge_queue();
    assert_eq!(fresh.rank_at(at(NOW)), Duration::from_secs(5_400));
    for age in [0, 1_800, 3_540] {
        ahead_in_both(
            &fresh,
            &aged(JobClass::Default, age),
            &format!("default aged {age}"),
        );
    }
    // Two hours is past the cap: only the order at a time counts the age as the placer does.
    let old = aged(JobClass::Default, 7_200);
    assert_eq!(old.rank_at(at(NOW)), MAX_AGE);
    assert_eq!(queue_order_at(&fresh, &old, at(NOW)), Ordering::Less);
    assert_eq!(queue_order_at(&old, &fresh, at(NOW)), Ordering::Greater);
}

// Catches a fresh merge-queue job behind a pull-request check or target job that waited under an
// hour (merge-queue at one step over pr-check instead of two), and a check of an hour that does
// not tie with it at 90 minutes (and then go first by its earlier submit, whatever the ids say).
#[test]
fn a_fresh_merge_queue_job_goes_ahead_of_a_check_under_an_hour_and_ties_with_one_of_an_hour() {
    let fresh = merge_queue();
    for class in [JobClass::PrCheck, JobClass::Target] {
        for age in [0, 3_540] {
            ahead_in_both(&fresh, &aged(class, age), &format!("{class:?} aged {age}"));
        }
    }
    let hour = aged(JobClass::PrCheck, 3_600);
    assert_eq!(hour.queue_key(), fresh.queue_key(), "a tie in the tables");
    assert_eq!(
        hour.rank_at(at(NOW)),
        fresh.rank_at(at(NOW)),
        "a tie at a time"
    );
    ahead_in_both(&hour, &fresh, "a check of an hour, by its earlier submit");
    // Past the hour the check's age is capped: still a tie at a time, still the earlier submit.
    let longer = aged(JobClass::PrCheck, 9_000);
    assert_eq!(longer.rank_at(at(NOW)), fresh.rank_at(at(NOW)));
    assert_eq!(queue_order_at(&longer, &fresh, at(NOW)), Ordering::Less);
    assert_eq!(queue_order(&longer, &fresh), Ordering::Less);
}

// Catches release work waiting for ever behind merge-queue work (merge-queue ranked more than one
// step over release), and release work going ahead of a fresh merge-queue job without having
// waited the step (merge-queue ranked at release's rank or below).
#[test]
fn release_work_that_waited_over_half_an_hour_goes_ahead_of_a_fresh_merge_queue_job() {
    let fresh = merge_queue();
    ahead_in_both(
        &aged(JobClass::Release, 1_860),
        &fresh,
        "release aged 31 minutes",
    );
    ahead_in_both(
        &fresh,
        &aged(JobClass::Release, 1_740),
        "release aged 29 minutes",
    );
    ahead_in_both(
        &fresh,
        &aged(JobClass::Release, 0),
        "release submitted with it",
    );
    let even = aged(JobClass::Release, 1_800);
    assert_eq!(even.queue_key(), fresh.queue_key());
    ahead_in_both(
        &even,
        &fresh,
        "release aged 30 minutes, by its earlier submit",
    );
}

/// The key the queue ordered a job of one of the four classes before merge-queue by: its submit
/// plus a step for each class below release.
fn key_before_merge_queue(class: JobClass, submit: u64) -> u64 {
    let below = match class {
        JobClass::Release => 0,
        JobClass::PrCheck | JobClass::Target => 1,
        JobClass::Default => 2,
        JobClass::MergeQueue => unreachable!("not one of the four"),
    };
    submit + 1_800 * below
}

// Catches a key that underflows for a class (the key of every class at the clock's origin is
// computed, which a subtraction below zero would panic on), a key that runs backwards from the
// submit, and a change in the order of the four classes that were there before merge-queue: of
// every two jobs of those classes submitted up to two hours apart, the one first before is first
// now, in the tables and at a time below the cap.
#[test]
fn the_queue_key_never_underflows_and_keeps_the_order_of_the_four_older_classes() {
    for class in JOB_CLASSES {
        for submit in [0, 1, 1_799, 1_800, 86_400] {
            let key = job("k", class, submit).queue_key();
            assert!(key >= at(submit), "{class:?} at {submit}");
            assert!(key <= at(submit + 3 * 1_800), "{class:?} at {submit}");
        }
    }
    let older = [
        JobClass::Default,
        JobClass::PrCheck,
        JobClass::Target,
        JobClass::Release,
    ];
    let submits: Vec<u64> = (0..=24).map(|step| step * 300).collect();
    for a_class in older {
        for b_class in older {
            for &a_at in &submits {
                for &b_at in &submits {
                    let a = job("a-one", a_class, a_at);
                    let b = job("b-two", b_class, b_at);
                    let before = key_before_merge_queue(a_class, a_at)
                        .cmp(&key_before_merge_queue(b_class, b_at))
                        .then(a_at.cmp(&b_at))
                        .then(Ordering::Less);
                    let what = format!("{a_class:?} at {a_at}, {b_class:?} at {b_at}");
                    assert_eq!(queue_order(&a, &b), before, "{what}");
                    // At a time when neither has waited past the cap, the order at a time is it too.
                    if a_at.abs_diff(b_at) <= 3_600 {
                        let now = at(a_at.max(b_at));
                        assert_eq!(queue_order_at(&a, &b, now), before, "{what}: at");
                    }
                }
            }
        }
    }
}
