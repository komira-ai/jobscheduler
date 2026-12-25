//! The host's swap facts after the hello: the session asks its gauge before each heartbeat and
//! puts each fact that differs from what the session's hello said in every heartbeat of the
//! session, and a new session's hello says the facts as last read. The gauge is a fake that
//! answers from a list; no file is read.

use std::cell::RefCell;
use std::collections::VecDeque;

use js_agent::usage::{SwapFacts, SwapGauge};
use js_agent::{HEARTBEAT_PATH, HELLO_PATH, Session};
use js_agent_wire::limits::MAX_MEMORY_BYTES;
use serde_json::Value;

use crate::support::{Reply, Script, Sent, beat_ok, hello, refused, welcome};

const GIB: u64 = 1 << 30;

/// Readings in order; the last one repeats.
struct Readings(RefCell<VecDeque<SwapFacts>>);

impl Readings {
    fn of(values: &[(Option<u64>, Option<bool>)]) -> Self {
        let facts = values
            .iter()
            .map(|&(swap_bytes, zswap)| SwapFacts { swap_bytes, zswap });
        Self(RefCell::new(facts.collect()))
    }
}

impl SwapGauge for Readings {
    fn facts(&self) -> SwapFacts {
        let mut left = self.0.borrow_mut();
        match left.len() {
            0 | 1 => left.front().copied().unwrap_or_default(),
            _ => left.pop_front().unwrap_or_default(),
        }
    }
}

/// The two swap fields of a body, `None` where the body has no such field.
fn facts(body: &Value) -> (Option<u64>, Option<bool>) {
    let swap = body.get("swap_bytes").map(|n| n.as_u64().unwrap());
    (swap, body.get("zswap").map(|on| on.as_bool().unwrap()))
}

/// The swap fields of every body sent to `path`.
fn told(sent: &Sent, path: &str) -> Vec<(Option<u64>, Option<bool>)> {
    let sent = sent.borrow();
    let bodies = sent.iter().filter(|(to, _)| to == path);
    bodies.map(|(_, body)| facts(body)).collect()
}

/// A session whose first hello said `said`, over `replies`, asking `gauge` before each
/// heartbeat; ticked `ticks` times.
fn run(said: (Option<u64>, Option<bool>), gauge: &dyn SwapGauge, replies: Vec<Reply>) -> Sent {
    let ticks = replies.len();
    let (mut transport, sent) = Script::new(replies);
    let mut first = hello("h1");
    (first.swap_bytes, first.zswap) = said;
    let lowest = crate::support::lowest();
    let mut session = Session::new(first, &mut transport, lowest).with_swap(gauge);
    for _ in 0..ticks {
        let _ = session.tick();
    }
    sent
}

/// Asserts a fact that differs from what the hello said rides every heartbeat of the session
/// from the first one after it was read, and a fact the same as the hello's rides none: the
/// hello says 8 GiB and zswap off; the gauge reads that for one beat, then 64 GiB with zswap
/// still off, then zswap on as well. Catches a session that never sends the facts (the server
/// would refuse the host every job until the agent starts again), one that sends them unchanged
/// (every beat would carry them), and one that stops once one beat was answered (a server that
/// took the host up from its row since would never learn them).
#[test]
fn a_changed_swap_fact_rides_every_later_heartbeat_and_an_unchanged_one_none() {
    let gauge = Readings::of(&[
        (Some(8 * GIB), Some(false)),
        (Some(64 * GIB), Some(false)),
        (Some(64 * GIB), Some(true)),
    ]);
    let replies = vec![welcome(1), beat_ok(), beat_ok(), beat_ok(), beat_ok()];
    let sent = run((Some(8 * GIB), Some(false)), &gauge, replies);
    let big = Some(64 * GIB);
    let wanted = vec![
        (None, None),
        (big, None),
        (big, Some(true)),
        (big, Some(true)),
    ];
    assert_eq!(told(&sent, HEARTBEAT_PATH), wanted);
}

