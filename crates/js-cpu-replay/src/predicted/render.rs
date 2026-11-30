//! The markdown of `predicted`.

use std::cmp::Reverse;
use std::collections::BTreeMap;
use std::fmt::Write as _;

use js_types::CpuBasis;

use super::input::{Input, Run};
use super::judge::{HOST_SLOTS, Row, analyse};
use super::kinds;

/// Millicores (or millicore-seconds) as cores (core-seconds) with two decimals.
pub(crate) fn cores(milli: u64) -> String {
    let hundredths = milli.saturating_add(5) / 10;
    format!("{}.{:02}", hundredths / 100, hundredths % 100)
}

/// `part` of `whole` as a percentage with one decimal, `-` of nothing.
pub(super) fn percent(part: u64, whole: u64) -> String {
    (u128::from(part) * 1000)
        .checked_div(u128::from(whole))
        .map_or_else(
            || "-".to_owned(),
            |tenths| format!("{}.{}%", tenths / 10, tenths % 10),
        )
}

/// What the table of hosts holds of one host.
#[derive(Debug, Default)]
struct HostRow {
    placements: u64,
    cpu_judged: u64,
    cpu_short: u64,
    cpu_short_sum: u64,
    cpu_worst: u64,
    memory_judged: u64,
    memory_short: u64,
    memory_worst: u64,
}

/// What the table of classes holds of one class.
#[derive(Debug, Default)]
struct ClassRow {
    runs: u64,
    by_curve: u64,
    curve: u64,
    gated: u64,
    no_profile: u64,
    named: u64,
    used: u64,
    predicted: u64,
    seconds: u64,
    short: u64,
    spare: u64,
    memory: Option<(u64, u64)>,
    over: u64,
}

