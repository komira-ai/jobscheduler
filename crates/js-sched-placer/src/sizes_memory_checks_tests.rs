//! The state of a class's six memory checks as `JobSizes` keeps it: whether a class has a memory
//! charge ([`JobSizes::memory_charge_of`]) and how the classes count ([`JobSizes::memory_curve_counts`])
//! after runs that stay within the curve, rise above it, peak over its age-0 charge, record no
//! whole series, spread too wide or book no memory. Runs of the job tables on the in-memory fake;
//! every clock is the test's.

use std::time::Duration;

use js_jobs::JobEnd;
use js_sizing::{Key, MemoryCurve};
use js_types::MemorySeries;
use js_types::sched::FarmTime;

use super::Curves;
use crate::engine::rig::Tables;
use crate::sizes::JobSizes;
use crate::sizes::curve_rig::{memory_run, queued_of};
use crate::sizes::tests::{GIB, MIB, booked, needs, of_class, output, ran_for};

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

    /// The memory charge of the class at [`now`].
    fn charge(&self) -> Option<MemoryCurve> {
        self.sizes.memory_charge_of(&self.key, FLAT, now())
    }

    /// The memory curve of the class at [`now`].
    fn curve(&self) -> Option<MemoryCurve> {
        self.sizes.memory_curve_of(&self.key, FLAT, now())
    }
}

/// A class of 24 runs of [`rising`], which passes all six memory checks.
fn passing() -> Class {
    let mut class = Class::new("link");
    class.learns_runs(24, &rising());
    class
}

/// Asserts that a shaped class with whole series has no memory charge and no memory curve at 15
/// scored runs (23 runs: a profile scores none of its first eight), and has both at 16 (24 runs),
/// the counts moving from flat (0, 1) to curve (1, 0). Catches a class charged before it has
/// scored enough runs, and a class with enough never charged.
#[test]
fn a_shaped_class_has_a_memory_charge_at_16_scored_runs_and_not_at_15() {
    let mut class = Class::new("link");
    class.learns_runs(23, &falling());
    assert!(class.curve().is_none());
    assert!(class.charge().is_none());
    assert_eq!(class.sizes.memory_curve_counts(), (0, 1));

    class.learns(&falling());
    let charge = class.charge().expect("16 scored runs pass");
    assert_eq!(class.curve().as_ref(), Some(&charge));
    assert!(charge.age0() >= 10240 * MIB);
    assert!(charge.age0() < FLAT);
    assert_eq!(class.sizes.memory_curve_counts(), (1, 0));
}

/// Asserts that a run whose series rises above the remaining maximum its class was charged from
/// 20 s on (5 GiB where the class held 1 GiB) sends the class flat at the next read, while its
/// memory curve is kept, and the counts move from curve (1, 0) to flat (0, 1); the run's peak
/// (10 GiB) is within the age-0 charge, so only the series check fails. Catches a series above
/// the remaining maximum taken as held, and the counts not following the class.
#[test]
fn a_run_rising_above_the_remaining_maximum_sends_the_class_flat_at_the_next_read() {
    let mut class = Class::new("fall");
    class.learns_runs(24, &falling());
    assert!(class.charge().is_some());
    assert_eq!(class.sizes.memory_curve_counts(), (1, 0));

    class.learns(&falling_then_rising());
    assert!(class.charge().is_none());
    assert!(class.curve().is_some());
    assert_eq!(class.sizes.memory_curve_counts(), (0, 1));
}

/// Asserts that a run whose exact peak is 1 byte over the age-0 charge of its class sends it flat
/// and one whose peak is exactly the age-0 charge does not (the run records no whole series, so
/// only the exact peak is held to the charge). Catches the peak compared with less than, or
/// against the flat booking instead of the age-0 charge.
#[test]
fn a_peak_one_byte_over_the_age_0_charge_sends_the_class_flat_and_one_at_it_does_not() {
    let age0 = passing().curve().expect("the class has a curve").age0();
    assert!(age0 < FLAT);

    let mut at = passing();
    at.learns_bare(age0);
    assert!(at.charge().is_some());
    assert_eq!(at.sizes.memory_curve_counts(), (1, 0));

    let mut over = passing();
    over.learns_bare(age0 + 1);
    assert!(over.charge().is_none());
    assert_eq!(over.sizes.memory_curve_counts(), (0, 1));

    let mut partial = passing();
    partial.learns_partial(age0 + 1);
    assert!(partial.charge().is_none());
}

/// Asserts the whole-series boundary of the last 16 runs: after 24 whole runs, four more with a
/// partial series or none (12 of 16 whole) leave the class its charge, and a fifth (11 of 16)
/// sends it flat, with its memory curve kept. Catches a boundary of 11 or 13, and a run with a
/// partial series or none counted as whole.
#[test]
fn a_class_needs_12_whole_series_in_its_last_16_runs() {
    let mut twelve = passing();
    twelve.learns_partial(GIB);
    twelve.learns_partial(GIB);
    twelve.learns_bare(GIB);
    twelve.learns_bare(GIB);
    assert!(twelve.charge().is_some());

    let mut eleven = passing();
    eleven.learns_partial(GIB);
    eleven.learns_partial(GIB);
    eleven.learns_partial(GIB);
    eleven.learns_bare(GIB);
    eleven.learns_bare(GIB);
    assert!(eleven.charge().is_none());
    assert!(eleven.curve().is_some());
    assert_eq!(eleven.sizes.memory_curve_counts(), (0, 1));
}

