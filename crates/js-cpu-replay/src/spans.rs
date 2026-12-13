//! `spans`: how far a memory slot's largest second stood above the mean of its seconds, and the
//! runs whose memory a class would not learn, from the records `js usage --json` prints.
//!
//! The job service's sizing store keeps only each run's largest memory per slot (the start slots
//! of 2 s up to 128 s, then spans of 32 s, [`js_sizing::memory_slot`]), never a slot's mean, so
//! the difference between the two cannot be read from the store. The usage records hold each
//! run's memory second by second, and [`predicted::parse`](crate::predicted::parse) reads them;
//! [`report`] prints, in markdown:
//!
//! - a header of how the records were counted;
//! - **runs not learned**, per class: its runs, how many the records show no reason against
//!   learning (learnable), and how many each reason below holds;
//! - **span maximum less span mean**, per class and memory slot (classes by name, slots
//!   ascending): the runs that reached the slot, the mean over them of the slot's largest second
//!   less the mean of its seconds, and the largest such difference, in MiB. A slot is listed
//!   when some run reached it; its seconds are the run's seconds from `from s` up to but not
//!   including `to s` (`-` for the last slot, which has no end).
//!
//! A run's second `s` is in the slot [`js_sizing::memory_slot`] gives for `1000 s` ms, and a
//! run's slot is as long as the run reached it: the last slot a run reached holds only the
//! seconds it had. Only runs with a usable memory series (as [`predicted`](crate::predicted)
//! judges one) count. A run's difference in a slot is exact and rounded down to a whole MiB
//! (the largest second times the seconds, less their sum, over the seconds); the mean over
//! runs is the sum of those over the runs, rounded down. A run that was no success, or ended
//! by its host's memory, still counts in these rows: they say what the series hold, not what a
//! class learns.
//!
//! The reasons a run's memory is not learned, as far as a record shows them, in the order they
//! are judged, each run counted under the first that holds:
//!
//! - **ended by host memory**: `endedReason` is `RESULT_REASON_HOST_MEMORY`. The class scores
//!   such a run and does not learn it;
//! - **end not recorded**: the record has no `endState` or an unspecified one, so the record
//!   cannot say the run was a success;
//! - **not a success**: `endState` is anything but `JOB_STATE_SUCCEEDED` (failed, cancelled,
//!   lost, failed to start), which the class does not learn from;
//! - **partial series**: the record's memory series says it is partial;
//! - **no series**: the record has no memory series, or one that is not usable (more than 128
//!   points, a granularity that is not a power of two, no second), which a record cannot tell
//!   from a missing one.
//!
//! The records cannot show whether a series agrees with the run's exact figures (a memory
//! series has none to agree with), whether the class's profile chose not to learn a run that
//! passed every check above (`not-learned` in the server's log), or a run squeezed by its
//! host; those runs count as learnable.

use std::collections::BTreeMap;
use std::fmt::Write as _;

use js_sizing::{memory_slot, memory_slot_ms};

use crate::predicted::{Input, Run};

/// The `endedReason` of a run its host's memory ended.
const HOST_MEMORY: &str = "RESULT_REASON_HOST_MEMORY";

/// The `endState` of a run that succeeded.
const SUCCEEDED: &str = "JOB_STATE_SUCCEEDED";

/// The `endState` of a run whose record does not say how it ended.
const UNSPECIFIED: &str = "JOB_STATE_UNSPECIFIED";

/// What a class's runs show for one slot.
#[derive(Default)]
struct Spread {
    /// The runs that reached the slot.
    runs: u64,
    /// The sum over them of their differences.
    total: u64,
    /// The largest difference.
    largest: u64,
}

/// What the records show of one class.
#[derive(Default)]
struct Class {
    /// Its runs.
    runs: u64,
    /// Its runs under each reason of [`not_learned`], by the reason's number.
    reasons: [u64; 5],
    /// Its slots that some run reached.
    slots: BTreeMap<usize, Spread>,
}

