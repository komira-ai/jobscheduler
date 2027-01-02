//! What a job's class says of the job ([`JobSizes::ahead_of`]): its term of each resource, from the
//! class's curve read at the job's own age, or its flat figure. Runs of the job tables on the
//! in-memory fake, each with the series its host recorded; every clock is the test's.

use std::time::Duration;

use js_sizing::{ClassCurve, JobCurve, TailSpans};
use js_types::sched::FarmTime;
use js_types::sched::Resources as Capacity;

use super::super::tests::{bk, sizes_with};
use super::{Ahead, CurveCache, FLAT_TERM_MS, Resource, followed_by};
use crate::curves::TermSource;
use crate::engine::rig::Tables;
use crate::sizes::curve_rig::{
    memory_run_at, memory_run_of, queued_of, queued_spec, series_run, series_run_of,
    spec_of_action, teach_both,
};
use crate::sizes::tests::{GIB, exited, ran_for};
use crate::sizes::{Curves, JobSizes, KindCurves, MeanKeys, bounds_of};

/// The farm time every curve is read at.
fn now() -> FarmTime {
    FarmTime::from_millis(5_000_000)
}

/// A history in mode `curves` over one host of 88 cores and 256 GiB.
fn sizes_in(curves: Curves) -> JobSizes {
    let mut sizes = sizes_with(curves);
    sizes.set_bounds(bounds_of([Capacity::new(88_000, 256 * GIB)]));
    sizes
}

/// What the class of a queued job of `class` says of its `resource` at `age_ms`.
fn ahead(
    sizes: &JobSizes,
    tables: &Tables,
    class: &str,
    (resource, age_ms): (Resource, u64),
) -> Ahead {
    let of = if resource == Resource::Cpu {
        "cpu"
    } else {
        "mem"
    };
    let job = queued_of(tables, &format!("q-{class}-{of}-{age_ms}"), class);
    let keys = JobSizes::mean_keys_of(&job);
    read(sizes, &keys, (resource, age_ms))
}

/// What the class `keys` name says of its `resource` at `age_ms`, with a cache of its own.
fn read(sizes: &JobSizes, keys: &MeanKeys, (resource, age_ms): (Resource, u64)) -> Ahead {
    let mut cache = CurveCache::default();
    let answer = sizes.ahead_of(keys, resource, (age_ms, now()), &mut cache);
    answer.expect("bounds are known")
}

/// A CPU series of 75 points of 16 s (a run of 1,200 s, 20 minutes) at a quarter core but for
/// two cores in the point of its 897th second to its 912th (the 57th), minute 15.
fn twenty_minutes() -> Vec<u16> {
    let mut points = vec![4; 75];
    points[56] = 32;
    points
}

/// Asserts that a class whose runs last 20 minutes has a period of 16 s (128 points of 16 s cover
/// 2,048 s; 8 s would cover 1,024 s) and its burst at minute 15 where it happens: a new job's term
/// is 75 points of 16 s, a quarter core (250 millicores) but for two cores (2,000) at the 57th;
/// a job 14 minutes old (840 s, 8 s into its 53rd point) is 23 points, its burst the fifth, so its
/// term is 2,000 at 56 s from now and 250 a millisecond before. Catches a curve of 2 s slots, which
/// holds nothing of a burst at minute 15, and a job's term read from its start instead of its age.
#[test]
fn a_class_of_twenty_minute_runs_has_its_burst_at_minute_15_in_a_16_second_period() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    for at in 0..3 {
        let job = series_run(
            &tables,
            (&format!("long-{at}"), "long"),
            (&twenty_minutes(), 16),
        );
        assert!(sizes.observe(&job, bk()));
    }
    let new = ahead(&sizes, &tables, "long", (Resource::Cpu, 0));
    let curve = new.curve.expect("a class with runs has a curve");
    let mut expected = vec![250; 75];
    expected[56] = 2_000;
    assert_eq!(
        (curve.period_ms(), curve.values().to_vec()),
        (16_000, expected)
    );
    assert!(new.has_run);
    let old = ahead(&sizes, &tables, "long", (Resource::Cpu, 840_000));
    let curve = old.curve.expect("a job inside its runs");
    assert_eq!((curve.period_ms(), curve.into_first_ms()), (16_000, 8_000));
    assert_eq!(curve.values().len(), 23);
    assert_eq!(
        [curve.value_at(55_999), curve.value_at(56_000)],
        [250, 2_000]
    );
}

