//! The budget a server sets on the class profiles (`ProfileBudget`, a share of its memory limit)
//! and the two ways a class goes under it: the background release of the classes idle past the
//! keep window, from nine tenths of the budget down to four fifths, and the eviction at the
//! budget itself, the class whose last run ended earliest first.

use js_sizing::{Basis, Instance, Key, PlatformClass, RunSeries, Shape};

use js_types::sched::FarmTime;

use super::super::tests::{capture, sizes_with};
use super::super::{ClassProfile, Profiles};
use super::{Classes, MILLIS_PER_DAY, ProfileBudget, class_bytes};
use crate::sizes::Curves;
use crate::telemetry::ProfileMemory;

/// The farm time the tests release at: day 20,000 since the epoch.
const NOW_MS: u64 = 20_000 * MILLIS_PER_DAY;

/// The key of the class of hash `n`.
fn key(n: u64) -> Key {
    Key::new(
        Instance::new("kbf"),
        PlatformClass::new("linux/x86_64"),
        Basis::Cgroup,
        Shape(n),
        None,
    )
}

/// A class that has learned nothing and whose last run ended at `ended_ms`.
fn ended(ended_ms: u64) -> ClassProfile {
    let mut class = ClassProfile::new();
    class.last_ended_ms = ended_ms;
    class
}

/// The bytes a class of no run holds (every key of [`key`] holds as many).
fn one() -> usize {
    class_bytes(&key(0), &ended(0))
}

/// The budget of a server whose memory limit gives `bytes` to the profiles, keeping the classes
/// whose last run ended within `keep_days` days.
fn budget_of(bytes: usize, keep_days: u64) -> ProfileBudget {
    ProfileBudget::of_memory_limit(bytes as u64 * 4, keep_days)
}

/// The hashes of the classes `classes` holds, in key order.
fn held(classes: &Classes) -> Vec<u64> {
    classes.map.keys().map(|key| key.shape().0).collect()
}

/// A class taught `runs` runs of `secs` seconds of CPU and memory through the path a run's check
/// takes ([`Profiles::learn`]), the last ending at `ended_ms`; taken out of `profiles`.
fn taught(
    profiles: &mut Profiles,
    n: u64,
    (runs, secs): (u64, usize),
    ended_ms: u64,
) -> ClassProfile {
    let points = vec![16u32; secs];
    for at in 0..runs {
        let series = RunSeries {
            granularity_secs: 1,
            points: &points,
            run_usec: secs as u64 * 1_000_000,
        };
        let end = ended_ms - (runs - 1 - at);
        profiles.learn(key(n), end, |class| {
            class.cpu.check_and_learn(series, end, true);
            class.memory.check_and_learn(series, end, true);
        });
    }
    profiles.classes.take(&key(n)).expect("taught")
}

/// Asserts that a farm-shaped day of classes, about 400 MiB of profiles all used within the last
/// day, keeps every class and its curve under the budget of a server of a 16 GiB memory limit (4
/// GiB), through the background release of each pass and through the eviction at the budget:
/// nothing is released or evicted. The mix is the farm's (`docs/design/placement-profiles-live.md`,
/// question 10): about a fifth of the classes that ran in a day keep 64 runs, half hold under
/// 6 KB, most of those one run; here two classes in eleven are mature, one keeps 16 runs, three
/// keep four and five keep one. The same
/// classes under the 256 MiB the profiles were once held to lose those whose last run ended
/// earliest, though they ran within the day. Catches a budget that is not the share of the limit,
/// a release that lets go classes used within the keep window, and an eviction below the budget.
#[test]
fn a_farm_shaped_day_of_400_mib_of_classes_keeps_every_curve() {
    let mut teacher = Profiles::default();
    let shapes = [
        taught(&mut teacher, 0, (70, 128), NOW_MS),
        taught(&mut teacher, 1, (16, 64), NOW_MS),
        taught(&mut teacher, 2, (4, 30), NOW_MS),
        taught(&mut teacher, 3, (1, 30), NOW_MS),
    ];
    let mix = [0, 0, 1, 2, 2, 2, 3, 3, 3, 3, 3];
    let mut profiles = Profiles::default();
    profiles.set_budget(ProfileBudget::of_memory_limit(16 << 30, 90));
    let mut old = Classes::with_bound(256 << 20);
    let mut n = 0u64;
    while profiles.classes.bytes() < 400 << 20 {
        let mut class = shapes[mix[n as usize % mix.len()]].clone();
        // Spread over the day before now, the earliest first.
        class.last_ended_ms = NOW_MS - MILLIS_PER_DAY + 1 + n;
        profiles.insert(key(n + 10), class.clone());
        old.put(key(n + 10), class);
        n += 1;
        if n.is_multiple_of(1024) {
            assert_eq!(profiles.release(NOW_MS), 0, "class {n}");
        }
    }
    assert_eq!(profiles.release(NOW_MS), 0);
    let memory = profiles.memory();
    assert!(memory.held_bytes >= 400 << 20, "{memory:?}");
    assert_eq!(memory.budget_bytes, Some(4 << 30));
    assert_eq!((memory.released, memory.evicted), (0, 0));
    assert_eq!(profiles.len() as u64, n);
    for at in 0..n {
        let class = profiles.get(&key(at + 10)).expect("every class is kept");
        assert!(class.memory.runs() > 0, "class {at} keeps its runs");
    }
    // The fixed bound of before keeps fewer, and drops the earliest of the day first.
    assert!(old.memory().evicted > 0);
    assert!((old.len() as u64) < n);
    assert!(old.get(&key(10)).is_none());
    assert!(old.get(&key(n + 9)).is_some());
}

