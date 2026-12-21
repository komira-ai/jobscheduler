//! What a memory class's kept runs held after their 128th second, span by span, and the slots a
//! memory curve of the slot layout is judged at ([`crate::MemoryCurve`]).
//!
//! A memory profile keeps each run's start slots and only its peak after 128 s, so a curve read
//! from it alone charges a job of 128 s or more the class's peak after 128 s at every age ahead.
//! [`TailSpans`] keeps beside it, for each kept memory run, the most it held in each span of
//! [`TAIL_SPAN_SECS`] of its age from 128 s on ([`TAIL_SPANS`] of them, the last holding the most
//! from its start to the run's end): a [`crate::MemoryCurve`] read with them charges a job at
//! each age ahead what the runs that reached the job's own age held there, a run that had ended by
//! then holding nothing. A run the spans do not hold (one a server kept before it kept spans) is
//! taken to hold its peak after 128 s in each span it reached, which is what a curve without
//! spans charges.
//!
//! The job service's exact sum does not read the spans: a class's runs are kept as their own
//! series ([`crate::RunCurves`]). The spans stay for the slot curve, and an old class's runs with
//! no series are converted from them ([`crate::RunCurves::completed`], `docs/design/curve-sum.md`,
//! section 6).
//!
//! A slot curve is judged at [`MEMORY_SLOTS`] slots ahead: the 64 slots of 2 s of the first 128 s,
//! then one of [`TAIL_SPAN_SECS`] for each tail span, the last from [`memory_slot_ms`]'s start on.
//! A job's age falls in the slot [`memory_slot`] names by the same layout.

use std::collections::VecDeque;

use crate::profile::{MAX_RUNS, RunSeries, START_SLOTS, spans};
use crate::stored::{Reader, Writer};

/// The seconds of a run's age one tail span covers.
pub const TAIL_SPAN_SECS: u64 = 32;
/// The tail spans a run's age is cut into from 128 s on; the last runs from its start to the
/// run's end.
pub const TAIL_SPANS: usize = 56;
/// The slots a memory charge is judged at: the start slots of 2 s, then one per tail span.
pub const MEMORY_SLOTS: usize = START_SLOTS + TAIL_SPANS;

/// Milliseconds of one start slot.
const SLOT_MS: u64 = 2_000;
/// Milliseconds of age at which the tail begins.
const TAIL_FROM_MS: u64 = SLOT_MS * START_SLOTS as u64;
/// Milliseconds of one tail span.
const SPAN_MS: u64 = TAIL_SPAN_SECS * 1_000;

/// The memory slot `age_ms` falls in: its age over 2 s under 128 s, then [`START_SLOTS`] plus its
/// tail span, the last from its start on.
#[must_use]
pub fn memory_slot(age_ms: u64) -> usize {
    match age_ms.checked_sub(TAIL_FROM_MS) {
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
    let start = TAIL_FROM_MS + SPAN_MS * (slot - START_SLOTS) as u64;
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

/// The most `run` held in each tail span it reached, in its unit: empty for a run that ended by
/// its 128th second.
#[must_use]
pub fn tail_spans_of(run: RunSeries<'_>) -> Vec<u32> {
    let mut held: Vec<u32> = Vec::new();
    for (start, len, value) in spans(run) {
        let end = start.saturating_add(len) * 1_000;
        let from = (start * 1_000).max(TAIL_FROM_MS);
        if end <= from {
            continue;
        }
        let first = memory_slot(from) - START_SLOTS;
        let last = memory_slot(end - 1) - START_SLOTS;
        if held.len() <= last {
            held.resize(last + 1, 0);
        }
        held[first..=last]
            .iter_mut()
            .for_each(|span| *span = (*span).max(value));
    }
    held
}

/// What a class's kept memory runs held span by span after 128 s (the module docs): each run's
/// end time and its spans, the oldest first, kept in step with the class's memory profile, which
/// keeps the same runs.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TailSpans {
    runs: VecDeque<(u64, Vec<u32>)>,
}

impl TailSpans {
    /// Learns the spans of `run`, which the class's memory profile has just learned as ended at
    /// `ended_ms`; the oldest run leaves with it at [`MAX_RUNS`], as the profile's does.
    pub fn learn(&mut self, run: RunSeries<'_>, ended_ms: u64) {
        if self.runs.len() == MAX_RUNS {
            self.runs.pop_front();
        }
        self.runs.push_back((ended_ms, tail_spans_of(run)));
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
    /// capacity. At most [`MAX_RUNS`] runs of [`TAIL_SPANS`] spans each.
    #[must_use]
    pub fn heap_bytes(&self) -> usize {
        let spans: usize = self
            .runs
            .iter()
            .map(|(_, spans)| spans.capacity() * size_of::<u32>())
            .sum();
        self.runs.capacity() * size_of::<(u64, Vec<u32>)>() + spans
    }

    /// Writes the stored form ([`crate::StoredTailSpans`]): each run's end time and its spans,
    /// the oldest first.
    pub(crate) fn write(&self, out: &mut Writer) {
        out.len(self.runs.len());
        for (ended_ms, spans) in &self.runs {
            out.varint(*ended_ms);
            out.len(spans.len());
            spans.iter().for_each(|span| out.varint(u64::from(*span)));
        }
    }

    /// Reads spans [`TailSpans::write`] wrote: at most [`MAX_RUNS`] runs of [`TAIL_SPANS`] spans.
    pub(crate) fn read(input: &mut Reader<'_>) -> Option<Self> {
        let run = |input: &mut Reader<'_>| {
            let ended_ms = input.varint()?;
            Some((ended_ms, input.list(TAIL_SPANS, Reader::u32)?))
        };
        Some(Self {
            runs: input.list(MAX_RUNS, run)?,
        })
    }
}