/// Asserts that a class whose runs last 3 s has a period of 1 s and three points, not a 2 s slot
/// that smears them: a run of a core, two cores and a core in its three seconds is the term
/// 1,000, 2,000, 1,000 of a new job, and a job 1.5 s old is 1.5 s into its second point, whose
/// term is 2,000 for the next 500 ms. Catches a curve held to 2 s slots.
#[test]
fn a_class_of_three_second_runs_has_three_points_of_a_second() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    let job = series_run(&tables, ("short-0", "short"), (&[16, 32, 16], 1));
    assert!(sizes.observe(&job, bk()));
    let new = ahead(&sizes, &tables, "short", (Resource::Cpu, 0))
        .curve
        .unwrap();
    assert_eq!(
        (new.period_ms(), new.values().to_vec()),
        (1_000, vec![1_000, 2_000, 1_000])
    );
    let old = ahead(&sizes, &tables, "short", (Resource::Cpu, 1_500))
        .curve
        .unwrap();
    assert_eq!(old.into_first_ms(), 500);
    assert_eq!(old.values(), [2_000, 1_000]);
    assert_eq!([old.value_at(499), old.value_at(500)], [2_000, 1_000]);
}

/// Asserts a class's memory is read in bytes, at the period its runs give: runs of 20 s of 1 GiB
/// at a point a second are twenty points of 1 GiB (1,073,741,824 bytes) and a job of 5 s is 15 of
/// them. Catches a memory term in MiB.
#[test]
fn a_class_with_memory_runs_gives_its_term_in_bytes() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach_both(&mut sizes, &tables, ("both", 3), (16, 1024, 20));
    let new = ahead(&sizes, &tables, "both", (Resource::Memory, 0))
        .curve
        .unwrap();
    assert_eq!(
        (new.period_ms(), new.values().to_vec()),
        (1_000, vec![GIB; 20])
    );
    let old = ahead(&sizes, &tables, "both", (Resource::Memory, 5_000))
        .curve
        .unwrap();
    assert_eq!(old.values().to_vec(), vec![GIB; 15]);
}

/// Asserts what a class that has kept no run is charged: its flat figure (for CPU, 62 s and nothing
/// after; a memory figure is held by the host's memory sum for as long as the job runs, not by
/// [`Ahead::term`]). A class never seen is charged the cold figures of the server (two cores, 4
/// GiB), its term [`FLAT_TERM_MS`] long; a class with runs but a job older than every one of them
/// has the median of its runs' mean CPU as sampled (999 millicores: the CPU time over the wall time
/// the job records hold) and of their memory samples (1 GiB) the same way, and a job as old as its
/// longest run has an empty term, not a flat one. Catches a flat term that is not the history's,
/// one that lasts past the fade, and a job that has outlived its runs read as ended.
#[test]
fn a_class_with_no_curve_is_charged_its_flat_figure_for_62_seconds() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    let cold = ahead(&sizes, &tables, "never", (Resource::Cpu, 0));
    assert_eq!(
        (cold.curve.as_ref(), cold.has_run, cold.flat),
        (None, false, 2_000)
    );
    assert_eq!(cold.term(), JobCurve::held(2_000, FLAT_TERM_MS));
    let cold = ahead(&sizes, &tables, "never", (Resource::Memory, 0));
    assert_eq!(
        (cold.curve.as_ref(), cold.has_run, cold.flat),
        (None, false, 4 * GIB)
    );
    teach_both(&mut sizes, &tables, ("both", 3), (16, 1024, 20));
    let past = ahead(&sizes, &tables, "both", (Resource::Cpu, 30_000));
    assert_eq!(
        (past.curve.as_ref(), past.has_run, past.flat),
        (None, true, 999)
    );
    let term = past.term();
    assert_eq!(
        (term.period_ms(), term.values().to_vec()),
        (62_000, vec![999])
    );
    let past = ahead(&sizes, &tables, "both", (Resource::Memory, 30_000));
    assert_eq!(
        (past.curve.as_ref(), past.has_run, past.flat),
        (None, true, GIB)
    );
    let ended = ahead(&sizes, &tables, "both", (Resource::Cpu, 20_000));
    assert!(ended.curve.as_ref().is_some_and(JobCurve::is_empty));
    assert!(ended.term().is_empty());
}

/// Asserts that nothing is read while no host's bounds are known (a job's flat figure is held to
/// the hosts'). Catches an answer from a history that has no host to hold its figures to.
#[test]
fn nothing_is_read_while_no_host_is_known() {
    let tables = Tables::new();
    let sizes = sizes_with(Curves::On);
    let keys = JobSizes::mean_keys_of(&queued_of(&tables, "q", "never"));
    let mut cache = CurveCache::default();
    assert_eq!(
        sizes.ahead_of(&keys, Resource::Cpu, (0, now()), &mut cache),
        None
    );
}

