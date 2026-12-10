//! The `egress_class` and the `principal` of a job start on the wire, which the server sets
//! from the job's client and the agent reads: absent for a start that names neither, `target`
//! and `trusted` or `untrusted` for one that does. Both fields are additive: a start without
//! them reads and encodes as it did, and a value this version does not know does not decode,
//! so the agent never runs a job with a list or a class it did not name.

mod common;

use common::job_start;
use js_agent_wire::{
    Command, EGRESS_TARGET_CAPABILITY, EgressClass, HeartbeatReply, JobStartSpec, PrincipalClass,
};
use serde_json::json;

/// [`job_start`] with the classes `egress_class` and `principal`.
fn classed(egress_class: Option<EgressClass>, principal: Option<PrincipalClass>) -> JobStartSpec {
    JobStartSpec {
        vm_outputs: Vec::new(),
        egress_class,
        principal,
        ..job_start()
    }
}

/// Asserts that a start of the class `target` from a trusted client encodes the two names
/// `"egress_class":"target"` and `"principal":"trusted"` in the text, that one from an untrusted
/// client encodes `"principal":"untrusted"`, that each decodes back to itself and validates, and
/// that the capability a host reports it under is `egress-target`. Catches a class written
/// under another name or spelling, which a server and an agent would read as two values.
#[test]
fn a_start_with_classes_encodes_their_names_and_reads_back() {
    let trusted = classed(Some(EgressClass::Target), Some(PrincipalClass::Trusted));
    let text = serde_json::to_string(&trusted).unwrap();
    assert!(
        text.ends_with(r#""egress_class":"target","principal":"trusted"}"#),
        "{text}"
    );
    let untrusted = classed(None, Some(PrincipalClass::Untrusted));
    let text = serde_json::to_string(&untrusted).unwrap();
    assert!(text.ends_with(r#","principal":"untrusted"}"#), "{text}");
    assert!(!text.contains("egress_class"), "{text}");
    for spec in [trusted, untrusted] {
        let text = serde_json::to_string(&spec).unwrap();
        let back: JobStartSpec = serde_json::from_str(&text).unwrap();
        assert_eq!(back, spec);
        assert_eq!(back.validate(), Ok(()));
    }
    assert_eq!(EGRESS_TARGET_CAPABILITY, "egress-target");
}

/// Asserts that a start naming neither class encodes with neither key, exactly the body of a
/// server from before the fields, and that such a body decodes with both absent. Catches a
/// field that is written when empty, which an agent from before the field would skip but a
/// golden of the start would no longer match.
#[test]
fn a_start_without_classes_leaves_both_keys_out() {
    let spec = classed(None, None);
    let body = serde_json::to_value(&spec).unwrap();
    let keys = body.as_object().unwrap();
    assert!(!keys.contains_key("egress_class"));
    assert!(!keys.contains_key("principal"));
    let old: JobStartSpec = serde_json::from_value(body).unwrap();
    assert_eq!((old.egress_class, old.principal), (None, None));
    assert_eq!(old, spec);
}

/// Asserts that a value of either class this version does not know fails to decode as a start
/// (an empty text too), and that inside a reply such a start reads as `Command::Unknown` with
/// the stop beside it kept. Catches an agent that runs a job with a list or a class a later
/// server named and it cannot read.
#[test]
fn a_class_this_version_does_not_know_fails_to_decode() {
    let plain = serde_json::to_value(classed(None, None)).unwrap();
    for (field, value) in [
        ("egress_class", "open"),
        ("egress_class", ""),
        ("principal", "admin"),
        ("principal", ""),
    ] {
        let mut wire = plain.clone();
        wire[field] = json!(value);
        assert!(
            serde_json::from_value::<JobStartSpec>(wire).is_err(),
            "{field}: {value:?}"
        );
    }
    let reply = HeartbeatReply {
        commands: vec![
            Command::JobStart(Box::new(classed(None, None))),
            Command::JobStop {
                job_id: "job-2".into(),
                reason: None,
            },
        ],
        ..HeartbeatReply::default()
    };
    let mut wire = serde_json::to_value(&reply).unwrap();
    wire["commands"][0]["principal"] = json!("admin");
    let read: HeartbeatReply = serde_json::from_value(wire).unwrap();
    assert_eq!(
        read.commands,
        vec![Command::Unknown, reply.commands[1].clone()]
    );
}
