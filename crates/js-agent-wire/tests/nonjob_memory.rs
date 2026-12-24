//! The memory outside the jobs on the wire: the heartbeat load's optional `nonjob_memory_bytes`.
//! Absent it is not written and reads as `None`, a reader of the release before skips it, a figure
//! that is not a number reads as absent, and it is bounded by `MAX_MEMORY_BYTES`.

mod common;

use common::{expect, heartbeat, load};
use js_agent_wire::limits::MAX_MEMORY_BYTES;
use js_agent_wire::{Heartbeat, NodeLoad, Rule, refusal};
use serde::Deserialize;
use serde_json::{Value, json};

/// The load of the release before the memory outside the jobs, cut to what this test reads. A
/// fixture for the servers already deployed; it must not follow later changes to `NodeLoad`.
#[derive(Debug, Deserialize)]
struct PreviousLoad {
    seq: u64,
    working_set_bytes: u64,
}

fn with_nonjob(held: Option<u64>) -> NodeLoad {
    NodeLoad {
        nonjob_memory_bytes: held,
        ..load()
    }
}

/// The load a heartbeat carrying the load text `text` reads as.
fn read_load(text: Value) -> Option<NodeLoad> {
    let mut body = serde_json::to_value(heartbeat()).unwrap();
    body["load"] = text;
    let beat: Heartbeat = serde_json::from_value(body).unwrap();
    beat.load
}

/// Asserts a load without the memory outside the jobs writes no key and reads back with none, and
/// one with it (0 included) writes the key `nonjob_memory_bytes` and reads back the same load.
/// Catches a `null` written for an absent figure and a renamed key.
#[test]
fn nonjob_memory_is_optional_on_the_load() {
    let absent = serde_json::to_value(with_nonjob(None)).unwrap();
    assert!(absent.get("nonjob_memory_bytes").is_none(), "{absent}");
    assert_eq!(read_load(absent), Some(with_nonjob(None)));
    for held in [0, 3 << 30] {
        let sent = with_nonjob(Some(held));
        let text = serde_json::to_value(&sent).unwrap();
        assert_eq!(text["nonjob_memory_bytes"], json!(held));
        assert_eq!(read_load(text), Some(sent));
    }
}

/// Asserts a value that is not a number (text, negative, fractional, null) reads as absent
/// while the rest of the load stands. Catches a bad figure costing the load.
#[test]
fn nonjob_memory_that_is_not_a_number_reads_as_absent() {
    let read_with = |value: Value| {
        let mut text = serde_json::to_value(load()).unwrap();
        text["nonjob_memory_bytes"] = value;
        read_load(text)
    };
    assert_eq!(read_with(json!(123)), Some(with_nonjob(Some(123))));
    for bad in [json!("1"), json!(-1), json!(1.5), Value::Null] {
        assert_eq!(read_with(bad.clone()), Some(with_nonjob(None)), "{bad}");
    }
}

/// Asserts a reader of the release before reads a load carrying the figure and keeps what it
/// knew, and that this release reads a load without it as one with none. Catches a field a
/// deployed server cannot skip, and one this server requires.
#[test]
fn the_release_before_and_this_one_read_each_others_loads() {
    let sent = with_nonjob(Some(2 << 30));
    let old: PreviousLoad = serde_json::from_value(serde_json::to_value(&sent).unwrap()).unwrap();
    assert_eq!(
        (old.seq, old.working_set_bytes),
        (sent.seq, sent.working_set_bytes)
    );
    let mut written = serde_json::to_value(&sent).unwrap();
    written
        .as_object_mut()
        .unwrap()
        .remove("nonjob_memory_bytes");
    let back = read_load(written).unwrap();
    assert_eq!(back.nonjob_memory_bytes, None);
    assert_eq!(back.working_set_bytes, sent.working_set_bytes);
}

/// Asserts the figure at `MAX_MEMORY_BYTES` vets and one above is refused as out of range on
/// `heartbeat.load.nonjob_memory_bytes` with `invalid-heartbeat`, and that an absent figure vets.
/// Catches `<` for `<=`, a figure that is not checked, and a rule on the wrong field.
#[test]
fn nonjob_memory_is_bounded() {
    assert_eq!(with_nonjob(None).vet(), Ok(()));
    assert_eq!(with_nonjob(Some(MAX_MEMORY_BYTES)).vet(), Ok(()));
    let err = with_nonjob(Some(MAX_MEMORY_BYTES + 1)).vet().unwrap_err();
    expect(
        err,
        "heartbeat.load.nonjob_memory_bytes",
        Rule::OutOfRange,
        refusal::INVALID_HEARTBEAT,
    );
}