/// Asserts that a history that keeps no profiles (curves off) reads every job flat: a class that
/// ran has no curve and is charged what its summaries learned (999 millicores of CPU). Catches a curve read
/// from profiles a history does not keep.
#[test]
fn a_history_that_keeps_no_profiles_reads_every_job_flat() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::Off);
    let job = series_run(&tables, ("c-0", "c"), (&[16; 10], 2));
    assert!(sizes.observe(&job, bk()));
    let cpu = ahead(&sizes, &tables, "c", (Resource::Cpu, 0));
    assert_eq!(
        (cpu.curve.as_ref(), cpu.has_run, cpu.flat),
        (None, false, 999)
    );
    let memory = ahead(&sizes, &tables, "c", (Resource::Memory, 0));
    assert_eq!((memory.curve.as_ref(), memory.has_run), (None, false));
}

/// Asserts that a curve is read once for a cache and again after it is cleared: a class's curve
/// is held in the cache, so a run learned since is not seen by it, and is by the next walk's.
/// Catches a cache that never forgets.
#[test]
fn a_cleared_cache_reads_the_runs_learned_since() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    let job = series_run(&tables, ("c-0", "c"), (&[16; 10], 2));
    assert!(sizes.observe(&job, bk()));
    let keys = JobSizes::mean_keys_of(&queued_of(&tables, "q", "c"));
    let mut cache = CurveCache::default();
    let first = sizes
        .ahead_of(&keys, Resource::Cpu, (0, now()), &mut cache)
        .unwrap();
    assert_eq!(first.curve.unwrap().values().to_vec(), vec![1_000; 10]);
    let job = series_run(&tables, ("c-1", "c"), (&[32; 10], 2));
    assert!(sizes.observe(&job, bk()));
    let held = sizes
        .ahead_of(&keys, Resource::Cpu, (0, now()), &mut cache)
        .unwrap();
    assert_eq!(held.curve.unwrap().values().to_vec(), vec![1_000; 10]);
    cache.clear();
    let read = sizes
        .ahead_of(&keys, Resource::Cpu, (0, now()), &mut cache)
        .unwrap();
    let curve = read.curve.unwrap();
    // The two runs weigh as the class weighs them at the farm time, the newer one more.
    let class = sizes.profiles.as_ref().unwrap().get(&keys.own).unwrap();
    let spans = TailSpans::default();
    let weighed = ClassCurve::of(&class.cpu, &class.cpu_curves, &spans, 5_000_000);
    assert_eq!(Some(curve.clone()), weighed.unwrap().at(0));
    let values = curve.values().to_vec();
    assert_eq!(values.len(), 10);
    assert!(
        values.iter().all(|value| (1_001..=1_999).contains(value)),
        "{values:?}"
    );
}

/// The history key of the compile `test` of the target `target`.
fn action_key(target: &str, test: &str) -> String {
    format!("komira//src/{target}:{target} mojo_compile cov/tests/{test}/{test}")
}

/// Asserts the stand-ins of a class that has kept no run: its target class's curve for CPU and
/// memory in every kind mode, and, for CPU, its kind's only when its target has no curve and the
/// kind mode is on. The kind `lib.kind` has a run of `lib`'s compile `old` (10 s at a core, and
/// 1 GiB) and one of `big`'s (10 s at 16 cores). A new compile of `lib` is read by its target, the
/// `old` run: five points of 1,000 millicores, and ten of 1 GiB, under `on`, `shadow` and `off`,
/// and it has no kind curve to record, its kind not being the one it is read by. A new compile of
/// a target that has never run is read by the kind under `on`, the mean of the two runs, between
/// a core and 16 (and has that kind curve to record), has no curve under `shadow` (but records
/// the kind curve) and nothing under `off`. Catches a new action's CPU read from its kind while
/// its target class has runs, a target read only under one kind mode, a kind curve recorded for a
/// job its target reads, and a stand-in read when the mode does not book by it.
#[test]
fn a_class_with_no_run_is_read_by_its_target_and_by_its_kind_only_when_its_target_has_none() {
    for kinds in [KindCurves::On, KindCurves::Shadow, KindCurves::Off] {
        let tables = Tables::new();
        let mut sizes = sizes_in(Curves::On).with_kind_curves(kinds);
        let spec = spec_of_action(&action_key("lib", "old"), ("lib.target", "lib.kind"));
        let cpu = series_run_of(&tables, ("old-cpu", spec.clone()), (&[16; 5], 2));
        assert!(sizes.observe(&cpu, bk()));
        let memory = memory_run_of(&tables, ("old-mem", spec), (1, &[1024; 10]));
        assert!(sizes.observe(&memory, bk()));
        let big = spec_of_action(&action_key("big", "old"), ("big.target", "lib.kind"));
        let big = series_run_of(&tables, ("big-cpu", big), (&[256; 5], 2));
        assert!(sizes.observe(&big, bk()));
        let fresh = spec_of_action(&action_key("lib", "fresh"), ("lib.target", "lib.kind"));
        let keys = JobSizes::mean_keys_of(&queued_spec(&tables, "fresh", fresh));
        let cpu = read(&sizes, &keys, (Resource::Cpu, 0));
        assert!(cpu.has_run, "{kinds:?}");
        let values = cpu.curve.map(|curve| curve.values().to_vec());
        assert_eq!(values, Some(vec![1_000; 5]), "{kinds:?}");
        let mut cache = CurveCache::default();
        assert_eq!(
            sizes.kind_curve_of(&keys, now(), &mut cache),
            None,
            "{kinds:?}"
        );
        let memory = read(&sizes, &keys, (Resource::Memory, 0));
        assert_eq!(
            memory.curve.map(|curve| curve.values().to_vec()),
            Some(vec![GIB; 10]),
            "{kinds:?}"
        );
        let stranger = spec_of_action(&action_key("new", "first"), ("new.target", "lib.kind"));
        let keys = JobSizes::mean_keys_of(&queued_spec(&tables, "stranger", stranger));
        let cpu = read(&sizes, &keys, (Resource::Cpu, 0));
        let booked = cpu.curve.map(|curve| curve.values().to_vec());
        let mut cache = CurveCache::default();
        let recorded = sizes.kind_curve_of(&keys, now(), &mut cache);
        let recorded = recorded.map(|curve| curve.values().to_vec());
        match kinds {
            KindCurves::On => {
                assert!(cpu.has_run);
                let mixed = booked.expect("the kind books it");
                assert_eq!(mixed.len(), 5);
                assert!(
                    mixed.iter().all(|value| (1_001..16_000).contains(value)),
                    "{mixed:?}"
                );
                assert_eq!(recorded, Some(mixed));
            }
            KindCurves::Shadow => {
                assert_eq!((cpu.has_run, booked), (false, None));
                assert!(recorded.is_some_and(|curve| curve.len() == 5));
            }
            KindCurves::Off => assert_eq!((cpu.has_run, booked, recorded), (false, None, None)),
        }
    }
}

