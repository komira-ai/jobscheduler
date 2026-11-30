//! How often the lifecycle asks a mount provider again after a call it could not serve
//! (`docs/design/mount-providers.md`, section 4).
//!
//! A provider answers a call it cannot serve now `UNAVAILABLE` (or `RESOURCE_EXHAUSTED`, or
//! not within the call's bound) at once, and every such call is safe to ask again. Asked
//! again at every step, a provider in trouble is asked hundreds of times a second by one host.
//! So each call is paced twice:
//!
//! - **Per source** ([`Pace`]): after a failed `Prepare`, `Mount` or `Release` of a source,
//!   its next call waits [`wait_ms`] of the failures in a row so far, from the moment the
//!   failed call was sent: 1 s, then 2, 4, 8 and 16 s, and 16 s from then on, each between
//!   half of that and all of it. A success starts the count again. Measured from the send, a
//!   `Mount` that the provider held until its own bound (25 s for tierstore) is asked again at
//!   once.
//! - **Per provider** ([`Gate`]): once a provider has answered a `Prepare` or a `Mount`
//!   unavailable (tierstore takes every `Prepare` and refuses at `Mount`, at its placement
//!   limit or while it cannot read its store), the `Prepare`s of the starts whose sources are
//!   not out yet go to it one start at a time (the sources of one start together), each after
//!   the wait of the provider's failures in a row. A
//!   new start's `Prepare` waits its turn with the rest, so a host with many starts waiting
//!   sends a provider that turns them away one `Prepare` per wait, not one for each start. A
//!   `Prepare` it takes changes nothing (it says nothing of the `Mount` after it); a `Mount`
//!   it answers with a directory ends the failures in a row, so the next `Prepare` waits the
//!   first wait, and [`SERVED_TO_OPEN`] of them in a row, with no failure between, remove
//!   the gate. A provider at its placement limit serves one `Mount` for each placement freed
//!   and refuses the next, so its gate stays while starts wait on it, and the starts go one
//!   per wait instead of all at once each time it serves one.
//!
//! The jitter is not random: it is taken from FNV-1a of the source (or the provider) and the
//! count, so sources that failed together are spread apart and a test sees the same waits
//! every run.

use crate::lifecycle::ProviderAnswer;

/// The ceiling of the first wait, in milliseconds.
pub(super) const FIRST_MS: u64 = 1_000;

/// The highest ceiling of a wait, in milliseconds: below the 25 s a tierstore `Mount` holds
/// a tree that is not ready, so a provider that holds its calls is never waited on longer
/// than it held.
pub(super) const CEILING_MS: u64 = 16_000;

/// The doublings after which [`FIRST_MS`] is at [`CEILING_MS`].
const MAX_DOUBLINGS: u32 = 4;

/// The `Mount`s a provider must answer with a directory in a row, with no failure between,
/// before its [`Gate`] is removed: one served `Mount` is what a provider at its placement
/// limit answers each time a placement is freed, and removing the gate then would send it
/// the `Prepare` of every waiting start at once.
pub(super) const SERVED_TO_OPEN: u32 = 4;

/// FNV-1a of `text` and `count`, for the jitter.
fn spread(text: &str, count: u32) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in text.bytes().chain(count.to_le_bytes()) {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash
}

/// The wait after a failure that follows `failures` failures in a row, of the source or
/// provider `seed` names: a ceiling of [`FIRST_MS`] doubled once for each of them, at most
/// [`CEILING_MS`], and somewhere from half the ceiling to the ceiling.
pub(super) fn wait_ms(failures: u32, seed: &str) -> u64 {
    let ceiling = (FIRST_MS << failures.min(MAX_DOUBLINGS)).min(CEILING_MS);
    let half = ceiling / 2;
    half + spread(seed, failures) % (half + 1)
}

/// What a failed answer did to a source's pace: the failures in a row it now has, and how
/// long after it the next call waits from now.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Step {
    /// The failures in a row, this one included.
    pub(super) failures: u32,
    /// How long from now until the next call may be sent.
    pub(super) wait_ms: u64,
}

/// The pace of one source's calls.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct Pace {
    /// The failed answers in a row.
    failures: u32,
    /// When the call that is out was sent; `None` when none is out.
    sent_ms: Option<u64>,
    /// When the next call may be sent.
    again_ms: u64,
    /// The failures were kept through a success that did not end them ([`Pace::resume`]):
    /// the next call is not one sent again, until an answer to it.
    resumed: bool,
}

impl Pace {
    /// Whether asking now is allowed: a call is out (asking it sends nothing and takes its
    /// answer), or the wait after the last failure has passed.
    pub(super) fn due(&self, now_ms: u64) -> bool {
        self.sent_ms.is_some() || now_ms >= self.again_ms
    }

