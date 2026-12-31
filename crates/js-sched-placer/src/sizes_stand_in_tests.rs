//! A job whose own class has no run of its own is booked from the class it falls back to (its
//! `size-fallback` class, else its client's whole history) at the 90th percentile of that class's
//! runs (the nearest rank: the `ceil(0.9 x n)`-th smallest), for its memory and its CPU, not at
//! that class's typical run; a job whose own class has a run is booked from its own runs.
//!
//! The rig is the farm's case on one host of 64 cores and 64 GiB: a kind whose last 32 runs are
//! 28 of small targets (2 GiB, one core) and 4 of large ones (20 GiB, eight cores), each target
//! its own class with one run. A new target of the kind is as likely to be a large one as a small
//! one, and booked at the median it is booked a small one's figure.

use std::collections::BTreeMap;
use std::time::Duration;

use js_jobs::{JobRecord, JobSpec};
use js_sizing::Day;
use js_types::Labels;

use super::super::{SIZE_FALLBACK_LABEL, SizedFrom};
use super::{
    GIB, JobSizes, MIB, MODULE_COLD, SIZE_CLASS_LABEL, Tables, booked, bounds_of, capacity, exited,
    needs, of_class, queued, ran, size, spec_of,
};

/// The kind every target of these tests is a step of.
const KIND: &str = "mojo-compile";

/// How many small and how many large targets the kind has run, one run each.
const SMALL: usize = 28;
const LARGE: usize = 4;

/// The spec of a job of the target `class`, a step of [`KIND`], that books nothing.
fn of_kind(class: &str) -> JobSpec {
    let mut spec = spec_of(needs(0, 0), 600);
    let labels = BTreeMap::from([
        (SIZE_CLASS_LABEL.to_owned(), class.to_owned()),
        (SIZE_FALLBACK_LABEL.to_owned(), KIND.to_owned()),
    ]);
    spec.labels = Labels::from_caller(&labels).unwrap();
    spec
}

/// One ten-second run of the target `target` of [`KIND`], booked 2 cores and 32 GiB, that peaks
/// at `peak` bytes and uses `cores` cores on average.
fn target_run(tables: &Tables, target: &str, (peak, cores): (u64, u64)) -> JobRecord {
    let cpu = Duration::from_secs(10 * cores);
    let end = exited(0, peak, cpu);
    let id = format!("{target}-run");
    ran(
        tables,
        (&id, None),
        of_kind(target),
        booked(2000, 32 * GIB),
        end,
    )
}

/// Sizes over one host of 64 cores and 64 GiB, taught the kind's last 32 runs (the module docs):
/// the large targets' runs first, then the small ones'.
fn kind_of_32() -> JobSizes {
    let tables = Tables::new();
    let large = (0..LARGE).map(|n| target_run(&tables, &format!("large-{n}"), (20 * GIB, 8)));
    let small = (0..SMALL).map(|n| target_run(&tables, &format!("small-{n}"), (2 * GIB, 1)));
    let runs: Vec<JobRecord> = large.chain(small).collect();
    let mut sizes = JobSizes::with_cold(MODULE_COLD);
    sizes.set_bounds(bounds_of([capacity(64_000, 64 * GIB)]));
    for run in &runs {
        assert!(sizes.observe(run, booked(2000, 32 * GIB)), "{}", run.id);
    }
    sizes
}

/// Asserts a new target of the kind books the memory the 29th smallest of the kind's last 32 peaks
/// asks for: 20 GiB, so `1.2 x 20 GiB + 128 MiB`, rounded up to 256 MiB, 24.25 GiB, where the
/// median (2 GiB) booked 2.75 GiB, a ninth of what a large target uses. A job that names no
/// fallback is booked from its client's whole history, which the same runs taught, the same way.
/// Catches the median of the fallback class, or of the client's history, booked for a class with
/// no run.
#[test]
fn a_new_target_books_the_90th_percentile_of_its_kinds_memory() {
    let sizes = kind_of_32();
    let at_p90 = 97 * 256 * MIB;
    assert!(at_p90 >= 20 * GIB * 6 / 5);
    let fresh = queued("fresh", of_kind("fresh"));
    assert_eq!(size(&sizes, &fresh).1, at_p90, "the kind's");
    assert_eq!(sizes.sized_from(&fresh, Day(0)), Some(SizedFrom::Fallback));
    let unlabelled = queued("unlabelled", of_class("fresh", needs(0, 0)));
    assert_eq!(size(&sizes, &unlabelled).1, at_p90, "the client's");
}

/// Asserts a new target of the kind books the CPU of the 29th smallest of the kind's runs' mean
/// CPU, eight cores, where the median booked one core; and a job that names no fallback the same
/// from its client's whole history. Catches the median of the fallback class's means, or of the
/// client's, booked for a class with no CPU sample of its own.
#[test]
fn a_new_target_books_the_90th_percentile_of_its_kinds_cpu() {
    let sizes = kind_of_32();
    let fresh = queued("fresh", of_kind("fresh"));
    assert_eq!(size(&sizes, &fresh).0, 8_000, "the kind's");
    let unlabelled = queued("unlabelled", of_class("fresh", needs(0, 0)));
    assert_eq!(size(&sizes, &unlabelled).0, 8_000, "the client's");
}

/// Asserts a target with one run of its own is booked from that run, as before, whatever its kind:
/// a small target books `1.2 x 2 GiB + 128 MiB`, rounded up to 256 MiB, 2.75 GiB, and one core; a
/// large one `1.2 x 20 GiB + 128 MiB`, 24.25 GiB, and eight cores; each sized from its class.
/// Catches the fallback's percentile booked for a class that has a run.
#[test]
fn a_target_with_a_run_of_its_own_books_from_its_own_run() {
    let sizes = kind_of_32();
    let small = queued("small-again", of_kind("small-0"));
    assert_eq!(size(&sizes, &small), (1_000, 11 * 256 * MIB));
    assert_eq!(sizes.sized_from(&small, Day(0)), Some(SizedFrom::Class));
    let large = queued("large-again", of_kind("large-0"));
    assert_eq!(size(&sizes, &large), (8_000, 97 * 256 * MIB));
    assert_eq!(sizes.sized_from(&large, Day(0)), Some(SizedFrom::Class));
}
