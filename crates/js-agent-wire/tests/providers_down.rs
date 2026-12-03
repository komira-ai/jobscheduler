//! A heartbeat's `providers_down`: the mount providers whose file system the agent finds gone.
//! The field is additive both ways: a heartbeat of the previous release (no field) is read as
//! one that changes nothing, and a reader of the previous release reads a heartbeat that
//! carries it.

mod common;

use common::{broken, expect, round_trip};
use js_agent_wire::limits::MAX_CAPABILITIES;
use js_agent_wire::{Heartbeat, Phase, Rule, refusal};
use serde::Deserialize;
use serde_json::json;

/// The previous release's heartbeat (v0.1.208), written by that tag: no `providers_down`.
const PREVIOUS: &str = include_str!("fixtures/v0.1.208/heartbeat.json");

/// What a server of the previous release reads of a heartbeat: the fields it knew, with
/// unknown ones skipped, as serde does by default. A fixture: it stands for a deployed
/// server and does not follow later changes to `Heartbeat`.
#[derive(Debug, Deserialize)]
struct PreviousHeartbeat {
    host_id: String,
    epoch: u64,
    phase: Phase,
    #[serde(default)]
    disk_gib: Option<u64>,
}

/// Asserts that a heartbeat without the field reads as `None` (unchanged), that the field is
/// left out when `None`, that an empty list is written (every provider serves again, which
/// is not the same as unchanged), and that both round-trip. It catches a field that is always
/// written, one that is required (the previous release's heartbeat would not decode), and an
/// empty list dropped on the way (the server would keep a provider down for ever).
#[test]
fn providers_down_is_left_out_when_unchanged_and_an_empty_list_is_written() {
    let previous: Heartbeat = serde_json::from_str(PREVIOUS).unwrap();
    assert_eq!(previous.providers_down, None);
    let beat = common::heartbeat();
    let body = serde_json::to_value(&beat).unwrap();
    assert!(body.get("providers_down").is_none(), "{body}");
    let cleared = Heartbeat {
        providers_down: Some(Vec::new()),
        ..beat.clone()
    };
    let body = serde_json::to_value(&cleared).unwrap();
    assert_eq!(body["providers_down"], json!([]));
    round_trip(&cleared);
    let down = Heartbeat {
        providers_down: Some(vec!["tierstore".to_owned()]),
        ..beat
    };
    let body = serde_json::to_value(&down).unwrap();
    assert_eq!(body["providers_down"], json!(["tierstore"]));
    round_trip(&down);
}

/// Asserts that a reader of the previous release reads a heartbeat that carries the field,
/// and reads its other fields as they are. It catches a change that makes the field one an
/// older server refuses.
#[test]
fn a_previous_reader_reads_a_heartbeat_with_providers_down() {
    let beat = Heartbeat {
        providers_down: Some(vec!["tierstore".to_owned()]),
        disk_gib: Some(40),
        ..common::heartbeat()
    };
    let body = serde_json::to_string(&beat).unwrap();
    let read: PreviousHeartbeat = serde_json::from_str(&body).unwrap();
    assert_eq!(
        (read.host_id.as_str(), read.epoch, read.phase, read.disk_gib),
        ("mac-01", 3, Phase::Draining, Some(40))
    );
}

/// Asserts the bounds of `providers_down`: an empty list and [`MAX_CAPABILITIES`] distinct
/// names pass; one more name is too many, a name that is not a provider's (upper case, empty,
/// a leading digit, too long) has bad characters, and a name twice is a duplicate, each under
/// `invalid-heartbeat`. It catches a list a hostile agent could grow without bound or fill
/// with text no hello could name.
#[test]
fn providers_down_holds_distinct_provider_names_within_the_capabilities_bound() {
    let names = |count: usize| -> Vec<String> { (0..count).map(|i| format!("p{i}")).collect() };
    for ok in [Vec::new(), names(1), names(MAX_CAPABILITIES)] {
        let mut beat = common::heartbeat();
        beat.providers_down = Some(ok.clone());
        assert_eq!(beat.validate(), Ok(()), "{ok:?}");
    }
    let field = "providers_down";
    let code = refusal::INVALID_HEARTBEAT;
    let err = broken(
        &common::heartbeat(),
        |b| b.providers_down = Some(names(MAX_CAPABILITIES + 1)),
        Heartbeat::validate,
    );
    expect(err, field, Rule::TooMany, code);
    let long = "a".repeat(js_agent_wire::limits::MAX_PROVIDER_NAME_LEN + 1);
    for bad in ["Tierstore", "", "9store", long.as_str()] {
        let err = broken(
            &common::heartbeat(),
            |b| b.providers_down = Some(vec!["cache".to_owned(), bad.to_owned()]),
            Heartbeat::validate,
        );
        expect(err, field, Rule::BadChars, code);
    }
    let err = broken(
        &common::heartbeat(),
        |b| b.providers_down = Some(vec!["cache".to_owned(), "cache".to_owned()]),
        Heartbeat::validate,
    );
    expect(err, field, Rule::Duplicate, code);
}

/// Asserts that the heartbeat's debug text names the providers down and still hides the
/// session secret. It catches the field left out of the hand-written `Debug`.
#[test]
fn the_debug_text_names_the_providers_down() {
    let beat = Heartbeat {
        providers_down: Some(vec!["tierstore".to_owned()]),
        ..common::heartbeat()
    };
    let text = format!("{beat:?}");
    assert!(
        text.contains("providers_down: Some([\"tierstore\"])"),
        "{text}"
    );
    assert!(!text.contains("s3cret-0"), "{text}");
}