    /// Whether an ask now sends a call: none is out.
    pub(super) fn idle(&self) -> bool {
        self.sent_ms.is_none()
    }

    /// Whether a call sent now is sent again after a failure of the source's last call: there
    /// were failures, and no success since ([`Pace::resume`] is not one that ends them).
    pub(super) fn retrying(&self) -> bool {
        self.failures > 0 && !self.resumed
    }

    /// Keeps `failures` failures in a row through the success just answered: a `Prepare`
    /// sent again after a `Mount` that failed was taken, and the `Mount` after it is still in
    /// that run of failures, so its own failure waits longer and not the first wait again. The
    /// `Mount` follows a success, so it is not counted as sent again ([`Pace::retrying`]).
    pub(super) fn resume(&mut self, failures: u32) {
        self.failures = failures;
        self.resumed = failures > 0;
    }

    /// The failed answers in a row so far.
    pub(super) fn failures(&self) -> u32 {
        self.failures
    }

    /// When the call that is out was sent.
    pub(super) fn sent_at(&self) -> Option<u64> {
        self.sent_ms
    }

    /// Notes an ask at `now_ms`: the moment a call is sent when none was out.
    pub(super) fn asked(&mut self, now_ms: u64) {
        self.sent_ms.get_or_insert(now_ms);
    }

    /// Takes the answer of the ask: a success starts the count again; a failure (refused,
    /// failed or unavailable) counts one more and sets the next call after the wait from the send;
    /// `Pending` leaves the call out. A failure gives the [`Step`] it took; `seed` names the
    /// source, for the jitter.
    pub(super) fn answered(
        &mut self,
        answer: &ProviderAnswer,
        now_ms: u64,
        seed: &str,
    ) -> Option<Step> {
        match answer {
            ProviderAnswer::Pending => None,
            ProviderAnswer::Done(_) => {
                *self = Self::default();
                None
            }
            ProviderAnswer::Refused(_)
            | ProviderAnswer::Failed(_)
            | ProviderAnswer::Unavailable(_) => {
                let sent = self.sent_ms.take().unwrap_or(now_ms);
                self.resumed = false;
                let wait = wait_ms(self.failures, seed);
                self.failures = self.failures.saturating_add(1);
                self.again_ms = sent.saturating_add(wait);
                Some(Step {
                    failures: self.failures,
                    wait_ms: self.again_ms.saturating_sub(now_ms),
                })
            }
        }
    }
}

/// The pace of the `Prepare`s to one provider while it fails calls.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct Gate {
    /// The failures in a row (a `Prepare` or a `Mount` answered unavailable), counted once
    /// for each turn; 0 after a `Mount` it served.
    failures: u32,
    /// When the next `Prepare` may be sent.
    again_ms: u64,
    /// When the gate last let a `Prepare` through; `None` once a failure of a call sent since
    /// was counted.
    turn_ms: Option<u64>,
    /// The `Mount`s answered with a directory since the last failure.
    served: u32,
}

impl Gate {
    /// Whether a `Prepare` may be sent now: the wait after the last one sent or failed has
    /// passed.
    pub(super) fn open(&self, now_ms: u64) -> bool {
        now_ms >= self.again_ms
    }

    /// A `Prepare` is sent at `now_ms` to the provider `name`: it takes the turn, and the
    /// next one waits from now the wait of the failures in a row before the last (the first
    /// wait once a `Mount` was served), so one goes at a time.
    pub(super) fn sent(&mut self, now_ms: u64, name: &str) {
        let wait = wait_ms(self.failures.saturating_sub(1), name);
        self.again_ms = now_ms.saturating_add(wait);
        self.turn_ms = Some(now_ms);
    }

    /// A `Prepare` or a `Mount` to the provider `name` sent at `sent_ms` was answered
    /// unavailable. The first failure, and the failure of a call sent since the gate last let
    /// a `Prepare` through (the `Prepare` of that turn, or the `Mount` after it), count one
    /// more failure in a row: the next `Prepare` waits the longer wait from that send. Any
    /// other (a call that was already out with others when the provider began to fail) counts
    /// nothing, so calls that fail together grow the wait once, not once each; it still keeps
    /// the next `Prepare` from going before the present wait after its send. Either ends the
    /// `Mount`s served in a row. (A refusal is about the ref, not the provider, and changes
    /// nothing.)
    pub(super) fn failed(&mut self, sent_ms: u64, name: &str) {
        let counts = self.failures == 0 || self.turn_ms.is_some_and(|turn| sent_ms >= turn);
        let wait = match counts {
            true => {
                let wait = wait_ms(self.failures, name);
                self.failures = self.failures.saturating_add(1);
                self.turn_ms = None;
                wait
            }
            false => wait_ms(self.failures - 1, name),
        };
        self.again_ms = self.again_ms.max(sent_ms.saturating_add(wait));
        self.served = 0;
    }

