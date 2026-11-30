//! A class's memory charge and its six memory checks as `JobSizes` keeps them: a class is charged
//! its remaining maximum from its first kept memory run ([`JobSizes::memory_charge_of`]), and the
//! checks only measure its curve ([`JobSizes::memory_curve_counts`] counts the classes passing
//! each), after runs that stay within the curve, rise above it, peak over its age-0 charge,
//! record no whole series, spread too wide, book no memory or are ended by their host's memory.
//! Runs of the job tables on the in-memory fake; every clock is the test's.

use std::time::Duration;

use js_jobs::{JobEnd, JobRecord, ResultReason};
use js_sizing::{Key, MemoryCurve};
use js_types::MemorySeries;
use js_types::sched::FarmTime;

use super::Curves;
use crate::curves::MemoryClassChecks;
use crate::engine::rig::Tables;
use crate::sizes::curve_rig::{memory_run, queued_of, spec_falling_back};
use crate::sizes::tests::{GIB, MIB, booked, needs, of_class, output, ran_for};
use crate::sizes::{JobSizes, KindCurves};

/// What every run of this module books, as the history teaches it: 32 GiB, more than any
/// series here peaks at but the one of [`a_run_that_booked_no_memory_is_held_to_no_flat_booking`].
const FLAT: u64 = 32 * GIB;

/// The farm time every curve is read at.
fn now() -> FarmTime {
    FarmTime::from_millis(5_000_000)
}

/// A series of 60 s, one MiB point a second: `low` for the first `at` seconds, `high` for the
/// rest.
fn stepped(low: u32, at: usize, high: u32) -> Vec<u32> {
    let mut points = vec![low; at];
    points.extend(vec![high; 60 - at]);
    points
}

/// The class that rises over its life: 1 GiB for 40 s, then 10 GiB to 60 s. Its memory is shaped
/// (it changes over its life), its peak is 10 GiB.
fn rising() -> Vec<u32> {
    stepped(1024, 40, 10240)
}

/// The class that falls over its life: 10 GiB for 20 s, then 1 GiB to 60 s. A run of it that
/// holds 5 GiB over its last 20 s is above what the class is charged from 20 s on, and under
/// its age-0 charge.
fn falling() -> Vec<u32> {
    let mut points = vec![10240; 20];
    points.extend(vec![1024; 40]);
    points
}

/// [`falling`] but for 5 GiB in its last 20 s.
fn falling_then_rising() -> Vec<u32> {
    let mut points = falling();
    points[40..].fill(5120);
    points
}

/// A whole memory series of `points` MiB at one second a point.
fn whole(points: &[u32]) -> MemorySeries {
    let run_usec = u64::try_from(points.len()).unwrap() * 1_000_000;
    MemorySeries::new(1, points.to_vec(), run_usec, false).unwrap()
}

/// One class of a history in a mode, and the tables its runs are recorded in.
struct Class {
    sizes: JobSizes,
    tables: Tables,
    name: &'static str,
    key: Key,
    taught: usize,
}

impl Class {
    /// A class `name` with no run, under `curves`.
    fn under(name: &'static str, curves: Curves) -> Self {
        let tables = Tables::new();
        let key = JobSizes::key_of(&queued_of(&tables, "queued", name));
        Self {
            sizes: JobSizes::new().with_curves(curves),
            tables,
            name,
            key,
            taught: 0,
        }
    }

    /// A class `name` with no run, under [`Curves::On`].
    fn new(name: &'static str) -> Self {
        Self::under(name, Curves::On)
    }

    /// The next run's id.
    fn next_id(&mut self) -> String {
        self.taught += 1;
        format!("{}-{:02}", self.name, self.taught)
    }

    /// A successful run with the whole series `points`, booked `memory_bytes`.
    fn learns_booked(&mut self, points: &[u32], memory_bytes: u64) {
        let id = self.next_id();
        let job = memory_run(&self.tables, (&id, self.name), points);
        self.sizes.observe(&job, booked(2000, memory_bytes));
    }

    /// A successful run with the whole series `points`, booked [`FLAT`].
    fn learns(&mut self, points: &[u32]) {
        self.learns_booked(points, FLAT);
    }

