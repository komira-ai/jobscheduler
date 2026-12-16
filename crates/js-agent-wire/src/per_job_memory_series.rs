//! A job's memory over its run, as its host reports it in the job's result
//! ([`MemorySeries`], [`JobResult::memory_series`](super::JobResult::memory_series)).

use serde::{Deserialize, Serialize};

/// The most points a [`MemorySeries`] holds.
pub const MEMORY_SERIES_MAX_POINTS: usize = 128;

/// The bytes of one unit of a [`MemorySeries`] point: one MiB.
pub const MEMORY_SERIES_BYTES_PER_POINT: u64 = 1 << 20;

/// A job's non-file memory over its run: at most [`MEMORY_SERIES_MAX_POINTS`] points, each the
/// most the job's group held over `granularity_secs` seconds of its run, in order from its
/// start, in MiB rounded up ([`MEMORY_SERIES_BYTES_PER_POINT`]).
///
/// Non-file memory is `memory.current - (file - shmem) - slab_reclaimable` of the group's
/// `memory.stat`: its anonymous memory, the kernel memory the kernel cannot free and its shared
/// memory and tmpfs pages, which the kernel cannot drop, and none of the page cache of the files
/// it read or of its reclaimable slab, which it can (an agent of an earlier release counts the
/// reclaimable slab as held). A series that `counts_swap` adds the group's pages in swap to
/// it, which `memory.current` leaves out and the job still holds. On a Mac, which runs a job as
/// the processes of an account, it is their physical footprint together, which counts no file
/// page either. The agent samples it about once a second while the job runs.
///
/// The series starts at one second a point. Each time a run outlasts its points, neighbouring
/// points are combined in pairs by their maximum and the granularity doubles, as a
/// [`CpuSeries`](super::CpuSeries) doubles, so the largest point is the most any sample saw. A
/// point holds the samples taken in its span; a span with no sample (a pause of the agent)
/// holds the last sample before it, so a gap never reads as nothing held.
///
/// It decodes only when well formed: `granularity_secs` a power of two and at most
/// [`MEMORY_SERIES_MAX_POINTS`] points; anything else fails to decode (and so, inside a
/// [`JobResult`](super::JobResult), reads as absent).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "MemorySeriesText")]
pub struct MemorySeries {
    /// The seconds each point covers: 1, 2, 4, 8 and so on.
    pub granularity_secs: u32,
    /// The most non-file memory of each span of the run, in MiB rounded up.
    pub points: Vec<u32>,
    /// The job's run as the agent measured it, in microseconds of its monotonic clock: from
    /// the moment its container was made (or, for a `partial` series, from the agent's first
    /// sample of it) to its last sample.
    pub run_usec: u64,
    /// Whether the series misses the start of the run: a run the agent adopted after a
    /// restart of its own, whose series starts at its first sample after the restart. Left
    /// out when false.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub partial: bool,
    /// Whether each point counts the job's pages in swap as well: on Linux the group's
    /// `memory.swap.current`, with a page in zswap counted at its whole size and once. Set by
    /// the crun runtime of an agent from this field on, whose points are the most the job
    /// held in memory and in swap together; the server then takes their largest as what the
    /// run held, and adds no swap peak to it. Left out when false: a series of an agent from
    /// before the field, and a Mac's, counts no swap. A server from before the field ignores
    /// it and adds the run's swap peak to the largest point, so a run that swapped is taken
    /// as holding more than it did, by at most that peak.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub counts_swap: bool,
}

/// A [`MemorySeries`] as text, before it is checked.
#[derive(Deserialize)]
struct MemorySeriesText {
    granularity_secs: u32,
    points: Vec<u32>,
    run_usec: u64,
    #[serde(default)]
    partial: bool,
    #[serde(default)]
    counts_swap: bool,
}

impl TryFrom<MemorySeriesText> for MemorySeries {
    type Error = String;

    fn try_from(text: MemorySeriesText) -> Result<Self, Self::Error> {
        if !text.granularity_secs.is_power_of_two() {
            return Err(format!(
                "granularity_secs {} is not a power of two",
                text.granularity_secs
            ));
        }
        if text.points.len() > MEMORY_SERIES_MAX_POINTS {
            return Err(format!(
                "{} points, more than {MEMORY_SERIES_MAX_POINTS}",
                text.points.len()
            ));
        }
        Ok(Self {
            granularity_secs: text.granularity_secs,
            points: text.points,
            run_usec: text.run_usec,
            partial: text.partial,
            counts_swap: text.counts_swap,
        })
    }
}
