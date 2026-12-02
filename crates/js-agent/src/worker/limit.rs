//! What the session tells the worker about the server's silence: when it heard the server
//! (the alive contact at every answer, the applied contact at a 200 welcome or heartbeat
//! only) and the silence limit the last welcome carried, which the worker thread hands to
//! its lifecycle before its next step ([`Lifecycle::set_silence_limit`]).

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use super::Worker;
use crate::lifecycle::{Lifecycle, fits_grace, fits_limit};

/// The limit of the last welcome, until the worker thread takes it: 0 when none is waiting,
/// 1 for a welcome that told none, and 2 more than the milliseconds of a limit.
#[derive(Default)]
pub(super) struct Told(AtomicU64);

impl Told {
    /// Leaves `limit` for the worker thread, in place of one it has not taken.
    fn tell(&self, limit: Option<Duration>) {
        let millis = |limit: Duration| u64::try_from(limit.as_millis()).unwrap_or(u64::MAX - 2);
        let value = limit.map_or(1, |limit| millis(limit).saturating_add(2));
        self.0.store(value, Ordering::SeqCst);
    }

    /// Gives `life` the limit left for it, if there is one. The session checked it against
    /// the stop grace the lifecycle holds, so the lifecycle takes it.
    pub(super) fn apply(&self, life: &mut Lifecycle) {
        let limit = match self.0.swap(0, Ordering::SeqCst) {
            0 => return,
            1 => None,
            millis => Some(Duration::from_millis(millis - 2)),
        };
        let _ = life.set_silence_limit(limit);
    }
}

impl Worker {
    /// Says that the server was heard now, on the lifecycle's clock: an answer the server
    /// wrote to a hello or a heartbeat, whatever its status, whether or not
    /// [`Worker::try_deliver`] found room for it. The silence after which the lifecycle stops
    /// starting work counts from the last of these. It never waits.
    pub fn heard(&self) {
        self.contact.heard(self.clock.now_ms());
    }

    /// Says that the server applied a message of this host now: a 200 welcome or a 200
    /// heartbeat answer. The silence after which the lifecycle stops its jobs counts from the
    /// last of these, as the server's limit does. It never waits.
    pub fn applied(&self) {
        self.applied.heard(self.clock.now_ms());
    }

    /// Whether the silence bound outlasts the grace a welcome names (`grace_ms`) plus the
    /// stop grace; always for a worker that watches no silence.
    ///
    /// # Errors
    ///
    /// The text names `--silence-stop` and the numbers: a bound the server's own grace
    /// could trip.
    pub fn check_grace(&self, grace_ms: u64) -> Result<(), String> {
        self.silence.map_or(Ok(()), |(bound, stop_grace)| {
            fits_grace(bound, grace_ms, stop_grace)
        })
    }

    /// Takes the silence limit a welcome carried (`None`: it carried none, which clears the
    /// limit) for the lifecycle, which has it before its next step. Always taken by a worker
    /// that watches no silence.
    ///
    /// # Errors
    ///
    /// The stop grace plus the margin is not below the limit: the text names `--stop-grace`.
    /// The limit is not taken.
    pub fn set_silence_limit(&self, limit: Option<Duration>) -> Result<(), String> {
        self.silence.map_or(Ok(()), |(_, stop_grace)| {
            fits_limit(limit, stop_grace)?;
            self.handle.shared.limit.tell(limit);
            Ok(())
        })
    }
}
