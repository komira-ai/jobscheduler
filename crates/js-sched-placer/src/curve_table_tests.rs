//! What a curve host's table says of a new job ([`HostTable`]): whether it fits the host's sum
//! within the host's cores, with what figures it is refused, from when it would fit, how full the
//! host gets with it and what a stored prediction keeps of the sum.

use js_sched::RefusalKind;
use js_sizing::{HostSum, JobCurve, JobTerm, Peak};

use super::super::super::memory_room::FOR_LIFE_MS;
use super::HostTable;

/// A host of 88 cores.
const CORES: u64 = 88_000;

/// A curve of points of 1 s.
fn curve(values: &[u64]) -> JobCurve {
    JobCurve::new(1_000, 0, values.to_vec())
}

/// The table of a host of [`CORES`] whose sum is of `terms`, `leases` and a host term of `host`.
fn table(terms: Vec<JobTerm>, leases: u64, host: i64) -> HostTable {
    HostTable::new(HostSum::new(terms, leases, host), CORES)
}

/// Asserts a new job is refused as `cpu-curve` at the first point where the sum with it is over the
/// host's cores, with that sum, the job's figure there, the cores as the limit, and the offset at
/// which the sum is largest over the point: a host of 2000 m of leases and a job of 80 000 m for
/// seconds 1 and 2 totals 82 000 m from 1 s, so a job of 0 and 10 000 m is refused with 82 000 m
/// counted, 10 000 m new, 88 000 m limit and offset 1000 ms; one of 0 and 6000 m fits (88 000 m is
/// the limit), one of 6001 m does not. Catches a limit above the cores (the slack), a refusal that
/// names a point other than the first that does not fit, and a refusal of another kind.
#[test]
fn a_new_job_is_refused_where_the_sum_with_it_passes_the_hosts_cores() {
    let host = table(vec![JobTerm::new(curve(&[0, 80_000, 80_000]))], 2_000, 0);
    assert_eq!(host.limit(), 88_000);
    let refused = host.first_over(&curve(&[0, 10_000])).unwrap();
    assert_eq!(refused.kind, RefusalKind::CpuCurve);
    assert_eq!(
        (refused.counted, refused.new, refused.limit),
        (82_000, 10_000, 88_000)
    );
    assert_eq!(refused.measured_cpu_millis, None);
    let terms = refused.terms.unwrap();
    assert_eq!((terms.offset_ms, terms.correction), (1_000, 0));
    assert!(!host.fits(&curve(&[0, 10_000])));
    assert!(host.fits(&curve(&[0, 6_000])));
    assert!(host.first_over(&curve(&[0, 6_000])).is_none());
    assert!(!host.fits(&curve(&[0, 6_001])));
}

/// Asserts a new job's figure is held to the host's cores before it is judged: a job of 100 000 m
/// on a host of 88 cores with 2000 m of leases is refused with 88 000 m new (not 100 000 m), and on
/// a host with nothing on it fits. Catches a job above the host's cores refused or reported at a
/// figure no host could take.
#[test]
fn a_new_job_above_the_hosts_cores_is_held_to_them() {
    let leased = table(Vec::new(), 2_000, 0);
    let refused = leased.first_over(&curve(&[100_000])).unwrap();
    assert_eq!((refused.counted, refused.new), (2_000, 88_000));
    assert_eq!(leased.held(&curve(&[100_000])), curve(&[88_000]));
    let empty = table(Vec::new(), 0, 0);
    assert!(empty.fits(&curve(&[100_000])));
    assert_eq!(empty.fullest(&curve(&[100_000])), 88_000);
}

/// Asserts a refusal says what the readings added to the sum where it was largest: a job reporting
/// 16 000 m against a curve of 10 000 m (correction +6000 m) on a host whose reading is 1000 m
/// below its jobs (host term -1000 m) totals 15 000 m at 0, so a job of 80 000 m is refused with
/// 15 000 m counted, offset 0 and a correction of +5000 m. Catches a correction that leaves out the
/// host's term or the jobs' own, or one that is not signed.
#[test]
fn a_refusal_names_the_correction_the_readings_made_to_the_sum() {
    let reporting = JobTerm::reported(JobCurve::held(10_000, 100_000), 16_000);
    let host = table(vec![reporting], 0, -1_000);
    assert_eq!(host.total_at(0), 15_000);
    assert_eq!(host.correction_at(0), 5_000);
    let refused = host.first_over(&curve(&[80_000])).unwrap();
    assert_eq!(
        (refused.counted, refused.new, refused.limit),
        (15_000, 80_000, 88_000)
    );
    let terms = refused.terms.unwrap();
    assert_eq!((terms.offset_ms, terms.correction), (0, 5_000));
}

