//! How a fill compares, and from when a job's memory curve fits a host's memory sum
//! ([`HostCharge`]), on sums the tests write out term by term.

use js_jobs::JobId;
use js_sizing::{HostSum, JobCurve, JobTerm};

use super::super::super::jobs_walker::{Walker, walker};
use super::super::super::memory_room::{FOR_LIFE_MS, HostCharge};
use super::super::tests::{NOW_MS, engine_in, mode};
use super::super::{CpuStart, HostTable, Shaped};
use super::{Engine, Fill};
use crate::curves::CurveSettings;
use crate::engine::rig::{Tables, at, host as named};
use crate::map;
use crate::sizes::Curves;
use crate::sizes::curve_rig::queued_of;

const GIB: u64 = 1 << 30;

/// The host sum of 100 GiB of room that holds `terms`, one job each, `leases` for the leases and
/// `host` as the readings' correction.
fn sum_of(terms: Vec<JobCurve>, leases: u64, host: i64) -> HostCharge {
    let jobs = (0..terms.len())
        .map(|at| JobId::parse(&format!("job-{at}")).unwrap())
        .collect();
    let terms = terms.into_iter().map(JobTerm::new).collect();
    HostCharge::new(HostSum::new(terms, leases, host), jobs, 100 * GIB, 0)
}

/// A host of 100 GiB whose running jobs hold `held` GiB for the first `secs` seconds ahead and
/// nothing after, with nothing else in use.
fn host(held: u64, secs: u64) -> HostCharge {
    sum_of(vec![JobCurve::held(held * GIB, secs * 1_000)], 0, 0)
}

/// A job that holds `gib` for `secs` seconds.
fn job(gib: u64, secs: u64) -> JobCurve {
    JobCurve::held(gib * GIB, secs * 1_000)
}

/// Asserts that a fill compares as the fraction it is: a third below a half, two quarters equal to
/// one half, and a limit of 0 read as 1, so nothing of nothing is empty and 5 of nothing is fuller
/// than 4 of 1. Catches a fill compared by what it uses alone, or by its limit alone, and one that
/// divides by a limit of 0.
#[test]
fn a_fill_compares_as_the_share_of_its_limit_it_takes() {
    assert!(Fill::new(1, 3) < Fill::new(1, 2));
    assert_eq!(Fill::new(2, 4), Fill::new(1, 2));
    assert!(Fill::new(3, 4) > Fill::new(2, 3));
    assert_eq!(Fill::new(0, 0), Fill::new(0, 5));
    assert!(Fill::new(5, 0) > Fill::new(4, 1));
    assert_eq!(
        Fill::new(1, 2).partial_cmp(&Fill::new(1, 2)),
        Some(std::cmp::Ordering::Equal)
    );
}

/// Asserts that a host's memory fill is the fullest its sum gets over the job's curve with the job
/// added, of its schedulable memory: 60 GiB held for 10 s and a job of 30 GiB fill the host to 90
/// of its 100 GiB, the same as a host holding 90 GiB with nothing added; a job of 50 GiB over a
/// host holding 60 fills it past its limit (110 of 100); a job that starts after the host's term
/// has ended (a curve of 10 s of nothing and then 30 GiB) adds its 30 GiB to what the host holds
/// then, 0, so the host is fullest, at 60 GiB, while the job is still using nothing; and a host with
/// no job at all reads its leases and the readings' correction. Catches a fill of
/// the host's sum alone, of the job's alone, or of the host's sum at its emptiest offset.
#[test]
fn a_hosts_memory_fill_is_its_fullest_offset_with_the_job_added() {
    let busy = host(60, 10);
    assert_eq!(busy.fullest(&job(30, 30)), 90 * GIB);
    assert_eq!(host(90, 10).fullest(&JobCurve::default()), 90 * GIB);
    assert_eq!(busy.fullest(&job(50, 5)), 110 * GIB);
    let late = JobCurve::new(10_000, 0, vec![0, 30 * GIB]);
    assert_eq!(busy.fullest(&late), 60 * GIB);
    let bare = sum_of(Vec::new(), GIB, i64::try_from(2 * GIB).unwrap());
    assert_eq!(bare.fullest(&JobCurve::default()), 3 * GIB);
    assert_eq!(
        Fill::new(bare.fullest(&JobCurve::default()), bare.limit()),
        Fill::new(3 * GIB, 100 * GIB)
    );
}

