//! The `memory_bytes` of a job a heartbeat lists: what the running job holds now. Its wire
//! form, that a value that is not a `u64` reads as absent without failing the heartbeat around
//! it, and that a listing with it and one without it are read by the release now deployed and
//! by this one.

mod common;

use common::heartbeat;
use js_agent_wire::{Heartbeat, HeldJob, HeldState};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// The `HeldJob` of the release before `memory_bytes`, kept as it was but for its result, which
/// these tests never carry: it stands for the servers and agents of the release now deployed,
/// and must not follow later changes to [`HeldJob`]. Fields it does not know are skipped, as
/// they were.
#[derive(Debug, Deserialize, Serialize, PartialEq)]
struct ReleasedHeldJob {
    job_id: String,
    state: HeldState,
}

/// The running job `job-1` holding `memory_bytes`.
fn running(memory_bytes: Option<u64>) -> HeldJob {
    HeldJob {
        job_id: "job-1".into(),
        state: HeldState::Running,
        result: None,
        memory_bytes,
    }
}

/// The text of the listing of `job-1` with `value` in place of its `memory_bytes`.
fn text_with(value: Value) -> Value {
    let mut text = serde_json::to_value(running(None)).unwrap();
    text["memory_bytes"] = value;
    text
}

/// Asserts the exact text of a listing that carries the memory, `memory_bytes` beside the id
/// and state, and that one without it carries no key at all; both read back as they were.
/// Catches a renamed key, and a `null` or 0 sent for a job whose memory is not known.
#[test]
fn a_listing_has_the_exact_wire_form() {
    let wire = serde_json::to_value(running(Some(30 << 30))).unwrap();
    assert_eq!(
        wire,
        json!({ "job_id": "job-1", "state": "running", "memory_bytes": 32_212_254_720_u64 })
    );
    assert_eq!(
        serde_json::from_value::<HeldJob>(wire).unwrap(),
        running(Some(30 << 30))
    );
    let none = serde_json::to_value(running(None)).unwrap();
    assert_eq!(none, json!({ "job_id": "job-1", "state": "running" }));
    assert_eq!(
        serde_json::from_value::<HeldJob>(none).unwrap(),
        running(None)
    );
}

/// Asserts the release now deployed, with its own copy of `HeldJob`, reads a listing that
/// carries the memory as the same listing without it, and sends back text that this release
/// reads with no memory; and that a heartbeat carrying it validates and reads back whole.
/// Catches a field an older server cannot skip, and one this release demands of an older agent.
#[test]
fn the_released_server_and_this_one_read_each_others_listings() {
    let new = serde_json::to_value(running(Some(1 << 30))).unwrap();
    let old: ReleasedHeldJob = serde_json::from_value(new).unwrap();
    let plain: ReleasedHeldJob =
        serde_json::from_value(serde_json::to_value(running(None)).unwrap()).unwrap();
    assert_eq!(old, plain);
    let back: HeldJob = serde_json::from_value(serde_json::to_value(&old).unwrap()).unwrap();
    assert_eq!(back, running(None));
    let beat = Heartbeat {
        jobs: vec![running(Some(1 << 30))],
        ..heartbeat()
    };
    assert_eq!(beat.validate(), Ok(()));
    let read: Heartbeat = serde_json::from_value(serde_json::to_value(&beat).unwrap()).unwrap();
    assert_eq!(read, beat);
}

/// Asserts a `memory_bytes` that is not a `u64` (text, a negative number, a fraction, one past
/// `u64::MAX`, `null`, an object) reads as absent and leaves the rest of the listing as it was,
/// and that a heartbeat carrying such a listing is still accepted; and that 0 and `u64::MAX`,
/// its bounds, read as sent. Catches a bad figure failing the heartbeat that carries it, which
/// would cost the host its beat for telemetry.
#[test]
fn a_malformed_memory_reads_as_absent_and_keeps_the_listing() {
    for bad in [
        json!("1024"),
        json!(-1),
        json!(1.5),
        json!(18_446_744_073_709_551_616_f64),
        Value::Null,
        json!({ "bytes": 1 }),
    ] {
        let read: HeldJob = serde_json::from_value(text_with(bad.clone())).unwrap();
        assert_eq!(read, running(None), "{bad}");
        let beat: Heartbeat = serde_json::from_value(json!({
            "host_id": "mac-01",
            "epoch": 3,
            "phase": "serving",
            "jobs": [text_with(bad.clone())],
        }))
        .unwrap();
        assert_eq!(beat.validate(), Ok(()), "{bad}");
        assert_eq!(beat.jobs, [running(None)], "{bad}");
    }
    for good in [0, u64::MAX] {
        let read: HeldJob = serde_json::from_value(text_with(json!(good))).unwrap();
        assert_eq!(read, running(Some(good)));
    }
}