/// Asserts the earliest start is the first moment the job fits, from the sum's own steps and with
/// no cap: a host holding 80 000 m for 2 s fits a job of 10 000 m from 2000 ms; a job of 1000 m on
/// a host leased 90 000 m (above its cores, for ever) fits at no start; a job of 100 000 m held to
/// the cores fits an empty host at 0; a host whose jobs hold all its cores for 300 s fits a job of
/// 1000 m from 300 000 ms, past the first 128 s. Catches a start that ignores the host's cores, a search that
/// stops at 128 s, and a job that cannot fit given a start.
#[test]
fn the_earliest_start_is_the_first_moment_the_job_fits_and_none_when_it_never_does() {
    let busy = table(vec![JobTerm::new(curve(&[80_000, 80_000]))], 0, 0);
    assert_eq!(busy.earliest(&curve(&[10_000]), 0), Some(2_000));
    let leased = table(Vec::new(), 90_000, 0);
    assert_eq!(leased.earliest(&curve(&[1_000]), 0), None);
    let empty = table(Vec::new(), 0, 0);
    assert_eq!(empty.earliest(&curve(&[100_000]), 0), Some(0));
    let long = table(vec![JobTerm::new(JobCurve::held(88_000, 300_000))], 0, 0);
    assert_eq!(long.earliest(&curve(&[1_000]), 0), Some(300_000));
}

/// Asserts a job charged for its life leaves no start where it ends: on a host whose cores a job
/// of 88 000 m holds for its life ([`FOR_LIFE_MS`]), a job of 1000 m has no start (the only point
/// it could start from is where the first ends), and beside a job of 80 000 m for its life one of
/// 8000 m starts now, one of 8001 m never, and one of 0 and 8000 m (its first point above 0 the
/// second) also now. Catches a start reported at the far end of a job charged for its life.
#[test]
fn a_start_is_none_where_it_would_come_only_when_a_job_charged_for_its_life_ends() {
    let full = table(
        vec![JobTerm::new(JobCurve::held(88_000, FOR_LIFE_MS))],
        0,
        0,
    );
    assert_eq!(full.earliest(&curve(&[1_000]), 0), None);
    let most = table(
        vec![JobTerm::new(JobCurve::held(80_000, FOR_LIFE_MS))],
        0,
        0,
    );
    assert_eq!(most.earliest(&curve(&[8_000]), 0), Some(0));
    assert_eq!(most.earliest(&curve(&[8_001]), 0), None);
    assert_eq!(most.earliest(&curve(&[0, 8_000]), 0), Some(0));
}

/// Asserts a job added to the table is a term at age 0 with no correction, held to the host's
/// cores, and moves the sum, the fullest figure and the peak: a host leased 1000 m takes a job of
/// 5000 m for 2 s (6000 m now and 1000 m from 2 s), then one of 100 000 m held to 88 000 m
/// (89 000 m for the first second), and the fullest with a job of 1000 m added is its largest
/// total in the first second plus that. Catches a term added at its age or above the cores, and a
/// peak that is not the largest total with where it is first reached.
#[test]
fn a_job_added_to_the_table_is_a_term_at_age_0_held_to_the_cores() {
    let mut host = table(Vec::new(), 1_000, 0);
    host.add(&curve(&[5_000, 5_000]));
    assert_eq!((host.now(), host.total_at(2_000)), (6_000, 1_000));
    assert_eq!(
        host.peak(),
        Peak {
            total: 6_000,
            at_ms: 0
        }
    );
    assert_eq!(host.fullest(&curve(&[1_000])), 7_000);
    host.add(&curve(&[100_000]));
    assert_eq!(host.now(), 94_000);
    assert_eq!(
        host.peak(),
        Peak {
            total: 94_000,
            at_ms: 0
        }
    );
    assert_eq!(host.total_at(1_000), 6_000);
}

/// Asserts the sum is recorded in the 65 slots a stored prediction keeps, each the largest total
/// over its 2 s (the last from 128 s on), less what the scheduler holds beyond the jobs, which the
/// prediction keeps apart: a host leased 500 m with a job of 2000 m for 5 s records 2000 m for the
/// first three slots and nothing after, and 500 m as its leases. Catches a slot that is the total
/// at its start and not the largest in it, and leases counted in the slots as well as apart.
#[test]
fn the_sum_is_recorded_in_the_slots_of_a_prediction_less_the_leases() {
    let host = table(vec![JobTerm::new(JobCurve::held(2_000, 5_000))], 500, 0);
    let mut slots = vec![2_000, 2_000, 2_000];
    slots.resize(65, 0);
    assert_eq!(host.projected(), slots);
    assert_eq!(host.leases(), 500);
}