    /// `runs` successful runs with the whole series `points`.
    fn learns_runs(&mut self, runs: usize, points: &[u32]) {
        for _ in 0..runs {
            self.learns(points);
        }
    }

    /// A run exiting with `exit_code` that reports `series` and the exact peak `peak_bytes`,
    /// booked [`FLAT`].
    fn ends(&mut self, exit_code: i32, series: Option<MemorySeries>, peak_bytes: u64) {
        let id = self.next_id();
        let mut out = output(peak_bytes, Duration::from_secs(60));
        out.memory_series = series;
        let end = JobEnd::Exited {
            exit_code,
            output: out,
        };
        let spec = of_class(self.name, needs(0, 0));
        let wall = Duration::from_secs(60);
        let job = ran_for(
            &self.tables,
            (&id, None),
            spec,
            booked(2000, 4 * GIB),
            end,
            wall,
        );
        self.sizes.observe(&job, booked(2000, FLAT));
    }

    /// A successful run that records a partial series (its host adopted it late), peaking at
    /// `peak_bytes`.
    fn learns_partial(&mut self, peak_bytes: u64) {
        let run_usec = 60_000_000;
        let series = MemorySeries::new(1, vec![1024; 60], run_usec, true).unwrap();
        self.ends(0, Some(series), peak_bytes);
    }

    /// A successful run that records no series, peaking at `peak_bytes`.
    fn learns_bare(&mut self, peak_bytes: u64) {
        self.ends(0, None, peak_bytes);
    }

    /// A run its host's memory ended, whose series is `points` MiB, booked `booked_bytes`.
    fn killed(&mut self, points: &[u32], booked_bytes: u64) {
        let id = self.next_id();
        let mut job = memory_run(&self.tables, (&id, self.name), points);
        let result = job.result.as_mut().unwrap();
        (result.reason, result.exit_code) = (ResultReason::HostMemory, Some(137));
        assert!(self.sizes.observe(&job, booked(2000, booked_bytes)), "{id}");
    }

    /// The counts of classes with a memory run, without, and passing each check.
    fn counts(&self) -> (u64, u64, MemoryClassChecks) {
        self.sizes.memory_curve_counts()
    }

    /// The classes passing each check.
    fn checks(&self) -> MemoryClassChecks {
        self.counts().2
    }

    /// The memory charge of the class at [`now`].
    fn charge(&self) -> Option<MemoryCurve> {
        self.sizes.memory_charge_of(&self.key, FLAT, now())
    }

    /// The memory curve of the class at [`now`].
    fn curve(&self) -> Option<MemoryCurve> {
        self.sizes.memory_curve_of(&self.key, FLAT, now())
    }
}

/// What the counts of `n` classes that pass every check are.
fn every(n: u64) -> MemoryClassChecks {
    MemoryClassChecks {
        scored: n,
        shaped: n,
        held_out: n,
        exact_peak: n,
        series_whole: n,
        spread: n,
        all: n,
    }
}

/// A class of 24 runs of [`rising`], which passes all six memory checks.
fn passing() -> Class {
    let mut class = Class::new("link");
    class.learns_runs(24, &rising());
    class
}

/// Asserts that a class with no run has no charge and no count, that its first run charges it
/// (one kept run is enough: the counts move from none to one curve class, passing only the
/// checks a single run can pass), the charge being the run's own values with the margin (10 GiB
/// for its first 20 s, then at least 1 GiB, never above the flat booking), that its memory curve
/// for the shadow waits for 16 scored runs (23 runs: none) and is the same figure as the charge
/// at 24. Catches a charge that waits for scored runs, a charge from the flat booking, and a
/// memory curve read before its 16 scored runs.
#[test]
fn a_class_is_charged_from_its_first_kept_run_and_its_curve_waits_for_16_scored_runs() {
    let mut class = Class::new("fall");
    assert!(class.charge().is_none());
    assert_eq!(class.counts(), (0, 0, MemoryClassChecks::default()));

    class.learns(&falling());
    let charge = class.charge().expect("one kept run charges");
    assert!(class.curve().is_none());
    let one_run = MemoryClassChecks {
        held_out: 1,
        exact_peak: 1,
        spread: 1,
        ..MemoryClassChecks::default()
    };
    assert_eq!(class.counts(), (1, 0, one_run));
    assert!(charge.age0() >= 10240 * MIB);
    assert!(charge.age0() < FLAT);
    let later = charge.remaining_max(30_000);
    assert!(later >= GIB);
    assert!(later < charge.age0());

    class.learns_runs(22, &falling());
    assert!(class.charge().is_some());
    assert!(class.curve().is_none());
    class.learns(&falling());
    assert_eq!(class.curve(), class.charge());
    assert_eq!(class.counts(), (1, 0, every(1)));
}

