//! The markdown of `pressure`.

use std::cmp::Reverse;
use std::fmt::Write as _;

use super::Hosts;
use super::blame::{Blamed, Tally};
use super::bound::{By, Host, MEASURED_P95, PRESSURE_MAX, PRESSURE_P95};
use super::samples::Sample;
use crate::predicted::cores;

/// A window shorter than this, in milliseconds, is said to be: the seven days the bound is
/// measured over.
const WEEK_MS: u64 = 7 * 24 * 3_600_000;

/// The header of the table of hosts.
const HOSTS_HEAD: &str = "| host | judged by | rows | rows without it | p95 | max | over 80% \
    | avg10 max | load1/cores p50 | load1/cores max | verdict |\n\
    |---|---|--:|--:|--:|--:|--:|--:|--:|--:|---|\n";

/// The header of a table of classes.
const CLASSES_HEAD: &str = "| class | minutes | runs | used core-s | booked core-s | used above \
    booked core-s |\n|---|--:|--:|--:|--:|--:|\n";

/// `value` with two decimals, `-` of none.
fn two(value: Option<f64>) -> String {
    value.map_or_else(|| "-".to_owned(), |value| format!("{value:.2}"))
}

/// The row of the table of hosts of `host`, named `name`.
fn host_row(out: &mut String, name: &str, host: &Host) {
    let (by, unit) = match host.by {
        By::Pressure => ("cpu some avg60", "%"),
        By::Measured => ("measured / capacity", ""),
        By::Nothing => ("no reading", ""),
    };
    let cell = |value: Option<f64>| match value {
        Some(_) => format!("{}{unit}", two(value)),
        None => two(value),
    };
    let over = match host.by {
        By::Pressure => host.over_max().to_string(),
        By::Measured | By::Nothing => "-".to_owned(),
    };
    let verdict = if host.passed() { "PASS" } else { "FAIL" };
    let _ = writeln!(
        out,
        "| {} | {by} | {} | {} | {} | {} | {over} | {} | {} | {} | {verdict} |",
        name.replace('|', "\\|"),
        host.rows,
        host.rows - host.readings.len(),
        cell(host.p95),
        cell(host.max),
        two(host.avg10_max),
        two(host.load.map(|load| load.0)),
        two(host.load.map(|load| load.1)),
    );
}

/// The section of the classes on each failed host, from `blamed`, `top` rows a host.
fn classes(out: &mut String, hosts: &Hosts<'_>, blamed: &Blamed, top: usize) {
    let _ = writeln!(
        out,
        "\n## Work on the hosts over the bound\n\n{} records, {} repeated, {} with no start and \
         no run time. Each failed host's samples at or above {PRESSURE_P95:.0}% (measured over \
         capacity: over {MEASURED_P95:.2}), the minute before each; per class the minutes it \
         ran in, its runs, the CPU they used and were booked there and the CPU used above the \
         booking, second by second.",
        blamed.records, blamed.duplicates, blamed.untimed,
    );
    if blamed.hosts.is_empty() {
        out.push_str("\nNo host failed with a sample over the percentile.\n");
    }
    for (name, tallies) in &blamed.hosts {
        let minutes = hosts
            .get(name.as_str())
            .map_or(0, |host| host.over().count());
        let ran: std::collections::BTreeSet<usize> = tallies
            .values()
            .flat_map(|tally| tally.samples.iter().copied())
            .collect();
        let _ = writeln!(
            out,
            "\n### {name}\n\n{minutes} minutes over; records ran in {} of them.\n",
            ran.len(),
        );
        let mut rows: Vec<(&String, &Tally)> = tallies.iter().collect();
        rows.sort_by_key(|(class, tally)| (Reverse(tally.over), Reverse(tally.used), *class));
        out.push_str(CLASSES_HEAD);
        for (class, tally) in rows.into_iter().take(top) {
            let class = match class.as_str() {
                "" => "(none)".to_owned(),
                named => named.replace('|', "\\|"),
            };
            let _ = writeln!(
                out,
                "| {class} | {} | {} | {} | {} | {} |",
                tally.samples.len(),
                tally.runs,
                cores(tally.used),
                cores(tally.booked),
                cores(tally.over),
            );
        }
    }
}

/// The report of `samples`, judged as `hosts`, with the classes of `blamed` when the records
/// were given, `top` classes a host.
pub(super) fn report(
    samples: &[Sample],
    hosts: &Hosts<'_>,
    blamed: Option<&Blamed>,
    top: usize,
) -> String {
    let mut out = String::from("# Host load\n\n");
    let first = samples.iter().min_by_key(|sample| sample.at_ms);
    let last = samples.iter().max_by_key(|sample| sample.at_ms);
    match first.zip(last) {
        Some((first, last)) => {
            let span = last.at_ms - first.at_ms;
            let _ = writeln!(
                out,
                "{} rows of {} hosts, {} to {} ({:.1} h).",
                samples.len(),
                hosts.len(),
                first.time,
                last.time,
                span as f64 / 3_600_000.0,
            );
            if span < WEEK_MS {
                out.push_str("The window is shorter than the 7 days the bound is measured over.\n");
            }
        }
        None => out.push_str("No rows.\n"),
    }
    let _ = writeln!(
        out,
        "\nThe bound: a host that reports its CPU pressure passes when the 95th percentile of its \
         `some avg60` is under {PRESSURE_P95:.0}% and no sample is over {PRESSURE_MAX:.0}%; one \
         that does not (a Mac) passes when the 95th percentile of its measured CPU over its \
         capacity is at most {MEASURED_P95:.2}; a host with neither fails. avg10 and load1 over \
         the cores are recorded and not judged.\n"
    );
    out.push_str(HOSTS_HEAD);
    for (name, host) in hosts {
        host_row(&mut out, name, host);
    }
    let failed = hosts.values().filter(|host| !host.passed()).count();
    let _ = match (hosts.len(), failed) {
        (0, _) => writeln!(out, "\nHost load: FAIL, no host has a row."),
        (all, 0) => writeln!(out, "\nHost load: PASS, {all} of {all} hosts."),
        (all, failed) => writeln!(out, "\nHost load: FAIL, {failed} of {all} hosts."),
    };
    if let Some(blamed) = blamed {
        classes(&mut out, hosts, blamed, top);
    }
    out
}
