//! How a fill compares, and from when a job's memory curve fits a host's memory sum
//! ([`HostCharge`]), on sums the tests write out term by term.

use js_jobs::JobId;
use js_sizing::{HostSum, JobCurve, JobTerm};

use super::super::super::memory_room::{FOR_LIFE_MS, HostCharge};
use super::Fill;

const GIB: u64 = 1 << 30;

/// The host sum of 100 GiB of room that holds `terms`, one job each, `leases` for the leases and
/// `host` as the readings' correction.
fn sum_of(terms: Vec<JobCurve>, leases: u64, host: i64) -> HostCharge {
    let jobs = (0..terms.len())
        .map(|at| JobId::parse(&format!("job-{at}")).unwrap())
        .collect();
    let terms = terms.into_iter().map(JobTerm::new).collect();
    HostCharge::new(HostSum::new(terms, leases, host), jobs, 100 * GIB)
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
/// then, 0, so the host is fullest, at 60 GiB, while the job is still using nothing; and a host with no job at all reads its leases and the readings' correction. Catches a fill of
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
    assert_eq!(host(60, 20).earliest(&job(40, 60)), Some(0));
    assert_eq!(host(70, 20).earliest(&job(40, 60)), Some(20_000));
    assert_eq!(host(70, 128).earliest(&job(40, 60)), Some(128_000));
    let for_life = sum_of(vec![JobCurve::held(70 * GIB, FOR_LIFE_MS)], 0, 0);
    assert_eq!(for_life.earliest(&job(40, 60)), None);
    assert_eq!(host(0, 0).earliest(&job(101, 60)), None);
    let middle = held_at(&[(5, 10)]);
    assert_eq!(middle.earliest(&job(40, 2)), Some(0));
    assert_eq!(middle.earliest(&job(40, 60)), Some(10_000));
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
    assert_eq!(held.earliest(&job(40, 2)), Some(60_000));
    assert_eq!(held.earliest(&job(40, 200)), Some(192_000));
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
    assert_eq!(for_life.earliest(&late), None);
    assert_eq!(host(70, 20).earliest(&late), Some(10_000));
    assert_eq!(host(70, 20).earliest(&JobCurve::default()), Some(0));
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
