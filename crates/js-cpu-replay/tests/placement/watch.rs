//! What the replay reads of the placer's own walks after each pass (`SchedPlacer::last_walk` and
//! `SchedPlacer::memory_terms`, of its `test-support` feature), and what it measures by them
//! (`docs/design/placement-replay.md`, section 3, "Backfill and aging"). The gate holds none of
//! these figures: they say how much two effects of the memory charge weigh on the recorded runs.
//!
//! **Backfill.** Each job a walk placed on a host it held for a job ahead of it is backfilled
//! behind that job. The walk counts it on the host's memory sum by its memory curve, which ends
//! where its class's runs end; it over-runs when its recorded run ends after that. A held job is
//! delayed by a backfilled job behind it when it is placed after the start the walk told it at
//! that walk while the backfilled job ran past its curve's end: the delay is the time from the
//! later of the start told and the curve's end to the earlier of the held job's placement and the
//! backfilled job's end, the most over the jobs backfilled behind it. A held job still waiting when
//! the replay stops counts as placed then.
//!
//! **Aging.** At each pass that places a job on a host, the host's memory sum is the sum the host
//! admitted against: each job's term from that walk on, the readings' correction left out. At each
//! pass after it, up to the next that places a job there, each job of that sum still in the host's
//! sum is charged its term now. The host's later charged sum exceeds the sum it admitted against
//! when those terms now add up to more than the admitted terms at the same time; the part of it
//! charged to jobs whose admitted term had ended by then (an own class's job past its class's
//! runs) is counted apart. Also the host-seconds the host's whole charge now, every job's term at
//! its age, stood above the memory it books.

use std::collections::BTreeMap;

use js_jobs::JobId;
use js_sched_placer::engine::last_walk::LastWalk;
use js_sched_placer::place::SchedPlacer;
use js_sizing::JobCurve;
use js_types::HostId;

use super::replay::{MIB, Placed, run_index};

/// What the backfill measure found.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct BackfillReport {
    /// The runs some walk held a host for.
    pub(crate) held_runs: u64,
    /// The held runs some walk placed a run behind, on the host it held for them.
    pub(crate) behind_runs: u64,
    /// The runs placed behind a held run.
    pub(crate) backfilled: u64,
    /// Of those, the runs whose recorded run ended after their memory curve's end.
    pub(crate) overran: u64,
    /// The held runs with a run behind them that were placed after a start a walk told them.
    pub(crate) late_runs: u64,
    /// The held runs delayed by a run behind them that over-ran (the module's doc).
    pub(crate) delayed_runs: u64,
    /// Their delays, in seconds, added up.
    pub(crate) delayed_secs: u64,
    /// The longest of their delays, in seconds.
    pub(crate) most_delayed_secs: u64,
    /// The held runs delayed by more than 60 s.
    pub(crate) delayed_over_60s: u64,
    /// The held runs delayed by more than 600 s.
    pub(crate) delayed_over_600s: u64,
}

/// What the aging measure found.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct AgingReport {
    /// The passes that placed a run on a host, over every host.
    pub(crate) admissions: u64,
    /// Of those, the admissions whose sum the host's later charged sum exceeded at some pass
    /// before the next admission there.
    pub(crate) exceeded: u64,
    /// The host-seconds the later charged sum stood above the sum admitted against.
    pub(crate) over_host_secs: u64,
    /// The most it stood above, in bytes.
    pub(crate) most_over_bytes: u64,
    /// How far above it stood, in byte-seconds, added up over every host.
    pub(crate) over_byte_secs: u64,
    /// The host-seconds part of the excess was charged to runs whose admitted term had ended.
    pub(crate) past_end_host_secs: u64,
    /// The most charged at once to runs whose admitted term had ended, in bytes.
    pub(crate) most_past_end_bytes: u64,
    /// The host-seconds a host's whole charge now stood above the memory it books.
    pub(crate) charged_over_capacity_host_secs: u64,
}

/// What the replay read of the placer's walks.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct Watched {
    /// The backfill.
    pub(crate) backfill: BackfillReport,
    /// The aging of the sums hosts admitted against.
    pub(crate) aging: AgingReport,
}

/// A run placed behind a held run, as the walk that placed it saw it.
#[derive(Clone, Copy, Debug)]
struct Behind {
    /// The start the walk told the held run, in milliseconds since the origin.
    promised_ms: u64,
    /// Where the backfilled run's memory curve ended, in milliseconds since the origin.
    curve_end_ms: u64,
    /// When the backfilled run really ends.
    ends_ms: u64,
}

