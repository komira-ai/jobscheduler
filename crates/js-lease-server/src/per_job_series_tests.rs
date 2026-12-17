//! The memory series of a result on its way to the stored job, through the per-job half of a
//! heartbeat on the job tables alone (kept apart from `per_job_tests.rs`, at its line limit).

use js_agent_wire::{JobResult, JobUsage, MemorySeries as WireMemorySeries, Outcome};
use js_jobs::JobEnd;
use js_types::MemorySeries;

use super::{end_of, ended};
use crate::agent_api::job_rig::{BOOKED, placed, spec, tables};

/// A result that carries a memory series ends the job with it stored in its output as reported
/// (its granularity, points, run length and partial flag), beside a usage and with none; a
/// result without one stores none; and a series whose granularity does not fit 16 bits (which
/// the job rows cannot hold) or is not a power of two is dropped, the rest of the result still
/// stored. It catches a series dropped on the way to the stored result, one tied to the usage,
/// and one the store cannot keep stored.
#[test]
fn the_memory_series_of_a_result_is_stored_as_reported_and_none_when_not() {
    let (_store, jobs) = tables();
    let (job, _) = placed(&jobs, "job-a", "host-a", spec(), BOOKED);
    let wire = WireMemorySeries {
        granularity_secs: 4,
        points: vec![0, 300, 70_000],
        run_usec: 9_000_000,
        partial: true,
        counts_swap: false,
    };
    let stored = MemorySeries::new(4, vec![0, 300, 70_000], 9_000_000, true);
    let output_of = |result: &JobResult| match end_of(&job, result) {
        Some(JobEnd::Exited { output, .. }) => output,
        other => panic!("an exit, not {other:?}"),
    };
    let mut reported = ended(Outcome::Succeeded, Some(0));
    reported.memory_series = Some(wire.clone());
    assert_eq!(output_of(&reported).memory_series, stored);
    assert_eq!(output_of(&reported).usage, None);

    reported.usage = Some(JobUsage {
        peak_memory_bytes: 1 << 20,
        cpu_usage_usec: 1,
        cpu_throttle: None,
        cpu_pressure_some_usec: None,
        cpu_peak: None,
        peak_swap_bytes: None,
        peak_open_files: None,
    });
    assert_eq!(output_of(&reported).memory_series, stored);
    assert!(output_of(&reported).usage.is_some());
    assert_eq!(
        output_of(&ended(Outcome::Succeeded, Some(0))).memory_series,
        None
    );

    for granularity_secs in [1 << 20, 3] {
        let mut bad = ended(Outcome::Succeeded, Some(0));
        bad.memory_series = Some(WireMemorySeries {
            granularity_secs,
            ..wire.clone()
        });
        let output = output_of(&bad);
        assert_eq!(
            (output.memory_series, output.stdout),
            (None, "done\n".to_owned())
        );
    }
}

/// A result whose memory series counts the job's pages in swap ends the job with a stored
/// series that says so, and one whose series does not (an agent from before the field) with
/// one that does not, the points the same either way. It catches the flag dropped on the way to
/// the stored result, which would have the placer add the run's swap peak to a series that
/// holds it already.
#[test]
fn a_series_that_counts_swap_is_stored_as_counting_it() {
    let (_store, jobs) = tables();
    let (job, _) = placed(&jobs, "job-a", "host-a", spec(), BOOKED);
    let stored_of = |counts_swap: bool| {
        let mut reported = ended(Outcome::Succeeded, Some(0));
        reported.memory_series = Some(WireMemorySeries {
            granularity_secs: 1,
            points: vec![600, 800],
            run_usec: 2_000_000,
            partial: false,
            counts_swap,
        });
        match end_of(&job, &reported) {
            Some(JobEnd::Exited { output, .. }) => output.memory_series,
            other => panic!("an exit, not {other:?}"),
        }
    };
    let plain = MemorySeries::new(1, vec![600, 800], 2_000_000, false).expect("well formed");
    let counting = MemorySeries {
        counts_swap: true,
        ..plain.clone()
    };
    assert_eq!(stored_of(true), Some(counting));
    assert_eq!(stored_of(false), Some(plain));
}
