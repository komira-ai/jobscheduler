//! The classes in use (a job queued, placed or running names them, [`Classes::name`]): they are
//! never evicted at the budget, never released, and kept when they alone are over the budget,
//! which is counted and logged once for each crossing.

use js_jobs::JobId;
use js_sizing::{Basis, Instance, Key, PlatformClass, Shape};

use super::super::ClassProfile;
use super::super::tests::capture;
use super::{Classes, MILLIS_PER_DAY, ProfileBudget, class_bytes};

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

/// The job of the name `name`.
fn job(name: &str) -> JobId {
    JobId::parse(name).unwrap()
}

/// The hashes of the classes `classes` holds, in key order.
fn held(classes: &Classes) -> Vec<u64> {
    classes.keys().map(|key| key.shape().0).collect()
}

/// Asserts that at the budget a class a job names is not evicted whenever its last run ended,
/// and that the classes no job names go, the one whose last run ended earliest first: a budget of
/// three classes, the classes 1 and 2 named by one job and 3 by none; a fourth class that ended
/// before every other's goes as it is put, then a fifth that ended last takes 3 with it, the
/// earliest of those no job names. Catches an eviction that drops a class a job names because its
/// last run ended earliest, and an index that still holds a class once a job names it.
#[test]
fn at_the_budget_the_classes_no_job_names_go_and_none_a_job_names() {
    let mut classes = Classes::default();
    classes.set_budget(budget_of(3 * one(), 90));
    classes.name(job("j1"), vec![key(1), key(2)]);
    classes.put(key(1), ended(10));
    classes.put(key(2), ended(20));
    classes.put(key(3), ended(30));
    assert_eq!(held(&classes), [1, 2, 3]);
    classes.put(key(4), ended(5));
    assert_eq!(held(&classes), [1, 2, 3], "4 ended before every other");
    classes.put(key(5), ended(40));
    assert_eq!(
        held(&classes),
        [1, 2, 5],
        "3 ended earliest of those unnamed"
    );
    assert_eq!(classes.memory().evicted, 2);
    assert!(!classes.memory().over_budget);
}

/// Asserts that a class named after it was held leaves the index of the classes that may go, and
/// goes back into it when no job names it any more: the class 1 held and named by a job is kept
/// when a budget below one class is set, and goes at once when the job is let go;
/// a job named twice names its classes once; a class named by two jobs stays in use until both
/// are let go. Catches a class that stays in use after its jobs ended, one that goes while a job
/// still names it, and a job counted twice.
#[test]
fn a_class_goes_back_among_those_that_may_go_when_the_last_job_naming_it_is_let_go() {
    let mut classes = Classes::default();
    classes.put(key(1), ended(10));
    classes.put(key(2), ended(20));
    classes.name(job("j1"), vec![key(1), key(1)]);
    classes.name(job("j1"), vec![key(2)]);
    classes.name(job("j2"), vec![key(1)]);
    assert!(classes.is_named(&job("j1")));
    classes.set_budget(budget_of(one() - 1, 90));
    assert_eq!(held(&classes), [1], "2 went, 1 is named");
    classes.retain_named(|job| job.to_string() == "j2");
    assert_eq!(held(&classes), [1], "j2 still names 1");
    classes.retain_named(|_| false);
    assert!(!classes.is_named(&job("j2")));
    assert_eq!(held(&classes), Vec::<u64>::new(), "no job names 1 now");
    assert_eq!(classes.memory().evicted, 2);
    classes.retain_named(|_| false);
}

