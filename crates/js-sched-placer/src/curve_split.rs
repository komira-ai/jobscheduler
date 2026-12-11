//! What a `cpu-curve` refusal says its reading term is made of, beside the terms that fill the
//! host's table ([`HostTable::terms`]): figures the refusal line prints and nothing books.
//!
//! The reading term is what the host's reading shows beyond the slot-0 charges of the jobs it
//! holds (`seen`), faded to the slot. Three things can make it large, and these figures tell
//! them apart:
//!
//! - **Jobs started inside the newest reading's window.** Such a job is not seen: it is charged
//!   in full, and the reading holds its use over the part of the window it ran too. A host table
//!   keeps the slot-0 charges of those jobs (`unseen`) and each one's charge times the share of
//!   the window it ran, summed (`overlap`): about how much of the reading is their use counted a
//!   second time. A job with no start read, or one that started after the window closed, is in
//!   neither: no reading holds any of its use.
//! - **Load on the host that is no job's**: what the reading shows beyond `seen` and `overlap`.
//! - **The pressure share of the demand**: the reading is the cores demanded, busy plus the busy
//!   cores times the share of the window in which some task waited for a CPU
//!   ([`js_types::sched::usage::NodeLoad::demand_millicores_since`]); the two parts are kept
//!   (`measured`).

use js_sched::{LoadView, MeasuredSplit};

use super::{HostTable, scale};

impl HostTable {
    /// Adds a job not seen by the newest reading to `unseen`, when it had started (`started`, in
    /// milliseconds of farm time) by the time the reading's `window` (opened, closed) closed: its
    /// slot-0 charge (the first of `charges`), and that charge times the share of the window from
    /// its start, or from the window's opening if it started before it, to the window's close.
    /// Nothing for a job with no start, one that started after the window closed, or a host whose
    /// reading has no window.
    pub(super) fn add_unseen(
        &mut self,
        charges: &[u64],
        started: Option<u64>,
        window: Option<(u64, u64)>,
    ) {
        let inside = started
            .zip(window)
            .filter(|(started, (_, closed))| started <= closed);
        let Some((started, (opened, closed))) = inside else {
            return;
        };
        let charge = charges.first().copied().unwrap_or(0);
        let ran = closed.saturating_sub(started.max(opened));
        // A window that closed when it opened (two readings at one farm time) has no share to
        // run: it is read as 1 ms long, so a job in it overlaps by nothing.
        let long = closed.saturating_sub(opened).max(1);
        let (unseen, overlap) = self.unseen;
        self.unseen = (
            unseen.saturating_add(charge),
            overlap.saturating_add(scale(charge, ran, long)),
        );
    }
}

/// The demand `view`'s reading measured, split into its busy and its pressure part, when the
/// host has a usable reading (as [`super::reading_of`] reads it: none in fallback).
pub(super) fn measured_of(view: &LoadView) -> Option<MeasuredSplit> {
    let usable = |figure: Option<u32>| figure.filter(|_| !view.fallback).map(u64::from);
    let busy = usable(view.measured_busy_cpu_millis);
    let split = |(measured, busy): (u64, u64)| MeasuredSplit {
        busy,
        pressure: measured.saturating_sub(busy),
    };
    usable(view.measured_cpu_millis).zip(busy).map(split)
}
