//! Who held the memory while a host stood above its capacity (`docs/design/placement-replay.md`,
//! section 3): at each sample a host's runs really hold more than its capacity, the sample's time
//! is shared among the runs on the host by how far each held more, at its age, than the memory
//! curve the placer booked it when the pass placed it (its term in the sum the placement was
//! checked against, from [`SchedPlacer::memory_terms`](js_sched_placer::place::SchedPlacer)). A
//! run placed before the window opened was placed as the farm placed it, with no curve, and
//! shares nothing; a sample at which no run held more than its curve is counted apart.
//!
//! Each share is sorted by what the run's own class, target and kind had taught when it was
//! placed: the runs of each that ended in success before its placement (the most recent 64, the
//! runs a class keeps). It is read from the file and the replay's ends, not from the placer's
//! choice of curve, which it does not expose. A share past the end of the run's booked curve,
//! where the sum it was admitted against counts it 0, has a row of its own beside its history's.
//!
//! The replay writes it after each part's gate passes (`tests/placement/recorded.rs`), so a build
//! of the gate's test keeps it in the test's output; the report's figures are not changed by it.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;

use js_cpu_replay::runs::{RunEnd, Runs};
use js_sizing::JobCurve;

use super::measure::{at_age, utc};
use super::replay::{MIB, Placed};

/// The runs a class keeps to read its curve by.
const KEPT_RUNS: usize = 64;

/// The jobs the table lists, most host-seconds first.
const LISTED: usize = 40;

/// What the pass booked a run when it placed it.
#[derive(Clone, Debug, Default)]
pub(crate) struct Booking {
    /// Which history sized its flat booking (`Allocation::sized_from`), by its log name.
    pub(crate) sized_from: Option<&'static str>,
    /// Its term in its host's memory sum from its placement on; `None` when the walk had no sum
    /// of the host.
    pub(crate) curve: Option<JobCurve>,
}

/// One run the pass placed, as the table reads it.
#[derive(Clone, Debug)]
struct Placement {
    at: Placed,
    booking: Booking,
    /// The runs of its own class, its target and its kind that had ended in success before its
    /// placement, at most [`KEPT_RUNS`] each.
    taught: (usize, usize, usize),
}

/// What one run was found holding while its host stood above its capacity.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Share {
    /// The time it was on a host above its capacity, in milliseconds.
    on_ms: u64,
    /// The host-milliseconds above capacity shared to it.
    shared_ms: u128,
    /// The most it held above its booked curve at one sample, in bytes.
    most_above: u64,
}

/// Why a share was what it was, in the order the table lists them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Taught {
    /// The run's own class had runs that ended before its placement.
    OwnClass,
    /// It had none, and its target had.
    TargetOnly,
    /// It had none and its target had none, and its kind had.
    KindOnly,
    /// None of its own class, its target or its kind had.
    NoRun,
    /// No run on the host held more than its booked curve.
    WithinBookings,
}

impl Taught {
    /// The table's words for it.
    fn words(self) -> &'static str {
        match self {
            Self::OwnClass => "own class had runs",
            Self::TargetOnly => "no own run; its target had runs",
            Self::KindOnly => "no own or target run; its kind had runs",
            Self::NoRun => "no run of its class, target or kind",
            Self::WithinBookings => "no run above its booked curve",
        }
    }
}

/// A row of the table: what the run's history had taught when it was placed, and whether the
/// share fell past the end of the curve it was booked, where the sum it was admitted against
/// counts it 0.
type Row = (Taught, bool);

/// The table's words for `row`.
fn words((kind, past): Row) -> String {
    match (kind, past) {
        (Taught::WithinBookings, _) => kind.words().to_owned(),
        (_, true) => format!("{}; older than its booked curve", kind.words()),
        (_, false) => format!("{}; within its booked curve", kind.words()),
    }
}

/// The table, kept while the replay runs.
pub(crate) struct ByJob<'a> {
    runs: &'a Runs,
    tick_ms: u64,
    /// The runs that ended in success with a memory series, in the order they ended, by class,
    /// by target and by kind.
    ended: [BTreeMap<u32, Vec<usize>>; 3],
    placements: BTreeMap<usize, Placement>,
    shares: BTreeMap<usize, Share>,
    /// By kind: the host-milliseconds shared, the byte-milliseconds above the curves, and the
    /// runs with a share.
    by_kind: BTreeMap<Row, (u128, u128, BTreeSet<usize>)>,
}

impl<'a> ByJob<'a> {
    /// The table of `runs`, sampled every `tick_ms`.
    pub(crate) fn new(runs: &'a Runs, tick_ms: u64) -> Self {
        Self {
            runs,
            tick_ms,
            ended: Default::default(),
            placements: BTreeMap::new(),
            shares: BTreeMap::new(),
            by_kind: BTreeMap::new(),
        }
    }

    /// `run` ended: one that succeeded with a memory series teaches its class, target and kind.
    pub(crate) fn ended(&mut self, run: usize) {
        let record = &self.runs.runs[run];
        if record.end != RunEnd::Ok || record.memory_series.is_none() {
            return;
        }
        let keys = [Some(record.class), record.target, record.kind];
        for (ended, key) in self.ended.iter_mut().zip(keys) {
            if let Some(key) = key {
                ended.entry(key).or_default().push(run);
            }
        }
    }

