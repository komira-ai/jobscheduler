//! The silence limit on the wire: an optional welcome field and a hello capability. A welcome
//! without the limit is what it was, byte for byte, and a reader from before the field reads a
//! welcome that has it.

mod common;

use common::{broken, expect, welcome};
use js_agent_wire::limits::{MAX_SILENCE_LIMIT_MS, MIN_SILENCE_LIMIT_MS};
use js_agent_wire::{HelloReply, Rule, SILENCE_BOUND_CAPABILITY, Welcome, refusal};
use serde::Deserialize;
use serde_json::{Value, json};

/// The welcome as the release before the silence limit declared it: no
/// `silence_limit_ms`, and no `deny_unknown_fields`.
#[derive(Debug, Deserialize, PartialEq)]
struct PreviousWelcome {
    #[serde(default)]
    protocol: u32,
    epoch: u64,
    heartbeat_interval_ms: u64,
    grace_ms: u64,
    pool: String,
    #[serde(default)]
    session: String,
    #[serde(default)]
    dispatch_poll: bool,
}

fn limited(limit_ms: u64) -> Welcome {
    Welcome {
        silence_limit_ms: Some(limit_ms),
        ..welcome()
    }
}

/// A welcome without a limit writes no `silence_limit_ms` (a server that sets none sends the
/// bytes it sent before), and one without the key decodes as no limit. Catches a field that
/// is always written, or that a missing key fails to decode.
#[test]
fn a_welcome_without_a_limit_is_the_welcome_it_was() {
    let old = json!({
        "protocol": 1, "epoch": 9, "heartbeat_interval_ms": 5000, "grace_ms": 15000,
        "pool": "builders", "session": "s3cret-0",
    });
    let read: Welcome = serde_json::from_value(old.clone()).unwrap();
    assert_eq!(read.silence_limit_ms, None);
    assert_eq!(read, welcome());
    assert_eq!(serde_json::to_value(&read).unwrap(), old);
}

/// A limit is written under its name, reads back as itself, and prints in the welcome's
/// `Debug`. Catches a field renamed on the wire or left out of the hand-written `Debug`.
#[test]
fn a_welcome_with_a_limit_carries_it_by_name() {
    let sent = limited(1_800_000);
    let text = serde_json::to_value(&sent).unwrap();
    assert_eq!(text["silence_limit_ms"], json!(1_800_000));
    assert_eq!(serde_json::from_value::<Welcome>(text).unwrap(), sent);
    let reply = HelloReply::Welcome(sent.clone());
    let framed = serde_json::to_value(&reply).unwrap();
    assert_eq!(framed["silence_limit_ms"], json!(1_800_000));
    assert_eq!(serde_json::from_value::<HelloReply>(framed).unwrap(), reply);
    assert!(format!("{sent:?}").contains("silence_limit_ms: Some(1800000)"));
}

/// An agent of the release before the field reads a welcome that has it, and reads every
/// other field as before. Catches a change that an older agent would refuse.
#[test]
fn the_previous_agent_reads_a_welcome_with_a_limit() {
    let text: Value = serde_json::to_value(limited(1_800_000)).unwrap();
    let read: PreviousWelcome = serde_json::from_value(text).unwrap();
    assert_eq!(
        read,
        PreviousWelcome {
            protocol: 1,
            epoch: 9,
            heartbeat_interval_ms: 5000,
            grace_ms: 15_000,
            pool: "builders".into(),
            session: "s3cret-0".into(),
            dispatch_poll: false,
        }
    );
}

/// The limit's floor and cap pass, and one millisecond past either is refused naming the
/// field, as is a zero. No limit passes. Catches a server (or whoever answers in its place)
/// that sets a limit too short for the agent to stop its jobs before it.
#[test]
fn a_limit_out_of_its_range_is_refused() {
    let code = refusal::INVALID_WELCOME;
    assert_eq!(limited(MIN_SILENCE_LIMIT_MS).validate(), Ok(()));
    assert_eq!(limited(MAX_SILENCE_LIMIT_MS).validate(), Ok(()));
    assert_eq!(welcome().validate(), Ok(()));
    for bad in [0, MIN_SILENCE_LIMIT_MS - 1, MAX_SILENCE_LIMIT_MS + 1] {
        let err = broken(
            &welcome(),
            |w| w.silence_limit_ms = Some(bad),
            Welcome::validate,
        );
        expect(err, "silence_limit_ms", Rule::OutOfRange, code);
    }
    assert_eq!(MIN_SILENCE_LIMIT_MS, 600_000);
    assert_eq!(MAX_SILENCE_LIMIT_MS, 604_800_000);
}

/// The capability's name is the one the note and the server read. Catches a rename.
#[test]
fn the_capability_is_silence_bound() {
    assert_eq!(SILENCE_BOUND_CAPABILITY, "silence-bound");
}
