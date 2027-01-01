//! What the tests of the live curve mode share: classes taught series that have a shape, and
//! queued jobs of them that book nothing. Every clock is the test's.

use std::collections::BTreeMap;
use std::time::Duration;

use js_jobs::{Booked, JobEnd, JobId, JobRecord, JobSpec, NewJob};
use js_types::{
    CpuSeries, HistoryKey, Labels, MemorySeries, SIZE_CLASS_LABEL, SIZE_FALLBACK_LABEL,
};

use super::JobSizes;
use super::tests::{GIB, MIB, booked, exited, needs, of_class, output, ran_for};
use crate::engine::rig::Tables;

pub(crate) use super::profile::tests::{capture, capture_debug_targets, capture_targets};

/// The seconds each point of the series of this module covers: a series of more than 128 s has
/// no more than 128 points.
pub(crate) const GRANULARITY: usize = 2;

/// The CPU a series of [`burst_at`] holds outside its burst: a quarter core (4 sixteenths).
pub(crate) const IDLE: u16 = 4;

/// A series of `len` seconds (a point every [`GRANULARITY`] seconds) at [`IDLE`] but for `burst`
/// sixteenths of a core in each of the four seconds from second `start`.
pub(crate) fn burst_at(start: usize, burst: u16, len: usize) -> Vec<u16> {
    let mut points = vec![IDLE; len / GRANULARITY];
    points[start / GRANULARITY..(start + 4) / GRANULARITY].fill(burst);
    points
}

/// What every run of this module booked: two cores and 4 GiB.
pub(crate) fn run_booking() -> Booked {
    booked(2000, 4 * GIB)
}

/// What a share of `cpu_millis` and `memory_bytes` books.
pub(crate) fn booking(cpu_millis: u64, memory_bytes: u64) -> Booked {
    booked(cpu_millis, memory_bytes)
}

/// The spec of a job of `class` that names `cpu_millis` and `memory_bytes`.
pub(crate) fn spec_of_class(class: &str, cpu_millis: u64, memory_bytes: u64) -> JobSpec {
    of_class(class, needs(cpu_millis, memory_bytes))
}

/// The spec of a job of `class` that books nothing and names `fallback` as its fallback class
/// (its kind).
pub(crate) fn spec_falling_back(class: &str, fallback: &str) -> JobSpec {
    let mut spec = of_class(class, needs(0, 0));
    let labels = BTreeMap::from([
        (SIZE_CLASS_LABEL.to_owned(), class.to_owned()),
        (SIZE_FALLBACK_LABEL.to_owned(), fallback.to_owned()),
    ]);
    spec.labels = Labels::from_caller(&labels).unwrap();
    spec
}

/// The queued job `id` of `class` that books nothing and names `fallback` as its fallback class,
/// recorded in `tables`.
pub(crate) fn queued_falling_back(
    tables: &Tables,
    id: &str,
    (class, fallback): (&str, &str),
) -> JobRecord {
    queued_spec(tables, id, spec_falling_back(class, fallback))
}

/// The spec of a build action's job as a build farm sends it: `key` its history key (the
/// action's target, kind and output path), `class` its `size-class` label (the target and kind)
/// and `kind` its `size-fallback` label; it books nothing.
pub(crate) fn spec_of_action(key: &str, (class, kind): (&str, &str)) -> JobSpec {
    let mut spec = spec_falling_back(class, kind);
    spec.history_key = Some(HistoryKey::parse(key).unwrap());
    spec
}