/// A host of 100 GiB whose running jobs hold 70 GiB for the seconds from `from` to `to` of each
/// of `spans`, a term each, and nothing else.
fn held_at(spans: &[(u64, u64)]) -> HostCharge {
    let terms = spans.iter().map(|&(from, to)| {
        let mut points = vec![0; usize::try_from(to).unwrap()];
        points[usize::try_from(from).unwrap()..].fill(70 * GIB);
        JobCurve::new(1_000, 0, points)
    });
    sum_of(terms.collect(), 0, 0)
}

/// Asserts the first start from which a job's memory curve fits a host's sum: at once when it fits
/// now (60 GiB held, a job of 40); from 20 s when 70 GiB are held for the next 20 s (the boundary:
/// 70 + 40 is over the 100 GiB, 0 + 40 is not), and from 128 s when they are held for 128; from no
/// start when the 70 GiB are held for the life of a job that named its memory, nor when the job
/// alone is above the host. A job's curve is shifted to its start: beside 70 GiB held from 5 s to
/// 10 s only, a job of 40 GiB for 2 s fits at once, and one of 40 GiB for 60 s only from 10 s.
/// Catches a start read from the host's sum now alone, one that does not shift the job's curve,
/// and one that tells a start where a job charged for its life ends.
#[test]
fn a_jobs_memory_start_is_the_first_offset_from_which_it_fits_at_every_point() {
    assert_eq!(host(60, 20).earliest(&job(40, 60), 0), Some(0));
    assert_eq!(host(70, 20).earliest(&job(40, 60), 0), Some(20_000));
    assert_eq!(host(70, 128).earliest(&job(40, 60), 0), Some(128_000));
    let for_life = sum_of(vec![JobCurve::held(70 * GIB, FOR_LIFE_MS)], 0, 0);
    assert_eq!(for_life.earliest(&job(40, 60), 0), None);
    assert_eq!(host(0, 0).earliest(&job(101, 60), 0), None);
    let middle = held_at(&[(5, 10)]);
    assert_eq!(middle.earliest(&job(40, 2), 0), Some(0));
    assert_eq!(middle.earliest(&job(40, 60), 0), Some(10_000));
}

/// Asserts that a start shifts a job's curve over the host's later terms by its age: beside 70 GiB
/// held for the first 60 s and again from 128 s to 192 s, a job of 40 GiB for 2 s fits from 60 s,
/// where the first has ended and its 2 s end before 128 s, while one of 200 s fits only from 192 s,
/// when the second has ended too. Catches a shift that reads the host's sum at the job's own offset
/// rather than at its shifted one, and one that lets a job's later points pass a term the host
/// holds.
#[test]
fn a_jobs_memory_start_reads_the_hosts_later_terms_at_the_jobs_shifted_age() {
    let held = held_at(&[(0, 60), (128, 192)]);
    assert_eq!(held.earliest(&job(40, 2), 0), Some(60_000));
    assert_eq!(held.earliest(&job(40, 200), 0), Some(192_000));
}

/// Asserts a job whose first points are 0 is not told a start by a job charged for its life: beside
/// 70 GiB held for life, a job of 40 GiB whose first 10 s are 0 fits from no start, where the end of
/// the held job less the job's own 10 s would be a start, and beside 70 GiB held for 20 s it fits
/// from 10 s, the start at which its first point above 0 comes where they have ended. Catches a
/// start that is only where a job charged for its life ends, reached by the leading points of 0.
#[test]
fn a_job_with_leading_zero_points_is_told_no_start_where_a_job_for_life_ends() {
    let late = JobCurve::new(10_000, 0, vec![0, 40 * GIB]);
    let for_life = sum_of(vec![JobCurve::held(70 * GIB, FOR_LIFE_MS)], 0, 0);
    assert_eq!(for_life.earliest(&late, 0), None);
    assert_eq!(host(70, 20).earliest(&late, 0), Some(10_000));
    assert_eq!(host(70, 20).earliest(&JobCurve::default(), 0), Some(0));
}

