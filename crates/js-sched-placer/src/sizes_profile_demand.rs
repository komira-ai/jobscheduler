//! What a run would have used on a host with room for it: a class's CPU profile learns a run's
//! demand, not only what its host gave it (`docs/design/placement-profiles-live.md`, section 2,
//! "What a run demanded").
//!
//! A job whose threads can all run at once (a compiler with a thread for every core) is elastic:
//! on a host whose cores are all busy it gets a share of what it asks, runs longer, and does the
//! same work. Its CPU series records what it got. A class that learned those seconds booked the
//! squeezed shape, the placer put more such jobs on the host, and the host ran further over its
//! cores. Its own control group's pressure does not show it: on the farm 98% of such compiles
//! waited for a CPU under a tenth of their run, the most a run may wait and still be learned as
//! is (`js_sizing::CPU_PRESSURE_MAX_PERMILLE`), while the hosts around them were full.
//!
//! So the placer keeps, per host, the windows between the readings it heard (for an hour, at most
//! [`MOST_WINDOWS`] of them) and in each how far the host was over its cores: the cores it
//! demanded, busy and waiting for a CPU, as the scheduler's reading counts them
//! (`NodeLoad::demand_millicores_since`), over its cores, at least 1 and at most [`MOST_PERMILLE`]
//! thousandths, its squeeze. When a run's CPU series is learned, each of its points is read as
//! what the job did at the squeeze of the windows it ran in (time-weighted; a second no window
//! covers is at 1): the job ran at the share 1 over that squeeze of what it asked, so it asked
//! its points times the squeeze, and did their work in their time over the squeeze. The series
//! the profile learns is that one: each point's value times its squeeze, laid over its seconds
//! divided by its squeeze, put back on points of the series' own granularity ([`Squeeze::demand`]).
//! A point is never raised above its host's cores ([`Squeeze::held`]): a run cannot have asked
//! more than every core of the host it ran on, so where its value times the squeeze would pass
//! them, it is read at the squeeze that brings it to them (at least 1). A run recorded at every
//! core, a point recorded above them, and a run on a host of unknown cores are learned as
//! recorded.
//! The CPU time is the run's, up to rounding; a run on a host that was never over its cores is
//! learned as it was recorded. The memory profile learns the memory series as recorded: memory is
//! not shared out as CPU is.

use std::collections::{BTreeMap, VecDeque};

use js_jobs::JobRecord;
use js_types::HostId;
use js_types::sched::FarmTime;
use js_types::sched::usage::NodeLoad;

use super::Read;
use crate::sizes::{JobSizes, millis};

/// A squeeze of 1, in thousandths: the host had room.
const ONE: u64 = 1_000;

/// Sixteenths of a core in a core: the unit of a CPU series' points.
const SIXTEENTHS: u64 = 16;

/// The most a squeeze reads, in thousandths: 2. The demand counts each busy core once more for
/// the share of the window in which some task waited, so it is at most twice the busy cores,
/// which are at most the host's cores.
pub(super) const MOST_PERMILLE: u64 = 2_000;

/// A host's windows that ended this long before its newest reading are let go: an hour.
const KEEP_MS: u64 = 3_600_000;

/// The most windows a host keeps: at a reading every 5 s, an hour is 720.
pub(super) const MOST_WINDOWS: usize = 4_096;

/// The span between two readings of a host, in milliseconds of farm time, and how far the host
/// was over its cores in it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Window {
    /// When the earlier reading was heard.
    from_ms: u64,
    /// When the later one was.
    to_ms: u64,
    /// The cores demanded over the host's cores, in thousandths, from [`ONE`] to
    /// [`MOST_PERMILLE`].
    permille: u64,
}

/// What a host's readings showed.
#[derive(Debug, Default)]
struct Host {
    /// The newest reading's counters and when it was heard.
    last: Option<(u64, NodeLoad)>,
    /// The host's cores as of its newest reading, in millicores: the most a run on it could use.
    cores: u64,
    /// The windows, oldest first.
    windows: VecDeque<Window>,
}

/// Each host's windows ([`Window`]).
#[derive(Debug, Default)]
pub(in crate::sizes) struct Squeezes {
    hosts: BTreeMap<HostId, Host>,
}

/// A host's squeeze over a window that demanded `demand` millicores of its `cores`.
fn squeeze(demand: u32, cores: u64) -> u64 {
    match cores {
        0 => ONE,
        cores => (u64::from(demand) * ONE / cores).clamp(ONE, MOST_PERMILLE),
    }
}