/// Asserts that one run charges its own values, not the flat booking: a class of one run peaking
/// at 10 GiB is charged the same age-0 figure whether its flat booking is 32 GiB or 64 GiB, and
/// at most 2 GiB (exactly) when its flat booking is 2 GiB. Catches a one-run charge that reads as
/// the flat booking, and one that is not capped at it.
#[test]
fn a_one_run_charge_is_its_own_values_and_never_above_the_flat_booking() {
    let mut class = Class::new("link");
    class.learns(&rising());
    let charged = |flat: u64| {
        let curve = class.sizes.memory_charge_of(&class.key, flat, now());
        curve.expect("one run charges")
    };
    let own = charged(FLAT).age0();
    assert!(own >= 10240 * MIB);
    assert!(own < FLAT);
    assert_eq!(charged(2 * FLAT).age0(), own);
    let capped = charged(2 * GIB);
    assert_eq!(capped.age0(), 2 * GIB);
    assert_eq!(capped.remaining_max(59_000), 2 * GIB);
}

/// Asserts that a run whose series rises above the remaining maximum its class was charged from
/// 20 s on (5 GiB where the class held 1 GiB) moves only the held-out count, from 1 to 0 (and
/// with it the count of classes passing all six): the class keeps its charge and the counts of
/// curve and flat classes, and its memory curve stays for the shadow (the kill gate is not
/// touched). Catches a check that gates the charge, a series above the remaining maximum taken as
/// held, and a miss that moves another check's count.
#[test]
fn a_run_rising_above_the_remaining_maximum_moves_only_the_held_out_count() {
    let mut class = Class::new("fall");
    class.learns_runs(24, &falling());
    assert!(class.charge().is_some());
    assert_eq!(class.counts(), (1, 0, every(1)));

    class.learns(&falling_then_rising());
    assert!(class.charge().is_some());
    assert!(class.curve().is_some());
    let missed = MemoryClassChecks {
        held_out: 0,
        all: 0,
        ..every(1)
    };
    assert_eq!(class.counts(), (1, 0, missed));
}

/// Asserts that a run whose exact peak is 1 byte over the age-0 charge of its class moves only
/// the exact-peak count (and the count passing all six), and one whose peak is exactly the age-0
/// charge moves none, whether the over run records no series or a partial one (so only the exact
/// peak is held to the charge); the class keeps its charge in each. Catches the peak compared
/// with less than, against the flat booking instead of the age-0 charge, and a check that gates
/// the charge.
#[test]
fn a_peak_one_byte_over_the_age_0_charge_moves_only_the_exact_peak_count() {
    let age0 = passing().curve().expect("the class has a curve").age0();
    assert!(age0 < FLAT);

    let mut at = passing();
    at.learns_bare(age0);
    assert!(at.charge().is_some());
    assert_eq!(at.counts(), (1, 0, every(1)));

    let over_peak = MemoryClassChecks {
        exact_peak: 0,
        all: 0,
        ..every(1)
    };
    let mut over = passing();
    over.learns_bare(age0 + 1);
    assert!(over.charge().is_some());
    assert_eq!(over.counts(), (1, 0, over_peak));

    let mut partial = passing();
    partial.learns_partial(age0 + 1);
    assert!(partial.charge().is_some());
    assert_eq!(partial.counts(), (1, 0, over_peak));
}

