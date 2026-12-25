//! The swap facts as the heartbeats carry them (`swap_bytes`, `zswap`): [`Swap`]. Before each
//! heartbeat the session reads the gauge ([`SwapGauge`]); once a fact differs from what the hello
//! of the session said, it rides that heartbeat and every one after it in the session as last
//! read (back at the hello's value too), so a server that did not take an earlier one (another
//! instance, or one that took the host up from its row) learns it from the next. Each fact read
//! is also written into the hello, so the next hello (a new session, after the server lost this
//! one) says it from the start and the beats of that session carry nothing of it. A fact the gauge could not read, and a swap size past the
//! wire's bound ([`MAX_MEMORY_BYTES`]), is not sent: the server keeps the last value it took.

use js_agent_wire::Hello;
use js_agent_wire::limits::MAX_MEMORY_BYTES;

use crate::usage::{SwapFacts, SwapGauge};

/// The gauge the session reads, what the hello of the session said, and which facts have since
/// moved off it.
pub(super) struct Swap<'a> {
    gauge: &'a dyn SwapGauge,
    /// The swap facts the hello the server welcomed said ([`Swap::welcomed`]).
    said: SwapFacts,
    /// Whether the swap size, and zswap, has differed from what the hello said since the
    /// welcome: from then on every beat of the session carries it as last read, even when it
    /// is read back to the hello's value or cannot be read.
    moved: (bool, bool),
}

impl<'a> Swap<'a> {
    /// Reads `gauge` before each heartbeat.
    pub(super) fn new(gauge: &'a dyn SwapGauge) -> Self {
        Self {
            gauge,
            said: SwapFacts::default(),
            moved: (false, false),
        }
    }

    /// The server welcomed `hello`: the session's beats carry what moves off its facts.
    pub(super) fn welcomed(&mut self, hello: &Hello) {
        self.said = SwapFacts {
            swap_bytes: hello.swap_bytes,
            zswap: hello.zswap,
        };
        self.moved = (false, false);
    }

    /// What a heartbeat about to be sent carries: each fact as last read (written into `hello`,
    /// for the next hello) once it has differed from what the session's hello said; `None` for
    /// one that never has. A fact the gauge cannot read keeps its last reading.
    pub(super) fn say(&mut self, hello: &mut Hello) -> SwapFacts {
        let mut read = self.gauge.facts();
        // A size past the wire's bound would make the hello and every beat unsendable.
        read.swap_bytes = read.swap_bytes.filter(|bytes| *bytes <= MAX_MEMORY_BYTES);
        hello.swap_bytes = read.swap_bytes.or(hello.swap_bytes);
        hello.zswap = read.zswap.or(hello.zswap);
        self.moved.0 |= hello.swap_bytes != self.said.swap_bytes;
        self.moved.1 |= hello.zswap != self.said.zswap;
        SwapFacts {
            swap_bytes: hello.swap_bytes.filter(|_| self.moved.0),
            zswap: hello.zswap.filter(|_| self.moved.1),
        }
    }
}
