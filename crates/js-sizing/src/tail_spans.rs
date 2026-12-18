//! What a class's kept runs held after their 128th second, span by span, and the slots a memory
//! charge is judged at (`docs/design/memory-over-time.md`, section 2).
//!
//! A profile keeps each run's start slots and only its peak (memory) or total (CPU) after 128 s, so
//! a curve read from it alone charges a job of 128 s or more the class's figure after 128 s at
//! every age ahead. [`TailSpans`] keeps beside it, for each kept run, a figure in each span of
//! [`TAIL_SPAN_SECS`] of its age from 128 s on, up to [`MAX_TAIL_SPANS`] spans (a run's age of
//! 24 hours): the most the run held in the span for [`Combine::Max`] (memory), or for
//! [`Combine::Mean`] (CPU) its seconds of the span over the span's 32 s in thousandths of a
//! sixteenth of a core (1000 to a sixteenth), so that the span's total is kept and a span's mean is
//! not rounded to whole sixteenths. A [`crate::ClassCurve`] read with them gives a job at each age
//! ahead what the runs that reached the job's own age held there, a run that had ended by then
//! holding nothing. A run the spans do not hold (one a server kept before it kept spans) is taken
//! to hold its figure after 128 s in each span it reached.
//!
//! Only a [`crate::MemoryCurve`] and a stored [`crate::StoredTailSpans`] (the `t` row) read at most
//! [`TAIL_SPANS`] spans a run: the rest are folded into the last by the most.
//!
//! A memory charge is judged at [`MEMORY_SLOTS`] slots ahead: the 64 slots of 2 s of the first
//! 128 s, then one of [`TAIL_SPAN_SECS`] for each tail span, the last from
//! [`memory_slot_ms`]'s start on. A job's age falls in the slot [`memory_slot`] names by the same
//! layout.

use std::collections::VecDeque;

use crate::profile::{Combine, MAX_RUNS, RunSeries, START_SLOTS, spans};
use crate::slots::{MAX_TAIL_SPANS, SLOT_MS, SPAN_MS, SPANS_FROM_MS};
use crate::stored::{Reader, Writer};

/// The seconds of a run's age one tail span covers.
pub const TAIL_SPAN_SECS: u64 = 32;
/// The tail spans a run's age is cut into from 128 s on; the last runs from its start to the
/// run's end.
pub const TAIL_SPANS: usize = 56;
/// The slots a memory charge is judged at: the start slots of 2 s, then one per tail span.
pub const MEMORY_SLOTS: usize = START_SLOTS + TAIL_SPANS;

/// The scale of a CPU figure of a span (and of a CPU run's start slots as a curve reads them):
/// thousandths of a sixteenth of a core, so that a span's mean is not rounded to whole sixteenths.
pub(crate) const CPU_SPAN_SCALE: u32 = 1_000;

/// The memory slot `age_ms` falls in: its age over 2 s under 128 s, then [`START_SLOTS`] plus its
/// tail span, the last from its start on.
#[must_use]
pub fn memory_slot(age_ms: u64) -> usize {
    match age_ms.checked_sub(SPANS_FROM_MS) {
        None => usize::try_from(age_ms / SLOT_MS).unwrap_or(START_SLOTS - 1),
        Some(tail_ms) => {
            let span = usize::try_from(tail_ms / SPAN_MS).unwrap_or(TAIL_SPANS - 1);
            START_SLOTS + span.min(TAIL_SPANS - 1)
        }
    }
}

/// The milliseconds memory slot `slot` covers: where it starts, and where it ends (`None` for the
/// last, which runs on). A slot past the last reads the last.
#[must_use]
pub fn memory_slot_ms(slot: usize) -> (u64, Option<u64>) {
    let slot = slot.min(MEMORY_SLOTS - 1);
    if slot < START_SLOTS {
        let start = SLOT_MS * slot as u64;
        return (start, Some(start + SLOT_MS));
    }
    let start = SPANS_FROM_MS + SPAN_MS * (slot - START_SLOTS) as u64;
    let end = (slot + 1 < MEMORY_SLOTS).then_some(start + SPAN_MS);
    (start, end)
}

