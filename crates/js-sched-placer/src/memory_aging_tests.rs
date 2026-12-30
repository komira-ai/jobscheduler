//! What the memory sum a placement was checked against becomes as the placed jobs age, through
//! whole passes over the job tables on the in-memory fake. The rule for a fit is that a job fits if
//! and only if, for every `s >= 0`, `sum_n curve_n(t_n + s) + curve_new(s) <= capacity`,
//! each running job `n` at its own age `t_n` in its curve and the new job from 0. So once the
//! placer has filled a host to what that rule allows, the sum a later pass reads of the same jobs,
//! with no new job placed and no reading heard, is never above the sum the placer checked.
//!
//! The class `mixed` keeps four runs, as one second a point of memory in MiB: three short runs
//! that hold 512 MiB for 4 s (a cache hit, say), and one long run that holds 8192 MiB for 120 s
//! (the compile itself). The runs end within 4 s of each other just before the first pass, so they
//! weigh about alike (no assertion rests on their being equal). Host `a`, whose agent reports a
//! cap on its jobs and a swap with zswap on, has 20 GiB bookable and no reading is ever heard of
//! it, so its sum is its jobs' terms alone.
//!
//! The rule above holds for a job of a class whose curve reads it at every age it runs. A job read
//! by its own class's curve that outlives every run of its class is 0 past their end in the sum it
//! was admitted against and its class's flat figure once older; the last test shows that rise.

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use js_jobs::{Capacity, JobId, JobState};
use js_sizing::HALF_LIFE_MS;
use js_types::{HostId, ManualClock, Timestamp};

use crate::curves::{CurveSettings, MemoryCurveHosts};
use crate::engine::jobs::{JobHosts, JobStarts, NoStarts, OpenHost, PassMetrics};
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::place::SchedPlacer;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};

/// The farm time of the first pass, in milliseconds: two half-lives, so that the runs taught just
/// before it weigh about alike and still do a few minutes on.
const NOW_MS: u64 = 2 * HALF_LIFE_MS;

const GIB: u64 = 1 << 30;

/// The memory host `a` can book.
const LIMIT: u64 = 20 * GIB;

/// Metrics a pass tells, kept: each refusal's reason.
#[derive(Default)]
struct Told {
    refused: RefCell<Vec<&'static str>>,
}

impl PassMetrics for Told {
    fn job_placed(&self, _: Duration) {}
    fn store_write_failed(&self) {}
    fn refused(&self, _: &HostId, reason: &'static str) {
        self.refused.borrow_mut().push(reason);
    }
}

/// A placer under `--placement-curves on` over host `a` (88 cores, 256 GiB, its jobs capped at
/// that and a swap with zswap behind them), named for memory, and its clock at [`NOW_MS`].
fn placer() -> (SchedPlacer, ManualClock) {
    let clock = ManualClock::new(Timestamp::from_millis(NOW_MS));
    let settings = crate::engine::Settings {
        curves: Curves::On,
        ..crate::engine::Settings::default()
    };
    let curve = CurveSettings {
        memory_hosts: MemoryCurveHosts::new(BTreeSet::from([host("a")])),
        ..CurveSettings::default()
    };
    let placer = SchedPlacer::new(settings, clock.clone()).with_curve_settings(curve);
    placer
        .engine()
        .host_up(&host("a"), &capped_shape(88_000, 256 * GIB), at(NOW_MS));
    (placer, clock)
}

/// Teaches `placer` the runs of `mixed`, one second a point, the `n`th of `series` ending
/// `series.len() - n` seconds before [`NOW_MS`] (each made in a store of its own, so that it ends
/// exactly there).
fn teach_mixed(placer: &SchedPlacer, series: &[Vec<u32>]) {
    let count = u64::try_from(series.len()).unwrap();
    for (n, points) in series.iter().enumerate() {
        let secs = u64::try_from(points.len()).unwrap();
        let end_ms = NOW_MS - (count - u64::try_from(n).unwrap()) * 1_000;
        let own = Tables::new();
        own.set_ms(end_ms - secs * 1_000);
        let job = memory_run_at(&own, (&format!("mixed-{n}"), "mixed"), (1, points));
        assert!(placer.engine().sizes().observe(&job, run_booking()), "{n}");
    }
}

/// One pass of `placer` over `tables` at the time both clocks are at, with `a` open and holding
/// [`LIMIT`] of memory and no reading heard: the jobs it placed.
fn pass(placer: &SchedPlacer, tables: &Tables, told: &Told) -> Vec<JobId> {
    let offer = OpenHost {
        capacity: Some(Capacity {
            cpu_millis: 88_000,
            memory_bytes: LIMIT,
            disk_bytes: 0,
            accelerators: 0,
            open_files: None,
        }),
        ..OpenHost::default()
    };
    let open = BTreeMap::from([(host("a"), offer)]);
    let none = BTreeSet::new();
    let hosts = JobHosts {
        open: &open,
        hello: &none,
        tainted: &none,
        whole: None,
    };
    let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, told);
    placer.place_jobs_with(&tables.jobs, &hosts, sinks).unwrap()
}

/// The largest total of host `a`'s memory sum the last pass read, over every offset ahead, and
/// where it is first reached, in milliseconds.
fn peak_of_a(placer: &SchedPlacer) -> (u64, u64) {
    let engine = placer.engine();
    let charge = engine.remaining.charges.get(&host("a")).unwrap();
    let peak = charge.peak();
    (peak.total, peak.at_ms)
}