/// Asserts what a job's term is at an offset is told for the jobs of the sum alone: the term of the
/// job named is its curve there, and a job that is no term of the sum has none, so it is not told
/// as a term of 0. Catches an absent job read as the first term's, or as holding nothing.
#[test]
fn a_job_that_is_no_term_of_the_sum_has_no_term_at_any_offset() {
    let held = host(60, 20);
    let named = JobId::parse("job-0").unwrap();
    assert_eq!(held.job_at(&named, 0), Some(60 * GIB));
    assert_eq!(held.job_at(&named, 20_000), Some(0));
    assert_eq!(held.job_at(&JobId::parse("absent").unwrap(), 0), None);
}

/// A curve of `values` per second.
fn per_second(values: &[u64]) -> JobCurve {
    JobCurve::new(1_000, 0, values.to_vec())
}

/// A host of 10 000 m of cores whose running jobs use 8000 m for the first 4 s, nothing for 2 s and
/// 8000 m again for 6 s, with `leases` held beyond them.
fn cores_with(leases: u64) -> HostTable {
    HostTable::new(cores_sum(leases), 10_000)
}

/// The sum of [`cores_with`]: 8000 m for the first 4 s, nothing for 2 s and 8000 m for 6 s.
fn cores_sum(leases: u64) -> HostSum {
    let busy = [
        8_000, 8_000, 8_000, 8_000, 0, 0, 8_000, 8_000, 8_000, 8_000, 8_000, 8_000,
    ];
    HostSum::new(vec![JobTerm::new(per_second(&busy))], leases, 0)
}

/// The engine of the tests, in mode `on`, whose host `a` has [`cores_with`] its CPU sum and 70 GiB
/// held for 5 s in its memory sum (100 GiB to book) judged by the walk, host `b` the same CPU sum
/// and a memory the room judges, and host `c` neither, with a waiting job that asks 4000 m for 2 s
/// and `gib` GiB for 2 s.
fn two_sums(gib: u64) -> (Engine, Walker) {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a", "b", "c"]);
    engine.book.tables.insert(named("a"), cores_with(0));
    engine.book.tables.insert(named("b"), cores_with(0));
    engine.remaining.charges.insert(named("a"), host(70, 5));
    engine.remaining.judged.insert(map::worker(&named("a")));
    let tables = Tables::new();
    let record = queued_of(&tables, "new-job", "any");
    let waiting = walker(&record, at(NOW_MS)).unwrap();
    let curve = Some(Shaped {
        curve: JobCurve::held(4_000, 2_000),
    });
    let waiting = Walker {
        curve,
        memory: job(gib, 2),
        ..waiting
    };
    (engine, waiting)
}

