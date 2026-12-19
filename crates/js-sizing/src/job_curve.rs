//! What one job is expected to use at each future moment ([`JobCurve`]): a step function of the
//! offset from now, whose steps fall where the job's age crosses a point of its class's curve.

/// A job's expected use, a step function of the offset `s` (milliseconds from now): the job's
/// age is `into_first_ms` into the first of its points, each `period_ms` long, and the point
/// `values[k]` holds from offset `k * period_ms - into_first_ms` to the next such offset; the
/// term is 0 after the last point. Figures are in the unit of
/// the resource the curve was made for (millicores or bytes). Trailing zero points are not kept.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JobCurve {
    period_ms: u64,
    into_first_ms: u64,
    values: Vec<u64>,
}

impl Default for JobCurve {
    /// A job that uses nothing.
    fn default() -> Self {
        Self::new(1, 0, Vec::new())
    }
}

impl JobCurve {
    /// A curve of `values`, one per point of `period_ms` (at least 1), from the point the job is
    /// `into_first_ms` into (reduced to within one period).
    #[must_use]
    pub fn new(period_ms: u64, into_first_ms: u64, mut values: Vec<u64>) -> Self {
        let period_ms = period_ms.max(1);
        values.truncate(
            values
                .iter()
                .rposition(|value| *value != 0)
                .map_or(0, |at| at + 1),
        );
        Self {
            period_ms,
            into_first_ms: into_first_ms % period_ms,
            values,
        }
    }

    /// A flat curve: `value` from now for `for_ms` milliseconds, then nothing.
    #[must_use]
    pub fn held(value: u64, for_ms: u64) -> Self {
        Self::new(for_ms, 0, vec![value])
    }

    /// The milliseconds one point covers.
    #[must_use]
    pub fn period_ms(&self) -> u64 {
        self.period_ms
    }

    /// The milliseconds of its first point the job has already lived.
    #[must_use]
    pub fn into_first_ms(&self) -> u64 {
        self.into_first_ms
    }

    /// The points, the first being the one the job is in.
    #[must_use]
    pub fn values(&self) -> &[u64] {
        &self.values
    }

    /// Whether the job uses nothing from now on.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.values.is_empty()
    }

    /// What the job uses `s_ms` from now.
    #[must_use]
    pub fn value_at(&self, s_ms: u64) -> u64 {
        let point = self.into_first_ms.saturating_add(s_ms) / self.period_ms;
        usize::try_from(point)
            .ok()
            .and_then(|point| self.values.get(point))
            .copied()
            .unwrap_or(0)
    }

    /// The offset, from now, at which the job's last non-zero point ends; 0 for a job that uses
    /// nothing.
    #[must_use]
    pub fn end_ms(&self) -> u64 {
        (self.values.len() as u64)
            .saturating_mul(self.period_ms)
            .saturating_sub(self.into_first_ms)
    }

    /// Each point as the offsets it holds from and to (from now) and its value, in order.
    pub fn steps(&self) -> impl Iterator<Item = (u64, u64, u64)> + '_ {
        self.values.iter().enumerate().map(|(at, value)| {
            let ends = (at as u64 + 1).saturating_mul(self.period_ms);
            let starts = ends - self.period_ms;
            (
                starts.saturating_sub(self.into_first_ms),
                ends - self.into_first_ms,
                *value,
            )
        })
    }

    /// The same curve with no point above `limit`.
    #[must_use]
    pub fn capped(&self, limit: u64) -> Self {
        let values = self.values.iter().map(|value| (*value).min(limit));
        Self::new(self.period_ms, self.into_first_ms, values.collect())
    }
}
