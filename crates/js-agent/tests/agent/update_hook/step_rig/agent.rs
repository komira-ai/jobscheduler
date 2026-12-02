//! The agent a `cutover` stops, as the tests of an update that drains see it: its runs never end
//! on their own; the stop reaches it and it reads the drain bound file in its state root with the
//! agent's own reader (`js_agent::lifecycle::drain_bound`), so it reads exactly what the hook
//! wrote; it drains (the unit `deactivating`) for that bound, or for its `--drain-wait` when that
//! is shorter or there is no file, and not at all when it holds no run; then it stops the runs it
//! still holds, each `killed` with the detail `host-stop`, the lease server sees no lease left,
//! and the unit is `inactive` after the next pause.

use std::time::Duration;

use js_agent::lifecycle::drain_bound::{self, DrainBound};
use js_agent::update_hook::Clock;

use super::{Spy, euid};

/// The agent of the rig's unit.
pub struct RigAgent {
    /// The unit it runs in.
    unit: String,
    /// Its `--drain-wait`.
    drain_wait: Duration,
    /// The runs it holds, none of which ends on its own.
    runs: Vec<String>,
    /// When its drain ends, once a stop has reached it.
    ends_at_ms: Option<u64>,
    /// What it read of the drain bound file when the stop reached it.
    pub read: Option<DrainBound>,
    /// The results of the runs it stopped: the run, the outcome and the detail.
    pub ended: Vec<(String, &'static str, &'static str)>,
}

impl RigAgent {
    /// The agent of `unit`, with `--drain-wait` of `drain_wait_secs`, holding `runs`.
    pub fn new(unit: &str, drain_wait_secs: u64, runs: &[&str]) -> RigAgent {
        RigAgent {
            unit: unit.to_owned(),
            drain_wait: Duration::from_secs(drain_wait_secs),
            runs: runs.iter().map(|run| (*run).to_owned()).collect(),
            ends_at_ms: None,
            read: None,
            ended: Vec::new(),
        }
    }
}

impl Spy<'_> {
    /// The stop of `unit` reaches the rig's agent, when it runs `unit`: it reads the drain bound
    /// file and drains. `false` when the rig has no agent in `unit`.
    pub(super) fn agent_stops(&self, unit: &str) -> bool {
        let mut agent = self.agent.borrow_mut();
        let Some(agent) = agent.as_mut().filter(|agent| agent.unit == unit) else {
            return false;
        };
        let read = drain_bound::read(self.state.path(), euid());
        let wait = match &read {
            _ if agent.runs.is_empty() => Duration::ZERO,
            DrainBound::Asked(bound) => agent.drain_wait.min(*bound),
            DrainBound::Absent | DrainBound::Refused(_) => agent.drain_wait,
        };
        agent.read = Some(read);
        let wait_ms = u64::try_from(wait.as_millis()).unwrap();
        agent.ends_at_ms = Some(self.world.now_ms() + wait_ms);
        self.world.seed_unit(unit, "deactivating", "stop-sigterm");
        true
    }

    /// Time has passed: a drain whose end has come stops the runs still held and ends the unit.
    pub(super) fn agent_steps(&self) {
        let mut agent = self.agent.borrow_mut();
        let Some(agent) = agent.as_mut() else {
            return;
        };
        if agent.ends_at_ms.is_none_or(|end| self.world.now_ms() < end) {
            return;
        }
        agent.ends_at_ms = None;
        let stopped = agent.runs.drain(..).map(|run| (run, "killed", "host-stop"));
        agent.ended.extend(stopped);
        self.world.alter_host(|host| {
            host.leases = 0;
            host.lease = None;
        });
        self.world.seed_unit(&agent.unit, "inactive", "dead");
    }
}