/// Asserts the flat CPU of a class that has kept no CPU sample, which a job is charged for 62 s
/// when it has no curve: the median of its target class's runs' means before its kind's. `lib`'s
/// compiles ran three times at 2 cores and `big`'s five times at 40 cores, none with a series, so
/// no class has a curve: a new compile of `lib` is charged its target's figure, and a new compile
/// of a target that has never run its kind's (the median of three runs of 2 cores and five of
/// 40), each a run's mean over the 10 s and 2 ms the rig's record measures as its wall: 1,999
/// and 39,992 millicores. Catches a flat figure read from the kind while the target has
/// samples.
#[test]
fn a_class_with_no_cpu_sample_is_charged_flat_by_its_target_before_its_kind() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    let runs = [("lib", 3, 20), ("big", 5, 400)];
    for (target, times, cpu_secs) in runs {
        for n in 0..times {
            let class = format!("{target}.target");
            let spec = spec_of_action(
                &action_key(target, &format!("old{n}")),
                (&class, "lib.kind"),
            );
            let end = exited(0, GIB, Duration::from_secs(cpu_secs));
            let id = format!("{target}-{n}");
            let job = ran_for(
                &tables,
                (&id, None),
                spec,
                bk(),
                end,
                Duration::from_secs(10),
            );
            assert!(sizes.observe(&job, bk()), "{id}");
        }
    }
    for (target, flat) in [("lib", 1_999), ("new", 39_992)] {
        let class = format!("{target}.target");
        let spec = spec_of_action(&action_key(target, "fresh"), (&class, "lib.kind"));
        let keys = JobSizes::mean_keys_of(&queued_spec(&tables, &format!("{target}-q"), spec));
        let cpu = read(&sizes, &keys, (Resource::Cpu, 0));
        assert_eq!(
            (cpu.curve, cpu.has_run, cpu.flat),
            (None, false, flat),
            "{target}"
        );
    }
}