    /// A `Mount` to the provider was answered with a directory: the failures in a row end,
    /// and one more is served in a row. Whether the gate is to be removed now: the
    /// [`SERVED_TO_OPEN`]th in a row.
    pub(super) fn served(&mut self) -> bool {
        self.failures = 0;
        self.served = self.served.saturating_add(1);
        self.served >= SERVED_TO_OPEN
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn down() -> ProviderAnswer {
        ProviderAnswer::Unavailable("down".to_owned())
    }

    /// Asserts that each wait lies between half its ceiling and the ceiling, the ceiling
    /// doubling from 1 s for each failure before it up to 16 s and staying there, and that
    /// the jitter differs between two sources. Catches a wait that does not grow, one that
    /// grows past the ceiling (or overflows for a long run of failures), and jitter that
    /// sends sources that failed together back together.
    #[test]
    fn the_wait_doubles_to_its_ceiling_and_is_jittered() {
        let ceilings = [1_000, 2_000, 4_000, 8_000, 16_000, 16_000, 16_000];
        for (failures, ceiling) in (0u32..).zip(ceilings) {
            let wait = wait_ms(failures, "tier/r1#0");
            assert!(
                (ceiling / 2..=ceiling).contains(&wait),
                "{failures}: {wait}"
            );
        }
        assert!((8_000..=16_000).contains(&wait_ms(u32::MAX, "tier/r1#0")));
        let apart = (0..8).filter(|n| wait_ms(*n, "tier/r1#0") != wait_ms(*n, "tier/r2#0"));
        assert!(apart.count() > 0, "two sources share every wait");
        assert_eq!(wait_ms(3, "tier/r1#0"), wait_ms(3, "tier/r1#0"));
    }

    /// Asserts that a pace resumed through a success keeps its failures, so the next failure
    /// waits the next wait and counts on from them, that the call after it is not one sent
    /// again, and that the next failure makes the call after that one sent again; and that
    /// resuming no failures leaves a fresh pace. Catches a `Prepare` sent again after a failed
    /// `Mount` whose success starts the waits over, and a `Mount` after a success counted as
    /// a retry.
    #[test]
    fn a_resumed_pace_keeps_its_failures_and_is_not_a_retry() {
        let mut pace = Pace::default();
        pace.asked(0);
        pace.answered(&down(), 0, "s");
        pace.asked(5_000);
        pace.answered(&ProviderAnswer::Done(None), 5_000, "s");
        assert!(!pace.retrying());
        pace.resume(1);
        assert_eq!(pace.failures(), 1);
        assert!(!pace.retrying(), "the call after a success");
        pace.asked(5_000);
        let step = pace.answered(&down(), 5_000, "s").expect("a step");
        assert_eq!(
            step,
            Step {
                failures: 2,
                wait_ms: wait_ms(1, "s")
            }
        );
        assert!(pace.retrying(), "sent again after that failure");
        let mut fresh = Pace::default();
        fresh.resume(0);
        assert_eq!(fresh, Pace::default());
    }

    /// Asserts that a source's pace is due while a call is out and once its wait has passed
    /// (measured from the send), not before, and starts again at a success. Catches a pace
    /// that holds back the ask that takes an answer, one measured from the answer, and a
    /// count that a success does not end.
    #[test]
    fn a_pace_waits_from_the_send_and_a_success_ends_it() {
        let mut pace = Pace::default();
        assert!(pace.due(0));
        assert!(pace.idle());
        pace.asked(100);
        assert!(!pace.idle());
        pace.asked(150);
        assert_eq!(pace.sent_at(), Some(100), "the first ask sent it");
        assert_eq!(pace.answered(&ProviderAnswer::Pending, 150, "s"), None);
        let first = pace.answered(&down(), 300, "s").expect("a step");
        let wait = wait_ms(0, "s");
        assert_eq!(
            first,
            Step {
                failures: 1,
                wait_ms: 100 + wait - 300
            }
        );
        assert!(!pace.due(100 + wait - 1));
        assert!(pace.due(100 + wait));
        pace.asked(30_000);
        let refused = ProviderAnswer::Refused("no".to_owned());
        let second = pace.answered(&refused, 60_000, "s").expect("a step");
        assert_eq!(
            second,
            Step {
                failures: 2,
                wait_ms: 0
            },
            "held longer than the wait"
        );
        assert_eq!(pace.failures(), 2);
        pace.asked(60_000);
        let failed = ProviderAnswer::Failed("not prepared".to_owned());
        let third = pace.answered(&failed, 60_000, "s").expect("a step");
        assert_eq!(third.failures, 3, "a provider's state counts as a failure");
        pace.asked(60_000);
        assert_eq!(
            pace.answered(&ProviderAnswer::Done(None), 60_001, "s"),
            None
        );
        assert_eq!(pace, Pace::default());
    }

    /// Asserts that a failure handed over with no call noted as out waits from now.
    #[test]
    fn a_failure_with_no_send_noted_waits_from_now() {
        let mut pace = Pace::default();
        let step = pace.answered(&down(), 5_000, "s").expect("a step");
        assert_eq!(step.wait_ms, wait_ms(0, "s"));
        assert!(!pace.due(5_000 + step.wait_ms - 1));
    }

    /// Asserts that a provider's gate is open until a call fails, then lets one `Prepare`
    /// through per wait (the send takes the turn), and that each failure grows the wait.
    /// Catches a gate that lets every waiting source through at once, and one that does not
    /// grow.
    #[test]
    fn a_gate_lets_one_prepare_through_per_wait() {
        let mut gate = Gate::default();
        assert!(gate.open(0));
        gate.failed(10, "tier");
        let first = wait_ms(0, "tier");
        assert!(!gate.open(10 + first - 1));
        assert!(gate.open(10 + first));
        gate.sent(10 + first, "tier");
        assert!(!gate.open(10 + first), "the send took the turn");
        let turn = 10 + first + wait_ms(0, "tier");
        assert!(gate.open(turn));
        gate.failed(turn, "tier");
        assert!(!gate.open(turn + wait_ms(1, "tier") - 1));
        assert!(gate.open(turn + wait_ms(1, "tier")));
    }

    /// Asserts that `Prepare`s that were out together and fail together count one failure,
    /// so the gate opens again after the first wait, not the fourth; and that a failure of a
    /// `Prepare` the gate let through counts. Catches a provider that answers a burst of
    /// in-flight `Prepare`s unavailable being held shut for 8 to 16 s at once.
    #[test]
    fn prepares_that_fail_together_count_once() {
        let mut gate = Gate::default();
        for _ in 0..4 {
            gate.failed(10, "tier");
        }
        let first = 10 + wait_ms(0, "tier");
        assert!(!gate.open(first - 1));
        assert!(gate.open(first), "one failure in a row, not four");
        gate.sent(first, "tier");
        gate.failed(first, "tier");
        assert!(!gate.open(first + wait_ms(1, "tier") - 1));
        assert!(gate.open(first + wait_ms(1, "tier")));
    }

    /// Asserts that a `Mount` served through a shut gate ends the failures in a row, so the
    /// next `Prepare` waits the first wait and not the longer one, while the gate stays and
    /// still lets one `Prepare` through per wait; that a failure between two served `Mount`s
    /// starts their count again; and that the gate is to be removed at the
    /// [`SERVED_TO_OPEN`]th served in a row, not before. Catches a gate that one served
    /// `Mount` removes (a provider at its placement limit, which serves one `Mount` for each
    /// placement freed, is then sent the `Prepare` of every waiting start at once), one that
    /// a served `Mount` leaves at the long wait, and one that counts served `Mount`s across a
    /// failure.
    #[test]
    fn served_mounts_end_the_failures_and_a_run_of_them_removes_the_gate() {
        let mut gate = Gate::default();
        gate.failed(0, "tier");
        for turn in 1..4u64 {
            let at = turn * 20_000;
            gate.sent(at, "tier");
            gate.failed(at, "tier");
        }
        let at = 100_000;
        gate.sent(at, "tier");
        assert!(!gate.open(at + wait_ms(3, "tier") - 1), "four in a row");
        assert!(!gate.served(), "one served is not a run");
        gate.sent(200_000, "tier");
        assert!(!gate.open(200_000 + wait_ms(0, "tier") - 1));
        assert!(gate.open(200_000 + wait_ms(0, "tier")), "the first wait");
        for _ in 1..SERVED_TO_OPEN - 1 {
            assert!(!gate.served());
        }
        gate.failed(300_000, "tier");
        assert!(!gate.open(300_000 + wait_ms(0, "tier") - 1), "shut again");
        for _ in 1..SERVED_TO_OPEN {
            assert!(!gate.served(), "counted again from the failure");
        }
        assert!(gate.served(), "the run removes the gate");
    }
}
