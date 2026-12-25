//! The heartbeat a session sends: what it carries (the worker's snapshot, the outbox's load, the
//! free disk, the mount providers down and the swap facts, each as the module documentation of
//! the session says) and how the outbox is told how it went.

use js_agent_wire::{Heartbeat, NodeLoad, Phase, ValidationError};
use serde_json::Value;

use super::swap::Swap;
use super::verdict::{Verdict, verdict};
use super::{HEARTBEAT_PATH, Live, Reason, Session};
use crate::exclusive::Fields;
use crate::refused_body::code_of;
use crate::transport::Answer;
use crate::usage::{Outbox, SwapFacts, SwapGauge};
use crate::worker::Snapshot;

/// Tells the outbox how the heartbeat that carried its load went (see the module
/// documentation).
fn settle(outbox: &Outbox, sent: &Result<Answer, Reason>) {
    let Ok(answer) = sent else {
        return outbox.failed();
    };
    match verdict(answer.status, &code_of(&answer.body)) {
        Verdict::Done => outbox.delivered(),
        Verdict::Fatal => outbox.refused(),
        Verdict::Conflict | Verdict::Retry => outbox.failed(),
    }
}

impl<'a> Session<'a> {
    /// The same session asking `gauge` for the host's swap facts before each heartbeat and
    /// sending each one that differs from what the session's hello said (see the module
    /// documentation of the session).
    #[must_use]
    pub fn with_swap(self, gauge: &'a dyn SwapGauge) -> Self {
        Self {
            swap: Some(Swap::new(gauge)),
            ..self
        }
    }

    /// Sends a heartbeat carrying the outbox's load, and tells the outbox how it went.
    pub(super) fn send_beat(
        &mut self,
        live: &Live,
        lease: Fields,
        jobs: Snapshot,
    ) -> Result<Answer, Reason> {
        self.seq = self.seq.saturating_add(1);
        let load = self.usage.as_ref().and_then(|outbox| outbox.take());
        self.saying = self
            .disk
            .and_then(|gauge| gauge.gib())
            .filter(|gib| Some(*gib) != self.told);
        let down = self.down.say(jobs.providers_down.clone());
        let hello = &mut self.hello;
        let swap = self.swap.as_mut().map(|swap| swap.say(hello));
        let tainted = jobs.tainted.unwrap_or_default();
        self.health
            .iter()
            .for_each(|health| health.own_taint(tainted, jobs.taint_detail.as_deref()));
        let carried = (load, down, swap.unwrap_or_default());
        let message = self.heartbeat_message(live, lease, jobs, carried);
        let sent = self.post(HEARTBEAT_PATH, message);
        if let Some(outbox) = &self.usage {
            settle(outbox, &sent);
        }
        sent
    }

    fn heartbeat_message(
        &self,
        live: &Live,
        lease: Fields,
        jobs: Snapshot,
        (load, providers_down, swap): (Option<NodeLoad>, Option<Vec<String>>, SwapFacts),
    ) -> Result<Value, ValidationError> {
        // The lease puts the agent in a phase only when nothing else does.
        let phase = match (self.phase, lease.phase) {
            (Phase::Serving, Some(phase)) => phase,
            (phase, _) => phase,
        };
        let beat = Heartbeat {
            seq: Some(self.seq),
            host_id: self.hello.host_id.clone(),
            epoch: live.epoch,
            session: live.secret.0.clone(),
            phase,
            held: Vec::new(),
            results: Vec::new(),
            taint: jobs.taint,
            taint_cleared: jobs.taint_cleared,
            tainted: jobs.tainted,
            exclusive_ready: lease.ready,
            exclusive_refused: lease.refused,
            load,
            disk_gib: self.saying,
            providers_down,
            jobs: jobs.jobs,
            retired_jobs: jobs.retired_jobs,
            log_grant_state: self.log_grant.as_ref().map(|cell| cell.state()),
            swap_bytes: swap.swap_bytes,
            zswap: swap.zswap,
        };
        beat.validate()
            .map(|()| serde_json::to_value(&beat).unwrap_or_default())
    }
}