impl Behind {
    /// How long this backfilled run's over-run delayed a held run placed at `placed_ms`.
    fn delay_ms(&self, placed_ms: u64) -> u64 {
        let from = self.promised_ms.max(self.curve_end_ms);
        let to = placed_ms.min(self.ends_ms);
        to.saturating_sub(from)
    }
}

/// A host's sum at the last pass that placed a run there.
#[derive(Clone, Debug)]
struct Admitted {
    /// When, in milliseconds since the origin.
    at_ms: u64,
    /// Each job's term from then on.
    terms: BTreeMap<JobId, JobCurve>,
    /// Whether a later charged sum has exceeded it.
    exceeded: bool,
}

/// The two measures while the replay runs.
pub(crate) struct Watch {
    tick_ms: u64,
    capacities: Vec<u64>,
    /// The runs some walk held a host for.
    held: BTreeMap<usize, bool>,
    /// The runs placed behind each held run not placed yet, by the held run.
    behind: BTreeMap<usize, Vec<Behind>>,
    admitted: Vec<Option<Admitted>>,
    report: Watched,
}

impl Watch {
    /// The measures of a replay at a tick of `tick_ms`, on hosts that book `capacities` of
    /// memory.
    pub(crate) fn new(tick_ms: u64, capacities: Vec<u64>) -> Self {
        Self {
            tick_ms,
            admitted: vec![None; capacities.len()],
            capacities,
            held: BTreeMap::new(),
            behind: BTreeMap::new(),
            report: Watched::default(),
        }
    }

    /// The pass at `ms` placed `new`, each run with its host, the replay holding `placed`: reads
    /// what the walk held, backfilled and charged on `hosts`.
    pub(crate) fn walked(
        &mut self,
        (ms, placer, hosts): (u64, &SchedPlacer, &[HostId]),
        new: &[(usize, usize)],
        placed: &BTreeMap<usize, Placed>,
    ) {
        let walk = placer.last_walk();
        let terms = hosts.iter().map(|host| placer.memory_terms(host)).collect();
        self.saw((ms, &walk, hosts), terms, new, placed);
    }

    /// The pass at `ms` held and backfilled `walk` and charged `terms` on `hosts` (each host's
    /// jobs with their terms, `None` where the walk summed none), placing `new`, the replay holding
    /// `placed`: [`Watch::walked`] with what it read of the placer.
    fn saw(
        &mut self,
        (ms, walk, hosts): (u64, &LastWalk, &[HostId]),
        terms: Vec<Option<Vec<(JobId, JobCurve)>>>,
        new: &[(usize, usize)],
        placed: &BTreeMap<usize, Placed>,
    ) {
        for (run, _) in new {
            self.resolve(*run, ms);
        }
        for hold in walk.held.values() {
            self.held.entry(run_index(&hold.job)).or_insert(false);
        }
        for backfilled in &walk.backfilled {
            let host = hosts.iter().position(|host| *host == backfilled.host);
            let curve = host
                .and_then(|host| terms[host].as_ref())
                .and_then(|terms| terms.iter().find(|(job, _)| *job == backfilled.job));
            let start_ms = walk
                .held
                .get(&backfilled.host)
                .map_or(0, |hold| hold.start_ms);
            let run = run_index(&backfilled.job);
            let behind = Behind {
                promised_ms: ms + start_ms,
                curve_end_ms: ms + curve.map_or(0, |(_, curve)| curve.end_ms()),
                ends_ms: placed.get(&run).map_or(ms, |at| at.ends_ms),
            };
            let report = &mut self.report.backfill;
            report.backfilled += 1;
            report.overran += u64::from(behind.ends_ms > behind.curve_end_ms);
            let held = run_index(&backfilled.held_for);
            self.held.insert(held, true);
            self.behind.entry(held).or_default().push(behind);
        }
        for (host, terms) in terms.into_iter().enumerate() {
            let placed_here = new.iter().any(|(_, on)| *on == host);
            self.aged(host, ms, terms, placed_here);
        }
    }