/// Asserts a cache reads each point over only the runs that reached it, and, set to the reading
/// placement once used, with a run that ended counting 0, and back again: a class `mixed` of runs
/// of 20 s at a core and runs of 60 s at a core for 20 s and two cores after, six of each, is a
/// core at 10 s for a new job by either reading (every run is there), and at 30 s two cores (the
/// only runs there are the long ones') and strictly between 0 and two cores by the ended-0 reading,
/// which counts the 20 s runs, which have ended, as 0; the same cache then reads the first again
/// after being set back, with its curves kept. Catches an ended-0 reading that is the other's, a
/// reading that leaves the long runs' points mixed with the ended ones, and a cache that cannot be
/// set back.
#[test]
fn a_cache_reads_each_point_over_the_runs_that_reached_it_and_set_to_ended0_counts_ended_runs_0() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    let long_run: Vec<u16> = [vec![16; 5], vec![32; 10]].concat();
    for at in 0..6 {
        let short = series_run(&tables, (&format!("short-{at}"), "mixed"), (&[16; 5], 4));
        assert!(sizes.observe(&short, bk()));
        let id = format!("long-{at}");
        assert!(sizes.observe(&series_run(&tables, (&id, "mixed"), (&long_run, 4)), bk()));
    }
    let keys = JobSizes::mean_keys_of(&queued_of(&tables, "model", "mixed"));
    let mut cache = CurveCache::default();
    let at = |cache: &mut CurveCache| {
        let curve = sizes.ahead_of(&keys, Resource::Cpu, (0, now()), cache);
        let curve = curve.unwrap().curve.unwrap();
        (curve.value_at(10_000), curve.value_at(30_000))
    };
    assert_eq!(at(&mut cache), (1_000, 2_000));
    cache.ended0(true);
    let (early, mixed) = at(&mut cache);
    assert_eq!(early, 1_000);
    assert!(0 < mixed && mixed < 2_000, "{mixed}");
    cache.ended0(false);
    assert_eq!(at(&mut cache), (1_000, 2_000));
}

/// What a job of the class `keys` name, `age_ms` old, is charged of `resource` at each of `moments`
/// (milliseconds of its age, each at least `age_ms`): its term read `moment - age_ms` ahead.
fn charged_at(
    sizes: &JobSizes,
    keys: &MeanKeys,
    (resource, age_ms): (Resource, u64),
    moments: &[u64],
) -> Vec<u64> {
    let term = read(sizes, keys, (resource, age_ms)).term();
    moments
        .iter()
        .map(|moment| term.value_at(moment - age_ms))
        .collect()
}

/// The moments, in milliseconds of a job's age, at which the tests of the class `mixed` read its
/// charge: every second from `from_ms` to the end of its long runs, 60 s, and one past.
fn moments_from(from_ms: u64) -> Vec<u64> {
    (from_ms / 1_000..=60).map(|secs| secs * 1_000).collect()
}

/// Asserts a job's memory charge at each moment of its age does not change as it outlives its
/// class's shorter runs: the class `mixed` keeps six runs of 20 s at 1 GiB and six of 60 s at
/// 1 GiB for 20 s and 4 GiB after (4 s a point). A new job is charged 1 GiB to its 20th second and
/// 4 GiB from it to its 60th (the runs still running there are the long ones), and a job 12 s,
/// 20 s, 24 s and 40 s old is charged the same at every moment ahead of it. Catches a new job
/// charged with the ended short runs counted 0 (2 GiB from 20 s) and the same job charged 4 GiB
/// once older than them: a charge that rises with no placement and no reading.
#[test]
fn a_job_s_memory_charge_at_each_moment_does_not_change_as_it_outlives_the_shorter_runs() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    let long_run: Vec<u32> = [vec![1_024; 5], vec![4_096; 10]].concat();
    for at in 0..6 {
        let short = memory_run_at(&tables, (&format!("short-{at}"), "mixed"), (4, &[1_024; 5]));
        assert!(sizes.observe(&short, bk()));
        let long = memory_run_at(&tables, (&format!("long-{at}"), "mixed"), (4, &long_run));
        assert!(sizes.observe(&long, bk()));
    }
    let keys = JobSizes::mean_keys_of(&queued_of(&tables, "model", "mixed"));
    let new = charged_at(&sizes, &keys, (Resource::Memory, 0), &moments_from(0));
    let mut expected = vec![GIB; 20];
    expected.extend(vec![4 * GIB; 40]);
    expected.push(0);
    assert_eq!(new, expected);
    for age_ms in [12_000, 20_000, 24_000, 40_000] {
        let moments = moments_from(age_ms);
        let older = charged_at(&sizes, &keys, (Resource::Memory, age_ms), &moments);
        let skip = usize::try_from(age_ms / 1_000).unwrap();
        assert_eq!(older, new[skip..], "a job {age_ms} ms old");
    }
}

