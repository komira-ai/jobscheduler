//! A success whose host pushed part of it into swap held more than its peak shows: its class
//! books its peak plus its swap peak (with the margin) next. The runs here go through the
//! job store, so the swap peak is read back from the stored row before it is taught. The host
//! is 16 GiB. A run whose memory series counts its pages in swap holds them in its series'
//! peak already, and its swap peak is not added to it.

use std::time::Duration;

use js_jobs::JobEnd;
use js_types::MemorySeries;

use super::{GIB, JobSizes, MIB, MODULE_COLD, Tables, booked, bounds, needs, of_class, output};
use super::{queued, ran, size};

/// The memory the next job of a class books after five successes booked 8 GiB that each peaked
/// at 3 GiB and reported `swap` as their swap peak.
fn next_after(swap: Option<u64>) -> u64 {
    next_with_series(swap, None)
}

/// [`next_after`] for runs that also reported the memory series `series`.
fn next_with_series(swap: Option<u64>, series: Option<MemorySeries>) -> u64 {
    let tables = Tables::new();
    let mut sizes = JobSizes::with_cold(MODULE_COLD);
    sizes.set_bounds(Some(bounds()));
    for n in 0..5 {
        let mut out = output(3 * GIB, Duration::from_secs(30));
        if let Some(usage) = out.usage.as_mut() {
            usage.peak_swap_bytes = swap;
        }
        out.memory_series.clone_from(&series);
        let at = booked(2000, 8 * GIB);
        let ended = ran(
            &tables,
            (&format!("run-{n}"), None),
            of_class("compile", needs(0, 0)),
            at,
            JobEnd::Exited {
                exit_code: 0,
                output: out,
            },
        );
        let job = tables.jobs.get_job(&ended.id).unwrap().unwrap();
        assert_eq!(
            job.result
                .as_ref()
                .and_then(|r| r.usage)
                .map(|u| u.peak_swap_bytes),
            Some(swap),
            "the stored run keeps its swap peak"
        );
        assert!(sizes.observe(&job, at), "run-{n} teaches a run");
    }
    size(&sizes, &queued("next", of_class("compile", needs(0, 0)))).1
}

/// Asserts that a class whose runs peaked at 3 GiB and swapped 1 GiB books 5 GiB next
/// (`1.2 x 4 GiB + 128 MiB`, rounded up to 256 MiB), while the same runs with a swap peak of 0,
/// or with none reported (an agent from before the field), book 3840 MiB, from the peak alone.
/// Catches a swap peak lost between the job's result and the estimator (the placer then books a
/// class squeezed into swap what its host could not hold, run after run), and a swap peak of 0
/// or an absent one counted as a swap.
#[test]
fn a_class_whose_runs_swapped_books_their_peak_plus_their_swap() {
    assert_eq!(next_after(Some(GIB)), 5 * GIB, "swapped 1 GiB");
    assert_eq!(next_after(Some(0)), 3840 * MIB, "a swap peak of 0");
    assert_eq!(next_after(None), 3840 * MIB, "no swap peak reported");
}

/// Asserts that a class whose runs' whole memory series counts their pages in swap, at most
/// 4 GiB in memory and in swap together, with a swap peak of 1 GiB beside it, books 5 GiB next
/// (`1.2 x 4 GiB + 128 MiB`, rounded up to 256 MiB), from the series' peak alone, with or
/// without the swap peak reported; while the same series from an agent from before the flag,
/// which counts no swap, books 6400 MiB (`1.2 x 5 GiB + 128 MiB`, rounded up), its peak plus
/// its swap peak, as before. Each run is read back from the stored row, so the flag goes
/// through the job store. Catches a run's swap counted twice, in its series and as its swap
/// peak, which books its class above what it used, and an older series taught without its swap.
#[test]
fn a_class_whose_series_counts_swap_books_the_series_peak_with_no_swap_added() {
    let plain = MemorySeries::new(1, vec![2048, 4096], 2_000_000, false).unwrap();
    let counting = MemorySeries {
        counts_swap: true,
        ..plain.clone()
    };
    let counted = next_with_series(Some(GIB), Some(counting.clone()));
    assert_eq!(counted, 5 * GIB, "a series that counts swap");
    let unreported = next_with_series(None, Some(counting));
    assert_eq!(unreported, 5 * GIB, "and no swap peak reported");
    let older = next_with_series(Some(GIB), Some(plain));
    assert_eq!(older, 6400 * MIB, "a series that counts no swap");
}
