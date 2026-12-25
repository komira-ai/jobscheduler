//! The heartbeat the fake agent of the job rig sends ([`Rig::heartbeat`]).

use js_agent_wire::{Heartbeat, Taint};

use super::{FakeAgent, Rig};

impl Rig {
    /// The next heartbeat of `agent`'s host reporting `taint`, as [`Rig::beat_reporting`] sends it.
    pub(crate) fn heartbeat(&self, agent: &FakeAgent, taint: Option<Taint>) -> Heartbeat {
        let (epoch, session) = self.sessions[&agent.host].clone();
        let seq = self.seq.as_ref();
        let seq = seq.map(|seq| seq.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1);
        Heartbeat {
            seq,
            host_id: agent.host.clone(),
            epoch,
            session,
            phase: agent.phase,
            held: Vec::new(),
            results: Vec::new(),
            taint,
            taint_cleared: None,
            tainted: agent.tainted,
            exclusive_ready: agent.ready.clone(),
            exclusive_refused: agent.refused.clone(),
            load: None,
            disk_gib: None,
            providers_down: None,
            jobs: agent.listing(),
            retired_jobs: agent.retired.iter().cloned().collect(),
            swap_bytes: None,
            zswap: None,
            log_grant_state: agent.log_state(),
        }
    }
}