/// Asserts that when every class left is one a job names and they hold more than the budget,
/// they are all kept, the classes put that no job names go, and the crossing of the budget is
/// counted and logged once, not each time a class is put: a budget of two classes, the classes 1
/// and 2 named, a third named crosses it, a class put that no job names goes at once and the
/// profiles stay over, and when the third's job is let go the class goes and they are under it
/// again; the next crossing is counted and logged again. Catches a named class dropped to meet the
/// budget, a crossing logged for every class put while over, one that is not counted, and a
/// gauge that does not say the profiles are over.
#[test]
fn classes_a_job_names_are_kept_over_the_budget_and_each_crossing_is_counted_and_logged_once() {
    let (lines, _guard) = capture();
    let mut classes = Classes::default();
    classes.set_budget(budget_of(2 * one(), 90));
    classes.name(job("j1"), vec![key(1)]);
    classes.name(job("j2"), vec![key(2)]);
    classes.put(key(1), ended(10));
    classes.put(key(2), ended(20));
    assert_eq!(lines.taken(), Vec::<String>::new());
    assert!(!classes.memory().over_budget);
    classes.name(job("j3"), vec![key(3)]);
    classes.put(key(3), ended(30));
    let over = format!(
        " WARN the class profiles hold more than their budget, every class left is one a job \
         names, so none is let go held_bytes={} budget_bytes={} classes_in_use=3",
        3 * one(),
        2 * one()
    );
    assert_eq!(lines.taken(), std::slice::from_ref(&over));
    let memory = classes.memory();
    assert_eq!(held(&classes), [1, 2, 3]);
    assert_eq!((memory.over_budget, memory.over_budget_total), (true, 1));
    assert_eq!((memory.released, memory.evicted), (0, 0));
    // A class no job names goes as it is put; the profiles stay over, with nothing logged.
    classes.put(key(4), ended(40));
    assert_eq!(held(&classes), [1, 2, 3]);
    let memory = classes.memory();
    assert_eq!((memory.over_budget, memory.over_budget_total), (true, 1));
    assert_eq!(memory.evicted, 1);
    assert_eq!(lines.taken(), Vec::<String>::new());
    // The job of the third class ends: it goes, and the profiles are under the budget.
    classes.retain_named(|job| job.to_string() != "j3");
    assert_eq!(held(&classes), [1, 2]);
    let memory = classes.memory();
    assert_eq!((memory.over_budget, memory.over_budget_total), (false, 1));
    assert_eq!(memory.evicted, 2);
    // Over it again is a second crossing.
    classes.name(job("j4"), vec![key(5)]);
    classes.put(key(5), ended(50));
    assert_eq!(classes.memory().over_budget_total, 2);
    assert_eq!(lines.taken().len(), 1);
}

/// Asserts that every class named by a job survives a budget of nothing: with the budget at one
/// byte or none, classes each named by a job are all kept whatever is put or taught, and none is counted
/// as evicted. Catches an eviction that empties profiles of classes the farm is waiting to run
/// when the limit is tiny (a memory limit of 0 gives a budget of nothing, one of 4 bytes of one).
#[test]
fn with_a_budget_of_nothing_every_class_a_job_names_is_kept() {
    let mut classes = Classes::default();
    classes.set_budget(ProfileBudget::of_memory_limit(4, 90));
    assert_eq!(classes.memory().budget_bytes, Some(1));
    let mut tiny = Classes::default();
    tiny.set_budget(ProfileBudget::of_memory_limit(0, 90));
    for (at, classes) in [&mut classes, &mut tiny].into_iter().enumerate() {
        let at = at as u64 * 100;
        for n in 0..20u64 {
            classes.name(job(&format!("j{n}")), vec![key(at + n)]);
            classes.put(key(at + n), ended(n));
        }
        assert_eq!(classes.len(), 20);
        assert_eq!(classes.memory().evicted, 0);
        assert_eq!(classes.memory().released, 0);
        assert_eq!(classes.release(NOW_MS), 0, "none is idle: all are named");
    }
    assert!(tiny.memory().over_budget);
}

/// Asserts that the background release lets go only the classes no job names: 95 classes under a
/// budget of 100, past nine tenths, all idle past the keep window; the oldest one is named by a
/// job. The release goes down to 80 classes, the 15 oldest of those unnamed, and the named class
/// stays though it ended before all of them. Catches a release that lets go a class a job names
/// because its last run ended earliest.
#[test]
fn the_release_never_lets_go_a_class_a_job_names() {
    let mut classes = Classes::default();
    classes.set_budget(budget_of(100 * one(), 30));
    classes.name(job("j0"), vec![key(0)]);
    for at in 0..95u64 {
        classes.put(key(at), ended(NOW_MS - 31 * MILLIS_PER_DAY - (100 - at)));
    }
    assert_eq!(classes.release(NOW_MS), 15);
    assert_eq!(classes.len(), 80);
    assert!(classes.get(&key(0)).is_some(), "named, though the oldest");
    assert!(classes.get(&key(1)).is_none());
    assert!(classes.get(&key(15)).is_none());
    assert!(classes.get(&key(16)).is_some());
}

/// Asserts that a copy of the classes and the classes loaded in place of others keep the classes
/// in use: a copy of classes with one named keeps it under a budget of nothing, and classes a load
/// put in the place of those take the names with the budget, so the class a job names is not
/// evicted by the load while one that no job names is. Catches a copy or a load that forgets
/// which classes are in use, and one whose index still holds a class a job names.
#[test]
fn a_copy_and_a_load_keep_the_classes_a_job_names() {
    let mut classes = Classes::default();
    classes.name(job("j1"), vec![key(1)]);
    classes.put(key(1), ended(10));
    classes.set_budget(budget_of(0, 90));
    let copy = classes.clone();
    assert!(copy.is_named(&job("j1")));
    assert_eq!(held(&copy), [1]);
    let mut loaded = Classes::default();
    loaded.put(key(1), ended(5));
    loaded.put(key(2), ended(6));
    loaded.carry_from(&copy);
    assert_eq!(held(&loaded), [1], "2 goes with the budget, 1 is named");
    assert_eq!(loaded.memory().evicted, 1);
}
