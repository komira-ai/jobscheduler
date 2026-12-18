//! The one slot layout of a class's curve, for both resources and for both axes: the age of a job
//! and the offset ahead of it.
//!
//! Slot `k` below [`START_SLOTS`] covers `[2k, 2k + 2)` seconds; slot `k` from there on covers
//! `[128 + 32 (k - 64), 128 + 32 (k - 63))` seconds. No slot is open-ended: a class's curve runs to
//! the end of its runs. A run is kept span by span ([`crate::tail_spans_with`]) up to
//! [`MAX_TAIL_SPANS`] spans, which is a run's age of 24 hours; past that a run is taken to have
//! ended at 24 hours.

use crate::profile::START_SLOTS;

/// The spans of 32 s a run's age holds from 128 s on up to 24 hours: `(86_400 - 128) / 32`.
pub const MAX_TAIL_SPANS: usize = 2_696;
/// The slots of the layout up to 24 hours: the start slots and [`MAX_TAIL_SPANS`] spans.
pub const MAX_SLOTS: usize = START_SLOTS + MAX_TAIL_SPANS;

/// Milliseconds of one start slot.
pub(crate) const SLOT_MS: u64 = 2_000;
/// Milliseconds of age at which the spans begin.
pub(crate) const SPANS_FROM_MS: u64 = SLOT_MS * START_SLOTS as u64;
/// Milliseconds of one span.
pub(crate) const SPAN_MS: u64 = 32_000;

/// The slot an age or an offset of `ms` milliseconds falls in. A time past the last slot of
/// [`MAX_SLOTS`] reads the slot the layout would give it, past the last.
#[must_use]
pub fn slot_of(ms: u64) -> usize {
    match ms.checked_sub(SPANS_FROM_MS) {
        None => (ms / SLOT_MS) as usize,
        Some(past) => START_SLOTS + (past / SPAN_MS) as usize,
    }
}

/// The milliseconds slot `slot` covers: where it starts and where it ends.
#[must_use]
pub fn slot_ms(slot: usize) -> (u64, u64) {
    let start = match slot.checked_sub(START_SLOTS) {
        None => SLOT_MS * slot as u64,
        Some(span) => SPANS_FROM_MS + SPAN_MS * span as u64,
    };
    let len = if slot < START_SLOTS { SLOT_MS } else { SPAN_MS };
    (start, start + len)
}

/// The offset slots of a job `age_ms` old whose age at their start is below `until_ms`: the
/// length of a row that ends where the runs it is read from end.
#[must_use]
pub(crate) fn offset_slots_before(age_ms: u64, until_ms: u64) -> usize {
    (0..)
        .take_while(|&slot| age_ms.saturating_add(slot_ms(slot).0) < until_ms)
        .count()
}
