//! The kind-curves section of `predicted`: the placements booked, or in shadow, by the curve of
//! a job's kind, against the placements booked by the curve of the job's class.

use std::collections::BTreeMap;
use std::fmt::Write as _;

use js_types::{CpuBasis, Slots};

use super::judge::{Row, slot_of};
use super::render::{cores, percent};

/// The text under the heading of the section.
const DEFINITIONS: &str = "A class-curve placement has the curve basis and no kind curve. A \
    kind-curve placement has a kind curve: the curve of the job's kind, present when its class \
    has no passing curve; it booked the job when its host booked it by curve (booked) and booked \
    nothing otherwise (shadow: it would have booked, or was only judged by). A run overran a curve when its peak CPU is \
    more than 25% above the curve's peak over the slots its seconds reach. Short core-s is the \
    CPU used above the curve, summed over the seconds of the runs with a CPU series.\n";

/// How a placement's curve came to be.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Source {
    /// The class's own passing curve booked it.
    Class,
    /// The kind's curve booked it.
    Booked,
    /// The kind's curve would have booked it.
    Shadow,
}

/// What one row of the section counts.
#[derive(Debug, Default)]
struct Tally {
    placements: u64,
    runs: u64,
    overran: u64,
    short: u64,
}

impl Tally {
    /// Counts a placement of `curve` whose run used `used` millicores each second, when it has
    /// a series.
    fn add(&mut self, curve: &Slots, used: Option<&[u64]>) {
        self.placements += 1;
        let Some(used) = used else {
            return;
        };
        self.runs += 1;
        let reach = used.len().saturating_sub(1);
        let peak_curve = (0..=slot_of(reach)).fold(0_u64, |peak, slot| peak.max(curve.get(slot)));
        let peak_used = used.iter().fold(0_u64, |peak, now| peak.max(*now));
        self.overran += u64::from(u128::from(peak_used) * 4 > u128::from(peak_curve) * 5);
        self.short += used
            .iter()
            .enumerate()
            .map(|(second, now)| now.saturating_sub(curve.get(slot_of(second))))
            .sum::<u64>();
    }

    /// The cells after the name of the row: placements, their share of `all`, the runs with a
    /// series, those that overran, their share of the runs and the core-seconds short.
    fn cells(&self, all: u64) -> String {
        format!(
            "{} | {} | {} | {} | {} | {}",
            self.placements,
            percent(self.placements, all),
            self.runs,
            self.overran,
            percent(self.overran, self.runs),
            cores(self.short),
        )
    }
}

/// The curve of a placement and where it came from: the kind's when there is one (booked when
/// its host booked the job by curve), else the class's when the basis is the curve, else none.
fn curve_of<'r>(row: &'r Row<'_>) -> Option<(Source, &'r Slots)> {
    match (&row.prediction.cpu.kind_curve, &row.prediction.cpu.basis) {
        (Some(kind), _) if row.prediction.cpu.booked_by_curve => Some((Source::Booked, kind)),
        (Some(kind), _) => Some((Source::Shadow, kind)),
        (None, CpuBasis::Curve(class)) => Some((Source::Class, class)),
        (None, _) => None,
    }
}

/// Writes the section for `rows`; `labels` names each class.
pub fn write(out: &mut String, rows: &[Row<'_>], labels: &BTreeMap<String, String>) {
    let mut all = BTreeMap::<&str, Tally>::new();
    let mut by_class = BTreeMap::<(&str, bool), Tally>::new();
    let mut class_curves = Tally::default();
    for row in rows {
        let Some((source, curve)) = curve_of(row) else {
            continue;
        };
        let used = row.run.cpu.as_deref();
        match source {
            Source::Class => class_curves.add(curve, used),
            Source::Booked | Source::Shadow => {
                let name = if source == Source::Booked {
                    "kind curves booked"
                } else {
                    "kind curves in shadow"
                };
                all.entry(name).or_default().add(curve, used);
                by_class
                    .entry((row.run.class.as_str(), source == Source::Booked))
                    .or_default()
                    .add(curve, used);
            }
        }
    }
    let total = rows.len() as u64;
    let _ = write!(out, "\n## Kind curves\n\n{DEFINITIONS}");
    out.push_str(
        "\n| group | placements | share of placements | runs with usage | overran | overran % \
         | short core-s |\n|---|--:|--:|--:|--:|--:|--:|\n",
    );
    let none = Tally::default();
    let _ = writeln!(out, "| class curves | {} |", class_curves.cells(total));
    for name in ["kind curves booked", "kind curves in shadow"] {
        let _ = writeln!(
            out,
            "| {name} | {} |",
            all.get(name).unwrap_or(&none).cells(total)
        );
    }
    out.push_str(
        "\n### Per class with a kind curve\n\n| class | kind curve | placements | share of \
         placements | runs with usage | overran | overran % | short core-s |\n\
         |---|---|--:|--:|--:|--:|--:|--:|\n",
    );
    for ((class, booked), tally) in &by_class {
        let _ = writeln!(
            out,
            "| {} | {} | {} |",
            labels.get(*class).cloned().unwrap_or_default(),
            if *booked { "booked" } else { "shadow" },
            tally.cells(total),
        );
    }
}
