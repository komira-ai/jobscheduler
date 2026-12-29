//! The backfill and aging measures on walks given by hand: each figure of the report is the one
//! the module's doc defines, worked out by hand for the walks below.

use std::collections::BTreeMap;

use js_jobs::JobId;
use js_sched_placer::engine::last_walk::{Backfilled, Hold, LastWalk};
use js_sizing::JobCurve;

use super::super::replay::{MIB, Placed, host_id, job_id};
use super::{AgingReport, BackfillReport, Watch, Watched};

const GIB: u64 = 1024 * MIB;
const TICK_MS: u64 = 5_000;

/// A walk that held `held` (host, run held for, start told) and backfilled `behind` (run, host,
/// run held for).
fn walk(held: &[(usize, usize, u64)], behind: &[(usize, usize, usize)]) -> LastWalk {
    LastWalk {
        held: held
            .iter()
            .map(|&(host, run, start_ms)| {
                let hold = Hold {
                    job: job_id(run),
                    start_ms,
                };
                (host_id(host), hold)
            })
            .collect(),
        backfilled: behind
            .iter()
            .map(|&(run, host, held_for)| Backfilled {
                job: job_id(run),
                host: host_id(host),
                held_for: job_id(held_for),
            })
            .collect(),
    }
}

/// A host's sum: each run with its term.
fn sum(terms: &[(usize, JobCurve)]) -> Option<Vec<(JobId, JobCurve)>> {
    Some(
        terms
            .iter()
            .map(|(run, curve)| (job_id(*run), curve.clone()))
            .collect(),
    )
}

/// Runs placed on `host` at `placed_ms` that end at `ends_ms`, each with its run.
fn placed(runs: &[(usize, usize, u64, u64)]) -> BTreeMap<usize, Placed> {
    runs.iter()
        .map(|&(run, host, placed_ms, ends_ms)| {
            let at = Placed {
                host,
                placed_ms,
                started_ms: placed_ms,
                ends_ms,
            };
            (run, at)
        })
        .collect()
}

