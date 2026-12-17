//! A run the kernel ended because its host ran short of memory (`sizes_kill`): the attempt the job
//! service retried keeps what it used, and its class is taught a held sample of its peak plus its
//! swap peak, once, when a pass frees the attempt or a start reads the job's history; with the
//! profiles kept it is scored in its class's check 3, and a kill above what it was charged keeps
//! the class's memory curve away from the memory shadow for its next 16 scored runs. The runs go
//! through the job store, so what an attempt used is read back from its stored row. The host is
//! 16 GiB.

use std::time::Duration;

use js_jobs::{
    AttemptOutcome, AttemptRecord, AttemptUsage, Booked, EndReason, JobId, JobRecord, JobSpec,
    JobState, NewJob, ResultReason,
};
use js_state::Clock as _;
use js_types::{MemorySeries, RetryPolicy};

use super::super::curve_rig::{memory_run, spec_falling_back, teach_memory};
use super::super::kill::{Kills, kills_of};
use super::super::profile::tests::capture;
use super::super::teach::Held;
use super::super::{Curves, JobSizes, KindCurves};
use super::{GIB, MIB, MODULE_COLD, booked, bounds, exited, needs, of_class, queued, ran, size};
use crate::engine::rig::{Tables, at, host};

/// The class of every job of this module.
const CLASS: &str = "link";

/// What every attempt of this module books: two cores and 4 GiB.
fn four() -> Booked {
    booked(2000, 4 * GIB)
}

/// A job of [`CLASS`] that books nothing and may run five times.
fn spec() -> JobSpec {
    JobSpec {
        retry: Some(RetryPolicy {
            max_attempts: 5,
            initial_backoff: None,
            max_backoff: None,
        }),
        ..of_class(CLASS, needs(0, 0))
    }
}

/// An attempt that failed with exit 137 for `reason`, having used `usage`.
fn ended_as(reason: ResultReason, usage: Option<AttemptUsage>) -> AttemptRecord {
    AttemptRecord {
        outcome: AttemptOutcome::Failed,
        exit_code: Some(137),
        reason: Some(reason),
        start_failure: None,
        start_failure_detail: None,
        usage,
    }
}

/// A kill for the host's memory that used `usage`.
fn killed(usage: AttemptUsage) -> AttemptRecord {
    ended_as(ResultReason::HostMemory, Some(usage))
}

/// What a run that held `peak` bytes (its exact peak, and the largest point of a whole series of
/// two seconds) and `swap` bytes of swap used.
fn used(peak: u64, swap: Option<u64>) -> AttemptUsage {
    let mib = u32::try_from(peak / MIB).unwrap();
    let series = MemorySeries::new(1, vec![mib / 4, mib], 2_000_000, false).unwrap();
    AttemptUsage {
        peak_memory_bytes: Some(peak),
        peak_swap_bytes: swap,
        memory_series: Some(series),
    }
}