/// `row`, a figure at each memory slot ([`MEMORY_SLOTS`]), as the slots of a CPU curve
/// ([`crate::CURVE_SLOTS`]): its start slots as they are, then one slot from 128 s on holding the
/// most of its tail spans (0 when it has none).
#[must_use]
pub fn in_curve_slots(row: &[u64]) -> Vec<u64> {
    let (start, tail) = row.split_at(row.len().min(START_SLOTS));
    let from_128_s = tail.iter().copied().max().unwrap_or(0);
    [start, &[from_128_s]].concat()
}

/// What `run` held in each span of 32 s it reached from 128 s on, in its unit and up to
/// [`MAX_TAIL_SPANS`] spans (past them it is taken to have ended): the most it held in the span
/// for [`Combine::Max`]; for [`Combine::Mean`] the total of its seconds in the span over the
/// span's 32 s, in thousandths of a unit (1000 to a sixteenth), rounded half up, so that a run's
/// last span, which it ended inside, holds only the seconds it lasted. Empty for a run that ended
/// by its 128th second.
#[must_use]
pub fn tail_spans_with(run: RunSeries<'_>, combine: Combine) -> Vec<u32> {
    let from_secs = SPANS_FROM_MS / 1_000;
    // Each span's sum of seconds x value and its largest value.
    let mut held: Vec<(u64, u32)> = Vec::new();
    for (start, len, value) in spans(run) {
        let end = start.saturating_add(len);
        let from = start.max(from_secs);
        if end <= from {
            continue;
        }
        let first = ((from - from_secs) / TAIL_SPAN_SECS) as usize;
        let last = (((end - 1 - from_secs) / TAIL_SPAN_SECS) as usize).min(MAX_TAIL_SPANS - 1);
        held.resize(held.len().max(last + 1), (0, 0));
        for (span, held) in held.iter_mut().enumerate().take(last + 1).skip(first) {
            let span_start = from_secs + TAIL_SPAN_SECS * span as u64;
            let secs = end.min(span_start + TAIL_SPAN_SECS) - from.max(span_start);
            let (sum, most) = *held;
            *held = (sum + secs * u64::from(value), most.max(value));
        }
    }
    held.into_iter()
        .map(|(sum, most)| match combine {
            Combine::Max => most,
            Combine::Mean => {
                let scaled = u128::from(sum) * u128::from(CPU_SPAN_SCALE);
                let span_secs = u128::from(TAIL_SPAN_SECS);
                u32::try_from((scaled * 2 + span_secs) / (span_secs * 2)).unwrap_or(u32::MAX)
            }
        })
        .collect()
}

/// The most `run` held in each tail span it reached, in its unit, as a memory curve and a stored
/// [`crate::StoredTailSpans`] read it: [`tail_spans_with`] for [`Combine::Max`], at most
/// [`TAIL_SPANS`] long, the spans from the last on folded into it by the most. Empty for a run that
/// ended by its 128th second.
#[must_use]
pub fn tail_spans_of(run: RunSeries<'_>) -> Vec<u32> {
    fold_to_v1(&tail_spans_with(run, Combine::Max))
}

/// `spans` as at most [`TAIL_SPANS`]: the first `TAIL_SPANS - 1` as they are, then the most of the
/// rest as the last.
pub(crate) fn fold_to_v1(spans: &[u32]) -> Vec<u32> {
    let (head, rest) = spans.split_at(spans.len().min(TAIL_SPANS - 1));
    let mut folded = head.to_vec();
    folded.extend(rest.iter().max());
    folded
}

/// `held`, the spans of a run that reached `reached` spans: a list of [`TAIL_SPANS`] spans (the
/// longest a stored `t` row holds) is read with its last span's value for each later span the run
/// reached; any other as it is.
pub(crate) fn with_v1_extended(held: &[u32], reached: usize) -> Vec<u32> {
    let mut spans = held.to_vec();
    if let Some(&last) = held.last().filter(|_| held.len() == TAIL_SPANS) {
        spans.resize(reached.max(TAIL_SPANS), last);
    }
    spans
}