/// Asserts the sum the placer checked a burst of one class against is the most the same jobs are
/// later counted at: the first pass places jobs of `mixed` on `a` until one is refused as
/// `memory-curve` (the sum with the walk's placements in it then peaks within the limit), the jobs
/// placed start at once, and passes 5 s, 30 s, 60 s and 110 s later, which place nothing new and
/// hear no reading, read a sum of the same jobs whose peak is never above the one checked. Catches
/// a new job charged its class's curve with the short runs counted 0 (2432 MiB for 4 s and
/// 2048 MiB to 120 s, so eight are placed) while the same job, once it has outlived the short runs,
/// is charged the long run alone (8192 MiB): eight such jobs then count 64 GiB on a host of 20.
#[test]
fn a_burst_placed_to_the_limit_is_not_counted_above_the_sum_it_was_checked_against_as_it_ages() {
    let tables = Tables::new();
    tables.set_ms(NOW_MS);
    let (placer, clock) = placer();
    let mut series = vec![vec![512; 4]; 3];
    series.push(vec![8_192; 120]);
    teach_mixed(&placer, &series);
    let queued: Vec<String> = (1..=12).map(|n| format!("burst-{n:02}")).collect();
    for id in &queued {
        queued_of(&tables, id, "mixed");
    }
    let told = Told::default();
    let placed = pass(&placer, &tables, &told);
    assert!(!placed.is_empty());
    assert!(placed.len() < queued.len(), "{placed:?}");
    assert!(told.refused.borrow().contains(&"memory-curve"));
    let (checked, checked_at) = peak_of_a(&placer);
    assert!(checked <= LIMIT, "{checked} at {checked_at} ms");
    for id in &placed {
        let starting = (JobState::Placed, JobState::Starting);
        tables.jobs.transition(id, starting.0, starting.1).unwrap();
        let running = (JobState::Starting, JobState::Running);
        tables.jobs.transition(id, running.0, running.1).unwrap();
    }
    let mut later = Vec::new();
    for after_ms in [5_000, 30_000, 60_000, 110_000] {
        tables.set_ms(NOW_MS + after_ms);
        clock.set(Timestamp::from_millis(NOW_MS + after_ms));
        let again = pass(&placer, &tables, &Told::default());
        assert_eq!(again, Vec::<JobId>::new(), "{after_ms} ms on");
        let (peak, peak_at) = peak_of_a(&placer);
        later.push((after_ms, peak, peak_at));
    }
    let over: Vec<_> = later
        .iter()
        .filter(|(_, peak, _)| *peak > checked)
        .collect();
    assert!(
        over.is_empty(),
        "{} jobs placed, checked at a peak of {checked} bytes ({checked_at} ms ahead) of a \
         {LIMIT} byte limit; later (ms on, peak bytes, ms ahead): {later:?}",
        placed.len(),
    );
}

/// What host `a`'s memory sum charges its jobs now, as the last pass ended, over every job of it:
/// each term at offset 0, the readings' correction left out (`SchedPlacer::memory_terms`).
fn charged_now_on_a(placer: &SchedPlacer) -> u64 {
    let terms = placer.memory_terms(&host("a")).unwrap();
    terms.iter().map(|(_, curve)| curve.value_at(0)).sum()
}

/// Asserts what a burst of an action whose runs peak at different offsets is charged once it has
/// outlived them, against the sum it was admitted against. `mixed` keeps two runs of 60 s: one
/// holds 8 GiB for its first 30 s and 1 GiB after, the other 1 GiB and then 8 GiB. Its curve is the
/// mean of the two, 4.5 GiB for 60 s and nothing after; its flat figure is the mean of their peaks,
/// 8 GiB. The first pass places four (18 GiB of the 20 GiB limit) and refuses a fifth as
/// `memory-curve`. 30 s on, the four are charged no more than the sum checked. 61 s on, past every
/// run of their class, each is charged its flat 8 GiB for as long as it runs: 32 GiB, where the
/// curves they were admitted with give 0 at that age, and above the limit. This is the effect of the
/// rule of `docs/design/curve-sum.md` for a job read by its own class's curve, which the placement
/// replay measures on the farm's runs (`docs/design/placement-replay.md`, section 3).
#[test]
fn a_burst_whose_runs_peak_apart_is_charged_above_the_sum_it_was_admitted_against_once_past_them() {
    let tables = Tables::new();
    tables.set_ms(NOW_MS);
    let (placer, clock) = placer();
    let early = [vec![8_192; 30], vec![1_024; 30]].concat();
    let late = [vec![1_024; 30], vec![8_192; 30]].concat();
    teach_mixed(&placer, &[early, late]);
    let queued: Vec<String> = (1..=6).map(|n| format!("apart-{n:02}")).collect();
    for id in &queued {
        queued_of(&tables, id, "mixed");
    }
    let told = Told::default();
    let placed = pass(&placer, &tables, &told);
    assert_eq!(placed.len(), 4, "{placed:?}");
    assert!(told.refused.borrow().contains(&"memory-curve"));
    let (checked, _) = peak_of_a(&placer);
    assert!(checked <= LIMIT, "{checked}");
    for id in &placed {
        let starting = (JobState::Placed, JobState::Starting);
        tables.jobs.transition(id, starting.0, starting.1).unwrap();
        let running = (JobState::Starting, JobState::Running);
        tables.jobs.transition(id, running.0, running.1).unwrap();
    }
    let mut charged = Vec::new();
    for after_ms in [30_000, 61_000] {
        tables.set_ms(NOW_MS + after_ms);
        clock.set(Timestamp::from_millis(NOW_MS + after_ms));
        let again = pass(&placer, &tables, &Told::default());
        assert_eq!(again, Vec::<JobId>::new(), "{after_ms} ms on");
        charged.push(charged_now_on_a(&placer));
    }
    assert!(charged[0] <= checked, "{charged:?} against {checked}");
    assert_eq!(charged[1], 4 * 8 * GIB);
    assert!(charged[1] > LIMIT);
}