/// Records the job `id` of [`spec`] in `tables` when it is new.
fn record(tables: &Tables, id: &JobId) {
    let new = NewJob {
        id: Some(id.clone()),
        spec: spec(),
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap();
}

/// Places the queued job `id` on host a booked as `at` and, when `runs`, starts it and lets ten
/// seconds pass.
fn place(tables: &Tables, id: &JobId, at: Booked, runs: bool) {
    tables.jobs.place(id, host("a"), at).unwrap();
    if runs {
        for (from, to) in [
            (JobState::Placed, JobState::Starting),
            (JobState::Starting, JobState::Running),
        ] {
            tables.jobs.transition(id, from, to).unwrap();
        }
        let now = tables.clock.now().as_duration().as_millis();
        tables.set_ms(u64::try_from(now).unwrap() + 10_000);
    }
}

/// Places the job `id` (recorded first when it is new), runs it when `runs`, retries its attempt
/// as `end` and frees its allocation: the job as stored, waiting for its next attempt.
fn retried(tables: &Tables, id: &str, end: AttemptRecord, runs: bool) -> JobRecord {
    let id = JobId::parse(id).unwrap();
    if tables.jobs.get_job(&id).unwrap().is_none() {
        record(tables, &id);
    }
    place(tables, &id, four(), runs);
    let now = tables.clock.now();
    tables.jobs.retry_txn(&id, end, now).unwrap();
    tables.jobs.free(&id, EndReason::Memory).unwrap();
    tables.jobs.get_job(&id).unwrap().unwrap()
}

/// A history under [`bounds`] taught five runs of [`CLASS`] that peaked at 1 GiB, profiled by
/// `curves`; the runs are recorded in tables of their own.
fn light(curves: Curves) -> JobSizes {
    let tables = Tables::new();
    let mut sizes = JobSizes::with_cold(MODULE_COLD).with_curves(curves);
    sizes.set_bounds(Some(bounds()));
    for n in 0..5 {
        let id = format!("light-{n}");
        let end = exited(0, GIB, Duration::from_secs(10));
        let job = ran(
            &tables,
            (&id, None),
            of_class(CLASS, needs(0, 0)),
            four(),
            end,
        );
        assert!(sizes.observe(&job, four()), "{id}");
    }
    sizes
}

/// Tables and a history in shadow under [`bounds`] taught 24 runs of [`CLASS`] whose memory
/// series rose to 2 GiB in three seconds: 16 scored, so the class has a memory curve.
fn shadowed() -> (Tables, JobSizes) {
    let tables = Tables::new();
    let mut sizes = JobSizes::with_cold(MODULE_COLD).with_curves(Curves::Shadow);
    sizes.set_bounds(Some(bounds()));
    teach_memory(&mut sizes, &tables, (CLASS, 24), &[512, 1024, 2048]);
    (tables, sizes)
}

/// Whether the memory shadow reads a memory curve for [`CLASS`] at a flat booking of 4 GiB.
fn has_curve(sizes: &JobSizes) -> bool {
    let key = JobSizes::key_of(&queued("probe", of_class(CLASS, needs(0, 0))));
    sizes.memory_curve_of(&key, 4 * GIB, at(0)).is_some()
}

/// The memory samples the history holds of [`CLASS`].
fn samples(sizes: &JobSizes) -> u64 {
    let key = JobSizes::key_of(&queued("probe", of_class(CLASS, needs(0, 0))));
    sizes
        .summaries
        .get(&key)
        .map_or(0, js_sizing::Summary::samples)
}

/// The memory the next job of [`CLASS`] books.
fn next(sizes: &JobSizes) -> u64 {
    size(sizes, &queued("next", of_class(CLASS, needs(0, 0)))).1
}

/// Asserts that a pass that frees the attempt a host's memory ended (6 GiB, 1 GiB of swap)
/// teaches its class a held sample of 7 GiB, so the next job books `1.2 x 7 GiB + 128 MiB`
/// (8960 MiB) where the class's runs of 1 GiB booked 1536 MiB, and its CPU booking stays; and
/// that once the job's next attempt is placed, a reading of it as freed teaches the kill no
/// second time. Catches a kill that teaches nothing (its class books again what its host could
/// not hold), its swap left out, and one taught twice.
#[test]
fn a_freed_attempt_its_hosts_memory_ended_books_its_class_at_least_its_peak() {
    let tables = Tables::new();
    let mut sizes = light(Curves::Off);
    let cpu = size(&sizes, &queued("next", of_class(CLASS, needs(0, 0)))).0;
    assert_eq!((next(&sizes), samples(&sizes)), (1536 * MIB, 5), "before");
    let job = retried(&tables, "big", killed(used(6 * GIB, Some(GIB))), true);
    let kept = job.attempt.history()[0].end.usage.clone();
    assert_eq!(kept, Some(used(6 * GIB, Some(GIB))), "the stored attempt");
    sizes.freed_run(job, four());
    assert_eq!((next(&sizes), samples(&sizes)), (8960 * MIB, 6), "after");
    assert_eq!(
        size(&sizes, &queued("n", of_class(CLASS, needs(0, 0)))).0,
        cpu
    );
    let id = JobId::parse("big").unwrap();
    place(&tables, &id, four(), false);
    let placed = tables.jobs.get_job(&id).unwrap().unwrap();
    assert_eq!(placed.attempt.number(), 2, "the next attempt");
    sizes.freed_run(placed, four());
    assert_eq!(samples(&sizes), 6, "taught once");
}

/// Asserts that a pass that frees an attempt its host's memory ended, whose whole memory series
/// counts its pages in swap (6 GiB at most in memory and in swap together) beside a swap peak
/// of 1 GiB, teaches its class a held sample of 6 GiB, its series' peak, so the next job books
/// 7680 MiB (`1.2 x 6 GiB + 128 MiB`, rounded up to 256 MiB), not the 8960 MiB of the 7 GiB that
/// adding its swap peak to it gives. The attempt is read back from the stored row, so the flag
/// goes through the job store. Catches a kill's swap counted twice, in its series and as its
/// swap peak.
#[test]
fn a_kill_whose_series_counts_swap_teaches_its_series_peak_alone() {
    let tables = Tables::new();
    let mut sizes = light(Curves::Off);
    let mut usage = used(6 * GIB, Some(GIB));
    usage.memory_series = usage.memory_series.map(|series| MemorySeries {
        counts_swap: true,
        ..series
    });
    let job = retried(&tables, "big", killed(usage.clone()), true);
    let kept = job.attempt.history()[0].end.usage.clone();
    assert_eq!(kept, Some(usage), "the stored attempt");
    sizes.freed_run(job, four());
    assert_eq!((next(&sizes), samples(&sizes)), (7680 * MIB, 6), "after");
}

/// Asserts that while a start's teaching is begun and not taught, a pass that frees the attempt
/// a host's memory ended (6 GiB, 1 GiB of swap) teaches the interim history the passes size from,
/// so the next job books 8960 MiB at once, and holds the run for the teaching; the history that
/// is kept is not taught it until the teaching is. Catches a kill freed during a start's teaching
/// that the interim history never learns, so its class books what its host could not hold until
/// the teaching ends.
#[test]
fn a_kill_freed_while_a_start_teaches_sizes_its_class_from_the_interim_history() {
    let tables = Tables::new();
    let mut sizes = light(Curves::Off);
    sizes.held = Some(Held {
        interim: sizes.summaries.clone(),
        ..Held::default()
    });
    let job = retried(&tables, "big", killed(used(6 * GIB, Some(GIB))), true);
    sizes.freed_run(job, four());
    assert_eq!(next(&sizes), 8960 * MIB, "sized from the interim history");
    let held = sizes.held.as_ref().unwrap();
    assert_eq!(held.runs.len(), 1, "the run is held for the teaching");
    assert_eq!(
        samples(&sizes),
        5,
        "the kept history waits for the teaching"
    );
}

/// Asserts that a start's reading of a job that ended after two attempts its host's memory ended
/// (4 GiB and 6 GiB) and a success of 1 GiB teaches its class all three, oldest first, and the
/// next job books from the larger kill (7680 MiB); and that a pass that frees that ended job
/// teaches its result alone. Catches a start that forgets the kills of the jobs it reads, and a
/// pass that teaches every kill of a job again at its end.
#[test]
fn a_start_teaches_every_kill_of_an_ended_job_and_a_pass_only_its_result() {
    let tables = Tables::new();
    retried(&tables, "twice", killed(used(4 * GIB, None)), true);
    retried(&tables, "twice", killed(used(6 * GIB, None)), true);
    let id = JobId::parse("twice").unwrap();
    place(&tables, &id, four(), true);
    let end = exited(0, GIB, Duration::from_secs(10));
    let (ended, _) = tables
        .jobs
        .end_and_free(&id, end, EndReason::Exited)
        .unwrap();
    let mut read = light(Curves::Off);
    assert!(read.observe(&ended, four()), "the result teaches");
    assert_eq!((next(&read), samples(&read)), (7680 * MIB, 8), "read");
    let mut freed = light(Curves::Off);
    freed.freed_run(ended, four());
    assert_eq!((next(&freed), samples(&freed)), (1536 * MIB, 6), "freed");
}

/// Asserts which retried attempts are no kill to teach: one that ended for another reason with
/// what it used, a kill whose host reported nothing of it, a kill of an attempt that never ran,
/// and any attempt of a job that booked the whole host; and that a kill whose series misses the
/// run's start is taught its exact peak, not the series'. Catches a retried attempt of any kind
/// taught as a kill, a kill taught without a measure, and a partial series read as whole.
#[test]
fn only_a_kill_of_an_attempt_that_ran_with_what_it_used_is_taught() {
    let tables = Tables::new();
    let other = retried(
        &tables,
        "other",
        ended_as(ResultReason::Exit, Some(used(GIB, None))),
        true,
    );
    let silent = retried(
        &tables,
        "silent",
        ended_as(ResultReason::HostMemory, None),
        true,
    );
    let never = retried(&tables, "never", killed(used(GIB, None)), false);
    for job in [&other, &silent, &never] {
        assert!(kills_of(job, four(), Kills::Every).is_empty(), "{}", job.id);
    }
    let whole = retried(&tables, "whole", killed(used(GIB, None)), true);
    assert_eq!(kills_of(&whole, four(), Kills::Every).len(), 1);
    assert!(kills_of(&whole, Booked::WholeHost, Kills::Every).is_empty());
    let mut partial = used(2 * GIB, None);
    partial.memory_series = Some(MemorySeries::new(1, vec![8192], 1_000_000, true).unwrap());
    let job = retried(&tables, "partial", killed(partial), true);
    let kills = kills_of(&job, four(), Kills::Freed);
    let read: Vec<_> = kills
        .iter()
        .map(|kill| (kill.run.peak_memory_bytes, kill.held()))
        .collect();
    assert_eq!(
        read,
        vec![(Some(2 * GIB), Some(8 * GIB))],
        "exact peak taught, series held"
    );
}

/// Asserts check 3 in shadow: a class with a memory curve keeps it after a kill that held no
/// more than its 4 GiB booking, and after one with neither a series nor a peak to score it by;
/// loses it at a kill that held more, and gets it back only after 16 more scored runs; and that
/// each kill scored while serving is logged with what it held, its charge and the misses.
/// Catches a kill above its charge that leaves the class on its curve, one at its charge counted
/// as a miss, a miss forgotten early, and a kill scored with nothing to score it by.
#[test]
fn a_kill_above_what_its_class_charged_it_keeps_the_class_flat_for_sixteen_runs() {
    let (lines, _guard) = capture();
    let (tables, mut sizes) = shadowed();
    assert!(has_curve(&sizes), "a curve");
    let at_charge = retried(&tables, "at-charge", killed(used(4 * GIB, None)), true);
    sizes.freed_run(at_charge, four());
    assert!(has_curve(&sizes), "a kill at its charge");
    let nothing = AttemptUsage {
        peak_swap_bytes: Some(GIB),
        ..AttemptUsage::default()
    };
    let unscored = retried(&tables, "unscored", killed(nothing), true);
    sizes.freed_run(unscored, four());
    assert!(has_curve(&sizes), "a kill with nothing to score");
    let above = retried(&tables, "above", killed(used(5 * GIB, None)), true);
    sizes.freed_run(above, four());
    let key = JobSizes::key_of(&queued("probe", of_class(CLASS, needs(0, 0))));
    assert_eq!(
        sizes.memory_basis(&key, 4 * GIB, at(0)),
        js_types::MemoryBasis::HeldOut,
        "the prediction says why the class has no curve"
    );
    for n in 0..16 {
        assert!(!has_curve(&sizes), "{n} runs after the kill");
        let job = memory_run(
            &tables,
            (&format!("after-{n:02}"), CLASS),
            &[512, 1024, 2048],
        );
        assert!(sizes.observe(&job, four()));
    }
    assert!(has_curve(&sizes), "16 runs after the kill");
    let logged: Vec<String> = lines
        .taken()
        .into_iter()
        .filter(|line| line.contains("a run its host's memory ended was scored"))
        .collect();
    let gib = |n: u64| format!("held_bytes={} charge_bytes={}", n * GIB, 4 * GIB);
    let expected = [
        (gib(4), "missed=false misses=0"),
        (gib(5), "missed=true misses=1"),
    ];
    assert_eq!(logged.len(), expected.len(), "{logged:?}");
    for (line, (held, missed)) in logged.iter().zip(expected) {
        assert!(line.contains(&held) & line.contains(missed), "{line}");
        assert!(line.contains("class=link"), "{line}");
    }
}

/// Asserts that a kill that held 1 MiB more than its 4 GiB booking is a miss whether its series
/// or its exact peak alone shows it. Catches a check that reads only one of the two: the series
/// misses a spike shorter than its second, and the exact peak is all a host without
/// `--memory-series` reports.
#[test]
fn a_kill_a_mebibyte_over_its_charge_by_its_series_or_its_peak_is_a_miss() {
    let exact_only = AttemptUsage {
        peak_memory_bytes: Some(4 * GIB + MIB),
        ..AttemptUsage::default()
    };
    let mut series_only = used(4 * GIB + MIB, None);
    series_only.peak_memory_bytes = None;
    for (case, usage) in [("its series", series_only), ("its exact peak", exact_only)] {
        let (tables, mut sizes) = shadowed();
        let job = retried(&tables, "over", killed(usage), true);
        sizes.freed_run(job, four());
        assert!(!has_curve(&sizes), "{case}");
    }
}

/// Asserts that a job whose result says its host's memory ended it (its last attempt) teaches its
/// class a held sample of its peak and is scored in check 3 by its result's series, as a retried
/// kill is. Catches the result of a job a host's memory ended for the last time taught as a plain
/// failure, which teaches nothing.
#[test]
fn a_result_its_hosts_memory_ended_teaches_as_a_retried_kill_does() {
    let (tables, mut sizes) = shadowed();
    let mut job = memory_run(&tables, ("last", CLASS), &[1024, 6144]);
    let result = job.result.as_mut().unwrap();
    (result.reason, result.exit_code) = (ResultReason::HostMemory, Some(137));
    assert!(sizes.observe(&job, four()), "a held sample");
    assert_eq!(next(&sizes), 7680 * MIB);
    assert!(!has_curve(&sizes), "a miss in check 3");
}

/// Asserts that a run of a thin class its host's memory ended above its charge is scored in its
/// kind's check 3 as well as its class's while kinds are taught: the kind (the class [`CLASS`],
/// which has a memory curve) loses its curve, and keeps it when the kind mode is off. Catches a
/// kill taught to the class alone, which would leave its kind on a curve its own targets
/// outgrew.
#[test]
fn a_kill_above_its_charge_is_scored_in_its_kinds_check_3_too() {
    for (kinds, kept) in [(KindCurves::Shadow, false), (KindCurves::Off, true)] {
        let (tables, sizes) = shadowed();
        let mut sizes = sizes.with_kind_curves(kinds);
        let end = exited(0, 6 * GIB, Duration::from_secs(10));
        let spec = spec_falling_back("thin", CLASS);
        let mut job = ran(&tables, ("thin-last", None), spec, four(), end);
        let result = job.result.as_mut().unwrap();
        (result.reason, result.exit_code) = (ResultReason::HostMemory, Some(137));
        assert!(sizes.observe(&job, four()), "{kinds:?}");
        assert_eq!(has_curve(&sizes), kept, "{kinds:?}");
    }
}
