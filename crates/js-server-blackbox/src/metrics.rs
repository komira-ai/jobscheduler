//! One scrape of the server's `/metrics` (`--metrics-listen`), as the driver reads it: the
//! Prometheus text format, a sample a line, each line the series (its name, and its labels as
//! the server writes them) and the value.

use std::collections::BTreeMap;

/// A line of `/metrics` that is neither a comment, blank, nor a sample.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("line {line} of /metrics is not a sample: {text:?}")]
pub struct NotASample {
    /// The line's number, from 1.
    pub line: usize,
    /// What it holds.
    pub text: String,
}

/// One scrape: every sample's value by its series.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Scrape {
    samples: BTreeMap<String, f64>,
}

impl Scrape {
    /// Reads `text`: comment lines (`#`) and blank lines are skipped, and every other line must
    /// be `SERIES VALUE` with a value that reads as a number.
    ///
    /// # Errors
    ///
    /// [`NotASample`] for the first line that is not one.
    pub fn parse(text: &str) -> Result<Scrape, NotASample> {
        let mut samples = BTreeMap::new();
        for (at, line) in text.lines().enumerate() {
            let line = line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let refused = || NotASample {
                line: at + 1,
                text: line.to_owned(),
            };
            let (series, value) = line.rsplit_once(' ').ok_or_else(refused)?;
            let value = value.parse::<f64>().map_err(|_| refused())?;
            samples.insert(series.trim_end().to_owned(), value);
        }
        Ok(Scrape { samples })
    }

    /// The value of `series` (`name`, or `name{label="value",...}` exactly as the server writes
    /// it), or `None` when the scrape has no such series.
    #[must_use]
    pub fn get(&self, series: &str) -> Option<f64> {
        self.samples.get(series).copied()
    }

    /// The value of `series` as a count: `None` when the scrape has no such series or its
    /// value is not a whole number of at least 0.
    #[must_use]
    pub fn count(&self, series: &str) -> Option<u64> {
        let value = self.get(series)?;
        let whole = value >= 0.0 && value.fract() == 0.0 && value <= 9.0e15;
        // A whole number below 2^53, so the conversion is exact.
        whole.then_some(value as u64)
    }

    /// How much the count `series` rose from `before` to this scrape: `None` when either
    /// scrape has no such count, or it fell (a counter that fell is not one, or the server
    /// restarted between the two).
    #[must_use]
    pub fn rise(&self, before: &Scrape, series: &str) -> Option<u64> {
        self.count(series)?.checked_sub(before.count(series)?)
    }
}