/// Asserts that once a class puts the profiles over the whole budget the classes whose last run
/// ended earliest go, and none used within the last day while an older one is held: classes of
/// ten days, put in an order that is not their order of use, then classes of the last day until
/// the budget is passed. The evicted classes are exactly the oldest ones, counted. Catches an
/// eviction by key or by the order classes were put, one that spares the keep window at the budget
/// (and so passes the budget), and one that goes past the oldest.
#[test]
fn at_the_budget_the_classes_used_longest_ago_go_and_none_used_in_the_last_day() {
    let mut classes = Classes::default();
    classes.set_budget(budget_of(40 * one(), 90));
    // 30 classes, three a day over the ten days before the last (each a millisecond or more
    // before it), put newest day first.
    for day in 0..10u64 {
        for at in 0..3u64 {
            let n = day * 3 + at;
            let ended_ms = NOW_MS - (10 - day) * MILLIS_PER_DAY - at - 1;
            classes.put(key(100 - n), ended(ended_ms));
        }
    }
    assert_eq!(classes.len(), 30);
    // 25 classes of the last day: 15 more than the budget holds.
    for at in 0..25u64 {
        classes.put(key(200 + at), ended(NOW_MS - at * 1000));
    }
    assert_eq!(classes.len(), 40);
    assert_eq!(classes.memory().evicted, 15);
    let day_ago = NOW_MS - MILLIS_PER_DAY;
    let kept: Vec<u64> = classes.map.values().map(|c| c.last_ended_ms).collect();
    assert!(kept.iter().filter(|ended| **ended >= day_ago).count() == 25);
    // The 15 evicted are the 15 oldest of the 30: the first five of the ten days.
    let oldest_kept = kept.iter().copied().min().expect("held");
    assert_eq!(oldest_kept, NOW_MS - 5 * MILLIS_PER_DAY - 3);
    assert_eq!(classes.memory().released, 0);
}

/// Asserts the background release: past nine tenths of the budget the classes idle past the keep
/// window go, the oldest first, until the profiles hold four fifths of it; a class used within
/// the window is never released, even when that leaves them above four fifths; at nine tenths
/// exactly nothing goes. Catches a release that starts at the budget or below nine tenths, one
/// that stops above four fifths with idle classes left or goes below it, and one that lets go a
/// class used within the window.
#[test]
fn past_nine_tenths_the_release_lets_idle_classes_go_down_to_four_fifths() {
    let budget = budget_of(100 * one(), 30);
    let idle = |at: u64| NOW_MS - 31 * MILLIS_PER_DAY - (100 - at);
    let recent = |at: u64| NOW_MS - at;
    // 60 idle classes and 30 used within the window: 90 classes, nine tenths exactly.
    let fill = |idle_count: u64, recent_count: u64| {
        let mut classes = Classes::default();
        classes.set_budget(budget);
        for at in 0..idle_count {
            classes.put(key(at), ended(idle(at)));
        }
        for at in 0..recent_count {
            classes.put(key(1000 + at), ended(recent(at)));
        }
        classes
    };
    let mut at_line = fill(60, 30);
    assert_eq!(at_line.release(NOW_MS), 0, "nine tenths exactly");
    // One more: past nine tenths, released down to 80 classes, the ten oldest idle.
    let mut past = fill(61, 30);
    assert_eq!(past.release(NOW_MS), 11);
    assert_eq!(past.len(), 80);
    assert_eq!(past.bytes(), 80 * one());
    assert!(past.get(&key(10)).is_none());
    assert!(past.get(&key(11)).is_some());
    assert_eq!(past.memory().released, 11);
    assert_eq!(past.release(NOW_MS), 0, "under nine tenths again");
    // Mostly recent: every idle class goes and the release stops at the window, above 80.
    let mut recent_full = fill(5, 90);
    assert_eq!(recent_full.release(NOW_MS), 5);
    assert_eq!(recent_full.len(), 90);
    assert!(held(&recent_full).iter().all(|n| *n >= 1000));
    // A class whose last run ended at the window's edge is within it.
    let mut edge = Classes::default();
    edge.set_budget(budget);
    for at in 0..95u64 {
        edge.put(key(at), ended(NOW_MS - 30 * MILLIS_PER_DAY + at));
    }
    assert_eq!(edge.release(NOW_MS), 0);
}