impl Squeezes {
    /// `host`, of `cores` millicores, read `load` at `now`: the window since its reading before
    /// is kept with its squeeze, when the two make a window ([`NodeLoad::busy_millicores_since`]:
    /// the same agent's, its sequence and counters forward). Windows an hour older than this one
    /// go.
    pub(in crate::sizes) fn heard(
        &mut self,
        host: &HostId,
        load: &NodeLoad,
        cores: u64,
        now: FarmTime,
    ) {
        let at = now.as_millis();
        let kept = NodeLoad {
            seq: load.seq,
            mono_usec: load.mono_usec,
            cpu_usage_usec: load.cpu_usage_usec,
            cpu_pressure_some_total_usec: load.cpu_pressure_some_total_usec,
            ..NodeLoad::default()
        };
        let entry = self.hosts.entry(host.clone()).or_default();
        entry.cores = cores;
        let Some((from_ms, earlier)) = entry.last.replace((at, kept)) else {
            return;
        };
        let Some(busy) = load.busy_millicores_since(&earlier) else {
            return;
        };
        let demand = load.demand_millicores_since(&earlier, busy);
        let windows = &mut entry.windows;
        windows.push_back(Window {
            from_ms,
            to_ms: at,
            permille: squeeze(demand, cores),
        });
        while windows.len() > MOST_WINDOWS
            || windows.front().is_some_and(|w| w.to_ms + KEEP_MS < at)
        {
            windows.pop_front();
        }
    }

    /// `host` is forgotten: its windows go.
    pub(in crate::sizes) fn forget(&mut self, host: &HostId) {
        self.hosts.remove(host);
    }

    /// The squeeze of the run `job` recorded, when it ran on a host this server heard: the
    /// windows of its host that overlap its run, which ended when its result was recorded and
    /// lasted its CPU series' run time. `None` for a job with no host, no result or no series.
    pub(in crate::sizes) fn of(&self, job: &JobRecord) -> Option<Squeeze> {
        let host = self.hosts.get(job.host.as_ref()?)?;
        let result = job.result.as_ref()?;
        let run_ms = result.cpu_series.as_ref()?.run_usec / 1_000;
        let end_ms = millis(result.timing.ended_at.as_duration());
        let start_ms = end_ms.saturating_sub(run_ms);
        let windows = host
            .windows
            .iter()
            .filter(|w| (w.to_ms > start_ms) & (w.from_ms < end_ms) & (w.permille > ONE))
            .copied()
            .collect();
        Some(Squeeze {
            start_ms,
            cores: host.cores,
            windows,
        })
    }
}

/// How far over its cores the host of the run `read` recorded was over that run, in thousandths,
/// as `squeeze` read it: the windows' squeezes weighted by how much of the run's seconds
/// ([`Read::secs`], at least one) each covers, 1 where none does; 1 for a run whose host this
/// server never heard (`None`). The check line logs it beside the mean the class learned.
pub(super) fn permille(squeeze: Option<&Squeeze>, read: &Read) -> u64 {
    squeeze.map_or(ONE, |squeeze| squeeze.over(0, read.secs().max(1)))
}

impl JobSizes {
    /// `host`, of `cores` millicores, read `load` at `now`: the window since its reading before
    /// is kept, which the runs that ran in it are learned by ([`Squeezes::heard`]).
    pub(crate) fn host_read(&mut self, host: &HostId, load: &NodeLoad, cores: u64, now: FarmTime) {
        self.squeezes.heard(host, load, cores, now);
    }

    /// `host` is forgotten, and the windows its readings showed with it.
    pub(crate) fn host_forgotten(&mut self, host: &HostId) {
        self.squeezes.forget(host);
    }
}

/// The windows over a run in which its host was over its cores, and when the run started, in
/// milliseconds of farm time.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(in crate::sizes) struct Squeeze {
    start_ms: u64,
    /// The cores of the run's host, in millicores: no point is raised above them
    /// ([`Squeeze::demand`]).
    cores: u64,
    windows: Vec<Window>,
}