/// Three hosts, a pass at 0, 10 s and 30 s, the replay stopping at 100 s.
///
/// - host 1 (12 GiB) is held for run 1 from 20 s; run 2 is placed behind it, its curve 2 GiB to
///   20 s, and it runs to 45 s. Run 1 is placed at 30 s: told 20 s, it waited 10 s past the later
///   of its start and run 2's curve's end, while run 2 still ran. At 10 s run 2 is charged its
///   2 GiB, what it was admitted at; at 30 s, past its curve, it is charged its flat 4 GiB against
///   the 0 it was admitted at, and with run 1's 10 GiB the host's 14 GiB is above its 12.
/// - host 2 (100 GiB) is held for run 3 from 10 s; run 4 behind it, its curve 1 GiB to 5 s, runs
///   to 200 s. Run 3 is never placed: the stop at 100 s delays it 90 s. The walk at 10 s sums no
///   host 2; at 30 s run 4 is charged 1 GiB past its curve's end.
/// - host 3 (100 GiB) is held for run 5 from 50 s; run 6 behind it, its curve 1 GiB to 60 s, ends
///   at 40 s: it does not over-run, and run 5, placed at 30 s before its start, waited for nothing.
///   Run 6 is charged at 30 s just what it was admitted at.
#[test]
fn three_held_runs_two_delayed_and_two_hosts_charged_above_their_admitted_sums() {
    let mut watch = Watch::new(TICK_MS, vec![12 * GIB, 100 * GIB, 100 * GIB]);
    let hosts = [host_id(0), host_id(1), host_id(2)];
    let flat = |value| JobCurve::held(value, 3_600_000);
    let runs = placed(&[(2, 0, 0, 45_000), (4, 1, 0, 200_000), (6, 2, 0, 40_000)]);
    watch.saw(
        (
            0,
            &walk(
                &[(0, 1, 20_000), (1, 3, 10_000), (2, 5, 50_000)],
                &[(2, 0, 1), (4, 1, 3), (6, 2, 5)],
            ),
            &hosts,
        ),
        vec![
            sum(&[(2, JobCurve::held(2 * GIB, 20_000))]),
            sum(&[(4, JobCurve::held(GIB, 5_000))]),
            sum(&[(6, JobCurve::held(GIB, 60_000))]),
        ],
        &[(2, 0), (4, 1), (6, 2)],
        &runs,
    );
    watch.saw(
        (10_000, &walk(&[], &[]), &hosts),
        vec![
            sum(&[(2, JobCurve::held(2 * GIB, 10_000))]),
            None,
            sum(&[(6, JobCurve::held(GIB, 50_000))]),
        ],
        &[],
        &runs,
    );
    watch.saw(
        (30_000, &walk(&[], &[]), &hosts),
        vec![
            sum(&[(1, flat(10 * GIB)), (2, flat(4 * GIB))]),
            sum(&[(4, flat(GIB))]),
            sum(&[(5, flat(GIB)), (6, JobCurve::held(GIB, 30_000))]),
        ],
        &[(1, 0), (5, 2)],
        &runs,
    );
    let watched = watch.report(100_000);
    assert_eq!(
        watched,
        Watched {
            backfill: BackfillReport {
                held_runs: 3,
                behind_runs: 3,
                backfilled: 3,
                overran: 2,
                late_runs: 2,
                delayed_runs: 2,
                delayed_secs: 100,
                most_delayed_secs: 90,
                delayed_over_60s: 1,
                delayed_over_600s: 0,
            },
            aging: AgingReport {
                admissions: 5,
                exceeded: 2,
                over_host_secs: 10,
                most_over_bytes: 4 * GIB,
                over_byte_secs: 25 * GIB,
                past_end_host_secs: 10,
                most_past_end_bytes: 4 * GIB,
                charged_over_capacity_host_secs: 5,
            },
        }
    );
    assert_eq!(
        watched.to_string(),
        "backfill: 3 runs held a host, 3 with runs placed behind them (3 runs, 2 over-ran their \
         memory curve); 2 placed after a start told them; 2 delayed by a run behind that over-ran: \
         100 s in all, at most 90 s, 1 over 60 s, 0 over 600 s\n\
         aging: 5 admissions, 2 later charged above their sum; 10 host-s above, at most 4096 MiB, \
         25 GiB-s in all; 10 host-s with runs past their admitted term's end charged, at most \
         4096 MiB; 5 host-s charged above the memory booked\n"
    );
}

/// A held run delayed exactly 60 s is not counted over 60 s; one delayed 601 s is counted over
/// both 60 s and 600 s.
#[test]
fn a_delay_of_60_s_is_not_over_60_s_and_one_of_601_s_is_over_600_s() {
    let mut watch = Watch::new(TICK_MS, vec![100 * GIB, 100 * GIB]);
    let hosts = [host_id(0), host_id(1)];
    let runs = placed(&[(2, 0, 0, 1_000_000), (4, 1, 0, 1_000_000)]);
    let curve = || JobCurve::held(GIB, 1_000);
    watch.saw(
        (
            0,
            &walk(&[(0, 1, 0), (1, 3, 0)], &[(2, 0, 1), (4, 1, 3)]),
            &hosts,
        ),
        vec![sum(&[(2, curve())]), sum(&[(4, curve())])],
        &[(2, 0), (4, 1)],
        &runs,
    );
    watch.saw(
        (61_000, &walk(&[], &[]), &hosts),
        vec![None, None],
        &[(1, 0)],
        &runs,
    );
    watch.saw(
        (602_000, &walk(&[], &[]), &hosts),
        vec![None, None],
        &[(3, 1)],
        &runs,
    );
    let backfill = watch.report(602_000).backfill;
    assert_eq!(
        backfill,
        BackfillReport {
            held_runs: 2,
            behind_runs: 2,
            backfilled: 2,
            overran: 2,
            late_runs: 2,
            delayed_runs: 2,
            delayed_secs: 661,
            most_delayed_secs: 601,
            delayed_over_60s: 1,
            delayed_over_600s: 1,
        }
    );
}
