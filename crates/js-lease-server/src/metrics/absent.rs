//! The brake on mass absence ([`crate::job_loss::brakes`]): `js_absent_brake_passes_total`, the
//! job passes it held, and `js_absent_brake_hosts`, a gauge of the hosts it held at this
//! server's last job pass, 0 while it does not hold. Only the server that claims a period runs
//! that period's pass, so a server that does not claim it leaves its gauge as its last claimed
//! pass set it.

use std::fmt::Write as _;
use std::sync::atomic::{AtomicU64, Ordering};

use super::Recorder;
use super::render::{counter, family};

/// The help text of the counter.
const PASSES_HELP: &str = "Job passes that ended no job for absence because more than one host, and more than half of the hosts that hold a live allocation, had no node row.";

/// The help text of the gauge.
const HOSTS_HELP: &str = "The hosts with no node row that the brake on mass absence kept from settlement at this server's last job pass; 0 while it does not hold.";

/// The job passes the brake held, and the hosts it held at the last job pass.
#[derive(Debug, Default)]
pub(super) struct AbsentBrake {
    passes: AtomicU64,
    hosts: AtomicU64,
}

impl AbsentBrake {
    /// A job pass's brake held `held` hosts, 0 when it did not hold: a pass that held is
    /// counted, and the gauge is set to `held` either way.
    pub(super) fn held(&self, held: usize) {
        self.passes
            .fetch_add(u64::from(held > 0), Ordering::Relaxed);
        let held = u64::try_from(held).unwrap_or(u64::MAX);
        self.hosts.store(held, Ordering::Relaxed);
    }

    /// The job passes held, and the hosts held at the last job pass.
    fn read(&self) -> (u64, u64) {
        let passes = self.passes.load(Ordering::Relaxed);
        (passes, self.hosts.load(Ordering::Relaxed))
    }

    /// Writes the counter and the gauge to `out`.
    pub(super) fn render(&self, out: &mut String) {
        let (passes, hosts) = self.read();
        counter(out, "js_absent_brake_passes_total", PASSES_HELP, passes);
        let name = "js_absent_brake_hosts";
        family(out, name, "gauge", HOSTS_HELP);
        let _ = writeln!(out, "{name} {hosts}");
    }
}

impl Recorder {
    /// The job passes the brake on mass absence held, and the hosts it held at the last pass.
    #[cfg(test)]
    pub(crate) fn absent_brakes(&self) -> (u64, u64) {
        self.absent.read()
    }
}
