//! The lower bound of a job's own class in its memory term ([`JobSizes::at_least_bound`]): the most
//! a recent run of the class held before it was cancelled or lost raises a term whose largest
//! figure is below it to that figure, flat, and leaves every other term as it is.

use js_jobs::JobRecord;
use js_types::sched::FarmTime;
use js_types::sched::Resources as Capacity;

use super::super::tests::{bk, sizes_with};
use super::{Ahead, CurveCache, Resource};
use crate::curves::TermSource;
use crate::engine::rig::Tables;
use crate::sizes::curve_rig::{
    cancelled_of, failed_of, memory_run_of, peak_run, queued_spec, spec_of_action,
};
use crate::sizes::tests::{GIB, MIB, needs, of_class};
use crate::sizes::{Curves, JobSizes, bounds_of};

/// The farm time every term is read at.
fn now() -> FarmTime {
    FarmTime::from_millis(5_000_000)
}

/// A history in mode `curves` over one host of 88 cores and 256 GiB.
fn sizes_in(curves: Curves) -> JobSizes {
    let mut sizes = sizes_with(curves);
    sizes.set_bounds(bounds_of([Capacity::new(88_000, 256 * GIB)]));
    sizes
}

/// The `size-class` label of the target's coverage compiles: their target, kind and `cov`.
const COV: &str = "run-sql-tests.mojo-compile.cov.build";

/// The `size-fallback` label of every compile: its kind.
const KIND: &str = "mojo-compile.build.kind";

/// The history key of the target's coverage compile of `test`.
fn action(test: &str) -> String {
    format!("komira//src/sql_shell:run_sql_tests mojo_compile cov/tests/{test}/{test}")
}

/// A queued compile of `test`, recorded in `tables` as `id`.
fn compile(tables: &Tables, id: &str, test: &str) -> JobRecord {
    queued_spec(tables, id, spec_of_action(&action(test), (COV, KIND)))
}

/// What the classes of `job` say of its `resource` at `age_ms`, with a cache of its own.
fn read(sizes: &JobSizes, job: &JobRecord, (resource, age_ms): (Resource, u64)) -> Ahead {
    let keys = JobSizes::mean_keys_of(job);
    let mut cache = CurveCache::default();
    let answer = sizes.ahead_of(&keys, resource, (age_ms, now()), &mut cache);
    answer.expect("bounds are known")
}

/// Teaches `sizes` `runs` runs of the coverage compile of `test` that each held `mib` for `secs`
/// seconds, four seconds a point.
fn teach_held(
    sizes: &mut JobSizes,
    tables: &Tables,
    (test, runs): (&str, usize),
    (mib, secs): (u32, u64),
) {
    let points = vec![mib; usize::try_from(secs / 4).unwrap()];
    for at in 0..runs {
        let spec = spec_of_action(&action(test), (COV, KIND));
        let job = memory_run_of(tables, (&format!("{test}-{at}"), spec), (4, &points));
        assert!(sizes.observe(&job, bk()), "{}", job.id);
    }
}

/// Teaches `sizes` a run of the coverage compile of `test` that its client cancelled after 400 s,
/// having held `peak` and swapped `swap`.
fn teach_cancel(
    sizes: &mut JobSizes,
    tables: &Tables,
    (id, test): (&str, &str),
    (peak, swap): (u64, Option<u64>),
) {
    let spec = spec_of_action(&action(test), (COV, KIND));
    let job = cancelled_of(tables, (id, spec), (peak, swap, 400));
    assert!(!sizes.observe(&job, bk()), "a cancel is no sample");
}

/// Asserts a coverage compile whose own class ended one run, cancelled at 23,437 MiB, and kept no
/// other, is charged that peak flat for its life (no curve: [`TermSource::Flat`]), where the same
/// compile with no such run is charged its target's other coverage compiles' curve of 7,168 MiB
/// for 300 s. Its CPU term does not change: a cancelled run teaches no CPU. Catches the cancelled
/// run dropped as if the class had never run (the kin's curve, 16 GiB short of what the run held
/// at once), a margin on the bound, and a cancel taught to the class's CPU.
#[test]
fn a_class_whose_only_run_was_cancelled_is_charged_its_peak_not_its_kin_s_curve() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach_held(&mut sizes, &tables, ("sibling", 4), (7_168, 300));
    let job = compile(&tables, "q", "multifile");
    let before = read(&sizes, &job, (Resource::Memory, 0));
    assert_eq!(before.source, TermSource::Target);
    let kin = before.curve.unwrap();
    assert_eq!(kin.values().iter().max(), Some(&(7_168 * MIB)));
    let cpu = read(&sizes, &job, (Resource::Cpu, 0));
    teach_cancel(
        &mut sizes,
        &tables,
        ("cancel", "multifile"),
        (23_437 * MIB, None),
    );
    for age_ms in [0, 200_000, 3 * 3_600_000] {
        let after = read(&sizes, &job, (Resource::Memory, age_ms));
        assert_eq!(after.curve, None, "{age_ms} ms");
        assert_eq!(after.flat, 23_437 * MIB, "{age_ms} ms");
        assert_eq!(after.source, TermSource::Flat, "{age_ms} ms");
    }
    assert_eq!(read(&sizes, &job, (Resource::Cpu, 0)), cpu);
}