/// Asserts the whole-series boundary of the last 16 runs: after 24 whole runs, four more with a
/// partial series or none (12 of 16 whole) move no count, and a fifth (11 of 16) moves only the
/// whole-series count (and the count passing all six); the class keeps its charge and its memory
/// curve. Catches a boundary of 11 or 13, a run with a partial series or none counted as whole,
/// and a check that gates the charge.
#[test]
fn a_class_needs_12_whole_series_in_its_last_16_runs_to_pass_that_check() {
    let mut twelve = passing();
    twelve.learns_partial(GIB);
    twelve.learns_partial(GIB);
    twelve.learns_bare(GIB);
    twelve.learns_bare(GIB);
    assert!(twelve.charge().is_some());
    assert_eq!(twelve.counts(), (1, 0, every(1)));

    let mut eleven = passing();
    eleven.learns_partial(GIB);
    eleven.learns_partial(GIB);
    eleven.learns_partial(GIB);
    eleven.learns_bare(GIB);
    eleven.learns_bare(GIB);
    assert!(eleven.charge().is_some());
    assert!(eleven.curve().is_some());
    let few = MemoryClassChecks {
        series_whole: 0,
        all: 0,
        ..every(1)
    };
    assert_eq!(eleven.counts(), (1, 0, few));
}

/// Asserts that a run that failed is a run with no whole series even when it recorded one: four
/// failed runs after 24 whole ones (12 of 16 whole) move no count, a fifth moves only the
/// whole-series count and the class keeps its charge; and a failed run of a class with no run
/// starts no class. Catches a failed run counted as whole, a failed run held against the curve,
/// and a failure that makes a class.
#[test]
fn a_failed_run_pushes_a_series_that_is_not_whole() {
    let mut class = passing();
    for _ in 0..4 {
        class.ends(1, Some(whole(&rising())), 10240 * MIB);
    }
    assert!(class.charge().is_some());
    assert_eq!(class.counts(), (1, 0, every(1)));
    class.ends(1, Some(whole(&rising())), 10240 * MIB);
    assert!(class.charge().is_some());
    let few = MemoryClassChecks {
        series_whole: 0,
        all: 0,
        ..every(1)
    };
    assert_eq!(class.counts(), (1, 0, few));

    let mut none = Class::new("never-ran");
    none.ends(1, Some(whole(&rising())), GIB);
    assert!(none.curve().is_none());
    assert_eq!(none.counts(), (0, 0, MemoryClassChecks::default()));
}

/// The 24 runs of the spread test: two whose last second holds `hi` MiB (the peak of the class's
/// runs apart from its other 22), then 22 that peak at 5 GiB.
fn spread_class(hi: u32) -> Class {
    let base = stepped(512, 40, 5120);
    let mut spiked = base.clone();
    spiked[59] = hi;
    let mut class = Class::new("spread");
    class.learns_runs(2, &spiked);
    class.learns_runs(22, &base);
    class
}

/// Asserts the spread boundary: of 24 kept runs, 22 peaking at 5 GiB and two at 10 GiB (the 95th
/// percentile exactly twice the median) pass, and two at 10 GiB and 1 MiB fail and move only the
/// spread count (and the count passing all six); both are charged. Catches a bound of less than
/// twice the median, of more, a spread read from the mean instead of the percentile, and a check
/// that gates the charge.
#[test]
fn a_spread_of_exactly_twice_the_median_passes_and_above_it_moves_only_the_spread_count() {
    let at = spread_class(10240);
    assert!(at.charge().is_some());
    assert_eq!(at.counts(), (1, 0, every(1)));

    let above = spread_class(10241);
    assert!(above.curve().is_some());
    assert!(above.charge().is_some());
    let wide = MemoryClassChecks {
        spread: 0,
        all: 0,
        ..every(1)
    };
    assert_eq!(above.counts(), (1, 0, wide));
}

