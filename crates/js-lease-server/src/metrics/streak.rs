//! The changes of hosts' start streaks this server wrote ([`crate::host_starts`]):
//! `js_host_start_streak_total`, by host and by `change`: `held-back` (the host's agent refused
//! its last starts for a cause of the host, and no pass offers it until its probe time),
//! `probe-refused` (the one job sent to a held-back host at its probe time was refused) and
//! `recovered` (a held-back host started a job, and takes placements again). Each is
//! counted by the server that applied the heartbeat that brought it.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::sync::{Mutex, PoisonError};

use js_types::HostId;

use super::Recorder;
use super::render::{family, label};

/// What changed of a host's start streak.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum StreakChange {
    /// The host is held back from placement.
    HeldBack,
    /// The probe job sent to the held-back host was refused.
    ProbeRefused,
    /// The held-back host started a job, and takes placements again.
    Recovered,
}

impl StreakChange {
    /// The label value of the change.
    fn as_str(self) -> &'static str {
        match self {
            StreakChange::HeldBack => "held-back",
            StreakChange::ProbeRefused => "probe-refused",
            StreakChange::Recovered => "recovered",
        }
    }
}

/// The name of the family.
const NAME: &str = "js_host_start_streak_total";

/// The help text of the family: its definition.
const HELP: &str = "Changes of a host's start streak this server wrote, by host and change: held-back (its agent refused its last starts for a cause of the host, so no pass offers it until one probe job may be sent), probe-refused (the probe job sent to a held-back host was refused, and the next probe waits longer) and recovered (a held-back host started a job and takes placements again).";

/// The changes counted, by host and change.
#[derive(Debug, Default)]
pub(super) struct Streaks(Mutex<BTreeMap<(String, &'static str), u64>>);

impl Streaks {
    /// Counts `change` of `host`'s streak.
    pub(super) fn note(&self, host: &HostId, change: StreakChange) {
        let mut counts = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        *counts
            .entry((host.as_str().to_owned(), change.as_str()))
            .or_default() += 1;
    }

    /// The changes counted, by host and change label.
    fn read(&self) -> BTreeMap<(String, &'static str), u64> {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    /// Writes the family to `out`.
    pub(super) fn render(&self, out: &mut String) {
        family(out, NAME, "counter", HELP);
        for ((host, change), count) in self.read() {
            let host = label(&host);
            let _ = writeln!(out, "{NAME}{{host=\"{host}\",change=\"{change}\"}} {count}");
        }
    }
}

impl Recorder {
    /// The changes of hosts' start streaks counted, by host and change label.
    #[cfg(test)]
    pub(crate) fn start_streaks(&self) -> BTreeMap<(String, &'static str), u64> {
        self.streaks.read()
    }
}