/// Asserts a class whose only runs were cancelled ends the memory chain as a class the profiles
/// dropped does: a coverage compile whose own class ended one run, cancelled at 20 GiB, is charged
/// that bound flat for its life, and not its target's other compiles' curve of 30,720 MiB for
/// 300 s, which it was charged before the cancel. Catches a class whose runs measured its memory
/// read by another class's curve because none of its runs gave a sample.
#[test]
fn a_class_whose_only_runs_were_cancelled_ends_the_chain_at_its_bound() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach_held(&mut sizes, &tables, ("sibling", 4), (30_720, 300));
    let job = compile(&tables, "q", "multifile");
    let before = read(&sizes, &job, (Resource::Memory, 0));
    assert_eq!(before.source, TermSource::Target);
    teach_cancel(
        &mut sizes,
        &tables,
        ("cancel", "multifile"),
        (20 * GIB, None),
    );
    for age_ms in [0, 200_000, 3 * 3_600_000] {
        let after = read(&sizes, &job, (Resource::Memory, age_ms));
        assert_eq!(after.curve, None, "{age_ms} ms");
        assert_eq!(after.flat, 20 * GIB, "{age_ms} ms");
        assert_eq!(after.source, TermSource::Flat, "{age_ms} ms");
    }
}

/// Asserts a class whose own curve reaches its bound keeps its curve and flat figure exactly: two
/// runs of 10,240 MiB for 100 s and a cancel at 8 GiB read as the two runs alone, at age 0 and at
/// 50 s. Catches the bound charged flat whatever the class's own runs held (a term of 8 GiB for
/// life in place of a 100 s curve), and the bound raising points below it inside a curve above it.
#[test]
fn a_class_whose_curve_reaches_its_bound_keeps_its_curve() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach_held(&mut sizes, &tables, ("joins", 2), (10_240, 100));
    let job = compile(&tables, "q", "joins");
    let before: Vec<Ahead> = [0, 50_000]
        .map(|age| read(&sizes, &job, (Resource::Memory, age)))
        .into();
    assert_eq!(before[0].source, TermSource::Class);
    teach_cancel(&mut sizes, &tables, ("cancel", "joins"), (8 * GIB, None));
    let after: Vec<Ahead> = [0, 50_000]
        .map(|age| read(&sizes, &job, (Resource::Memory, age)))
        .into();
    assert_eq!(after, before);
}

/// Asserts a class whose own curve stays below its bound is charged the bound flat: two runs of
/// 4,096 MiB for 100 s and a cancel at 12 GiB read as 12 GiB with no curve, for a new job and for
/// one that has outlived both runs, whose flat figure would be their 4 GiB mean. Catches the curve
/// kept below what a cancelled run held, and the bound left out of the flat figure past the runs.
#[test]
fn a_class_whose_curve_stays_below_its_bound_is_charged_the_bound_flat() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach_held(&mut sizes, &tables, ("iceberg", 2), (4_096, 100));
    teach_cancel(&mut sizes, &tables, ("cancel", "iceberg"), (12 * GIB, None));
    let job = compile(&tables, "q", "iceberg");
    for age_ms in [0, 200_000] {
        let after = read(&sizes, &job, (Resource::Memory, age_ms));
        assert_eq!((after.curve, after.flat), (None, 12 * GIB), "{age_ms} ms");
        assert_eq!(after.source, TermSource::Flat);
    }
}