/// Asserts that a run is scored against the curve its class's first run gave: a second run that
/// rises above the first (5 GiB over the 1 GiB the first held from 20 s on) misses, and the same
/// run as a class's first run, which has no curve to be held to, passes; both classes are
/// charged. Catches a run scored against a curve the class does not have, and a class that
/// waits for scored runs before it scores its runs.
#[test]
fn a_second_run_is_scored_against_the_curve_of_the_first_and_a_first_run_against_none() {
    let miss = MemoryClassChecks {
        held_out: 0,
        exact_peak: 1,
        spread: 1,
        ..MemoryClassChecks::default()
    };
    let mut second = Class::new("second");
    second.learns(&falling());
    second.learns(&falling_then_rising());
    assert!(second.charge().is_some());
    assert_eq!(second.counts(), (1, 0, miss));

    let mut first = Class::new("first");
    first.learns(&falling_then_rising());
    assert!(first.charge().is_some());
    let pass = MemoryClassChecks {
        held_out: 1,
        ..miss
    };
    assert_eq!(first.counts(), (1, 0, pass));
}

/// Asserts that a run that booked no memory (a whole host) is held to no flat booking: a run
/// peaking at 33 000 MiB after 24 runs of a class peaking at 30 720 MiB passes the held-out and
/// exact-peak counts when it booked 0 (the curve is not held to its flat, so its age-0 charge is
/// the margin over 30 720 MiB, above 32 GiB), and misses both when it booked 32 GiB (the curve is
/// held to it, and the run is above); the class is charged either way. Catches a booking of 0
/// taken as a flat of 0, which would hold the curve to nothing, and a booking of 0 as flat.
#[test]
fn a_run_that_booked_no_memory_is_held_to_no_flat_booking() {
    let big = stepped(3072, 40, 30720);
    let beyond = stepped(3072, 40, 33000);

    let mut free = Class::new("big");
    free.learns_runs(24, &big);
    assert_eq!(free.curve().expect("it has a curve").age0(), FLAT);
    free.learns_booked(&beyond, 0);
    assert!(free.charge().is_some());
    let (held_out, exact_peak) = (free.checks().held_out, free.checks().exact_peak);
    assert_eq!((held_out, exact_peak), (1, 1));

    let mut held = Class::new("big");
    held.learns_runs(24, &big);
    held.learns(&beyond);
    assert!(held.charge().is_some());
    let (held_out, exact_peak) = (held.checks().held_out, held.checks().exact_peak);
    assert_eq!((held_out, exact_peak), (0, 0));
}

/// Asserts how a run its host's memory ended is scored: one that held 10 GiB of a 16 GiB booking
/// moves no count, one that held it of a 4 GiB booking moves the held-out count (the scored
/// window) and the count passing all six, and keeps the class's memory curve from the shadow (the
/// kill window) while the class keeps its charge; and 15 runs later the miss is still there, and
/// at the 16th it has left both windows. A kill does not count in the whole-series check. Catches
/// a kill scored in one window only, one at its booking counted as a miss, a miss forgotten early
/// or late, and a kill that gates the charge.
#[test]
fn a_kill_above_its_charge_moves_the_held_out_count_and_ages_out_after_16_runs() {
    let mut class = passing();
    class.killed(&rising(), 16 * GIB);
    assert_eq!(class.counts(), (1, 0, every(1)));
    assert!(class.curve().is_some());

    class.killed(&rising(), 4 * GIB);
    assert!(class.charge().is_some());
    assert!(class.curve().is_none());
    let missed = MemoryClassChecks {
        held_out: 0,
        all: 0,
        ..every(1)
    };
    assert_eq!(class.counts(), (1, 0, missed));

    class.learns_runs(15, &rising());
    assert!(class.curve().is_none());
    assert_eq!(class.counts(), (1, 0, missed));
    class.learns(&rising());
    assert!(class.curve().is_some());
    assert_eq!(class.counts(), (1, 0, every(1)));
}

