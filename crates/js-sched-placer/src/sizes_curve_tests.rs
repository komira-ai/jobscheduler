//! The curve a class books under [`Curves::On`] from its first kept run, and the four checks
//! that measure it and gate nothing ([`JobSizes::curve_of`], [`JobSizes::curve_counts`]): runs of
//! the job tables on the in-memory fake, each with the series its host recorded; every clock is
//! the test's.

use js_sizing::{TAIL_SLOT, age_slot};
use js_types::sched::FarmTime;
use js_types::sched::Resources as Capacity;

use super::Curves;
use crate::curves::ClassChecks;
use crate::engine::rig::Tables;
use crate::sizes::curve_rig::{burst_at, failed, queued_of, series_run, teach, without_series};
use crate::sizes::tests::{GIB, booked};
use crate::sizes::{JobSizes, bounds_of};

/// The farm time every curve is read at.
fn now() -> FarmTime {
    FarmTime::from_millis(5_000_000)
}

/// A history in mode `curves` over one host of 88 cores (a class's flat number is at most 22 of
/// them, its curve at most all 88).
fn sizes_in(curves: Curves) -> JobSizes {
    let mut sizes = JobSizes::new().with_curves(curves);
    sizes.set_bounds(bounds_of([Capacity::new(88_000, 256 * GIB)]));
    sizes
}

/// The bursting class every test teaches: 22 cores in each of the four seconds from the 20th, of
/// a run of 140 s.
fn bursting() -> Vec<u16> {
    burst_at(20, 352, 140)
}

/// Asserts the curve a class of 24 runs books under `on`: its mean per
/// 2 s slot held to a quarter core and to the host's cores (22 cores, as its runs used)
/// at the two slots the burst is in (the seconds 20 to 23), a quarter core in every other slot
/// and in the slot from 128 s on, which no run's CPU rises in. Catches a curve read in any other
/// unit, one not held to the least booking, and one that books the slots of another age.
#[test]
fn a_class_of_many_runs_books_its_curve_on_the_slots_of_its_burst() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach(&mut sizes, &tables, ("burst", 24), &bursting());
    let job = queued_of(&tables, "next", "burst");
    let key = JobSizes::key_of(&job);
    let curve = sizes.curve_of(&key, 750, now()).expect("it has runs");
    assert_eq!(age_slot(20_000), 10);
    let booked: Vec<u64> = [0, 9, 10, 11, 12, 63, TAIL_SLOT]
        .iter()
        .map(|slot| curve.booking(*slot))
        .collect();
    assert_eq!(booked, [250, 250, 22_000, 22_000, 250, 250, 250]);
    assert_eq!(curve.peak(), 22_000);
}

/// Asserts that a curve books what its class's runs used at each slot, above a quarter of the
/// host, and never more than the largest host's cores: a class whose runs burst to 60 cores
/// books 60 000 m in its burst slots over hosts of 88 cores, and one whose runs burst to all 88
/// books 88 000 m (the boundary); over hosts of 16 cores at most, the same class books 16 000 m
/// there. Its slots outside the burst book a quarter core, as its runs used. Catches a curve held
/// to a quarter of the host (22 000 m at the burst), which let compiles that use every core fit
/// four to a host and ask for four times its cores, and a curve booked above every host's cores.
#[test]
fn a_curve_books_its_runs_burst_up_to_the_largest_hosts_cores() {
    for (burst, cores, booked) in [
        (960, 88_000, 60_000),
        (1408, 88_000, 88_000),
        (960, 16_000, 16_000),
    ] {
        let tables = Tables::new();
        let mut sizes = JobSizes::new().with_curves(Curves::On);
        sizes.set_bounds(bounds_of([Capacity::new(cores, 256 * GIB)]));
        teach(&mut sizes, &tables, ("wide", 24), &burst_at(20, burst, 140));
        let job = queued_of(&tables, "next", "wide");
        let key = JobSizes::key_of(&job);
        let curve = sizes.curve_of(&key, 750, now()).expect("it has runs");
        let slots = [9, 10, 11, 12].map(|slot| curve.booking(slot));
        assert_eq!(slots, [250, booked, booked, 250], "{burst} on {cores}");
        assert_eq!(curve.peak(), booked, "{burst} on {cores}");
    }
}