impl Squeeze {
    /// The squeeze over the `len` seconds of the run from second `start`, in thousandths:
    /// the windows' squeezes weighted by how much of the span each covers, 1 where none does.
    fn over(&self, start: u64, len: u64) -> u64 {
        let from = self.start_ms + start * 1_000;
        let to = from + len * 1_000;
        let mut weighed = 0u128;
        let mut covered = 0u64;
        for window in &self.windows {
            let overlap = window
                .to_ms
                .min(to)
                .saturating_sub(window.from_ms.max(from));
            weighed += u128::from(overlap) * u128::from(window.permille);
            covered += overlap;
        }
        // Windows heard from one host do not overlap, so they cover at most the span.
        let rest = (to - from).saturating_sub(covered);
        weighed += u128::from(rest) * u128::from(ONE);
        u64::try_from(weighed / u128::from((to - from).max(1))).unwrap_or(MOST_PERMILLE)
    }

    /// The most a run on the host could use, in sixteenths of a core (the unit of a CPU series):
    /// the host's cores.
    fn most(&self) -> u64 {
        self.cores.saturating_mul(SIXTEENTHS) / 1_000
    }

    /// The squeeze `permille` a point of `value` (sixteenths of a core) is read at, held so that
    /// it asks no more than the host's cores ([`Squeeze::most`]): a run that got every core asked
    /// no more than it got, and one that got half of them asked them all at most. Never below 1:
    /// a point recorded above the cores (or on a host of unknown cores) is learned as recorded.
    fn held(&self, value: u64, permille: u64) -> u64 {
        let most = self.most();
        if value.saturating_mul(permille) <= most.saturating_mul(ONE) {
            return permille;
        }
        (most.saturating_mul(ONE) / value).max(ONE)
    }

    /// The series `read` would have been on a host with room for it (the module docs): each
    /// point times the squeeze over its seconds, over those seconds divided by it, put back on
    /// points of `read`'s granularity, the last one covering what is left. A run its host never
    /// squeezed answers `None`: it is learned as recorded.
    pub(super) fn demand(&self, read: &Read) -> Option<Read> {
        let g = u64::from(read.granularity_secs.max(1));
        let n = read.points.len() as u64;
        // The spans `js_sizing` reads the points over: `g` seconds each, the last up to the run
        // rounded up to a whole second, at least one second and at most a point.
        let spans: Vec<(u64, u64, u64)> = (0..n)
            .map(|i| {
                let start = i * g;
                let len = match i + 1 == n {
                    true => read.run_usec.div_ceil(1_000_000).clamp(start + 1, n * g) - start,
                    false => g,
                };
                let value = u64::from(read.points[i as usize]);
                (len, value, self.held(value, self.over(start, len)))
            })
            .collect();
        if spans.iter().all(|&(_, _, permille)| permille == ONE) {
            return None;
        }
        // In milliseconds of the run as it would have been: each span lasts `len` seconds over
        // its squeeze and holds `value x len` of work.
        let lasts: Vec<u64> = spans
            .iter()
            .map(|&(len, _, permille)| len * 1_000 * ONE / permille)
            .collect();
        let run_ms: u64 = lasts.iter().sum();
        let point_ms = g * 1_000;
        // The work of each new point: each span's spread evenly over its milliseconds, which
        // end within the run, so within the last point.
        let mut work = vec![0u128; usize::try_from(run_ms.div_ceil(point_ms)).unwrap_or(0)];
        let mut from = 0;
        for (&(len, value, _), &last) in spans.iter().zip(&lasts) {
            let to = from + last;
            let mut t = from;
            while t < to {
                let point = t / point_ms;
                let upto = ((point + 1) * point_ms).min(to);
                work[point as usize] +=
                    u128::from(value * len * 1_000) * u128::from(upto - t) / u128::from(last);
                t = upto;
            }
            from = to;
        }
        // No point is read above the host's cores (or the run's highest recorded point, where a
        // reading put that above them): a span its rounding shortened stays within them.
        let recorded = read.points.iter().copied().max().unwrap_or(0);
        let top = u32::try_from(self.most()).unwrap_or(u32::MAX).max(recorded);
        let points = work.iter().enumerate().map(|(i, work)| {
            // The last point covers what is left of the run.
            let covers = u128::from(point_ms.min(run_ms - i as u64 * point_ms));
            u32::try_from((work + covers / 2) / covers).map_or(top, |point| point.min(top))
        });
        let points = points.collect();
        Some(Read {
            granularity_secs: read.granularity_secs,
            points,
            run_usec: run_ms * 1_000,
            partial: read.partial,
        })
    }
}

#[cfg(test)]
#[path = "sizes_profile_demand_tests.rs"]
mod tests;