/// Asserts how the counts split the classes: a class with a memory run kept is counted as curve
/// whatever its checks say (a class whose memory is the same at every second, 2 GiB for 20 s,
/// which has no shape, is charged and fails only the shaped count), a class whose runs kept no
/// memory run (a successful run with no series) as flat, and its checks are counted as the
/// checks of a class with no run: held out and exact peak. Catches counts that lump classes
/// together, a class gated out of the curve count by a check, and a flat class counted as curve.
#[test]
fn the_counts_split_the_classes_with_a_memory_run_from_those_without() {
    let mut class = passing();
    class.name = "steady";
    class.learns_runs(24, &[2048; 20]);
    let steady = JobSizes::key_of(&queued_of(&class.tables, "queued-steady", "steady"));
    let charge = class.sizes.memory_charge_of(&steady, FLAT, now());
    let charge = charge.expect("a class with no shape is charged");
    assert!(charge.age0() >= 2048 * MIB);
    assert!(charge.age0() < FLAT);
    assert!(class.charge().is_some());
    let both = MemoryClassChecks {
        shaped: 1,
        all: 1,
        ..every(2)
    };
    assert_eq!(class.counts(), (2, 0, both));

    class.name = "bare";
    class.learns_bare(GIB);
    let bare = JobSizes::key_of(&queued_of(&class.tables, "queued-bare", "bare"));
    assert!(class.sizes.memory_charge_of(&bare, FLAT, now()).is_none());
    let three = MemoryClassChecks {
        held_out: 3,
        exact_peak: 3,
        ..both
    };
    assert_eq!(class.counts(), (2, 1, three));
}

/// Asserts that a kind's profile is counted as the class it is keyed as: one run of the class
/// `thin` that names the kind `early` as its fallback makes two classes with a memory run while
/// kinds are taught, and one when they are not. Catches counts that leave a kind's profile out,
/// and kinds taught under `off`.
#[test]
fn a_kinds_profile_counts_as_the_class_it_is_keyed_as() {
    for (kinds, classes) in [(KindCurves::Shadow, 2), (KindCurves::Off, 1)] {
        let tables = Tables::new();
        let mut sizes = JobSizes::new()
            .with_curves(Curves::On)
            .with_kind_curves(kinds);
        let job = memory_run_falling_back(&tables, "thin-01", ("thin", "early"), &rising());
        assert!(sizes.observe(&job, booked(2000, FLAT)), "{kinds:?}");
        let one_run = MemoryClassChecks {
            held_out: classes,
            exact_peak: classes,
            spread: classes,
            ..MemoryClassChecks::default()
        };
        assert_eq!(
            sizes.memory_curve_counts(),
            (classes, 0, one_run),
            "{kinds:?}"
        );
    }
}

/// A successful run `id` of `class` that names `kind` as its fallback, with the whole series
/// `points` MiB at one second a point.
fn memory_run_falling_back(
    tables: &Tables,
    id: &str,
    (class, kind): (&str, &str),
    points: &[u32],
) -> JobRecord {
    let secs = u64::try_from(points.len()).unwrap();
    let peak = u64::from(points.iter().copied().max().unwrap()) * MIB;
    let mut out = output(peak, Duration::from_secs(secs));
    out.memory_series =
        Some(MemorySeries::new(1, points.to_vec(), secs * 1_000_000, false).unwrap());
    let end = JobEnd::Exited {
        exit_code: 0,
        output: out,
    };
    let spec = spec_falling_back(class, kind);
    let wall = Duration::from_secs(secs);
    ran_for(tables, (id, None), spec, booked(2000, 4 * GIB), end, wall)
}

/// Asserts that no profile is kept under [`Curves::Off`]: after 24 runs the counts are zero
/// and the class has no curve and no charge, while the same runs under [`Curves::Shadow`] count
/// one curve class passing all six checks. Catches profiles learned with curves off, and counts
/// that read them.
#[test]
fn the_counts_are_zero_when_profiles_are_not_kept() {
    let mut off = Class::under("link", Curves::Off);
    off.learns_runs(24, &rising());
    assert_eq!(off.counts(), (0, 0, MemoryClassChecks::default()));
    assert!(off.curve().is_none());
    assert!(off.charge().is_none());

    let mut shadow = Class::under("link", Curves::Shadow);
    shadow.learns_runs(24, &rising());
    assert_eq!(shadow.counts(), (1, 0, every(1)));
    assert!(shadow.charge().is_some());
}