/// Asserts CPU follows the same rule: the class `mixed` keeps six runs of 20 s at a core and six
/// of 60 s at a core for 20 s and two cores after (4 s a point). A new job is charged 1,000
/// millicores to its 20th second and 2,000 from it to its 60th, and a job 12 s, 20 s, 24 s and
/// 40 s old the same at every moment ahead of it. Catches a CPU charge of a new job with the ended
/// short runs counted 0 (1,000 from 20 s) that doubles once the job is older than them.
#[test]
fn a_job_s_cpu_charge_at_each_moment_does_not_change_as_it_outlives_the_shorter_runs() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    let long_run: Vec<u16> = [vec![16; 5], vec![32; 10]].concat();
    for at in 0..6 {
        let short = series_run(&tables, (&format!("short-{at}"), "mixed"), (&[16; 5], 4));
        assert!(sizes.observe(&short, bk()));
        let long = series_run(&tables, (&format!("long-{at}"), "mixed"), (&long_run, 4));
        assert!(sizes.observe(&long, bk()));
    }
    let keys = JobSizes::mean_keys_of(&queued_of(&tables, "model", "mixed"));
    let new = charged_at(&sizes, &keys, (Resource::Cpu, 0), &moments_from(0));
    let mut expected = vec![1_000; 20];
    expected.extend(vec![2_000; 40]);
    expected.push(0);
    assert_eq!(new, expected);
    for age_ms in [12_000, 20_000, 24_000, 40_000] {
        let moments = moments_from(age_ms);
        let older = charged_at(&sizes, &keys, (Resource::Cpu, age_ms), &moments);
        let skip = usize::try_from(age_ms / 1_000).unwrap();
        assert_eq!(older, new[skip..], "a job {age_ms} ms old");
    }
}

/// Asserts the runs still running at a moment weigh by how recently each ended: the class `mixed`
/// keeps a long run of 60 s at a core that ended long before the curve is read (its weight below
/// a whole one), then two short runs of 20 s at a core and a long run of 60 s at three cores that
/// ended just before it. At 30 s, where only the two long runs are still running, a new job is
/// charged their mean weighted by recency: above the 2,000 millicores of their plain mean (the
/// recent run weighs more) and below the recent run's 3,000. Catches a mean whose runs weigh
/// alike, and one that counts the ended short runs as 0 there (about 1,000).
#[test]
fn the_runs_still_running_at_a_moment_weigh_by_how_recently_each_ended() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    let old = series_run(&tables, ("old-long", "mixed"), (&[16; 15], 4));
    assert!(sizes.observe(&old, bk()));
    tables.set_ms(now().as_millis() - 300_000);
    for at in 0..2 {
        let short = series_run(&tables, (&format!("short-{at}"), "mixed"), (&[16; 5], 4));
        assert!(sizes.observe(&short, bk()));
    }
    let recent = series_run(&tables, ("recent-long", "mixed"), (&[48; 15], 4));
    assert!(sizes.observe(&recent, bk()));
    let keys = JobSizes::mean_keys_of(&queued_of(&tables, "model", "mixed"));
    let at_30 = charged_at(&sizes, &keys, (Resource::Cpu, 0), &[30_000])[0];
    assert!(2_000 < at_30 && at_30 < 3_000, "{at_30}");
}

/// Asserts what a job read by two curves in turn is charged, `near` to its end and `far` from there:
/// of one period, `near`'s points and then `far`'s, for a new job and for one halfway into a point;
/// where the periods differ, points of the longer one counted from the job's start, each the
/// largest figure in it, whichever of the two has it; and `near` as it is when `far` ends with it
/// or before it. Catches a job charged nothing from `near`'s end on, `far` read where `near` still
/// says what the job holds, and points counted from now rather than from the job's start.
#[test]
fn a_job_is_read_by_one_curve_to_its_end_and_by_the_next_from_there() {
    let curve = |period_ms: u64, age_ms: u64, values: &[u64]| {
        JobCurve::new(period_ms, age_ms % period_ms, values.to_vec())
    };
    let new = followed_by(curve(1_000, 0, &[2, 3]), &curve(1_000, 0, &[9, 9, 9, 8]), 0);
    assert_eq!(new, curve(1_000, 0, &[2, 3, 9, 8]));
    let old = followed_by(
        curve(1_000, 1_500, &[3]),
        &curve(1_000, 1_500, &[9, 9, 8]),
        1_500,
    );
    assert_eq!(old, curve(1_000, 1_500, &[3, 9, 8]));
    assert_eq!([old.value_at(499), old.value_at(500)], [3, 9]);
    let finer = curve(1_000, 0, &[1, 2, 4, 3, 5]);
    let joined = followed_by(finer, &curve(4_000, 0, &[9, 7, 6]), 0);
    assert_eq!(joined, curve(4_000, 0, &[4, 7, 6]));
    let finer = curve(1_000, 6_000, &[5, 6]);
    let joined = followed_by(finer, &curve(4_000, 6_000, &[9, 7]), 6_000);
    assert_eq!(joined, curve(4_000, 6_000, &[6, 7]));
    let coarser = curve(4_000, 0, &[5]);
    let joined = followed_by(coarser, &curve(1_000, 0, &[9, 9, 9, 9, 7, 8]), 0);
    assert_eq!(joined, curve(4_000, 0, &[5, 8]));
    for far in [curve(1_000, 0, &[9, 9]), curve(1_000, 0, &[9])] {
        let near = curve(1_000, 0, &[2, 3]);
        assert_eq!(followed_by(near.clone(), &far, 0), near);
    }
}

