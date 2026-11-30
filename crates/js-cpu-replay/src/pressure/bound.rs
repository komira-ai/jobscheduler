//! The bound of `pressure`: each host's readings and whether they pass.

use super::Hosts;
use super::samples::Sample;

/// The 95th percentile of a host's `some avg60` must be under this, in percent.
pub(super) const PRESSURE_P95: f64 = 50.0;

/// No `some avg60` reading of a host may be over this, in percent.
pub(super) const PRESSURE_MAX: f64 = 80.0;

/// The 95th percentile of a host's measured CPU over its capacity must be at most this.
pub(super) const MEASURED_P95: f64 = 1.0;

/// What a host is judged by.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum By {
    /// Its CPU pressure, `some avg60`.
    Pressure,
    /// Its measured CPU over its capacity.
    Measured,
    /// Nothing: no row of it has either reading.
    Nothing,
}

/// One host's readings and its verdict.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Host {
    /// What it is judged by.
    pub(super) by: By,
    /// Its rows.
    pub(super) rows: usize,
    /// The readings it is judged by, in row order: `(at_ms, value)`.
    pub(super) readings: Vec<(u64, f64)>,
    /// The 95th percentile of those readings.
    pub(super) p95: Option<f64>,
    /// The largest of them.
    pub(super) max: Option<f64>,
    /// Its `some avg10` readings' largest.
    pub(super) avg10_max: Option<f64>,
    /// The median and the largest of its `load1` over its cores.
    pub(super) load: Option<(f64, f64)>,
}

impl Host {
    /// Whether the host passes the bound.
    pub(super) fn passed(&self) -> bool {
        let (p95, max) = (self.p95.unwrap_or(f64::INFINITY), self.max.unwrap_or(0.0));
        match self.by {
            By::Pressure => p95 < PRESSURE_P95 && max <= PRESSURE_MAX,
            By::Measured => p95 <= MEASURED_P95,
            By::Nothing => false,
        }
    }

    /// The times of the readings that are over the bound's percentile: at or above 50% of
    /// pressure, or a measured CPU over its capacity.
    pub(super) fn over(&self) -> impl Iterator<Item = u64> + '_ {
        let by = self.by;
        let over = move |value: f64| match by {
            By::Pressure => value >= PRESSURE_P95,
            By::Measured | By::Nothing => value > MEASURED_P95,
        };
        let readings = self.readings.iter();
        readings
            .filter(move |(_, value)| over(*value))
            .map(|(at, _)| *at)
    }

    /// How many of its readings are over 80% of pressure.
    pub(super) fn over_max(&self) -> usize {
        let readings = self
            .readings
            .iter()
            .filter(|(_, value)| *value > PRESSURE_MAX);
        if self.by == By::Pressure {
            readings.count()
        } else {
            0
        }
    }
}

/// The nearest-rank percentile `permille` of `values`: the `ceil(n * permille / 1000)`-th
/// smallest of `n`, the smallest when that is 0; `None` of no value.
pub(super) fn rank(mut values: Vec<f64>, permille: usize) -> Option<f64> {
    values.sort_by(f64::total_cmp);
    let at = (values.len() * permille).div_ceil(1000).max(1);
    values.get(at - 1).copied()
}

/// The measured CPU over the capacity of `sample`, when it has both and a capacity above 0.
fn measured(sample: &Sample) -> Option<f64> {
    let capacity = sample.capacity.filter(|capacity| *capacity > 0.0)?;
    Some(sample.measured? / capacity)
}

/// `load1` over the cores of `sample`, when it has both and cores above 0.
fn per_core(sample: &Sample) -> Option<f64> {
    let cores = sample.cores.filter(|cores| *cores > 0.0)?;
    Some(sample.load1? / cores)
}

/// Each host of `samples` with its readings and verdict.
pub(super) fn judge(samples: &[Sample]) -> Hosts<'_> {
    let mut rows = Hosts::new();
    let mut of_host = std::collections::BTreeMap::<&str, Vec<&Sample>>::new();
    for sample in samples {
        of_host
            .entry(sample.host.as_str())
            .or_default()
            .push(sample);
    }
    for (name, samples) in of_host {
        let pressure: Vec<(u64, f64)> = samples
            .iter()
            .filter_map(|sample| Some((sample.at_ms, sample.avg60?)))
            .collect();
        let (by, readings) = if pressure.is_empty() {
            let measured: Vec<(u64, f64)> = samples
                .iter()
                .filter_map(|sample| Some((sample.at_ms, measured(sample)?)))
                .collect();
            let by = if measured.is_empty() {
                By::Nothing
            } else {
                By::Measured
            };
            (by, measured)
        } else {
            (By::Pressure, pressure)
        };
        let values: Vec<f64> = readings.iter().map(|(_, value)| *value).collect();
        let loads: Vec<f64> = samples
            .iter()
            .filter_map(|sample| per_core(sample))
            .collect();
        let load = rank(loads.clone(), 500).zip(rank(loads, 1000));
        let avg10 = samples.iter().filter_map(|sample| sample.avg10);
        rows.insert(
            name,
            Host {
                by,
                rows: samples.len(),
                p95: rank(values.clone(), 950),
                max: rank(values, 1000),
                readings,
                avg10_max: avg10.max_by(f64::total_cmp),
                load,
            },
        );
    }
    rows
}
