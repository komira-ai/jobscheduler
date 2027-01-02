//! Where a replay's time goes ([`Costs`]): the time of each step of the replay's loop, and what
//! the placer's passes did phase by phase ([`PassWork`]), apart for the steps before the opening,
//! where the passes only learn, and from it. A part of the gate prints it after its figures
//! ([`super::recorded::gate_part`]); the gate holds none of it.

use std::collections::BTreeMap;
use std::fmt;
use std::time::Instant;

use js_sched_placer::pass_work::PassWork;

/// The time of each step of the replay's loop, and the placer's work, over some of its steps.
#[derive(Clone, Debug, Default)]
pub(crate) struct Part {
    /// How many steps of the loop ran.
    pub(crate) steps: u64,
    /// Each step of the loop, with how many times it ran and its time in all, in nanoseconds.
    pub(crate) loop_nanos: BTreeMap<&'static str, (u64, u64)>,
    /// What the placer's passes did.
    pub(crate) placer: PassWork,
}

impl Part {
    /// Adds the time since `since` to step `step` of the loop.
    pub(crate) fn timed(&mut self, step: &'static str, since: Instant) {
        let nanos = u64::try_from(since.elapsed().as_nanos()).unwrap_or(u64::MAX);
        let (count, total) = self.loop_nanos.entry(step).or_default();
        *count += 1;
        *total += nanos;
    }
}

/// Where a replay's time went: before the opening, and from it.
#[derive(Clone, Debug, Default)]
pub(crate) struct Costs {
    /// The steps before the opening, where the farm's own placements run and the passes learn.
    pub(crate) teach: Part,
    /// The steps from the opening, where the passes place the runs.
    pub(crate) window: Part,
}

/// Seconds, from nanoseconds, with three places.
fn secs(nanos: u64) -> String {
    format!("{:.3}", nanos as f64 / 1e9)
}

impl fmt::Display for Part {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        writeln!(f, "{} steps", self.steps)?;
        writeln!(f, "| step of the loop | runs | s |")?;
        writeln!(f, "|---|---:|---:|")?;
        for (step, (count, nanos)) in &self.loop_nanos {
            writeln!(f, "| {step} | {count} | {} |", secs(*nanos))?;
        }
        writeln!(f, "| phase of a pass | runs or items | s |")?;
        writeln!(f, "|---|---:|---:|")?;
        for (phase, count) in &self.placer.counts {
            let nanos = self
                .placer
                .nanos
                .get(phase)
                .map_or(String::new(), |n| secs(*n));
            writeln!(f, "| {phase} | {count} | {nanos} |")?;
        }
        Ok(())
    }
}

impl fmt::Display for Costs {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        writeln!(
            f,
            "where the replay's time went, before the opening (the passes learn):"
        )?;
        writeln!(f, "{}", self.teach)?;
        writeln!(
            f,
            "where the replay's time went, from the opening (the passes place):"
        )?;
        write!(f, "{}", self.window)
    }
}