/// Asserts a job of an action that has kept a run is read by that class alone, and a job of a new
/// action by its target class's curve and then its kind's from where the target class's end. The
/// action `own` kept a run of 1 GiB for 10 s (under the target `t`), the action `near` of the target
/// `u` a run of 2 GiB for 20 s and the action `far` of another target 3 GiB for 30 s. A job of `own` 5 s old
/// is charged 1 GiB for 5 s and nothing after; one 15 s old has no curve and a flat figure of 1 GiB.
/// A new action of the target `u`, 15 s old, is charged 2 GiB for 5 s and 3 GiB for the 10 s after;
/// at 5 s old, 2 GiB for 15 s and 3 GiB for 10; and under `--placement-kind-curves shadow`, which
/// books nothing by a kind, 2 GiB for 5 s and 2 GiB for 15. Catches the kind or the target read past
/// the end of an action's own runs, and a new action charged nothing past its target class's.
#[test]
fn a_job_of_an_action_with_runs_is_read_by_it_alone_and_a_new_action_by_its_target_then_kind() {
    let gib = |held: &[u64]| held.iter().map(|gib| gib * GIB).collect::<Vec<u64>>();
    let after = [2, 2, 2, 2, 2, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3];
    let young = [[2; 15].as_slice(), &[3; 10]].concat();
    for (kinds, left, within) in [
        (KindCurves::On, gib(&after), gib(&young)),
        (KindCurves::Shadow, gib(&after[..5]), gib(&young[..15])),
    ] {
        let tables = Tables::new();
        let mut sizes = sizes_in(Curves::On).with_kind_curves(kinds);
        let runs = [
            ("own", "t", 10, 1_024),
            ("near", "u", 20, 2_048),
            ("far", "v", 30, 3_072),
        ];
        for (key, target, secs, mib) in runs {
            let spec = spec_of_action(key, (target, "kind"));
            let run = memory_run_of(&tables, (key, spec), (1, &vec![mib; secs]));
            assert!(sizes.observe(&run, bk()), "{key}");
        }
        let held = |action: &str, target: &str, age_ms: u64| {
            let spec = spec_of_action(action, (target, "kind"));
            let job = queued_spec(&tables, &format!("job-{action}-{age_ms}"), spec);
            let keys = JobSizes::mean_keys_of(&job);
            let read = read(&sizes, &keys, (Resource::Memory, age_ms));
            (
                read.curve.map(|curve| curve.values().to_vec()),
                read.has_run,
            )
        };
        assert_eq!(
            held("own", "t", 5_000),
            (Some(gib(&[1; 5])), true),
            "{kinds:?}"
        );
        assert_eq!(held("own", "t", 15_000), (None, true), "{kinds:?}");
        assert_eq!(held("fresh", "u", 15_000), (Some(left), true), "{kinds:?}");
        assert_eq!(held("fresh", "u", 5_000), (Some(within), true), "{kinds:?}");
    }
}

/// Asserts a job of an action that has kept a CPU run is read by that class alone, as its memory
/// is, in every kind mode: the action `own` kept a run of a core for 10 s, the action `near` of
/// the same target `t` a run of 2 cores for 20 s and the action `far` of another target 3 cores
/// for 30 s, all of the kind `kind`. A job of `own` 5 s old is charged a core for 5 s and nothing
/// after, by its class; one 15 s old has no curve and is charged its flat figure for 62 s. Catches
/// the target or the kind read past the end of an action's own CPU runs, whose late part is the
/// longest runs of its kin.
#[test]
fn a_job_of_an_action_with_cpu_runs_is_read_by_it_alone_past_its_runs() {
    for kinds in [KindCurves::On, KindCurves::Shadow, KindCurves::Off] {
        let tables = Tables::new();
        let mut sizes = sizes_in(Curves::On).with_kind_curves(kinds);
        let runs = [
            ("own", "t", 10, 16),
            ("near", "t", 20, 32),
            ("far", "v", 30, 48),
        ];
        for (key, target, secs, sixteenths) in runs {
            let spec = spec_of_action(key, (target, "kind"));
            let run = series_run_of(&tables, (key, spec), (&vec![sixteenths; secs], 1));
            assert!(sizes.observe(&run, bk()), "{key}");
        }
        let job = queued_spec(&tables, "job-own", spec_of_action("own", ("t", "kind")));
        let keys = JobSizes::mean_keys_of(&job);
        let young = read(&sizes, &keys, (Resource::Cpu, 5_000));
        assert_eq!(
            (
                young.curve.map(|curve| curve.values().to_vec()),
                young.source
            ),
            (Some(vec![1_000; 5]), TermSource::Class),
            "{kinds:?}"
        );
        let past = read(&sizes, &keys, (Resource::Cpu, 15_000));
        assert_eq!(
            (past.curve.as_ref(), past.has_run, past.source),
            (None, true, TermSource::Flat),
            "{kinds:?}"
        );
        assert_eq!(
            past.term(),
            JobCurve::held(past.flat, FLAT_TERM_MS),
            "{kinds:?}"
        );
    }
}

