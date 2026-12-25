//! A host refused every queued job for want of swap (`memory-no-swap`, [`super::memory_room`]),
//! said when it starts and when it ends, and a host's swap facts as a heartbeat changes them.
//!
//! **Said once.** Each refusal of a queued job on such a host is logged at debug only, and the
//! pass's info line counts them among every other reason, so at the default log level nothing
//! said for how long, or why, a host that took no job was refused them all. So the engine keeps,
//! across walks, the hosts that stand refused for want of swap with the swap facts their agent
//! stated ([`RemainingBook::standing`]), and says each change of it once: a warning when a walk
//! first refuses a host so (or refuses it with other facts than before), naming the facts
//! (`swap-bytes=8589934592 zswap=none compressor=none`); and an info line when a walk that judges
//! the host's memory no longer refuses it so, with the facts that host states now. A host a walk
//! does not hold to a memory capacity (not offered: cordoned, draining or held, or one the room
//! holds to none) keeps where it stood; a host the engine forgets leaves without a line, its
//! departure said where hosts leave.
//!
//! **Reshaped.** A heartbeat that changes a host's swap facts gives the host a new shape within
//! its session ([`js_registry::Placer::host_reshaped`]): the engine keeps that shape, which every
//! later walk judges, and tells the scheduler the worker's new capacity and capabilities as a
//! change within its registration (`Event::Capacity`), which opens no session and leaves what
//! the scheduler holds there as it was.

use js_sched::Event;
use js_types::sched::FarmTime;
use js_types::{HostId, Shape};
use tracing::{info, warn};

use super::Engine;
use super::memory_room::swap_facts;
use crate::map;

impl Engine {
    /// `host`, listed since its hello, is now placed as `shape`: a heartbeat changed the swap facts
    /// it is placed by (see the module documentation). A host the engine does not know is taken
    /// up as at a hello ([`Engine::host_up`]).
    pub fn host_reshaped(&mut self, host: &HostId, shape: &Shape, now: FarmTime) {
        if !self.hosts.contains_key(host) {
            return self.host_up(host, shape, now);
        }
        if let Ok((capacity, caps)) = map::host(shape) {
            let changed = Event::Capacity {
                worker: map::worker(host),
                capacity,
                caps,
            };
            self.feed(now, changed);
        }
        self.hosts.insert(host.clone(), shape.clone());
    }

    /// Says how the hosts the walk judged (`judged`: every host it held to a memory capacity)
    /// stand against the last walk's: each newly refused for want of swap, or refused with
    /// other facts, at warn; each no longer refused so at info. Called once the walk's refusals
    /// for want of swap are known ([`Engine::begin_remaining_walk`]).
    pub(super) fn say_no_swap(&mut self, judged: &[&HostId]) {
        for host in judged {
            let now = self.remaining.no_swap.get(*host).cloned();
            let before = self.remaining.standing.get(*host);
            if now.as_ref() == before {
                continue;
            }
            match now {
                Some(facts) => {
                    warn!(
                        host = %host,
                        facts = %facts,
                        "a host is refused every queued job: its agent reports no swap to take \
                         what its jobs hold beyond their memory charge"
                    );
                    self.remaining.standing.insert((*host).clone(), facts);
                }
                None => {
                    let caps = self.hosts.get(*host).map(Shape::capabilities);
                    let facts = caps.map(swap_facts).unwrap_or_default();
                    info!(
                        host = %host,
                        facts = %facts,
                        "a host is no longer refused queued jobs for want of swap"
                    );
                    self.remaining.standing.remove(*host);
                }
            }
        }
    }

    /// Forgets that `host` stood refused for want of swap: the engine forgets the host.
    pub(super) fn forget_no_swap(&mut self, host: &HostId) {
        self.remaining.standing.remove(host);
    }
}

#[cfg(test)]
#[path = "memory_no_swap_tests.rs"]
mod tests;