/// Asserts a class books a curve from its first clean run, not its flat number: the run's burst
/// of 22 cores at slots 10 and 11 and a quarter core in every other slot and from 128 s on, where
/// its flat number (750) would book 750 at every slot. Catches a class held to flat until it has
/// scored runs.
#[test]
fn a_class_with_one_clean_run_books_a_curve_not_its_flat_number() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach(&mut sizes, &tables, ("burst", 1), &bursting());
    let key = JobSizes::key_of(&queued_of(&tables, "next", "burst"));
    let curve = sizes
        .curve_of(&key, 750, now())
        .expect("a curve from one run");
    let booked: Vec<u64> = [0, 9, 10, 11, 12, 63, TAIL_SLOT]
        .iter()
        .map(|slot| curve.booking(*slot))
        .collect();
    assert_eq!(booked, [250, 250, 22_000, 22_000, 250, 250, 250]);
}

/// Asserts that adding runs changes the slots, each from the runs that reached it: after a run
/// bursting at 20 s, one bursting at 60 s makes the slots of both bursts (10 and 30) the decayed
/// mean of a burst and a quiet second, near (352 + 4) / 2 = 178 sixteenths (11 125 m): the run
/// that ended later weighs a little more, so slot 10, where the first run burst, books 11 063 m
/// and slot 30 11 188 m. Catches a curve that keeps its first run, and one that books another
/// statistic.
#[test]
fn adding_runs_changes_the_slots_of_a_class() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    let key = JobSizes::key_of(&queued_of(&tables, "next", "burst"));
    let granularity = u32::try_from(crate::sizes::curve_rig::GRANULARITY).unwrap();
    let mut seen = Vec::new();
    for (at, start) in [20, 60].into_iter().enumerate() {
        let run = series_run(
            &tables,
            (&format!("burst-{at}"), "burst"),
            (&burst_at(start, 352, 140), granularity),
        );
        assert!(sizes.observe(&run, booked_by()));
        let curve = sizes.curve_of(&key, 750, now()).expect("a curve");
        seen.push([10, 30].map(|slot| curve.booking(slot)));
    }
    assert_eq!(seen, [[22_000, 250], [11_063, 11_188]]);
}

/// Asserts when a class has a curve: under [`Curves::Shadow`], which only judges by it, and
/// [`Curves::On`], which books it, for a class with one kept run; not under [`Curves::Off`] (it
/// keeps no profile), before any host is known, for a class with no profile, or for one whose
/// profile has kept no CPU run (its runs recorded no series). A class whose curve predicts no
/// better than its level (check 2 fails) has its curve all the same. Catches a curve kept with no
/// profiles, with no bounds or with no run, a shadow that cannot judge by the curve `on` would
/// book, and a curve the checks still gate.
#[test]
fn a_curve_is_known_outside_off_for_a_class_with_a_run_and_with_bounds_known() {
    let tables = Tables::new();
    let job = queued_of(&tables, "next", "burst");
    let key = JobSizes::key_of(&job);
    let mut booked = Vec::new();
    for curves in [Curves::Off, Curves::Shadow, Curves::On] {
        let mut sizes = sizes_in(curves);
        teach(&mut sizes, &Tables::new(), ("burst", 1), &bursting());
        booked.push(sizes.curve_of(&key, 750, now()).is_some());
    }
    assert_eq!(booked, [false, true, true]);

    let mut unbounded = JobSizes::new().with_curves(Curves::On);
    teach(&mut unbounded, &Tables::new(), ("burst", 24), &bursting());
    assert!(
        unbounded.curve_of(&key, 750, now()).is_none(),
        "no host is known"
    );

    let mut sizes = sizes_in(Curves::On);
    let bare = without_series(&tables, "bare-0", "bare");
    assert!(sizes.observe(&bare, booked_by()));
    let bare = JobSizes::key_of(&queued_of(&tables, "n2", "bare"));
    assert!(sizes.curve_of(&bare, 750, now()).is_none(), "no CPU run");

    let flat = [16_u16, 32].map(|level| vec![level; 10]);
    for at in 0..24 {
        let run = series_run(&tables, (&format!("flat-{at}"), "flat"), (&flat[at % 2], 1));
        assert!(sizes.observe(&run, booked_by()));
    }
    let flat_job = queued_of(&tables, "n3", "flat");
    assert!(
        sizes
            .curve_of(&JobSizes::key_of(&flat_job), 750, now())
            .is_some(),
        "not shaped, and booked by its curve all the same"
    );
    let unknown = queued_of(&tables, "n4", "unknown");
    assert!(
        sizes
            .curve_of(&JobSizes::key_of(&unknown), 750, now())
            .is_none(),
        "no profile"
    );
}