/// Asserts that a budget set on classes held evicts at once down to it, the oldest first; that the
/// default budget bounds nothing and reports no budget; that a budget is a quarter of the memory
/// limit, rounded down, and the keep window whole days; that a copy of the classes (a teaching
/// starts from one) keeps the budget and counts on the same counters; and that classes loaded in
/// place of others take their budget and their counts. Catches a budget applied only from the next
/// put (a start that loads more than its budget would keep it), a default bound left at a fixed
/// size, a share other than a quarter, a copy that forgets the budget, and a dropped count that
/// goes down when a teaching's history or a load takes the place of the classes.
#[test]
fn a_budget_set_on_held_classes_evicts_at_once_and_the_default_bounds_nothing() {
    let mut classes = Classes::default();
    for at in 0..50u64 {
        classes.put(key(at), ended(NOW_MS - 50 + at));
    }
    assert_eq!(
        classes.memory(),
        ProfileMemory {
            held_bytes: 50 * one() as u64,
            budget_bytes: None,
            released: 0,
            evicted: 0,
            over_budget: false,
            over_budget_total: 0,
        }
    );
    assert_eq!(classes.release(NOW_MS), 0, "no budget, no release");
    classes.set_budget(budget_of(20 * one(), 90));
    assert_eq!(classes.len(), 20);
    assert_eq!(held(&classes), (30..50).collect::<Vec<u64>>());
    assert_eq!(classes.memory().evicted, 30);
    assert_eq!(classes.memory().budget_bytes, Some(20 * one() as u64));
    let mut copy = classes.clone();
    assert_eq!(copy.memory(), classes.memory());
    assert_eq!(copy.budget, classes.budget);
    // A copy (a teaching's history) counts on the counters of what it copies, so the counts do
    // not go down when it takes the original's place: here it evicts five more.
    copy.put(key(100), ended(NOW_MS));
    copy.set_budget(budget_of(16 * one(), 90));
    assert_eq!(classes.memory().evicted, 35);
    // Classes loaded in place of others take their budget, evicting at once, and their counts.
    let mut loaded = Classes::default();
    for at in 0..20u64 {
        loaded.put(key(300 + at), ended(NOW_MS - 20 + at));
    }
    loaded.carry_from(&copy);
    assert_eq!(loaded.len(), 16);
    assert_eq!(loaded.budget, copy.budget);
    assert_eq!(loaded.memory().evicted, 39);
    assert_eq!(classes.memory().evicted, 39);
    let budget = ProfileBudget::of_memory_limit(4 * 1000 + 3, 2);
    assert_eq!(budget.bytes(), Some(1000));
    assert_eq!(budget.keep_ms, 2 * MILLIS_PER_DAY);
    assert_eq!(ProfileBudget::default().bytes(), None);
    assert_eq!(ProfileBudget::default().bound(), usize::MAX);
}

/// Asserts what the sizes do with the budget: sizes that keep profiles hold them to it, run the
/// release at the time given in farm milliseconds and report what they hold; sizes that keep none
/// ([`Curves::Off`]) report nothing and release nothing. A release that let classes go logs one
/// line, compared whole, with how many and what the profiles hold against their budget; one that
/// let none go logs nothing. Catches a budget lost between the placer and its profiles, a release
/// read in another unit of time, a report of profiles that do not exist, and a release that goes
/// unlogged or logs other figures than the profiles hold.
#[test]
fn the_sizes_hold_their_profiles_to_the_budget_and_report_them() {
    let mut off = sizes_with(Curves::Off);
    off.set_profile_budget(budget_of(10 * one(), 1));
    off.release_profiles(FarmTime::from_millis(NOW_MS));
    assert_eq!(off.profile_memory(), None);

    let mut sizes = sizes_with(Curves::Shadow);
    let profiles = sizes.profiles.as_mut().expect("kept");
    for at in 0..12u64 {
        profiles.insert(key(at), ended(NOW_MS - 2 * MILLIS_PER_DAY - (12 - at)));
    }
    sizes.set_profile_budget(budget_of(10 * one(), 1));
    assert_eq!(sizes.profile_memory().map(|m| m.evicted), Some(2));
    // Ten classes of ten: past nine tenths, all idle past a day, released down to eight.
    let (lines, _guard) = capture();
    sizes.release_profiles(FarmTime::from_millis(NOW_MS));
    let memory = sizes.profile_memory().expect("kept");
    assert_eq!((memory.released, memory.held_bytes), (2, 8 * one() as u64));
    let logged = format!(
        " INFO class profiles idle past the history retention released released=2 \
         held_bytes={} budget_bytes={}",
        8 * one(),
        10 * one()
    );
    assert_eq!(lines.taken(), [logged]);
    // Under nine tenths a release lets nothing go, and logs nothing.
    sizes.release_profiles(FarmTime::from_millis(NOW_MS));
    assert_eq!(sizes.profile_memory().map(|m| m.released), Some(2));
    assert_eq!(lines.taken(), Vec::<String>::new());
}