    /// The pass placed `run` as `at` says, booked as `booking` says.
    pub(crate) fn placed(&mut self, run: usize, at: Placed, booking: Booking) {
        let record = &self.runs.runs[run];
        let taught = |which: usize, key: Option<u32>| {
            key.and_then(|key| self.ended[which].get(&key))
                .map_or(0, |ended| ended.len().min(KEPT_RUNS))
        };
        let taught = (
            taught(0, Some(record.class)),
            taught(1, record.target),
            taught(2, record.kind),
        );
        let placement = Placement {
            at,
            booking,
            taught,
        };
        self.placements.insert(run, placement);
    }

    /// A host stood above its capacity at `ms` with `on` running, each at its age.
    pub(crate) fn over(&mut self, on: &[(usize, u64)]) {
        let above: Vec<(usize, u64, Row)> = on
            .iter()
            .filter_map(|(run, age)| {
                let placement = self.placements.get(run)?;
                let curve = placement.booking.curve.as_ref()?;
                let held = at_age(&self.runs.runs[*run], *age).0;
                let kind = match placement.taught {
                    (own, _, _) if own > 0 => Taught::OwnClass,
                    (_, target, _) if target > 0 => Taught::TargetOnly,
                    (_, _, kind) if kind > 0 => Taught::KindOnly,
                    _ => Taught::NoRun,
                };
                let row = (kind, *age >= curve.end_ms());
                Some((*run, held.saturating_sub(curve.value_at(*age)), row))
            })
            .collect();
        for (run, _) in on {
            self.shares.entry(*run).or_default().on_ms += self.tick_ms;
        }
        let total: u128 = above.iter().map(|(_, bytes, _)| u128::from(*bytes)).sum();
        if total == 0 {
            let row = (Taught::WithinBookings, false);
            self.by_kind.entry(row).or_default().0 += u128::from(self.tick_ms);
            return;
        }
        for (run, bytes, kind) in above.into_iter().filter(|(_, bytes, _)| *bytes > 0) {
            let shared = u128::from(self.tick_ms) * u128::from(bytes) / total;
            let share = self.shares.entry(run).or_default();
            share.shared_ms += shared;
            share.most_above = share.most_above.max(bytes);
            let sums = self.by_kind.entry(kind).or_default();
            sums.0 += shared;
            sums.1 += u128::from(bytes) * u128::from(self.tick_ms);
            sums.2.insert(run);
        }
    }

    /// The table.
    pub(crate) fn text(&self) -> String {
        let gib = |bytes: u64| bytes as f64 / (1024.0 * MIB as f64);
        let mut text = String::from(
            "host-seconds above capacity, shared by what each run held above its booked curve:\n\
             | what its run had taught | runs | host-s | GiB-s above its curve |\n|---|---:|---:|---:|\n",
        );
        for (row, (shared_ms, byte_ms, runs)) in &self.by_kind {
            let runs = runs.len();
            let _ = writeln!(
                text,
                "| {} | {runs} | {} | {:.0} |",
                words(*row),
                shared_ms / 1000,
                *byte_ms as f64 / 1000.0 / (1024.0 * MIB as f64)
            );
        }
        let mut listed: Vec<(&usize, &Share)> = self
            .shares
            .iter()
            .filter(|(_, share)| share.shared_ms > 0)
            .collect();
        listed.sort_by_key(|(run, share)| (std::cmp::Reverse(share.shared_ms), **run));
        let _ = writeln!(
            text,
            "\nthe runs with the most of it ({} of {} on a host above capacity):\n\
             | run | class | target | kind | own, target, kind runs | sized from | placed (UTC) | host | \
             waited s | booked peak GiB at s | booked to s | held peak GiB | ran s | above capacity s | \
             host-s | most above its curve GiB |\n\
             |---:|---:|---:|---:|---|---|---|---:|---:|---|---:|---:|---:|---:|---:|---:|",
            listed.len().min(LISTED),
            self.shares.len()
        );
        for (run, share) in listed.into_iter().take(LISTED) {
            let record = &self.runs.runs[*run];
            let Some(placement) = self.placements.get(run) else {
                continue;
            };
            let (peak, peak_at, end) = placement
                .booking
                .curve
                .as_ref()
                .map_or((0, 0, 0), curve_peak);
            let key = |key: Option<u32>| key.map_or_else(|| "-".to_owned(), |key| key.to_string());
            let (own, target, kind) = placement.taught;
            let _ = writeln!(
                text,
                "| {run} | {} | {} | {} | {own}, {target}, {kind} | {} | {} | host-{} | {} | {:.1} at {} | {} | \
                 {:.1} | {} | {} | {} | {:.1} |",
                record.class,
                key(record.target),
                key(record.kind),
                placement.booking.sized_from.unwrap_or("-"),
                utc(self.runs.origin_ms, placement.at.placed_ms),
                placement.at.host + 1,
                placement.at.placed_ms.saturating_sub(record.arrive_ms) / 1000,
                gib(peak),
                peak_at / 1000,
                end / 1000,
                gib(record.peak_mib * MIB),
                record.wall_ms / 1000,
                share.on_ms / 1000,
                share.shared_ms / 1000,
                gib(share.most_above)
            );
        }
        text
    }
}

/// The most `curve` reaches, the first offset it does and where it ends, in bytes and
/// milliseconds.
fn curve_peak(curve: &JobCurve) -> (u64, u64, u64) {
    let peak = curve.steps().fold(
        (0, 0),
        |most, (from, _, value)| if value > most.0 { (value, from) } else { most },
    );
    (peak.0, peak.1, curve.end_ms())
}
