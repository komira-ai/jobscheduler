//! The host's swap on the wire: the hello's `swap_bytes` (its size) and the heartbeat load's
//! `host_swap_used_bytes` (what is in use). Both are optional across releases: absent they are
//! not written and read as `None`, a reader of the release before skips them, a figure that is
//! not a number in a load reads as absent, and each is bounded by `MAX_MEMORY_BYTES`.
//!
//! The swap facts a heartbeat carries after the hello (`swap_bytes`, `zswap`), and the claim a
//! server writes them over (`swap_claim`), are additive the same way: a body from before them
//! decodes with them unset and is written back without them, and a server from before them reads
//! a beat that carries them with every field it knows kept.

mod common;

use std::collections::BTreeMap;

use common::{broken, expect, heartbeat, hello, load, round_trip};
use js_agent_wire::limits::MAX_MEMORY_BYTES;
use js_agent_wire::{Heartbeat, Hello, NodeLoad, Phase, Rule, refusal, swap_claim};
use js_types::{Resources, Shape};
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

const HEARTBEAT_V0_1_208: &str = include_str!("fixtures/v0.1.208/heartbeat.json");

/// The fields of a heartbeat the server of the previous release reads that this test checks,
/// kept as they were: it skips fields it does not know, as that server's reader does, and must
/// not follow later changes to `Heartbeat`.
#[derive(Debug, Deserialize)]
struct PreviousHeartbeat {
    host_id: String,
    epoch: u64,
    #[serde(default)]
    session: String,
    phase: Phase,
    #[serde(default)]
    seq: Option<u64>,
    #[serde(default)]
    disk_gib: Option<u64>,
}

/// A claim of 8 cores and 16 GiB with the capabilities `caps`.
fn claim(caps: &[(&str, &str)]) -> Shape {
    let caps: BTreeMap<String, String> = caps
        .iter()
        .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
        .collect();
    Shape::new(Resources::new(8_000, 16 << 30, 0, None).unwrap(), caps)
}

/// Asserts the two fields are additive: unset they are not in the body at all, a body from
/// before them decodes with them unset, and set values survive a round trip under their names
/// (zswap `false` written as `false`, not left out). Catches a field always written, one required
/// of an older agent, and a `false` read as unset.
#[test]
fn a_heartbeat_swap_facts_are_additive() {
    let beat = common::heartbeat();
    let mut body = serde_json::to_value(&beat).unwrap();
    assert!(body.get("swap_bytes").is_none(), "{body}");
    assert!(body.get("zswap").is_none(), "{body}");
    let old: Heartbeat = serde_json::from_value(body.clone()).unwrap();
    assert_eq!((old.swap_bytes, old.zswap), (None, None));
    body["swap_bytes"] = json!(68_719_476_736_u64);
    body["zswap"] = json!(false);
    let new: Heartbeat = serde_json::from_value(body).unwrap();
    assert_eq!((new.swap_bytes, new.zswap), (Some(64 << 30), Some(false)));
    let written = serde_json::to_value(&new).unwrap();
    assert_eq!(written["zswap"], json!(false));
    round_trip(&new);
}

/// Asserts the previous release's heartbeat (written by that tag's code) decodes with no swap
/// facts, and that a beat of this release carrying both decodes in the previous release's
/// reader with every field it knows equal to what was sent. Catches a field that makes an
/// older agent's beat unreadable here, and one that makes an older server refuse a new agent's
/// beat (and so lose the host).
#[test]
fn a_heartbeat_with_swap_facts_reads_across_the_previous_release_both_ways() {
    let old: Heartbeat = serde_json::from_str(HEARTBEAT_V0_1_208).unwrap();
    assert_eq!((old.swap_bytes, old.zswap), (None, None));
    let beat = Heartbeat {
        seq: Some(7),
        disk_gib: Some(400),
        swap_bytes: Some(64 << 30),
        zswap: Some(true),
        ..common::heartbeat()
    };
    let body = serde_json::to_value(&beat).unwrap();
    let read: PreviousHeartbeat = serde_json::from_value(body).unwrap();
    let kept = (read.host_id.as_str(), read.epoch, read.session.as_str());
    assert_eq!(
        kept,
        (beat.host_id.as_str(), beat.epoch, beat.session.as_str())
    );
    assert_eq!(
        (read.phase, read.seq, read.disk_gib),
        (beat.phase, Some(7), Some(400))
    );
}

/// Asserts the bounds of `swap_bytes`: 0 (no swap) and the memory maximum pass, one more is
/// refused as out of range under `invalid-heartbeat`, as a hello's swap size is. Catches a beat
/// that can say a swap a hello may not.
#[test]
fn a_heartbeat_swap_size_is_bounded_like_the_hello() {
    for ok in [0, 1, MAX_MEMORY_BYTES] {
        let mut beat = common::heartbeat();
        beat.swap_bytes = Some(ok);
        assert_eq!(beat.validate(), Ok(()), "{ok}");
    }
    let err = broken(
        &common::heartbeat(),
        |beat| beat.swap_bytes = Some(MAX_MEMORY_BYTES + 1),
        Heartbeat::validate,
    );
    expect(
        err,
        "swap_bytes",
        Rule::OutOfRange,
        refusal::INVALID_HEARTBEAT,
    );
}

/// Asserts what a beat's facts make of a claim: none reported, or only what the claim already
/// says (the same size, zswap `true` where it is on, `false` where it is absent), changes
/// nothing; a new size is written as decimal bytes over the old one or where there was none;
/// zswap `true` is written as `true`, `false` takes the key away (as a hello writes it); the
/// resources and every other capability are kept. Catches a claim rewritten by a beat that
/// changed nothing (every beat would reshape the host), a `false` written as a value, and a
/// rewrite that drops the claim's other facts.
#[test]
fn a_claim_takes_the_swap_facts_a_beat_changes_and_keeps_the_rest() {
    let before = claim(&[("arch", "x86_64"), ("swap-bytes", "8589934592")]);
    let on = claim(&[
        ("arch", "x86_64"),
        ("swap-bytes", "8589934592"),
        ("zswap", "true"),
    ]);
    let none = claim(&[("arch", "x86_64")]);
    for (claim, swap, zswap) in [
        (&before, None, None),
        (&before, Some(8 << 30), None),
        (&before, None, Some(false)),
        (&on, Some(8 << 30), Some(true)),
        (&none, None, Some(false)),
    ] {
        assert_eq!(swap_claim(claim, swap, zswap), None, "{swap:?} {zswap:?}");
    }
    let big = swap_claim(&before, Some(64 << 30), Some(true)).unwrap();
    let wanted = claim(&[
        ("arch", "x86_64"),
        ("swap-bytes", "68719476736"),
        ("zswap", "true"),
    ]);
    assert_eq!(big, wanted);
    let off = swap_claim(&on, None, Some(false)).unwrap();
    assert_eq!(off, before);
    let sized = swap_claim(&none, Some(0), None).unwrap();
    assert_eq!(sized, claim(&[("arch", "x86_64"), ("swap-bytes", "0")]));
}

/// Asserts the heartbeat's debug text names the swap facts it carries and still hides the
/// session secret. Catches the fields left out of the hand-written `Debug`.
#[test]
fn the_debug_text_names_the_swap_facts() {
    let beat = Heartbeat {
        swap_bytes: Some(64 << 30),
        zswap: Some(true),
        ..common::heartbeat()
    };
    let text = format!("{beat:?}");
    let named = "swap_bytes: Some(68719476736), zswap: Some(true)";
    assert!(text.contains(named), "{text}");
    assert!(!text.contains("s3cret-0"), "{text}");
}
