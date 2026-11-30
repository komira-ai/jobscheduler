//! `predicted`: lays what the job service predicted at each placement (`--placement-curves
//! shadow` or `on`, `docs/design/cpu-over-time.md`) against the CPU and memory its agents
//! recorded, from the records `js usage --json` prints.
//!
//! [`parse`] reads the records (one JSON object per line, either a `GetUsage` page or one usage
//! record) and [`report`] prints, in markdown:
//!
//! - a header of how the records were counted;
//! - **per host**: the placements on the host, the 2 s slots of the host's projection that were
//!   judged against what the host's jobs used, how many were short (used more than the
//!   projection, which is the host's charges, its residual and what the host judged the placed
//!   job to book: its curve when it was booked by its curve, else its flat number), by how much in all and at the worst, for CPU and for memory;
//! - **per class**: the runs, how many were booked by their curve, their CPU predictions by
//!   basis, the CPU the runs used and was predicted for them (per second of the runs with a
//!   series), the core-seconds they used above their prediction (short) and the prediction
//!   left over (spare), the most memory a run used, what was predicted of that run at the slot
//!   it reached it, and how many runs used more memory than predicted;
//! - **kind curves**: how many placements a class's own curve booked, how many a kind's
//!   curve booked (`--placement-kind-curves on`) and how many it would have booked (`shadow`),
//!   for each: the runs with a CPU series, how many overran the curve and the core-seconds they
//!   used above it, and the same for each class that had a kind curve;
//! - **largest misses**: the runs and placements that missed most, four tables.
//!
//! A run's seconds are those its series covers: point `i` of a series of granularity `g` covers
//! seconds `[i * g, (i + 1) * g)` of the run, cut at the run's length rounded up to a second. A
//! CPU point is in sixteenths of a core and a memory point in MiB. Second `s` of a run is in
//! slot `s / 2` of its prediction, and every second from 128 on in the last slot (64). A
//! series that is partial, whose granularity is not a power of two, or that has more than 128
//! points is not used.
//!
//! A class-curve placement has the basis curve and no kind curve. A kind-curve placement has a
//! kind curve (`kindCurveMillis`): the kind's curve, present when the job's class has none
//! (in records of a release before curves were booked from a class's first run, the kind's
//! passing curve, present when the class had no passing one), which booked the job when its
//! host booked it by curve (`judgedByCurve`) and booked
//! nothing otherwise. A run overran a curve when its peak CPU over its seconds is more than 25%
//! above the curve's peak over the slots those seconds reach, the 25% of the profiles'
//! calibrated check. A kind curve of a wrong length is left off its prediction, which stays
//! readable.
//!
//! A job's CPU is short by the sum over its seconds of what it used above its prediction at the
//! second's slot, and spare by the sum of what the prediction held above its use. Its worst
//! slot is the one whose mean use was most above the prediction. A job's memory is short by the
//! most any second used above its prediction.
//!
//! A host's slot `k` below 64 of a placement is judged over the window of 2 s from the
//! placement's time plus `2000 k` ms. What the host's jobs used is read from the records of
//! the same host that have a start time and a series: the mean of the two seconds' sums for CPU,
//! the larger of the two for memory. That counts only the jobs in the input with a series, so it
//! is a lower bound of the host's use and leaves out what no job owns, which the projection's
//! residual holds. The placed job is charged from the placement's time, as the placer charged it,
//! while its own use starts at its start. A placement whose window reaches past the host's last
//! record is still judged. The last slot (64) is not judged.

use thiserror::Error;

mod input;
mod judge;
mod kinds;
mod render;

pub use input::{Input, Run, parse};
pub(crate) use input::{number, prediction, series, text};
pub(crate) use render::cores;
pub use render::report;

/// A line of the records that does not read.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum PredictedError {
    /// The line is not a JSON object.
    #[error("line {line}: not a JSON object")]
    Line {
        /// The line, counted from 1.
        line: usize,
    },
}

#[cfg(test)]
#[path = "predicted/tests.rs"]
mod tests;
