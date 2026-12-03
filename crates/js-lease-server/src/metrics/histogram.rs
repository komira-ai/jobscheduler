//! A histogram of durations over fixed buckets, which the duration families of the scrape
//! are written from.

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use super::Bound;

/// A histogram of durations over fixed buckets: how many fell in each (not yet cumulative;
/// the last slot is above every bound) and their sum in microseconds.
#[derive(Debug)]
pub(super) struct Histogram {
    bounds: &'static [Bound],
    counts: Vec<AtomicU64>,
    sum_micros: AtomicU64,
}

impl Histogram {
    /// An empty histogram over `bounds`.
    pub(super) fn new(bounds: &'static [Bound]) -> Self {
        Self {
            bounds,
            counts: (0..=bounds.len()).map(|_| AtomicU64::new(0)).collect(),
            sum_micros: AtomicU64::new(0),
        }
    }

    /// Counts `value` in its bucket and adds it to the sum.
    pub(super) fn observe(&self, value: Duration) {
        let mut bounds = self.bounds.iter();
        let slot = bounds.position(|bound| value <= bound.upto);
        let slot = slot.unwrap_or(self.bounds.len());
        self.counts[slot].fetch_add(1, Ordering::Relaxed);
        let micros = u64::try_from(value.as_micros()).unwrap_or(u64::MAX);
        self.sum_micros.fetch_add(micros, Ordering::Relaxed);
    }

    /// Each bound's `le` with how many fell at or below it, then the count of all of them and
    /// their sum in microseconds.
    pub(super) fn read(&self) -> (Vec<(&'static str, u64)>, u64, u64) {
        let mut seen = 0;
        let below = self.bounds.iter().zip(&self.counts).map(|(bound, count)| {
            seen += count.load(Ordering::Relaxed);
            (bound.le, seen)
        });
        let below: Vec<_> = below.collect();
        let above: u64 = self
            .counts
            .iter()
            .map(|count| count.load(Ordering::Relaxed))
            .sum();
        (below, above, self.sum_micros.load(Ordering::Relaxed))
    }
}
