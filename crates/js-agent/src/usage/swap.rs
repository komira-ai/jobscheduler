//! The host's swap facts after the hello. The hello says the swap size and whether zswap is on
//! once, as the agent read them when it started (`Hello::swap_bytes`, `Hello::zswap`); a swap set
//! up after that (a swap file grown or zswap turned on by the host's own setup) would otherwise
//! reach the server only with the agent's next start. The session asks a [`SwapGauge`] before
//! each heartbeat and tells the server each fact that differs from what the session's hello said
//! (`Heartbeat::swap_bytes`, `Heartbeat::zswap`).
//!
//! [`HostSwap`] is the gauge the program uses. It reads what the hello read
//! ([`host_swap_bytes`] and [`host_zswap`]), at most once in [`SWAP_REREAD_MS`], so a heartbeat
//! every few seconds does not read the files every few seconds. A fact that cannot be read gives no
//! answer, which the session does not send: the server keeps the last value it took.

use std::cell::Cell;

use crate::Platform;
use crate::SharedClock;
use crate::facts::FileReader;
use crate::lifecycle::Clock;

use super::host::{host_swap_bytes, host_zswap};

/// The least time between two reads of the swap facts, in milliseconds: a minute.
pub const SWAP_REREAD_MS: u64 = 60_000;

/// The swap facts of the host at one reading; each `None` when it could not be read (and on a
/// Mac, which reads neither).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct SwapFacts {
    /// The swap size in bytes: `SwapTotal` of `/proc/meminfo`, 0 for none ([`host_swap_bytes`]).
    pub swap_bytes: Option<u64>,
    /// Whether zswap is on ([`host_zswap`]).
    pub zswap: Option<bool>,
}

/// What a session asks before a heartbeat: the host's swap facts now.
pub trait SwapGauge {
    /// The swap facts now.
    fn facts(&self) -> SwapFacts;
}

/// The gauge over the host's own files: what the hello read, read again at most once in
/// [`SWAP_REREAD_MS`] of the agent's clock.
pub struct HostSwap<'a> {
    platform: &'a Platform,
    files: &'a dyn FileReader,
    clock: SharedClock,
    /// When the facts were last read, on the clock, and what was read then.
    last: Cell<Option<(u64, SwapFacts)>>,
}

impl<'a> HostSwap<'a> {
    /// The gauge of the host `platform` names, reading `files`, timed by `clock`.
    #[must_use]
    pub fn new(platform: &'a Platform, files: &'a dyn FileReader, clock: SharedClock) -> Self {
        Self {
            platform,
            files,
            clock,
            last: Cell::new(None),
        }
    }
}

impl SwapGauge for HostSwap<'_> {
    fn facts(&self) -> SwapFacts {
        let now = self.clock.now_ms();
        match self.last.get() {
            Some((at, read)) if now.saturating_sub(at) < SWAP_REREAD_MS => read,
            _ => {
                let read = SwapFacts {
                    swap_bytes: host_swap_bytes(self.platform, self.files),
                    zswap: host_zswap(self.platform, self.files),
                };
                self.last.set(Some((now, read)));
                read
            }
        }
    }
}
