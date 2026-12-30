//! The gate: a replay's report held to the baseline checked in beside the runs
//! (`docs/design/placement-replay.md`, section 4).
//!
//! - No host's real memory may stand above its capacity (the memory it offers, its `MemTotal` on a
//!   host with no cap; swap is not room) for longer than the baseline's `over_memory_host_secs`,
//!   over every host, with no tolerance: the baseline holds what the placer on main already does
//!   there, as a debt no change may grow; less than it fails too, until the change that pays it
//!   writes the new figure.
//! - No host's real memory may stand above its capacity plus its swap for longer than the
//!   baseline's `over_swap_host_secs`, over every host: a host there thrashes. It is held as the
//!   time above capacity is, and is none when the baseline does not name it.
//! - The replay may not have stopped for its queue: more runs waiting at once than its bound is a
//!   placer that keeps runs waiting far past any baseline.
//! - The under-booking run-seconds may move from the baseline by at most their tolerance, either
//!   way. Worse fails: the change keeps runs waiting while a host had room. Better by more than the
//!   tolerance fails too, as the coverage ratchet does: the pull request that improves them writes
//!   the new figures into the baseline, so the next change is held to them.
//!
//! The baseline is a text file: `#` lines are comments, and every other line is a figure's name
//! and its value, separated by a space, one per figure of [`Report::figures`]; a figure named on
//! two lines is refused.

use std::collections::BTreeMap;

use super::measure::Report;

/// The figure of the time hosts' real memory stood above their capacity, which the gate holds to
/// its baseline exactly and every baseline names.
pub(crate) const OVER_MEMORY: &str = "over_memory_host_secs";

/// The figures the gate holds to their baseline within a tolerance: a share of the baseline, in
/// thousandths, and a floor in the figure's unit.
pub(crate) const HELD: [(&str, Tolerance); 1] = [(
    "room_job_secs",
    Tolerance {
        permille: 50,
        floor: 3600,
    },
)];

/// How far a held figure may move from its baseline: the larger of a share of the baseline and a
/// floor.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Tolerance {
    /// The share of the baseline, in thousandths.
    pub(crate) permille: u64,
    /// The floor, in the figure's unit.
    pub(crate) floor: u64,
}

impl Tolerance {
    /// How far a figure whose baseline is `baseline` may move.
    pub(crate) fn of(self, baseline: u64) -> u64 {
        (baseline * self.permille / 1000).max(self.floor)
    }
}

/// The figures of a baseline file, by name.
///
/// # Errors
/// The line that is neither a comment nor a name and a number, or that names a figure a line
/// above it already named: a second line would hide the first.
pub(crate) fn parse(text: &str) -> Result<BTreeMap<String, u64>, String> {
    let mut figures = BTreeMap::new();
    // The line each figure is named on.
    let mut named: BTreeMap<String, usize> = BTreeMap::new();
    for (at, line) in text.lines().enumerate() {
        if line.starts_with('#') || line.trim().is_empty() {
            continue;
        }
        let figure = line
            .split_once(' ')
            .and_then(|(name, value)| Some((name.to_owned(), value.parse().ok()?)));
        let (name, value) = figure.ok_or(format!("line {}: not a name and a number", at + 1))?;
        if let Some(first) = named.insert(name.clone(), at + 1) {
            return Err(format!(
                "line {}: {name} is named a second time, first on line {first}",
                at + 1
            ));
        }
        figures.insert(name, value);
    }
    Ok(figures)
}

/// The figures of `report` as a baseline file writes them, under `comment`.
pub(crate) fn write(report: &Report, comment: &str) -> String {
    let mut text: String = comment.lines().map(|line| format!("# {line}\n")).collect();
    for (name, value) in report.figures() {
        text.push_str(&format!("{name} {value}\n"));
    }
    text
}

/// Why `report` does not pass against `baseline`: one line per failure, none when it passes.
pub(crate) fn judge(report: &Report, baseline: &BTreeMap<String, u64>) -> Vec<String> {
    let mut failures = Vec::new();
    let thrashed = report.over_swap_secs();
    let owed = baseline.get("over_swap_host_secs").copied().unwrap_or(0);
    if thrashed < owed {
        failures.push(format!(
            "over_swap_host_secs: {thrashed}, less than the baseline's {owed}: write the new \
             figures into the baseline"
        ));
    }
    for (index, host) in report.hosts.iter().enumerate() {
        if thrashed > owed && host.over_swap_secs > 0 {
            failures.push(format!(
                "host-{}: its runs' real memory stood above its capacity plus its swap for {} s, \
                 at most {} MiB above: the host thrashes",
                index + 1,
                host.over_swap_secs,
                host.most_over_swap_bytes >> 20
            ));
        }
    }
    let dropped = report
        .profiles
        .filter(|profiles| profiles.released + profiles.evicted + profiles.over_budget_total > 0);
    if let Some(profiles) = dropped {
        failures.push(format!(
            "the placer let go {} class profiles ({} released, {} evicted) and held more than its \
             budget {} times: the classes the replay places do not fit the bound the server applies, \
             and a class let go books flat",
            profiles.released + profiles.evicted,
            profiles.released,
            profiles.evicted,
            profiles.over_budget_total
        ));
    }
    if let Some(ms) = report.overflowed_ms {
        failures.push(format!(
            "{} runs waited at once at {} UTC, past the replay's bound, and it stopped there: \
             the placer keeps runs waiting",
            report.most_waiting,
            super::measure::utc(report.origin_ms, ms)
        ));
    }
    let above = report.over_memory_secs();
    match baseline.get(OVER_MEMORY).copied() {
        None => failures.push(format!("{OVER_MEMORY}: the baseline has no figure")),
        Some(owed) if above < owed => failures.push(format!(
            "{OVER_MEMORY}: {above}, less than the baseline's {owed}: write the new figures into \
             the baseline"
        )),
        Some(owed) => {
            let over = report.hosts.iter().enumerate();
            for (index, host) in over.filter(|(_, host)| above > owed && host.over_memory_secs > 0)
            {
                failures.push(format!(
                    "host-{}: its runs' real memory stood above its capacity for {} s, at most {} \
                     MiB above ({OVER_MEMORY} {above} against the baseline's {owed})",
                    index + 1,
                    host.over_memory_secs,
                    host.most_over_memory_bytes >> 20
                ));
            }
        }
    }
    let figures: BTreeMap<&str, u64> = report.figures().into_iter().collect();
    for (name, tolerance) in HELD {
        let Some(&base) = baseline.get(name) else {
            failures.push(format!("{name}: the baseline has no figure"));
            continue;
        };
        let now = figures[name];
        let allowed = tolerance.of(base);
        if now > base + allowed {
            failures.push(format!(
                "{name}: {now}, worse than the baseline's {base} by more than {allowed}"
            ));
        } else if now + allowed < base {
            failures.push(format!(
                "{name}: {now}, better than the baseline's {base} by more than {allowed}: \
                 write the new figures into the baseline"
            ));
        }
    }
    failures
}