/// Asserts a class that kept no memory run but measured a memory figure ends the chain after a
/// class that kept a curve, and leaves that job's flat figure the mean: `lib`'s compiles `one`
/// (1 GiB for 10 s) and `three` (3 GiB for 10 s) teach its target class, its target kind class and
/// its kind, and a compile of another target teaches the kind alone a run of 20 s. With the target
/// kind class's curve gone from the cache (as when the profiles' bound has dropped it, which it
/// does to no class before its target class's), a new compile of `lib` is read by its target
/// class's curve, ten points that its kind's longer curve does not follow, and its flat figure is
/// its target class's mean, 2 GiB, not the target kind class's most, 3 GiB. Catches the most of
/// the class that ended the chain charged to a job a class before it reads, and a class after the
/// end read.
#[test]
fn a_class_that_measured_its_memory_and_kept_no_curve_ends_the_chain_after_a_class_with_one() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On).with_kind_curves(KindCurves::On);
    for (test, mib) in [("one", 1_024), ("three", 3_072)] {
        let spec = spec_of_action(&action_key("lib", test), ("lib.target", "lib.kind"));
        let run = memory_run_of(&tables, (test, spec), (1, &[mib; 10]));
        assert!(sizes.observe(&run, bk()), "{test}");
    }
    let other = spec_of_action(&action_key("other", "long"), ("other.target", "lib.kind"));
    let long = memory_run_of(&tables, ("long", other), (1, &[1_024; 20]));
    assert!(sizes.observe(&long, bk()));
    let fresh = spec_of_action(&action_key("lib", "fresh"), ("lib.target", "lib.kind"));
    let keys = JobSizes::mean_keys_of(&queued_spec(&tables, "fresh", fresh));
    let kin = keys.target_kind.clone().expect("a target kind class");
    assert_eq!(
        sizes.class_max_memory_of(&kin, js_sizing::Day(0)),
        Some(3 * GIB)
    );
    let mut cache = CurveCache::default();
    cache
        .curves
        .entry(Resource::Memory)
        .or_default()
        .insert(kin, None);
    let memory = sizes.ahead_of(&keys, Resource::Memory, (0, now()), &mut cache);
    let memory = memory.expect("bounds are known");
    assert!(memory.has_run);
    assert_eq!(memory.curve.map(|curve| curve.values().len()), Some(10));
    assert_eq!(memory.flat, 2 * GIB);
}

/// Asserts when a walk reads the curve an earlier walk made of a class ([`CurveCache`]): at the
/// same time, the class as it was, the curve made then (no curve is made); once the class is
/// taught a run, a curve made anew; an hour later, when its runs weigh otherwise, the curve read
/// again by their new weights (none made); and after a walk that did not read it, a curve made
/// anew. Each walk answers what a cache of its own answers.
/// Catches a kept curve read after its class was taught or its runs' weights changed, and a cache
/// that keeps every curve it made.
#[test]
fn a_kept_curve_is_read_only_while_its_class_and_its_runs_weights_are_as_they_were() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach_both(&mut sizes, &tables, ("fall", 24), (16, 512, 60));
    let keys = JobSizes::mean_keys_of(&queued_of(&tables, "q-fall", "fall"));
    let later = FarmTime::from_millis(now().as_millis() + 3_600_000);
    let mut cache = CurveCache::default();
    // A walk at `at`: what it made and read again, after checking its answer.
    let walk = |sizes: &JobSizes, at: FarmTime, cache: &mut CurveCache| {
        cache.clear();
        let _ = crate::pass_work::take();
        let kept = sizes.ahead_of(&keys, Resource::Cpu, (0, at), cache);
        let work = crate::pass_work::take();
        let own = sizes.ahead_of(&keys, Resource::Cpu, (0, at), &mut CurveCache::default());
        assert!(kept.as_ref().is_some_and(|kept| kept.curve.is_some()));
        assert_eq!(kept, own);
        let count = |what| work.counts.get(what).copied().unwrap_or(0);
        (count("class_curve.made"), count("class_curve.weighed"))
    };
    assert_eq!(walk(&sizes, now(), &mut cache), (1, 0));
    assert_eq!(walk(&sizes, now(), &mut cache), (0, 0));
    let more = series_run(&tables, ("fall-more", "fall"), (&[16; 30], 2));
    sizes.observe(&more, bk());
    assert_eq!(walk(&sizes, now(), &mut cache), (1, 0));
    assert_eq!(walk(&sizes, later, &mut cache), (0, 1));
    cache.clear();
    assert_eq!(walk(&sizes, later, &mut cache), (1, 0));
}
