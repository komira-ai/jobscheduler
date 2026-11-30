//! The running agent program on the wire: the hello's `agent_start_secs` (when the program that
//! says hello started) and the heartbeat load's `agent_rss_bytes` (the agent process's own
//! resident memory). Both are optional across releases: absent they are not written and read as
//! `None`, a reader of the release before skips them, and a resident size that is not a number in
//! a load reads as absent and is bounded by `MAX_MEMORY_BYTES`.

mod common;

use common::{expect, heartbeat, hello, load};
use js_agent_wire::limits::MAX_MEMORY_BYTES;
use js_agent_wire::{Heartbeat, Hello, NodeLoad, Rule, refusal};
use serde::Deserialize;
use serde_json::{Value, json};

/// The hello of the release before the start time, cut to what this test reads. A fixture for
/// the servers already deployed; it must not follow later changes to `Hello`.
#[derive(Debug, Deserialize)]
struct PreviousHello {
    host_id: String,
    agent_version: String,
}

/// The load of the release before the agent's resident size, cut to what this test reads.
#[derive(Debug, Deserialize)]
struct PreviousLoad {
    seq: u64,
    working_set_bytes: u64,
}

/// The hello of the release before the field, as that release's agents send it.
const PREVIOUS_HELLO: &str = include_str!("fixtures/v0.1.208/hello_per_job.json");

/// The heartbeat of the release before the field, as that release's agents send it.
const PREVIOUS_HEARTBEAT: &str = include_str!("fixtures/v0.1.208/heartbeat.json");

fn started(at: Option<u64>) -> Hello {
    Hello {
        agent_start_secs: at,
        ..hello()
    }
}

fn resident(bytes: Option<u64>) -> NodeLoad {
    NodeLoad {
        agent_rss_bytes: bytes,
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

/// Asserts a hello without the start time writes no key, reads back with none and validates,
/// and one with it (0 and `u64::MAX` included, the field is not checked) writes the key
/// `agent_start_secs`, reads back the same hello and validates. Catches a `null` written for an
/// absent time, which a deployed server would misread, a renamed key, and a check that refuses
/// a hello for its start time.
#[test]
fn the_start_time_is_optional_on_the_hello_and_never_refuses_it() {
    let absent = serde_json::to_value(started(None)).unwrap();
    assert!(absent.get("agent_start_secs").is_none(), "{absent}");
    let back: Hello = serde_json::from_value(absent).unwrap();
    assert_eq!(back, started(None));
    assert_eq!(back.validate(), Ok(()));

    for at in [0, 1_800_000_000, u64::MAX] {
        let said = started(Some(at));
        let text = serde_json::to_value(&said).unwrap();
        assert_eq!(text["agent_start_secs"], json!(at));
        let back = serde_json::from_value::<Hello>(text).unwrap();
        assert_eq!(back, said);
        assert_eq!(back.validate(), Ok(()), "{at}");
    }
}

/// Asserts the hello of the release before (no start time) still decodes, validates and reads
/// as a hello with none, and that a reader of that release reads a hello carrying the time and
/// keeps what it knew. Catches a required field, which would refuse every deployed agent, and a
/// field a deployed server cannot skip.
#[test]
fn the_release_before_and_this_one_read_each_others_hellos() {
    let previous: Hello = serde_json::from_str(PREVIOUS_HELLO).unwrap();
    assert_eq!(previous.validate(), Ok(()));
    assert_eq!(previous.agent_start_secs, None);

    let said = started(Some(1_800_000_000));
    let old: PreviousHello = serde_json::from_value(serde_json::to_value(&said).unwrap())
        .expect("the previous hello decodes a new one");
    assert_eq!(
        (old.host_id.as_str(), old.agent_version.as_str()),
        (said.host_id.as_str(), said.agent_version.as_str())
    );
}

/// Asserts a load without the agent's resident size writes no key and reads back with none, and
/// one with it (0 included) writes the key `agent_rss_bytes` and reads back the same load.
/// Catches a `null` written for an absent figure and a renamed key.
#[test]
fn the_resident_size_is_optional_on_the_load() {
    let absent = serde_json::to_value(resident(None)).unwrap();
    assert!(absent.get("agent_rss_bytes").is_none(), "{absent}");
    assert_eq!(read_load(absent), Some(resident(None)));

    for bytes in [0, 48 << 20] {
        let held = resident(Some(bytes));
        let text = serde_json::to_value(&held).unwrap();
        assert_eq!(text["agent_rss_bytes"], json!(bytes));
        assert_eq!(read_load(text), Some(held));
    }
}

/// Asserts the load reads the resident size as a number, and reads a value that is not a number
/// (text, negative, fractional, null) as absent while the rest of the load stands. Catches a bad
/// figure costing the load, or the heartbeat around it.
#[test]
fn a_resident_size_that_is_not_a_number_reads_as_absent() {
    let read_with = |value: Value| {
        let mut text = serde_json::to_value(load()).unwrap();
        text["agent_rss_bytes"] = value;
        read_load(text)
    };
    assert_eq!(read_with(json!(123)), Some(resident(Some(123))));
    for bad in [json!("1"), json!(-1), json!(1.5), Value::Null] {
        assert_eq!(read_with(bad.clone()), Some(resident(None)), "{bad}");
    }
}

/// Asserts a reader of the release before reads a load carrying the resident size and keeps
/// what it knew, and that the heartbeat of the release before (no such figure) still decodes
/// with its load reading none. Catches a field a deployed server cannot skip, and one this
/// server requires.
#[test]
fn the_release_before_and_this_one_read_each_others_loads() {
    let held = resident(Some(48 << 20));
    let old: PreviousLoad = serde_json::from_value(serde_json::to_value(&held).unwrap()).unwrap();
    assert_eq!(
        (old.seq, old.working_set_bytes),
        (held.seq, held.working_set_bytes)
    );

    let previous: Heartbeat = serde_json::from_str(PREVIOUS_HEARTBEAT).unwrap();
    let load = previous
        .load
        .expect("the fixture's heartbeat carries a load");
    assert_eq!(load.agent_rss_bytes, None);
    assert_eq!(load.seq, 7);
}

/// Asserts a resident size at `MAX_MEMORY_BYTES` vets and one above is refused as out of range
/// on `heartbeat.load.agent_rss_bytes` with `invalid-heartbeat`, and that an absent figure vets.
/// Catches `<` for `<=`, a figure that is not checked, and a rule on the wrong field.
#[test]
fn the_resident_size_is_bounded() {
    assert_eq!(resident(None).vet(), Ok(()));
    assert_eq!(resident(Some(MAX_MEMORY_BYTES)).vet(), Ok(()));
    let err = resident(Some(MAX_MEMORY_BYTES + 1)).vet().unwrap_err();
    expect(
        err,
        "heartbeat.load.agent_rss_bytes",
        Rule::OutOfRange,
        refusal::INVALID_HEARTBEAT,
    );
}