    /// The held run `run` was placed at `ms`: what the runs behind it did to it.
    fn resolve(&mut self, run: usize, ms: u64) {
        let Some(behind) = self.behind.remove(&run) else {
            return;
        };
        let report = &mut self.report.backfill;
        report.late_runs += u64::from(behind.iter().any(|at| ms > at.promised_ms));
        let delay = behind.iter().map(|at| at.delay_ms(ms)).max().unwrap_or(0) / 1000;
        if delay > 0 {
            report.delayed_runs += 1;
            report.delayed_secs += delay;
            report.most_delayed_secs = report.most_delayed_secs.max(delay);
            report.delayed_over_60s += u64::from(delay > 60);
            report.delayed_over_600s += u64::from(delay > 600);
        }
    }

    /// Host `host`'s sum at the pass at `ms` (`None`: the walk had none), against the sum it
    /// admitted against; a new admission when `placed_here`.
    fn aged(
        &mut self,
        host: usize,
        ms: u64,
        terms: Option<Vec<(JobId, JobCurve)>>,
        placed_here: bool,
    ) {
        let Some(terms) = terms else {
            return;
        };
        let tick_secs = self.tick_ms / 1000;
        let report = &mut self.report.aging;
        let now: u64 = terms.iter().map(|(_, curve)| curve.value_at(0)).sum();
        if now > self.capacities[host] {
            report.charged_over_capacity_host_secs += tick_secs;
        }
        if let Some(admitted) = &mut self.admitted[host] {
            let since = ms - admitted.at_ms;
            let (mut later, mut then, mut past_end) = (0u64, 0u64, 0u64);
            for (job, curve) in &terms {
                if let Some(was) = admitted.terms.get(job) {
                    let charged = curve.value_at(0);
                    later += charged;
                    then += was.value_at(since);
                    if since >= was.end_ms() {
                        past_end += charged;
                    }
                }
            }
            if later > then {
                let over = later - then;
                admitted.exceeded = true;
                report.over_host_secs += tick_secs;
                report.most_over_bytes = report.most_over_bytes.max(over);
                report.over_byte_secs += over * tick_secs;
                if past_end > 0 {
                    report.past_end_host_secs += tick_secs;
                    report.most_past_end_bytes = report.most_past_end_bytes.max(past_end);
                }
            }
        }
        if placed_here {
            let ended = self.admitted[host].take();
            report.exceeded += u64::from(ended.is_some_and(|ended| ended.exceeded));
            report.admissions += 1;
            self.admitted[host] = Some(Admitted {
                at_ms: ms,
                terms: terms.into_iter().collect(),
                exceeded: false,
            });
        }
    }

    /// What the measures found, the replay having stopped at `ms`.
    pub(crate) fn report(mut self, ms: u64) -> Watched {
        let waiting: Vec<usize> = self.behind.keys().copied().collect();
        for run in waiting {
            self.resolve(run, ms);
        }
        let ended = self.admitted.iter().flatten();
        self.report.aging.exceeded += ended.filter(|ended| ended.exceeded).count() as u64;
        let backfill = &mut self.report.backfill;
        backfill.held_runs = self.held.len() as u64;
        backfill.behind_runs = self.held.values().filter(|behind| **behind).count() as u64;
        self.report
    }
}

impl std::fmt::Display for Watched {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let b = &self.backfill;
        writeln!(
            f,
            "backfill: {} runs held a host, {} with runs placed behind them ({} runs, {} over-ran \
             their memory curve); {} placed after a start told them; {} delayed by a run behind \
             that over-ran: {} s in all, at most {} s, {} over 60 s, {} over 600 s",
            b.held_runs,
            b.behind_runs,
            b.backfilled,
            b.overran,
            b.late_runs,
            b.delayed_runs,
            b.delayed_secs,
            b.most_delayed_secs,
            b.delayed_over_60s,
            b.delayed_over_600s
        )?;
        let a = &self.aging;
        writeln!(
            f,
            "aging: {} admissions, {} later charged above their sum; {} host-s above, at most {} \
             MiB, {} GiB-s in all; {} host-s with runs past their admitted term's end charged, at \
             most {} MiB; {} host-s charged above the memory booked",
            a.admissions,
            a.exceeded,
            a.over_host_secs,
            a.most_over_bytes / MIB,
            a.over_byte_secs / (MIB * 1024),
            a.past_end_host_secs,
            a.most_past_end_bytes / MIB,
            a.charged_over_capacity_host_secs
        )
    }
}

#[cfg(test)]
#[path = "watch_tests.rs"]
mod tests;
