//! The host's swap on the wire: the hello's `swap_bytes` (its size) and the heartbeat load's
//! `host_swap_used_bytes` (what is in use). Both are optional across releases: absent they are
//! not written and read as `None`, a reader of the release before skips them, a figure that is
//! not a number in a load reads as absent, and each is bounded by `MAX_MEMORY_BYTES`.

mod common;

use common::{broken, expect, heartbeat, hello, load};
use js_agent_wire::limits::MAX_MEMORY_BYTES;
use js_agent_wire::{Heartbeat, Hello, NodeLoad, Rule, refusal};
use serde::Deserialize;
use serde_json::{Value, json};

/// The hello of the release before the swap size, cut to what this test reads. A fixture for
/// the servers already deployed; it must not follow later changes to `Hello`.
#[derive(Debug, Deserialize)]
struct PreviousHello {
    host_id: String,
    pool: String,
    agent_version: String,
}

/// The load of the release before swap in use, cut to what this test reads.
#[derive(Debug, Deserialize)]
struct PreviousLoad {
    seq: u64,
    working_set_bytes: u64,
    #[serde(default)]
    host_nonfile_bytes: Option<u64>,
}

/// The hello of the release before the field, as that release's agents send it.
const PREVIOUS_HELLO: &str = include_str!("fixtures/v0.1.208/hello_per_job.json");

fn with_swap(swap: Option<u64>) -> Hello {
    Hello {
        swap_bytes: swap,
        ..hello()
    }
}

fn with_swapped(swapped: Option<u64>) -> NodeLoad {
    NodeLoad {
        host_swap_used_bytes: swapped,
        jobs_memory_bytes: None,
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

/// Asserts a hello without the swap size writes no key and reads back with none, and one with
/// it (0, a host with no swap, included) writes the key `swap_bytes` and reads back the same
/// hello. Catches a `null` written for an absent size, which a deployed server would misread,
/// and a renamed key, which a round trip alone cannot see.
#[test]
fn the_swap_size_is_optional_on_the_hello() {
    let absent = serde_json::to_value(with_swap(None)).unwrap();
    assert!(absent.get("swap_bytes").is_none(), "{absent}");
    let back: Hello = serde_json::from_value(absent).unwrap();
    assert_eq!(back, with_swap(None));

    for size in [0, 32 << 30] {
        let said = with_swap(Some(size));
        let text = serde_json::to_value(&said).unwrap();
        assert_eq!(text["swap_bytes"], json!(size));
        assert_eq!(serde_json::from_value::<Hello>(text).unwrap(), said);
    }
}

/// Asserts the hello of the release before (no swap size) still decodes, validates and reads
/// as a hello with none, and that a reader of that release reads a hello carrying the size and
/// keeps what it knew. Catches a required field, which would refuse every deployed agent, and a
/// field a deployed server cannot skip.
#[test]
fn the_release_before_and_this_one_read_each_others_hellos() {
    let previous: Hello = serde_json::from_str(PREVIOUS_HELLO).unwrap();
    assert_eq!(previous.validate(), Ok(()));
    assert_eq!(previous.swap_bytes, None);

    let said = with_swap(Some(32 << 30));
    let old: PreviousHello = serde_json::from_value(serde_json::to_value(&said).unwrap())
        .expect("the previous hello decodes a new one");
    assert_eq!(
        (
            old.host_id.as_str(),
            old.pool.as_str(),
            old.agent_version.as_str()
        ),
        (
            said.host_id.as_str(),
            said.pool.as_str(),
            said.agent_version.as_str()
        )
    );
}

/// Asserts a swap size at `MAX_MEMORY_BYTES` validates and one above is refused as out of range
/// on `swap_bytes` with `invalid-hello`, and that an absent size validates. Catches `<` for
/// `<=`, a size that is not checked, and a rule on the wrong field.
#[test]
fn the_swap_size_is_bounded() {
    assert_eq!(with_swap(None).validate(), Ok(()));
    assert_eq!(with_swap(Some(MAX_MEMORY_BYTES)).validate(), Ok(()));
    let err = broken(
        &hello(),
        |h| h.swap_bytes = Some(MAX_MEMORY_BYTES + 1),
        Hello::validate,
    );
    expect(err, "swap_bytes", Rule::OutOfRange, refusal::INVALID_HELLO);
}

/// Asserts a load without swap in use writes no key and reads back with none, and one with it
/// (0 included) writes the key `host_swap_used_bytes` and reads back the same load. Catches a
/// `null` written for an absent figure and a renamed key.
#[test]
fn swap_in_use_is_optional_on_the_load() {
    let absent = serde_json::to_value(with_swapped(None)).unwrap();
    assert!(absent.get("host_swap_used_bytes").is_none(), "{absent}");
    assert_eq!(read_load(absent), Some(with_swapped(None)));

    for used in [0, 3 << 30] {
        let held = with_swapped(Some(used));
        let text = serde_json::to_value(&held).unwrap();
        assert_eq!(text["host_swap_used_bytes"], json!(used));
        assert_eq!(read_load(text), Some(held));
    }
}

/// Asserts the load reads swap in use as a number, and reads a value that is not a number
/// (text, negative, fractional, null) as absent while the rest of the load stands. Catches a bad
/// figure costing the load, or the heartbeat around it.
#[test]
fn swap_in_use_that_is_not_a_number_reads_as_absent() {
    let read_with = |value: Value| {
        let mut text = serde_json::to_value(load()).unwrap();
        text["host_swap_used_bytes"] = value;
        read_load(text)
    };
    assert_eq!(read_with(json!(123)), Some(with_swapped(Some(123))));
    for bad in [json!("1"), json!(-1), json!(1.5), Value::Null] {
        assert_eq!(read_with(bad.clone()), Some(with_swapped(None)), "{bad}");
    }
}

/// Asserts a reader of the release before reads a load carrying swap in use and keeps what it
/// knew, and that this release reads a load without it (what that release's agents send) as one
/// with none. Catches a field a deployed server cannot skip, and one this server requires.
#[test]
fn the_release_before_and_this_one_read_each_others_loads() {
    let held = NodeLoad {
        host_nonfile_bytes: Some(5 << 30),
        ..with_swapped(Some(2 << 30))
    };
    let old: PreviousLoad = serde_json::from_value(serde_json::to_value(&held).unwrap()).unwrap();
    assert_eq!(
        (old.seq, old.working_set_bytes, old.host_nonfile_bytes),
        (held.seq, held.working_set_bytes, Some(5 << 30))
    );

    let mut written = serde_json::to_value(&held).unwrap();
    written
        .as_object_mut()
        .unwrap()
        .remove("host_swap_used_bytes");
    let back = read_load(written).unwrap();
    assert_eq!(back.host_swap_used_bytes, None);
    assert_eq!(back.host_nonfile_bytes, Some(5 << 30));
}

/// Asserts swap in use at `MAX_MEMORY_BYTES` vets and one above is refused as out of range on
/// `heartbeat.load.host_swap_used_bytes` with `invalid-heartbeat`, and that an absent figure
/// vets. Catches `<` for `<=`, a figure that is not checked, and a rule on the wrong field.
#[test]
fn swap_in_use_is_bounded() {
    assert_eq!(with_swapped(None).vet(), Ok(()));
    assert_eq!(with_swapped(Some(MAX_MEMORY_BYTES)).vet(), Ok(()));
    let err = with_swapped(Some(MAX_MEMORY_BYTES + 1)).vet().unwrap_err();
    expect(
        err,
        "heartbeat.load.host_swap_used_bytes",
        Rule::OutOfRange,
        refusal::INVALID_HEARTBEAT,
    );
}