/// The number of the first reason `run`'s memory is not learned for, when its record shows one.
fn not_learned(run: &Run) -> Option<usize> {
    if run.ended_reason == HOST_MEMORY {
        Some(0)
    } else if run.end_state.is_empty() || run.end_state == UNSPECIFIED {
        Some(1)
    } else if run.end_state != SUCCEEDED {
        Some(2)
    } else if run.memory_partial {
        Some(3)
    } else if run.memory.is_none() {
        Some(4)
    } else {
        None
    }
}

/// For each slot `memory`'s seconds reach: the largest second, the sum of the seconds and how
/// many there are.
fn slot_stats(memory: &[u64]) -> BTreeMap<usize, (u64, u64, u64)> {
    let mut slots = BTreeMap::new();
    for (second, mib) in (0u64..).zip(memory) {
        let (largest, sum, count) = slots
            .entry(memory_slot(second.saturating_mul(1000)))
            .or_insert((0u64, 0u64, 0u64));
        *largest = (*largest).max(*mib);
        *sum = sum.saturating_add(*mib);
        *count += 1;
    }
    slots
}

/// The report of `input`. `hide_classes` names the classes `class 1`, `class 2` and so on, in
/// name order.
#[must_use]
pub fn report(input: &Input, hide_classes: bool) -> String {
    let mut classes = BTreeMap::<&str, Class>::new();
    for run in &input.runs {
        let class = classes.entry(run.class.as_str()).or_default();
        class.runs += 1;
        if let Some(reason) = not_learned(run) {
            class.reasons[reason] += 1;
        }
        let stats = run.memory.as_deref().map(slot_stats).unwrap_or_default();
        for (slot, (largest, sum, count)) in stats {
            let difference = largest.saturating_mul(count).saturating_sub(sum) / count;
            let spread = class.slots.entry(slot).or_default();
            spread.runs += 1;
            spread.total += difference;
            spread.largest = spread.largest.max(difference);
        }
    }
    let named: Vec<(String, &Class)> = classes
        .iter()
        .enumerate()
        .map(|(number, (name, class))| {
            let label = if hide_classes {
                format!("class {}", number + 1)
            } else {
                name.replace('|', "\\|")
            };
            (label, class)
        })
        .collect();
    let mut out = String::new();
    let _ = writeln!(
        out,
        "# Memory spans\n\n{} runs from {} records ({} repeats left out).\n\n## Runs not learned\n\n\
         | class | runs | learnable | ended by host memory | end not recorded | not a success | \
         partial series | no series |\n|---|--:|--:|--:|--:|--:|--:|--:|",
        input.runs.len(),
        input.records,
        input.duplicates,
    );
    for (label, class) in &named {
        let [host, unrecorded, failed, partial, missing] = class.reasons;
        let learnable = class.runs - class.reasons.iter().sum::<u64>();
        let _ = writeln!(
            out,
            "| {label} | {} | {learnable} | {host} | {unrecorded} | {failed} | {partial} | \
             {missing} |",
            class.runs,
        );
    }
    out.push_str(
        "\n## Span maximum less span mean (MiB)\n\n| class | slot | from s | to s | runs | mean | \
         largest |\n|---|--:|--:|--:|--:|--:|--:|\n",
    );
    for (label, class) in &named {
        for (slot, spread) in &class.slots {
            let (from, to) = memory_slot_ms(*slot);
            let to = to.map_or_else(|| "-".to_owned(), |end| (end / 1000).to_string());
            let _ = writeln!(
                out,
                "| {label} | {slot} | {} | {to} | {} | {} | {} |",
                from / 1000,
                spread.runs,
                spread.total / spread.runs,
                spread.largest,
            );
        }
    }
    out
}

#[cfg(test)]
#[path = "spans/tests.rs"]
mod tests;