/// What every run of this module booked.
fn booked_by() -> js_jobs::Booked {
    booked(2000, 4 * GIB)
}

/// Asserts that check 4 gates nothing: a class whose last 16 runs held 11 usable series (5 runs
/// that recorded none after its 24 good ones), and one with 5 failed runs after them, keep their
/// curves, unchanged. Catches a curve that check 4 still turns flat.
#[test]
fn a_class_with_few_usable_series_keeps_its_curve() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach(&mut sizes, &tables, ("burst", 24), &bursting());
    let key = JobSizes::key_of(&queued_of(&tables, "next", "burst"));
    let before = sizes.curve_of(&key, 750, now()).expect("a curve");
    for at in 0..5 {
        let run = without_series(&tables, &format!("none-{at}"), "burst");
        assert!(sizes.observe(&run, booked_by()));
    }
    assert_eq!(
        sizes.curve_of(&key, 750, now()),
        Some(before.clone()),
        "11 of 16"
    );

    let mut failing = sizes_in(Curves::On);
    teach(&mut failing, &tables, ("burstf", 24), &bursting());
    let key = JobSizes::key_of(&queued_of(&tables, "nextf", "burstf"));
    for at in 0..5 {
        let run = failed(&tables, &format!("fail-{at}"), "burstf");
        let _ = failing.observe(&run, booked_by());
    }
    assert_eq!(failing.curve_of(&key, 750, now()), Some(before), "11 of 16");
}

/// Asserts that a run that is no success starts no class (a failed run of a class never seen
/// leaves the profiles as they are). Catches a failure that makes a class (and may evict a
/// learned one).
#[test]
fn a_failed_run_of_a_class_never_seen_starts_no_class() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    let run = failed(&tables, "fail-0", "never");
    let _ = sizes.observe(&run, booked_by());
    assert_eq!(sizes.curve_counts(), (0, 0, ClassChecks::default()));
}

/// Asserts the counts `/metrics` reads: the classes with a kept CPU run (a bursting class of 24
/// runs, one of 3, two that are not shaped, and a bursting one whose last 5 runs recorded no
/// series), those with a profile and none (a class whose run recorded no series), and how many
/// pass each check, every count a different number: scored the four of 24 runs, shaped the two
/// bursting ones, calibrated all six (none overran), usable the three of 24 whose series were
/// usable, all four the first bursting one; and nothing when the profiles are not kept. Catches
/// a count that includes a class with no profile, counts by the checks, a check counted as
/// another, or a count under `off`.
#[test]
fn the_classes_are_counted_by_whether_they_have_a_curve_and_by_each_check() {
    let mut counts = Vec::new();
    for curves in [Curves::Off, Curves::On] {
        let (mut sizes, tables) = (sizes_in(curves), Tables::new());
        assert_eq!(sizes.curve_counts(), (0, 0, ClassChecks::default()));
        teach(&mut sizes, &tables, ("burst", 24), &bursting());
        teach(&mut sizes, &tables, ("young", 3), &bursting());
        teach(&mut sizes, &tables, ("weak", 24), &bursting());
        for at in 0..5 {
            let run = without_series(&tables, &format!("weak-none-{at}"), "weak");
            let _ = sizes.observe(&run, booked_by());
        }
        let flat = [16_u16, 32].map(|level| vec![level; 10]);
        for class in ["flat", "level"] {
            for at in 0..24 {
                let id = format!("{class}-{at}");
                let run = series_run(&tables, (&id, class), (&flat[at % 2], 1));
                assert!(sizes.observe(&run, booked_by()));
            }
        }
        let bare = without_series(&tables, "bare-0", "bare");
        let _ = sizes.observe(&bare, booked_by());
        counts.push(sizes.curve_counts());
    }
    let checks = ClassChecks {
        scored: 4,
        shaped: 2,
        calibrated: 6,
        usable: 3,
        all: 1,
    };
    assert_eq!(counts, [(0, 0, ClassChecks::default()), (5, 1, checks)]);
}