/// The label of each class name: the name, or `class 1`, `class 2` and so on in name order
/// when hidden.
fn labels(rows: &[Row<'_>], hide: bool) -> BTreeMap<String, String> {
    let names: std::collections::BTreeSet<&str> =
        rows.iter().map(|row| row.run.class.as_str()).collect();
    names
        .into_iter()
        .enumerate()
        .map(|(number, name)| {
            let label = if hide {
                format!("class {}", number + 1)
            } else {
                name.replace('|', "\\|")
            };
            (name.to_owned(), label)
        })
        .collect()
}

/// The `top` rows of `rows` with the most, ties by job id then attempt.
fn largest<T>(mut rows: Vec<(u64, &Run, T)>, top: usize) -> Vec<(u64, &Run, T)> {
    rows.sort_by(|a, b| {
        (Reverse(a.0), &a.1.job, a.1.attempt).cmp(&(Reverse(b.0), &b.1.job, b.1.attempt))
    });
    rows.truncate(top);
    rows
}

/// The report of `input`: the header, the table of hosts, of classes, of kind curves and the
/// `top` largest misses of each of four kinds. `hide_classes` names the classes `class 1`, `class 2` and so
/// on.
#[must_use]
pub fn report(input: &Input, top: usize, hide_classes: bool) -> String {
    let rows = analyse(input);
    let labels = labels(&rows, hide_classes);
    let label = |run: &Run| labels.get(run.class.as_str()).cloned().unwrap_or_default();
    let mut hosts = BTreeMap::<&str, HostRow>::new();
    let mut classes = BTreeMap::<&str, ClassRow>::new();
    for row in &rows {
        let host = hosts.entry(row.run.host.as_str()).or_default();
        host.placements += 1;
        if let Some(judged) = row.host_cpu {
            host.cpu_judged += HOST_SLOTS as u64;
            host.cpu_short += judged.short_slots;
            host.cpu_short_sum += judged.short_sum;
            host.cpu_worst = host
                .cpu_worst
                .max(judged.worst.map_or(0, |miss| miss.short));
        }
        if let Some(judged) = row.host_memory {
            host.memory_judged += HOST_SLOTS as u64;
            host.memory_short += judged.short_slots;
            host.memory_worst = host
                .memory_worst
                .max(judged.worst.map_or(0, |miss| miss.short));
        }
        let class = classes.entry(row.run.class.as_str()).or_default();
        class.runs += 1;
        class.by_curve += u64::from(row.prediction.cpu.booked_by_curve);
        match row.prediction.cpu.basis {
            CpuBasis::Curve(_) => class.curve += 1,
            CpuBasis::Gated(_) => class.gated += 1,
            CpuBasis::NoProfile => class.no_profile += 1,
            CpuBasis::Named => class.named += 1,
        }
        if let Some(cpu) = row.cpu {
            class.used += cpu.used;
            class.predicted += cpu.predicted;
            class.seconds += cpu.seconds;
            class.short += cpu.short;
            class.spare += cpu.spare;
        }
        if let Some(memory) = row.memory {
            class.over += u64::from(memory.short > 0);
            if class.memory.is_none_or(|(peak, _)| memory.peak > peak) {
                class.memory = Some((memory.peak, memory.predicted_at_peak));
            }
        }
    }
    let usable = |pick: fn(&Run) -> bool| input.runs.iter().filter(|run| pick(run)).count();
    let mut out = String::new();
    let _ = writeln!(
        out,
        "{} records ({} repeating a job's attempt, left out), {} with a prediction ({} \
         unreadable), {} with a usable CPU series, {} with a usable memory series",
        input.records,
        input.duplicates,
        rows.len(),
        input.unreadable,
        usable(|run| run.cpu.is_some()),
        usable(|run| run.memory.is_some()),
    );
    out.push_str(
        "Used by jobs counts only the jobs in the input with a series, so it is a lower bound of \
         a host's use and leaves out what no job owns, which the projection's residual includes.\n",
    );
    out.push_str(
        "\n## Per host\n\n| host | placements | CPU slots judged | CPU slots short | CPU short \
         core-s | worst CPU short (cores) | memory slots judged | memory slots short | worst \
         memory short (MiB) |\n|---|--:|--:|--:|--:|--:|--:|--:|--:|\n",
    );
    for (name, host) in &hosts {
        let _ = writeln!(
            out,
            "| {} | {} | {} | {} ({}) | {} | {} | {} | {} ({}) | {} |",
            name.replace('|', "\\|"),
            host.placements,
            host.cpu_judged,
            host.cpu_short,
            percent(host.cpu_short, host.cpu_judged),
            cores(host.cpu_short_sum * 2),
            cores(host.cpu_worst),
            host.memory_judged,
            host.memory_short,
            percent(host.memory_short, host.memory_judged),
            host.memory_worst,
        );
    }
    out.push_str(
        "\n## Per class\n\n| class | runs | by curve | curve | gated | no profile | named | mean \
         used (cores) | mean predicted (cores) | CPU short core-s | CPU spare core-s | peak \
         memory used (MiB) | predicted memory at the peak (MiB) | runs over memory |\n\
         |---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|\n",
    );
    for (name, class) in &classes {
        let mean = |total: u64| {
            total
                .checked_div(class.seconds)
                .map_or_else(|| "-".to_owned(), cores)
        };
        let (peak, predicted) = class.memory.map_or_else(
            || ("-".to_owned(), "-".to_owned()),
            |(peak, predicted)| (peak.to_string(), predicted.to_string()),
        );
        let _ = writeln!(
            out,
            "| {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {peak} | {predicted} | {} |",
            labels.get(*name).cloned().unwrap_or_default(),
            class.runs,
            class.by_curve,
            class.curve,
            class.gated,
            class.no_profile,
            class.named,
            mean(class.used),
            mean(class.predicted),
            cores(class.short),
            cores(class.spare),
            class.over,
        );
    }
    kinds::write(&mut out, &rows, &labels);
    out.push_str("\n## Largest misses\n");
    let jobs_cpu: Vec<_> = rows
        .iter()
        .filter_map(|row| row.cpu.map(|cpu| (cpu.short, row.run, cpu)))
        .filter(|(short, _, _)| *short > 0)
        .collect();
    out.push_str(
        "\n### Job CPU, by core-s used above the prediction\n\n| job | attempt | class | host | \
         short core-s | worst slot | used there (cores) | predicted there (cores) |\n\
         |---|--:|---|---|--:|--:|--:|--:|\n",
    );
    for (short, run, cpu) in largest(jobs_cpu, top) {
        let _ = writeln!(
            out,
            "| {} | {} | {} | {} | {} | {} | {} | {} |",
            run.job,
            run.attempt,
            label(run),
            run.host,
            cores(short),
            cpu.worst.slot,
            cores(cpu.worst.used),
            cores(cpu.worst.predicted),
        );
    }
    let jobs_memory: Vec<_> = rows
        .iter()
        .filter_map(|row| row.memory.map(|memory| (memory.short, row.run, memory)))
        .filter(|(short, _, _)| *short > 0)
        .collect();
    out.push_str(
        "\n### Job memory, by MiB used above the prediction\n\n| job | attempt | class | host | \
         short (MiB) | peak used (MiB) | predicted at the peak (MiB) |\n\
         |---|--:|---|---|--:|--:|--:|\n",
    );
    for (short, run, memory) in largest(jobs_memory, top) {
        let _ = writeln!(
            out,
            "| {} | {} | {} | {} | {short} | {} | {} |",
            run.job,
            run.attempt,
            label(run),
            run.host,
            memory.peak,
            memory.predicted_at_peak,
        );
    }
    let host_cpu: Vec<_> = rows
        .iter()
        .filter_map(|row| {
            let miss = row.host_cpu?.worst?;
            Some((miss.short, row.run, (miss, row.prediction.at_ms)))
        })
        .collect();
    out.push_str(
        "\n### Host CPU, by the worst slot's use above the projection\n\n| job | attempt | host \
         | at ms | slot | projected (cores) | used (cores) | short (cores) |\n\
         |---|--:|---|--:|--:|--:|--:|--:|\n",
    );
    for (short, run, (miss, at_ms)) in largest(host_cpu, top) {
        let _ = writeln!(
            out,
            "| {} | {} | {} | {} | {} | {} | {} | {} |",
            run.job,
            run.attempt,
            run.host,
            at_ms,
            miss.slot,
            cores(miss.projected),
            cores(miss.used),
            cores(short),
        );
    }
    let host_memory: Vec<_> = rows
        .iter()
        .filter_map(|row| {
            let miss = row.host_memory?.worst?;
            Some((miss.short, row.run, (miss, row.prediction.at_ms)))
        })
        .collect();
    out.push_str(
        "\n### Host memory, by the worst slot's use above the projection\n\n| job | attempt | \
         host | at ms | slot | projected (MiB) | used (MiB) | short (MiB) |\n\
         |---|--:|---|--:|--:|--:|--:|--:|\n",
    );
    for (short, run, (miss, at_ms)) in largest(host_memory, top) {
        let _ = writeln!(
            out,
            "| {} | {} | {} | {} | {} | {} | {} | {short} |",
            run.job, run.attempt, run.host, at_ms, miss.slot, miss.projected, miss.used,
        );
    }
    out
}