/// Asserts a flat figure (a class with peaks and no series, so no curve) is raised to a bound above
/// it and kept above a bound below it: peaks of 2 GiB with a cancel at 9 GiB read 9 GiB; peaks of
/// 6 GiB with a cancel at 4 GiB read their 6 GiB mean. Catches the bound in place of a larger
/// figure (charging less than the class's runs used) and the bound left out of the flat figure.
#[test]
fn a_flat_figure_is_raised_to_a_bound_above_it_and_kept_above_one_below_it() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    for (class, peak, cancel) in [("light", 2 * GIB, 9 * GIB), ("heavy", 6 * GIB, 4 * GIB)] {
        for at in 0..2 {
            let job = peak_run(&tables, (&format!("{class}-{at}"), class), peak);
            assert!(sizes.observe(&job, bk()));
        }
        let spec = of_class(class, needs(0, 0));
        let job = cancelled_of(&tables, (&format!("{class}-x"), spec), (cancel, None, 400));
        assert!(!sizes.observe(&job, bk()));
    }
    let job = |id: &str, class: &str| queued_spec(&tables, id, of_class(class, needs(0, 0)));
    let light = read(&sizes, &job("q-light", "light"), (Resource::Memory, 0));
    assert_eq!((light.curve, light.flat), (None, 9 * GIB));
    let heavy = read(&sizes, &job("q-heavy", "heavy"), (Resource::Memory, 0));
    assert_eq!((heavy.curve, heavy.flat), (None, 6 * GIB));
}

/// Asserts the bound is the cancelled run's peak plus its swap peak: a cancel that held 20 GiB and
/// swapped 3 GiB charges 23 GiB. Catches the swap left out, which a run whose memory was pushed out
/// held too.
#[test]
fn the_bound_adds_the_cancelled_run_s_swap_peak() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach_cancel(
        &mut sizes,
        &tables,
        ("cancel", "spill"),
        (20 * GIB, Some(3 * GIB)),
    );
    let after = read(
        &sizes,
        &compile(&tables, "q", "spill"),
        (Resource::Memory, 0),
    );
    assert_eq!((after.curve, after.flat), (None, 23 * GIB));
}

/// Asserts a cancel that measured no memory (a peak of 0) and a failed run whatever it held give
/// no bound: the compile is charged as a compile of a class that never ran. Catches a cancel with
/// no measurement read as a bound of 0 or more, and failed runs taken as bounds.
#[test]
fn a_cancel_that_measured_nothing_or_a_failed_run_raises_nothing() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach_held(&mut sizes, &tables, ("sibling", 4), (7_168, 300));
    let never = read(
        &sizes,
        &compile(&tables, "q-never", "never"),
        (Resource::Memory, 0),
    );
    teach_cancel(&mut sizes, &tables, ("cancel", "empty"), (0, Some(GIB)));
    let spec = spec_of_action(&action("broken"), (COV, KIND));
    assert!(!sizes.observe(&failed_of(&tables, "failed", spec), bk()));
    for test in ["empty", "broken"] {
        let job = compile(&tables, &format!("q-{test}"), test);
        assert_eq!(read(&sizes, &job, (Resource::Memory, 0)), never, "{test}");
    }
}

/// Asserts a job is raised by its own class's bound alone: a cancel of one compile at 30 GiB,
/// which its target class and target kind class are taught too, leaves another compile of the
/// target, read by its target's curve, as it was. Catches a bound read from a stand-in class, which
/// would charge every new action of a target what one of its actions held.
#[test]
fn a_bound_raises_its_own_class_alone() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach_held(&mut sizes, &tables, ("sibling", 4), (7_168, 300));
    let other = compile(&tables, "q", "q6");
    let before = read(&sizes, &other, (Resource::Memory, 0));
    teach_cancel(&mut sizes, &tables, ("cancel", "s3"), (30 * GIB, None));
    assert_eq!(read(&sizes, &other, (Resource::Memory, 0)), before);
}

/// Asserts a bound is held at the most memory a host has, as the class's own figure is: a cancel
/// at 200 GiB on a farm of 256 GiB hosts charges 200 GiB, and 64 GiB once the largest host has
/// 64 GiB. Catches a bound charged above every host, which no host could ever take.
#[test]
fn a_bound_is_held_at_the_most_memory_a_host_has() {
    let tables = Tables::new();
    let mut sizes = sizes_in(Curves::On);
    teach_cancel(&mut sizes, &tables, ("cancel", "huge"), (200 * GIB, None));
    let job = compile(&tables, "q", "huge");
    assert_eq!(read(&sizes, &job, (Resource::Memory, 0)).flat, 200 * GIB);
    sizes.set_bounds(bounds_of([Capacity::new(88_000, 64 * GIB)]));
    assert_eq!(read(&sizes, &job, (Resource::Memory, 0)).flat, 64 * GIB);
}