/// Asserts a beat that did not reach the server, and one the server refused, are followed by
/// beats that say the facts again, and that after the server lost the session the agent's next
/// hello says the facts as last read and the beats of that session carry none of them. Catches
/// a fact counted as told when it was sent (a lost beat would lose it), and a new session whose
/// hello still says the facts of the agent's start (its server would refuse the host again).
#[test]
fn a_swap_fact_is_said_again_until_a_new_hello_says_it() {
    let gauge = Readings::of(&[(Some(64 * GIB), Some(true))]);
    let down: Reply = Err("down".to_owned());
    let replies = vec![
        welcome(1),
        down,
        refused(503, "busy"),
        beat_ok(),
        refused(409, "stale-epoch"),
        welcome(2),
        beat_ok(),
    ];
    let sent = run((Some(8 * GIB), None), &gauge, replies);
    let said = (Some(64 * GIB), Some(true));
    let beats = told(&sent, HEARTBEAT_PATH);
    assert_eq!(beats, vec![said, said, said, said, (None, None)]);
    let hellos = told(&sent, HELLO_PATH);
    assert_eq!(hellos, vec![(Some(8 * GIB), None), said]);
}

/// Asserts a fact the gauge could not read is not sent when it never moved off the hello's, and
/// is sent at its last reading when it did; a swap size past the wire's bound is read as no
/// reading (the beat would be refused); and a hello that could not read a fact is followed by
/// beats that say it once it can be read. Catches an unread fact sent as 0 or as off (the server would take
/// the host for one with no swap), a hello whose fact an unread gauge wipes, and an oversized
/// figure that makes every beat unsendable.
#[test]
fn an_unread_or_unsendable_swap_fact_is_not_said() {
    let gauge = Readings::of(&[
        (None, Some(true)),
        (Some(MAX_MEMORY_BYTES + 1), None),
        (Some(16 * GIB), None),
    ]);
    let replies = vec![
        welcome(1),
        beat_ok(),
        beat_ok(),
        beat_ok(),
        refused(409, "stale-epoch"),
        welcome(2),
    ];
    let sent = run((None, Some(false)), &gauge, replies);
    let beats = told(&sent, HEARTBEAT_PATH);
    let wanted = vec![
        (None, Some(true)),
        (None, Some(true)),
        (Some(16 * GIB), Some(true)),
    ];
    assert_eq!(beats, [wanted, vec![(Some(16 * GIB), Some(true))]].concat());
    let hellos = told(&sent, HELLO_PATH);
    assert_eq!(
        hellos,
        vec![(None, Some(false)), (Some(16 * GIB), Some(true))]
    );
}

/// Asserts a session given no gauge sends no swap field. Catches a default that reports facts
/// the agent never read.
#[test]
fn a_session_with_no_gauge_says_nothing_of_swap() {
    let (mut transport, sent) = Script::new(vec![welcome(1), beat_ok()]);
    let mut session = Session::new(hello("h1"), &mut transport, crate::support::lowest());
    let _ = (session.tick(), session.tick());
    assert_eq!(told(&sent, HEARTBEAT_PATH), vec![(None, None)]);
}

/// Asserts a fact read back to the hello's value after it moved off it is said, at that value,
/// in every later beat of the session: 8 GiB at the hello, 64 GiB, then 8 GiB again. Catches a
/// session that stops saying a fact once it equals the hello's again (the server would keep
/// 64 GiB until the agent's next hello).
#[test]
fn a_swap_fact_read_back_to_the_hellos_is_said_at_that_value() {
    let gauge = Readings::of(&[(Some(64 * GIB), None), (Some(8 * GIB), None)]);
    let replies = vec![welcome(1), beat_ok(), beat_ok(), beat_ok()];
    let sent = run((Some(8 * GIB), None), &gauge, replies);
    let wanted = vec![
        (Some(64 * GIB), None),
        (Some(8 * GIB), None),
        (Some(8 * GIB), None),
    ];
    assert_eq!(told(&sent, HEARTBEAT_PATH), wanted);
}