/// What a class's kept runs held span by span after 128 s, for one resource (the module docs):
/// each run's end time and its spans, the oldest first, kept in step with the class's profile of
/// that resource, which keeps the same runs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TailSpans {
    combine: Combine,
    runs: VecDeque<(u64, Vec<u32>)>,
}

impl Default for TailSpans {
    /// No run, kept as memory keeps them.
    fn default() -> Self {
        Self::new(Combine::Max)
    }
}

impl TailSpans {
    /// No run, kept as `combine` reduces the seconds of a span: [`Combine::Max`] for memory,
    /// [`Combine::Mean`] for CPU.
    #[must_use]
    pub fn new(combine: Combine) -> Self {
        Self {
            combine,
            runs: VecDeque::new(),
        }
    }

    /// How the spans reduce their seconds.
    #[must_use]
    pub fn combine(&self) -> Combine {
        self.combine
    }

    /// Learns the spans of `run` ([`tail_spans_with`], up to [`MAX_TAIL_SPANS`] of them), which the
    /// class's profile has just learned as ended at `ended_ms`; the oldest run leaves with it at
    /// [`MAX_RUNS`], as the profile's does.
    pub fn learn(&mut self, run: RunSeries<'_>, ended_ms: u64) {
        if self.runs.len() == MAX_RUNS {
            self.runs.pop_front();
        }
        self.runs
            .push_back((ended_ms, tail_spans_with(run, self.combine)));
    }

    /// The spans of the kept run ended at `ended_ms` that is `back` runs from the newest the
    /// profile keeps (0: the newest), when these spans hold that run: their run as many from
    /// their newest ended at the same time. `None` when they do not (a run kept before the spans
    /// were, or spans out of step with the profile).
    pub(crate) fn of(&self, back: usize, ended_ms: u64) -> Option<&[u32]> {
        let ours = self.runs.len().checked_sub(back + 1)?;
        let (ended, spans) = self.runs.get(ours)?;
        (*ended == ended_ms).then_some(spans.as_slice())
    }

    /// Runs whose spans are kept.
    #[must_use]
    pub fn len(&self) -> usize {
        self.runs.len()
    }

    /// Whether no run's spans are kept.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.runs.is_empty()
    }

    /// The bytes the spans hold outside themselves: their buffer and each run's spans, by their
    /// capacity. At most [`MAX_RUNS`] runs of [`MAX_TAIL_SPANS`] spans each.
    #[must_use]
    pub fn heap_bytes(&self) -> usize {
        let spans: usize = self
            .runs
            .iter()
            .map(|(_, spans)| spans.capacity() * size_of::<u32>())
            .sum();
        self.runs.capacity() * size_of::<(u64, Vec<u32>)>() + spans
    }

    /// Writes the stored form of [`crate::StoredRunSpans`]: each run's end time and all its spans,
    /// the oldest first.
    pub(crate) fn write(&self, out: &mut Writer) {
        self.write_with(out, <[u32]>::to_vec);
    }

    /// Writes the stored form of [`crate::StoredTailSpans`]: each run's end time and its spans
    /// as [`fold_to_v1`] holds them, the oldest first.
    pub(crate) fn write_v1(&self, out: &mut Writer) {
        self.write_with(out, fold_to_v1);
    }

    fn write_with(&self, out: &mut Writer, shape: fn(&[u32]) -> Vec<u32>) {
        out.len(self.runs.len());
        for (ended_ms, spans) in &self.runs {
            out.varint(*ended_ms);
            let spans = shape(spans);
            out.len(spans.len());
            spans.iter().for_each(|span| out.varint(u64::from(*span)));
        }
    }

    /// Reads spans a write wrote, kept as `combine` reduces them: at most [`MAX_RUNS`] runs of at
    /// most `most` spans each.
    pub(crate) fn read(input: &mut Reader<'_>, combine: Combine, most: usize) -> Option<Self> {
        let runs = input.len(MAX_RUNS)?;
        let runs = (0..runs).map(|_| {
            let ended_ms = input.varint()?;
            let len = input.len(most)?;
            let spans = (0..len).map(|_| input.u32()).collect::<Option<Vec<_>>>()?;
            Some((ended_ms, spans))
        });
        Some(Self {
            combine,
            runs: runs.collect::<Option<_>>()?,
        })
    }
}