/// Asserts a job's start on a host is the first moment both its curves fit, not the later of the
/// two sums' earliest starts: host `a`'s cores are used 8000 m of 10 000 for 4 s, free for 2 s and
/// used again for 6 s, and its memory holds 70 of 100 GiB for 5 s. A job asking 4000 m and 40 GiB for
/// 2 s fits the cores from 4 s (the free 2 s) and the memory from 5 s, but at 5 s its CPU meets
/// the 8000 m at 6 s, so it is told 12 s: the cores' own earliest start from 5 s is 12 s, and the
/// memory's from 0 is 5 s and from 12 s is 12 s. The start is the first moment the fit test of
/// both sums accepts the job: at 12 s both accept it, and at no millisecond before it do both.
/// Catches a start taken as the later of the two earliest starts (5 s), where the CPU is over its
/// cores.
#[test]
fn a_start_is_the_first_moment_both_curves_fit_not_the_later_of_their_earliest_starts() {
    let (engine, waiting) = two_sums(40);
    let a = named("a");
    assert_eq!(engine.cpu_start(&waiting, &a, 0), CpuStart::At(4_000));
    assert_eq!(engine.memory_start(&a, &waiting, 0), Some(5_000));
    assert_eq!(engine.cpu_start(&waiting, &a, 5_000), CpuStart::At(12_000));
    assert_eq!(engine.memory_start(&a, &waiting, 12_000), Some(12_000));
    assert_eq!(engine.start_on(&waiting, &a), (true, Some(12_000)));
    let cores = cores_sum(0);
    let memory = HostSum::new(vec![JobTerm::new(job(70, 5))], 0, 0);
    let cpu_fits = |at: u64| {
        let cpu = &waiting.curve.as_ref().unwrap().curve;
        cores.fit(cpu, at, 10_000).is_ok()
    };
    let memory_fits = |at: u64| memory.fit(&waiting.memory, at, 100 * GIB).is_ok();
    assert!(cpu_fits(12_000) && memory_fits(12_000));
    assert!(memory_fits(5_000) && !cpu_fits(5_000));
    assert!((0..12_000).all(|at| !(cpu_fits(at) && memory_fits(at))));
}

/// Asserts what a start is on the other hosts: the first moment the CPU fits (4 s) on a curve host
/// whose memory the room judges, where the memory start is the offset itself; none on a host with
/// no CPU sum in the walk, which the walk cannot tell ahead (it is not curved); none on a host whose
/// cores never leave room for the job (10 000 m leased beyond its jobs); and none on a host whose
/// memory sum never has room (a job of 101 GiB beside a host of 100). Catches a host that books no CPU by curve
/// told a start, a job that fits no sum told one, and a host whose memory the room judges held to a
/// memory sum.
#[test]
fn a_start_is_told_on_curve_hosts_only_and_only_where_both_sums_ever_have_room() {
    let (mut engine, waiting) = two_sums(40);
    assert_eq!(engine.start_on(&waiting, &named("b")), (true, Some(4_000)));
    assert_eq!(engine.start_on(&waiting, &named("c")), (false, None));
    engine.book.tables.insert(named("a"), cores_with(10_000));
    assert_eq!(engine.start_on(&waiting, &named("a")), (true, None));
    let (engine, waiting) = two_sums(101);
    assert_eq!(engine.start_on(&waiting, &named("a")), (true, None));
    assert_eq!(engine.start_on(&waiting, &named("b")), (true, Some(4_000)));
}

/// Asserts the earliest start of a sum from an offset: the memory of host `a` fits a job of 40
/// GiB for 60 s from 20 s and from no earlier, so from 0 it is 20 s, from 25 s it is 25 s (the
/// offset itself), and a job charged for a life, where the host holds a job for its life, has none from
/// any offset. The CPU table of the host does the same: from 0 the job fits from 4 s, from 4 s at
/// 4 s, and from 4.001 s only from 12 s (its 2 s no longer fit the 2 s the cores are free). Catches
/// a search from an offset that begins at 0, and one that returns a start before the offset.
#[test]
fn the_earliest_start_from_an_offset_is_the_first_fit_at_or_after_it() {
    assert_eq!(host(70, 20).earliest(&job(40, 60), 0), Some(20_000));
    assert_eq!(host(70, 20).earliest(&job(40, 60), 25_000), Some(25_000));
    assert_eq!(host(70, 20).earliest(&job(40, 60), 19_999), Some(20_000));
    let for_life = sum_of(vec![JobCurve::held(70 * GIB, FOR_LIFE_MS)], 0, 0);
    assert_eq!(for_life.earliest(&job(40, 60), 25_000), None);
    let cores = cores_with(0);
    let new = JobCurve::held(4_000, 2_000);
    assert_eq!(cores.earliest(&new, 0), Some(4_000));
    assert_eq!(cores.earliest(&new, 4_000), Some(4_000));
    assert_eq!(cores.earliest(&new, 4_001), Some(12_000));
    assert_eq!(cores.earliest(&new, 5_000), Some(12_000));
}
