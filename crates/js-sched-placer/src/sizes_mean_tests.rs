//! The flat figure of the mean memory charge ([`JobSizes::mean_memory_of`]): the mean of a
//! class's last 32 peaks, else the nearest-rank 90th percentile of its fallback class's, else of
//! its client's, else the cold memory, with no margin; and the one bound it keeps, the most
//! memory a host has.

use std::collections::BTreeMap;
use std::time::Duration;

use js_jobs::{JobId, JobRecord, JobSpec, NewJob};
use js_sizing::{Bounds, Day};

use super::super::tests::{GIB, booked, exited, needs, of_class, ran};
use super::super::{ColdMemoryOn, ColdSize, JobSizes};
use super::MeanKeys;
use crate::engine::rig::Tables;
use crate::sizes::curve_rig::spec_falling_back;

impl JobSizes {
    /// The flat figure on `day` of a job whose figure `keys` read, under the bounds the history
    /// holds ([`JobSizes::mean_memory_under`]); `None` while no host's bounds are known.
    pub(crate) fn mean_memory_of(&self, keys: &MeanKeys, day: Day) -> Option<u64> {
        let bounds = self.bounds.as_ref()?;
        Some(self.mean_memory_under(keys, day, bounds))
    }
}

/// The day of every run and figure of these tests: the store's clock starts at 0.
const DAY: Day = Day(0);

/// Bounds of hosts of `host_memory`: the server's cold memory, 1 GiB, is held at it.
fn bounds(host_memory: u64) -> Bounds {
    Bounds {
        default_memory: 4 * GIB,
        host_memory,
        node_cpu_millis: 32_000,
    }
}

/// A history whose cold memory is 1 GiB, and 2 GiB for a job that names `macos`, under hosts of
/// 64 GiB.
fn sizes() -> JobSizes {
    let cold = ColdSize {
        cpu_millis: 2_000,
        memory_bytes: GIB,
    };
    let on = ColdMemoryOn::new(BTreeMap::from([("macos".to_owned(), 2 * GIB)]));
    let mut sizes = JobSizes::with_cold(cold).with_cold_memory_on(on);
    sizes.set_bounds(Some(bounds(64 * GIB)));
    sizes
}

/// Teaches `sizes` a run of `spec` recorded as `id` that peaked at `peak`, booked well above it.
fn teach(sizes: &mut JobSizes, tables: &Tables, (id, spec): (&str, JobSpec), peak: u64) {
    let wide = booked(2_000, 32 * GIB);
    let end = exited(0, peak, Duration::from_secs(10));
    let job = ran(tables, (id, None), spec, wide, end);
    assert!(sizes.observe(&job, wide), "{id}");
}

/// The queued job `id` of `spec`, recorded in `tables`.
fn queued(tables: &Tables, id: &str, spec: JobSpec) -> JobRecord {
    let new = NewJob {
        id: Some(JobId::parse(id).unwrap()),
        spec,
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap().record
}

/// The flat figure of the queued job `id` of `spec` in `sizes`.
fn figure(sizes: &JobSizes, tables: &Tables, (id, spec): (&str, JobSpec)) -> Option<u64> {
    let keys = JobSizes::mean_keys_of(&queued(tables, id, spec));
    sizes.mean_memory_of(&keys, DAY)
}

/// Asserts a class with samples of its own is charged their plain mean, with no margin: peaks of
/// 1, 2 and 6 GiB give 3 GiB. Once the largest host has 2 GiB, the figure books the whole host,
/// 2 GiB. Catches today's flat booking (the 95th percentile with the margin, 7.5 GiB) and a
/// figure above every host.
#[test]
fn a_class_is_charged_the_mean_of_its_peaks_held_at_the_whole_host() {
    let (mut sizes, tables) = (sizes(), Tables::new());
    for (n, peak) in [GIB, 2 * GIB, 6 * GIB].into_iter().enumerate() {
        let spec = of_class("own", needs(0, 0));
        teach(&mut sizes, &tables, (&format!("own-{n}"), spec), peak);
    }
    let own = || ("own-next", of_class("own", needs(0, 0)));
    assert_eq!(figure(&sizes, &tables, own()), Some(3 * GIB));
    sizes.set_bounds(Some(bounds(2 * GIB)));
    assert_eq!(figure(&sizes, &tables, own()), Some(2 * GIB));
}

/// Asserts a class with no sample of its own takes the 90th percentile of its fallback class's
/// peaks, else of its client's: runs of the class `other` falling back to `kind` peaked at 2 and
/// 6 GiB, and a run of `third` at 10 GiB, all of one client. A job of `target`, which falls back
/// to `kind`, is charged the kind's 90th percentile, the 2nd of 2 peaks, 6 GiB (its mean is
/// 4 GiB); a job of `lonely`, which names no fallback, its client's, the 3rd of 3 peaks, 10 GiB
/// (the mean is 6 GiB). Once the largest host has 4 GiB, the 6 GiB figure is not below it, and
/// `target` is charged the cold memory, 1 GiB. Catches a stand-in charged its mean or median, a
/// stand-in's figure at or above every host taken, and the client's history read before the
/// fallback's.
#[test]
fn a_class_with_no_sample_takes_its_fallback_s_mean_then_its_client_s() {
    let (mut sizes, tables) = (sizes(), Tables::new());
    for (n, peak) in [2 * GIB, 6 * GIB].into_iter().enumerate() {
        let spec = spec_falling_back("other", "kind");
        teach(&mut sizes, &tables, (&format!("other-{n}"), spec), peak);
    }
    let spec = of_class("third", needs(0, 0));
    teach(&mut sizes, &tables, ("third-0", spec), 10 * GIB);
    let target = || ("target-next", spec_falling_back("target", "kind"));
    assert_eq!(figure(&sizes, &tables, target()), Some(6 * GIB));
    let lonely = ("lonely-next", of_class("lonely", needs(0, 0)));
    assert_eq!(figure(&sizes, &tables, lonely), Some(10 * GIB));
    sizes.set_bounds(Some(bounds(4 * GIB)));
    assert_eq!(figure(&sizes, &tables, target()), Some(GIB));
}

/// Asserts a key never seen, with no fallback or client history, takes the cold memory: the
/// server's 1 GiB, or the 2 GiB set for `macos` for a job that names it. Catches a figure other
/// than the cold memory, and the operating system's cold memory left out.
#[test]
fn a_key_never_seen_takes_the_cold_memory_of_its_os_or_the_server_s() {
    let (sizes, tables) = (sizes(), Tables::new());
    let fresh = ("fresh-next", of_class("fresh", needs(0, 0)));
    assert_eq!(figure(&sizes, &tables, fresh), Some(GIB));
    let mut on_mac = of_class("fresh", needs(0, 0));
    on_mac.constraints.os = Some("macos".to_owned());
    assert_eq!(figure(&sizes, &tables, ("mac-next", on_mac)), Some(2 * GIB));
}

/// Asserts there is no figure while no host's bounds are known: the caller charges the job's flat
/// booking. Catches a figure read against bounds that do not exist.
#[test]
fn no_figure_while_no_host_is_known() {
    let tables = Tables::new();
    let sizes = JobSizes::new();
    let fresh = ("fresh-next", of_class("fresh", needs(0, 0)));
    assert_eq!(figure(&sizes, &tables, fresh), None);
}