/// Asserts that a run that failed is a run with no whole series even when it recorded one: four
/// failed runs after 24 whole ones (12 of 16 whole) leave the class its charge, a fifth sends it
/// flat; and a failed run of a class with no run starts no class. Catches a failed run counted
/// as whole, a failed run held against the curve, and a failure that makes a class.
#[test]
fn a_failed_run_pushes_a_series_that_is_not_whole() {
    let mut class = passing();
    for _ in 0..4 {
        class.ends(1, Some(whole(&rising())), 10240 * MIB);
    }
    assert!(class.charge().is_some());
    class.ends(1, Some(whole(&rising())), 10240 * MIB);
    assert!(class.charge().is_none());

    let mut none = Class::new("never-ran");
    none.ends(1, Some(whole(&rising())), GIB);
    assert!(none.curve().is_none());
    assert_eq!(none.sizes.memory_curve_counts(), (0, 0));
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
/// percentile exactly twice the median) pass, and two at 10 GiB and 1 MiB fail, with the memory
/// curve kept. Catches a bound of less than twice the median, of more, and a spread read from
/// the mean instead of the percentile.
#[test]
fn a_spread_of_exactly_twice_the_median_passes_and_above_it_fails() {
    let at = spread_class(10240);
    assert!(at.charge().is_some());
    assert_eq!(at.sizes.memory_curve_counts(), (1, 0));

    let above = spread_class(10241);
    assert!(above.curve().is_some());
    assert!(above.charge().is_none());
    assert_eq!(above.sizes.memory_curve_counts(), (0, 1));
}

/// Asserts that a run of a class with no memory curve yet is not held to anything: the 24th run
/// of a class, which would rise above the curve of the 23 before it, passes (the class has its
/// charge), and the same run as the 25th, with the curve in place, sends the class flat. Catches
/// a run scored against a curve the class does not have.
#[test]
fn a_run_of_a_class_with_no_curve_yet_passes_and_the_same_run_after_it_does_not() {
    let mut early = Class::new("early");
    early.learns_runs(23, &falling());
    early.learns(&falling_then_rising());
    assert!(early.charge().is_some());

    let mut late = Class::new("late");
    late.learns_runs(24, &falling());
    late.learns(&falling_then_rising());
    assert!(late.charge().is_none());
}

/// Asserts that a run that booked no memory (a whole host) is held to no flat booking: a run
/// peaking at 33 000 MiB after 24 runs of a class peaking at 30 720 MiB passes when it booked 0
/// (the curve is not held to its flat, so its age-0 charge is the margin over 30 720 MiB, above
/// 32 GiB), and sends the class flat when it booked 32 GiB (the curve is held to it, and the
/// run is above). Catches a booking of 0 taken as a flat of 0, which would hold the curve to
/// nothing, and a booking of 0 as flat.
#[test]
fn a_run_that_booked_no_memory_is_held_to_no_flat_booking() {
    let big = stepped(3072, 40, 30720);
    let beyond = stepped(3072, 40, 33000);

    let mut free = Class::new("big");
    free.learns_runs(24, &big);
    assert_eq!(free.curve().expect("it has a curve").age0(), FLAT);
    free.learns_booked(&beyond, 0);
    assert!(free.charge().is_some());

    let mut held = Class::new("big");
    held.learns_runs(24, &big);
    held.learns(&beyond);
    assert!(held.charge().is_none());
}

/// Asserts how the counts split classes: a class whose memory changes over its life that passes
/// its checks is counted as curve, a class whose memory is the same at every second (2 GiB for
/// 20 s, which has no shape) as flat, and one in each is (1, 1). Catches counts that lump
/// classes together or count each by its profile alone.
#[test]
fn the_counts_split_the_classes_that_pass_from_those_that_do_not() {
    let mut class = passing();
    class.name = "steady";
    class.learns_runs(24, &[2048; 20]);
    let steady = JobSizes::key_of(&queued_of(&class.tables, "queued-steady", "steady"));
    assert!(class.sizes.memory_charge_of(&steady, FLAT, now()).is_none());
    assert!(class.charge().is_some());
    assert_eq!(class.sizes.memory_curve_counts(), (1, 1));
}

/// Asserts that no profile is kept under [`Curves::Off`]: after 24 runs the counts are (0, 0)
/// and the class has no curve and no charge, while the same runs under [`Curves::Shadow`] count
/// (1, 0). Catches profiles learned with curves off, and counts that read them.
#[test]
fn the_counts_are_zero_when_profiles_are_not_kept() {
    let mut off = Class::under("link", Curves::Off);
    off.learns_runs(24, &rising());
    assert_eq!(off.sizes.memory_curve_counts(), (0, 0));
    assert!(off.curve().is_none());
    assert!(off.charge().is_none());

    let mut shadow = Class::under("link", Curves::Shadow);
    shadow.learns_runs(24, &rising());
    assert_eq!(shadow.sizes.memory_curve_counts(), (1, 0));
    assert!(shadow.charge().is_some());
}