/// The queued job `id` of `spec`, recorded in `tables`.
pub(crate) fn queued_spec(tables: &Tables, id: &str, spec: JobSpec) -> JobRecord {
    let new = NewJob {
        id: Some(JobId::parse(id).unwrap()),
        spec,
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap().record
}

/// A series of `len` seconds at `level` sixteenths of a core until second `until`, then at
/// [`IDLE`].
pub(crate) fn busy_until(until: usize, level: u16, len: usize) -> Vec<u16> {
    let mut points = vec![IDLE; len / GRANULARITY];
    points[..until / GRANULARITY].fill(level);
    points
}

/// The queued job `id` of `class` that books nothing, recorded in `tables`.
pub(crate) fn queued_of(tables: &Tables, id: &str, class: &str) -> JobRecord {
    let new = NewJob {
        id: Some(JobId::parse(id).unwrap()),
        spec: of_class(class, needs(0, 0)),
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap().record
}

/// A successful run of `class` recorded as `id` and freed in `tables`, whose CPU series is
/// `points` (a point every `granularity` seconds, a sixteenth of a core for a second being
/// 62 500 microseconds) and whose wall time is the series'. It reports no five-second peak, so
/// its class books the median of its runs' mean CPU.
pub(crate) fn series_run(
    tables: &Tables,
    (id, class): (&str, &str),
    (points, granularity): (&[u16], u32),
) -> JobRecord {
    let spec = of_class(class, needs(0, 0));
    series_run_of(tables, (id, spec), (points, granularity))
}

/// A successful run of the spec `spec`, as [`series_run`] makes one of a class.
pub(crate) fn series_run_of(
    tables: &Tables,
    (id, spec): (&str, JobSpec),
    (points, granularity): (&[u16], u32),
) -> JobRecord {
    let sixteenths: u64 = points.iter().map(|point| u64::from(*point)).sum();
    let secs = u64::try_from(points.len()).unwrap() * u64::from(granularity);
    let cpu = Duration::from_micros(sixteenths * u64::from(granularity) * 62_500);
    let mut output = output(GIB, cpu);
    let series = CpuSeries::new(granularity, points.to_vec(), secs * 1_000_000, false);
    output.cpu_series = Some(series.unwrap());
    output.usage.as_mut().unwrap().cpu_peak = None;
    let end = JobEnd::Exited {
        exit_code: 0,
        output,
    };
    let booked = booked(2000, 4 * GIB);
    let wall = Duration::from_secs(secs);
    ran_for(tables, (id, None), spec, booked, end, wall)
}

/// Teaches `sizes` `runs` runs of `class` whose CPU series is `points` at [`GRANULARITY`]
/// seconds a point. One run gives the class its curve; 24 runs score 16 (a profile scores none
/// of its first eight), which fills the window of its checks.
pub(crate) fn teach(
    sizes: &mut JobSizes,
    tables: &Tables,
    (class, runs): (&str, usize),
    points: &[u16],
) {
    let granularity = u32::try_from(GRANULARITY).unwrap();
    for at in 0..runs {
        let id = format!("{class}-{at:02}");
        let job = series_run(tables, (&id, class), (points, granularity));
        assert!(sizes.observe(&job, booked(2000, 4 * GIB)), "{}", job.id);
    }
}

/// A run of `class` that succeeded and recorded no CPU series.
pub(crate) fn without_series(tables: &Tables, id: &str, class: &str) -> JobRecord {
    without_series_of(tables, id, of_class(class, needs(0, 0)))
}

/// A run of the spec `spec` that succeeded and recorded no CPU series.
pub(crate) fn without_series_of(tables: &Tables, id: &str, spec: JobSpec) -> JobRecord {
    let end = exited(0, GIB, Duration::from_secs(10));
    ran_for(
        tables,
        (id, None),
        spec,
        booked(2000, 4 * GIB),
        end,
        Duration::from_secs(10),
    )
}

/// A run of `class` that exited with code 1, with no series.
pub(crate) fn failed(tables: &Tables, id: &str, class: &str) -> JobRecord {
    failed_of(tables, id, of_class(class, needs(0, 0)))
}

/// A run of the spec `spec` that exited with code 1, with no series.
pub(crate) fn failed_of(tables: &Tables, id: &str, spec: JobSpec) -> JobRecord {
    let end = exited(1, GIB, Duration::from_secs(10));
    ran_for(
        tables,
        (id, None),
        spec,
        booked(2000, 4 * GIB),
        end,
        Duration::from_secs(10),
    )
}

/// A run of the spec `spec` recorded as `id` and freed in `tables` that its client cancelled after
/// `secs` seconds, having held `peak` bytes at most and swapped `swap` bytes (`None`: no swap
/// reported), with a core of CPU time a second and no series.
pub(crate) fn cancelled_of(
    tables: &Tables,
    (id, spec): (&str, JobSpec),
    (peak, swap, secs): (u64, Option<u64>, u64),
) -> JobRecord {
    let mut output = output(peak, Duration::from_secs(secs));
    output.usage.as_mut().unwrap().peak_swap_bytes = swap;
    let end = JobEnd::Cancelled {
        exit_code: None,
        output,
    };
    let wall = Duration::from_secs(secs);
    ran_for(tables, (id, None), spec, booked(2000, 4 * GIB), end, wall)
}

/// A successful run of `class` recorded as `id` and freed in `tables`, of ten seconds, that
/// peaked at `peak` bytes and recorded no series: its class keeps the peak among its memory
/// samples and keeps no memory run.
pub(crate) fn peak_run(tables: &Tables, (id, class): (&str, &str), peak: u64) -> JobRecord {
    let end = exited(0, peak, Duration::from_secs(10));
    let spec = of_class(class, needs(0, 0));
    let wall = Duration::from_secs(10);
    ran_for(tables, (id, None), spec, booked(2000, 16 * GIB), end, wall)
}

/// A successful run of `class` recorded as `id` and freed in `tables`, whose memory series is
/// `points` MiB (one second a point) and whose wall time and peak are the series': it records
/// no CPU series.
pub(crate) fn memory_run(tables: &Tables, (id, class): (&str, &str), points: &[u32]) -> JobRecord {
    memory_run_at(tables, (id, class), (1, points))
}

/// A run as [`memory_run`] makes one, whose memory series is `points` MiB at `granularity`
/// seconds a point, so a run can outlast the 128 points of a series of one second a point.
pub(crate) fn memory_run_at(
    tables: &Tables,
    (id, class): (&str, &str),
    (granularity, points): (u32, &[u32]),
) -> JobRecord {
    let spec = of_class(class, needs(0, 0));
    memory_run_of(tables, (id, spec), (granularity, points))
}

/// A run as [`memory_run_at`] makes one, of the spec `spec`.
pub(crate) fn memory_run_of(
    tables: &Tables,
    (id, spec): (&str, JobSpec),
    (granularity, points): (u32, &[u32]),
) -> JobRecord {
    let secs = u64::try_from(points.len()).unwrap() * u64::from(granularity);
    let peak = u64::from(points.iter().copied().max().unwrap()) * MIB;
    let mut output = output(peak, Duration::from_secs(secs));
    let series = MemorySeries::new(granularity, points.to_vec(), secs * 1_000_000, false);
    output.memory_series = Some(series.unwrap());
    let end = JobEnd::Exited {
        exit_code: 0,
        output,
    };
    let wall = Duration::from_secs(secs);
    ran_for(tables, (id, None), spec, booked(2000, 4 * GIB), end, wall)
}

/// Teaches `sizes` `runs` runs of `class` whose memory series is `points` MiB, one second a
/// point; 24 runs score 16, which is what a class needs to have a memory curve.
pub(crate) fn teach_memory(
    sizes: &mut JobSizes,
    tables: &Tables,
    (class, runs): (&str, usize),
    points: &[u32],
) {
    for at in 0..runs {
        let id = format!("{class}-{at:02}");
        let job = memory_run(tables, (&id, class), points);
        assert!(sizes.observe(&job, booked(2000, 4 * GIB)), "{}", job.id);
    }
}

/// Teaches `sizes` `runs` runs of `class` that each record both series over `secs` seconds: a CPU
/// series of `cpu` sixteenths of a core at every point ([`GRANULARITY`] seconds a point) and a
/// memory series of `memory` MiB at every second, so the class has a CPU curve and a memory
/// curve, each flat at its figure.
pub(crate) fn teach_both(
    sizes: &mut JobSizes,
    tables: &Tables,
    (class, runs): (&str, usize),
    (cpu, memory, secs): (u16, u32, usize),
) {
    let granularity = u32::try_from(GRANULARITY).unwrap();
    let wall = u64::try_from(secs).unwrap();
    let points = vec![cpu; secs / GRANULARITY];
    let used = Duration::from_micros(u64::from(cpu) * wall * 62_500);
    for at in 0..runs {
        let id = format!("{class}-{at:02}");
        let mut output = output(u64::from(memory) * MIB, used);
        let cpu_series = CpuSeries::new(granularity, points.clone(), wall * 1_000_000, false);
        output.cpu_series = Some(cpu_series.unwrap());
        let memory_series = MemorySeries::new(1, vec![memory; secs], wall * 1_000_000, false);
        output.memory_series = Some(memory_series.unwrap());
        output.usage.as_mut().unwrap().cpu_peak = None;
        let end = JobEnd::Exited {
            exit_code: 0,
            output,
        };
        let spec = of_class(class, needs(0, 0));
        let ran = Duration::from_secs(wall);
        let job = ran_for(tables, (&id, None), spec, booked(2000, 4 * GIB), end, ran);
        assert!(sizes.observe(&job, booked(2000, 4 * GIB)), "{}", job.id);
    }
}

/// Teaches `sizes` `runs` runs of `class` that each last `secs` seconds and record both series at
/// 4 s a point: a core (16 sixteenths) for the first `cpu_secs` seconds and 64 MiB for the first
/// `memory_secs`, nothing after, so the class's CPU curve ends at the first and its memory curve
/// at the second. All three are multiples of 4, and `secs` is at most 512.
pub(crate) fn teach_ends(
    sizes: &mut JobSizes,
    tables: &Tables,
    (class, runs): (&str, usize),
    (secs, cpu_secs, memory_secs): (usize, usize, usize),
) {
    let wall = u64::try_from(secs).unwrap();
    let points = secs / 4;
    let mut cpu = vec![16u16; cpu_secs / 4];
    cpu.resize(points, 0);
    let mut memory = vec![64u32; memory_secs / 4];
    memory.resize(points, 0);
    let used = Duration::from_micros(u64::from(16u16) * u64::try_from(cpu_secs).unwrap() * 62_500);
    for at in 0..runs {
        let id = format!("{class}-{at:02}");
        let mut output = output(64 * MIB, used);
        let cpu_series = CpuSeries::new(4, cpu.clone(), wall * 1_000_000, false);
        output.cpu_series = Some(cpu_series.unwrap());
        let memory_series = MemorySeries::new(4, memory.clone(), wall * 1_000_000, false);
        output.memory_series = Some(memory_series.unwrap());
        output.usage.as_mut().unwrap().cpu_peak = None;
        let end = JobEnd::Exited {
            exit_code: 0,
            output,
        };
        let spec = of_class(class, needs(0, 0));
        let ran = Duration::from_secs(wall);
        let job = ran_for(tables, (&id, None), spec, booked(2000, 4 * GIB), end, ran);
        assert!(sizes.observe(&job, booked(2000, 4 * GIB)), "{}", job.id);
    }
}

/// Teaches `sizes` `runs` runs of `class` that each record both series: the CPU series `cpu`, in
/// sixteenths of a core at [`GRANULARITY`] seconds a point, and a memory series of `memory` MiB at
/// every second it lasts, so the class has the CPU curve `cpu` and a flat memory curve, both
/// ending where the run does.
pub(crate) fn teach_shaped(
    sizes: &mut JobSizes,
    tables: &Tables,
    (class, runs): (&str, usize),
    (cpu, memory): (&[u16], u32),
) {
    let granularity = u32::try_from(GRANULARITY).unwrap();
    let secs = cpu.len() * GRANULARITY;
    let wall = u64::try_from(secs).unwrap();
    let sixteenths: u64 = cpu.iter().map(|point| u64::from(*point)).sum();
    let used = Duration::from_micros(sixteenths * u64::from(granularity) * 62_500);
    for at in 0..runs {
        let id = format!("{class}-{at:02}");
        let mut output = output(u64::from(memory) * MIB, used);
        let cpu_series = CpuSeries::new(granularity, cpu.to_vec(), wall * 1_000_000, false);
        output.cpu_series = Some(cpu_series.unwrap());
        let memory_series = MemorySeries::new(1, vec![memory; secs], wall * 1_000_000, false);
        output.memory_series = Some(memory_series.unwrap());
        output.usage.as_mut().unwrap().cpu_peak = None;
        let end = JobEnd::Exited {
            exit_code: 0,
            output,
        };
        let spec = of_class(class, needs(0, 0));
        let ran = Duration::from_secs(wall);
        let job = ran_for(tables, (&id, None), spec, booked(2000, 4 * GIB), end, ran);
        assert!(sizes.observe(&job, booked(2000, 4 * GIB)), "{}", job.id);
    }
}

/// The CPU of the burst of [`teach_brief_burst`], in sixteenths of a core: 40 cores.
const BRIEF_BURST: u16 = 640;

/// The points of a run of a compile that bursts briefly, as its agent records them: `coarse`, a run
/// of 300 s at 4 s a point (75 points, which makes its class's period 4 s), at `idle` but for
/// `burst` over its points 5 and 6 (20 s to 28 s); else a run of 200 s at 2 s a point (100 points)
/// at `idle` but for `burst` over its points 11 and 12 (22 s to 26 s). Each 4 s point of the class
/// from 20 s to 28 s holds one 2 s point of the burst of a run of 2 s points and one idle one.
fn brief_points(coarse: bool, (idle, burst): (u16, u16)) -> (Vec<u16>, u32) {
    let (len, from, every) = if coarse { (75, 5, 4) } else { (100, 11, 2) };
    let mut points = vec![idle; len];
    points[from..from + 2].fill(burst);
    (points, every)
}

/// Teaches `sizes` the class `class` of a compile whose CPU bursts briefly to 40 cores
/// ([`BRIEF_BURST`]) and idles at [`IDLE`] otherwise: first a run of [`brief_points`] at 4 s a point,
/// then seven at 2 s a point. Every run holds 40 cores somewhere in each of the class's 4 s points
/// from 20 s to 28 s.
pub(crate) fn teach_brief_burst(sizes: &mut JobSizes, tables: &Tables, class: &str) {
    for at in 0..8 {
        let id = format!("{class}-{at:02}");
        let (points, every) = brief_points(at == 0, (IDLE, BRIEF_BURST));
        let job = series_run(tables, (&id, class), (&points, every));
        assert!(sizes.observe(&job, run_booking()), "{}", job.id);
    }
}
