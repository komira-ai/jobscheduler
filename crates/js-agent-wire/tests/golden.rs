//! The literal wire form of each message. A renamed field, a changed tag or a lost
//! `rename_all` changes these texts, so each assertion goes red on the rename.

mod common;

use std::collections::{BTreeMap, BTreeSet};

use common::{heartbeat, hello, job, welcome};
use js_agent_wire::refusal;
use js_agent_wire::{
    Ack, Command, DispatchPoll, DispatchReply, ExclusiveRefusal, Heartbeat, HeartbeatReply, Hello,
    HelloReply, InputRef, Isolation, JobResult, JobSpec, NetworkLevel, Outcome, OutputKind,
    OutputSpec, Placement, ProtocolRange, RefusalReason, Refused, ResultAck, RunSpec, Taint,
    TreeUnavailable,
};
use js_types::{Arch, Os};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

/// Asserts the exact JSON of a hello, with an instance identity and every optional
/// field present. It catches a renamed hello field (including `protocol`, `instance`,
/// `max_leases` and `gpu_class`), which an encode-decode round trip cannot see.
#[test]
fn hello_wire_form() {
    let mut value = hello();
    value.instance = Some(js_agent_wire::InstanceIdentity {
        provider: "aws".into(),
        instance_id: "i-0abc".into(),
    });
    assert_eq!(
        serde_json::to_value(&value).unwrap(),
        json!({
            "protocol": {"min": 1, "max": 1},
            "host_id": "mac-01",
            "pool": "builders",
            "agent_version": "0.1.0",
            "instance": {"provider": "aws", "instance_id": "i-0abc"},
            "shape": {
                "cpu_millis": 8000,
                "memory_bytes": 17179869184u64,
                "gpus": 1,
                "gpu_class": "nvidia-a100",
                "max_leases": 4
            },
            "capabilities": {"os": "macos"},
            "gpu_devices": [{
                "index": 0,
                "uuid": "GPU-1",
                "model": "A100",
                "memory_bytes": 68719476736u64
            }],
            "labels": {"rack": "r1"},
            "phase": "serving",
            "held": [{"run_id": "run-1", "state": "running"}]
        })
    );
}

/// Asserts the exact JSON of a welcome, and of a hello reply that carries a welcome and
/// one that carries a refusal with the supported range. It catches a renamed welcome
/// field and a changed `type` tag, which would make a deployed agent read a refusal as a
/// welcome or fail to read either.
#[test]
fn welcome_and_hello_reply_wire_forms() {
    assert_eq!(
        serde_json::to_value(welcome()).unwrap(),
        json!({
            "protocol": 1,
            "epoch": 9,
            "heartbeat_interval_ms": 5000,
            "grace_ms": 15000,
            "pool": "builders",
            "session": "s3cret-0"
        })
    );
    assert_eq!(
        serde_json::to_value(HelloReply::Welcome(welcome())).unwrap(),
        json!({
            "type": "welcome",
            "protocol": 1,
            "epoch": 9,
            "heartbeat_interval_ms": 5000,
            "grace_ms": 15000,
            "pool": "builders",
            "session": "s3cret-0"
        })
    );
    let refused = HelloReply::Refused(Refused {
        code: "unsupported-protocol".into(),
        supported: Some(ProtocolRange { min: 2, max: 3 }),
        field: None,
        reason: None,
    });
    assert_eq!(
        serde_json::to_value(&refused).unwrap(),
        json!({
            "type": "refused",
            "code": "unsupported-protocol",
            "supported": {"min": 2, "max": 3}
        })
    );
    let bare = HelloReply::Refused(Refused {
        code: "host-live".into(),
        supported: None,
        field: None,
        reason: None,
    });
    assert_eq!(
        serde_json::to_value(&bare).unwrap(),
        json!({"type": "refused", "code": "host-live"})
    );
    let named = HelloReply::Refused(Refused {
        code: refusal::HOST_CONTRACT.into(),
        supported: None,
        field: Some("runtime".into()),
        reason: None,
    });
    assert_eq!(
        serde_json::to_value(&named).unwrap(),
        json!({"type": "refused", "code": "host-contract", "field": "runtime"})
    );
    let shaped = HelloReply::Refused(Refused {
        code: refusal::SHAPE_NOT_ACCEPTED.into(),
        supported: None,
        field: None,
        reason: Some(refusal::SHAPE_QUOTA_WITHOUT_DISK.into()),
    });
    assert_eq!(
        serde_json::to_value(&shaped).unwrap(),
        json!({
            "type": "refused",
            "code": "shape-not-accepted",
            "reason": "quota-without-pool-disk"
        })
    );
    // A refusal an older server sent has no `field` or `reason`; it reads as none.
    let old: Refused = serde_json::from_value(json!({"code": "host-live"})).unwrap();
    assert_eq!((old.field, old.reason), (None, None));
}

/// Asserts the exact JSON of a job spec, and that it decodes back to the value. It catches a
/// renamed job or limits field, a lost `snake_case` on isolation, and a `valid_for_ms` written
/// into a spec that no longer has the field.
#[test]
fn job_spec_wire_form() {
    let expected = json!({
        "run_id": "run-1",
        "lease_id": "1-1",
        "image": "ubuntu:24.04@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "args": ["make", "all"],
        "limits": {
            "cpu_millis": 2000,
            "memory_bytes": 1073741824u64,
            "pids": 512,
            "wall_ms": 60000
        },
        "gpu_indices": [0],
        "mounts": [{"root_name": "cache", "rel": "inputs/a", "ro": true}],
        "isolation": "host",
        "labels": {"team": "infra"},
        "heartbeat_seq": 7
    });
    let spec = job();
    assert_eq!(serde_json::to_value(&spec).unwrap(), expected);
    let decoded: JobSpec = serde_json::from_value(expected).unwrap();
    assert_eq!(decoded, spec);
    let contained = serde_json::to_value(Isolation::Contained).unwrap();
    assert_eq!(contained, json!("contained"));
}

/// Asserts the exact JSON of a job spec that pins a bundle: `bundle` is a plain string beside
/// `image`, and it is absent (see `job_spec_wire_form`) when there is none. It catches
/// a renamed field or a bundle written as an object.
#[test]
fn job_spec_with_bundle_wire_form() {
    let mut spec = job();
    spec.image = String::new();
    spec.bundle = Some(
        "toolchain:1@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
            .into(),
    );
    let value = serde_json::to_value(&spec).unwrap();
    assert_eq!(value["image"], json!(""));
    assert_eq!(
        value["bundle"],
        json!(
            "toolchain:1@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        )
    );
    assert_eq!(value.as_object().unwrap().len(), 11);
    let decoded: JobSpec = serde_json::from_value(value).unwrap();
    assert_eq!(decoded, spec);
}

/// Asserts the exact text of a start in the one job definition: an image with a `run`
/// (every field set), `os` and `arch`, in the order a receiver sees them, `run` right after
/// `image`. It catches a renamed `run`, `os` or `arch` field or run field, an `arch` written
/// as `aarch64` or as the variant's name, and a lost `snake_case` on the os.
#[test]
fn one_job_start_wire_form() {
    let mut spec = job();
    spec.args = Vec::new();
    spec.run = Some(RunSpec {
        program: "@bundle/tool".into(),
        args: vec!["--version".into()],
        env: BTreeMap::from([("LANG".to_owned(), "C".to_owned())]),
        cwd: "work".into(),
        inputs: vec![InputRef::Stage {
            stage_id: format!("sha256:{HEX}"),
            dest: "in".into(),
            placement: Placement::ReadOnly,
        }],
        outputs: vec![OutputSpec {
            path: "out".into(),
            kind: OutputKind::Dir,
        }],
        network: NetworkLevel::Loopback,
        local_mounts: false,
    });
    spec.os = Some(Os::Macos);
    spec.arch = Some(Arch::Arm64);
    let text = serde_json::to_string(&spec).unwrap();
    assert_eq!(text, ONE_JOB_START);
    let decoded: JobSpec = serde_json::from_str(ONE_JOB_START).unwrap();
    assert_eq!(decoded, spec);
    assert_eq!(spec.validate(), Ok(()));
}

/// The text `one_job_start_wire_form` expects.
const ONE_JOB_START: &str = r#"{"run_id":"run-1","lease_id":"1-1","image":"ubuntu:24.04@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","run":{"program":"@bundle/tool","args":["--version"],"env":{"LANG":"C"},"cwd":"work","inputs":[{"type":"stage","stage_id":"sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","dest":"in","placement":"read_only"}],"outputs":[{"path":"out","kind":"dir"}],"network":"loopback"},"os":"macos","arch":"arm64","args":[],"limits":{"cpu_millis":2000,"memory_bytes":1073741824,"pids":512,"wall_ms":60000},"gpu_indices":[0],"mounts":[{"root_name":"cache","rel":"inputs/a","ro":true}],"isolation":"host","labels":{"team":"infra"},"heartbeat_seq":7}"#;

const HEX: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// Asserts the exact JSON of a heartbeat that carries a held run, a run result and a
/// taint, and the spelling of every outcome. It catches a renamed heartbeat, result or
/// taint field and a changed outcome spelling.
#[test]
fn heartbeat_with_result_wire_form() {
    assert_eq!(
        serde_json::to_value(heartbeat()).unwrap(),
        json!({
            "host_id": "mac-01",
            "epoch": 3,
            "session": "s3cret-0",
            "phase": "draining",
            "held": [{"run_id": "run-1", "state": "exited_unacked"}],
            "results": [{
                "run_id": "run-1",
                "lease_id": "1-1",
                "outcome": "timed_out",
                "exit_code": 137,
                "detail": "wall limit"
            }],
            "taint": {"reason": "cleanup-failed", "run_id": "run-1", "check": "new_mount"}
        })
    );
    let outcomes = [
        Outcome::Succeeded,
        Outcome::Failed,
        Outcome::Killed,
        Outcome::TimedOut,
        Outcome::OutOfMemory,
        Outcome::FailedToStart,
    ];
    assert_eq!(
        serde_json::to_string(&outcomes).unwrap(),
        r#"["succeeded","failed","killed","timed_out","out_of_memory","failed_to_start"]"#
    );
    let taint = Taint {
        reason: "x".into(),
        run_id: None,
        check: None,
    };
    assert_eq!(
        serde_json::to_value(&taint).unwrap(),
        json!({"reason": "x"})
    );
}

/// Asserts the exact JSON of a reply with a job stop, an unknown command, an acknowledgement
/// and a taint acknowledgement, and the spelling of every verdict. It catches a renamed
/// reply field, command tag or verdict.
#[test]
fn heartbeat_reply_wire_form() {
    let reply = HeartbeatReply {
        commands: vec![
            Command::JobStop {
                job_id: "j1".into(),
                reason: None,
            },
            Command::Unknown,
        ],
        result_acks: vec![ResultAck {
            run_id: "r1".into(),
            ack: Ack::Unknown,
        }],
        taint_ack: true,
        taint_cleared_ack: false,
        host_taint: None,
        exclusive: None,
        job_acks: Vec::new(),
        retired_acks: Vec::new(),
        unknown_jobs: Vec::new(),
        log_grant: None,
        beat_now: false,
    };
    assert_eq!(
        serde_json::to_value(&reply).unwrap(),
        json!({
            "commands": [
                {"type": "job_stop", "job_id": "j1"},
                {"type": "unknown"}
            ],
            "result_acks": [{"run_id": "r1", "ack": "UNKNOWN"}],
            "taint_ack": true
        })
    );
    let verdicts = [
        Ack::Accepted,
        Ack::Duplicate,
        Ack::Stale,
        Ack::Mismatch,
        Ack::Unknown,
    ];
    assert_eq!(
        serde_json::to_string(&verdicts).unwrap(),
        r#"["ACCEPTED","DUPLICATE","STALE","MISMATCH","UNKNOWN"]"#
    );
}

/// Asserts the exact JSON of a held reply with nothing else to say, and that a reply that was
/// not held leaves `beat_now` out, and the spelling of the capability that asks for held
/// replies. It catches a renamed field or capability, and a `beat_now: false` written into
/// every reply (which would change the bytes every agent already reads).
#[test]
fn held_reply_wire_form() {
    let held = HeartbeatReply {
        beat_now: true,
        ..HeartbeatReply::default()
    };
    assert_eq!(
        serde_json::to_value(&held).unwrap(),
        json!({"commands": [], "result_acks": [], "taint_ack": false, "beat_now": true})
    );
    assert_eq!(
        serde_json::to_value(HeartbeatReply::default()).unwrap(),
        json!({"commands": [], "result_acks": [], "taint_ack": false})
    );
    assert_eq!(js_agent_wire::HELD_BEAT_CAPABILITY, "held-beat");
}

/// Asserts that a golden heartbeat decodes from literal text with the phase spelled as
/// the design spells it. It catches a heartbeat that serializes but no longer reads the
/// text a deployed agent sends.
#[test]
fn heartbeat_decodes_from_literal_text() {
    let text = r#"{"host_id":"mac-01","epoch":3,"phase":"memory-pressure",
        "held":[{"run_id":"run-1","state":"starting"}]}"#;
    let beat: Heartbeat = serde_json::from_str(text).unwrap();
    assert_eq!(beat.phase, js_agent_wire::Phase::MemoryPressure);
    assert_eq!(beat.held[0].state, js_agent_wire::HeldState::Starting);
    let _: Value = serde_json::from_str(text).unwrap();
}

/// Asserts the exact JSON of a heartbeat that reports an exclusive lease ready, and of
/// one that refuses it, and that a reply with `exclusive` encodes to fixed bytes. It
/// catches a renamed field or code spelling, and a field sent when it is None.
#[test]
fn exclusive_wire_form() {
    let ready = Heartbeat {
        exclusive_ready: Some("7-1".into()),
        taint: None,
        results: Vec::new(),
        held: Vec::new(),
        ..heartbeat()
    };
    assert_eq!(
        serde_json::to_string(&ready).unwrap(),
        concat!(
            r#"{"host_id":"mac-01","epoch":3,"session":"s3cret-0","phase":"draining","#,
            r#""held":[],"results":[],"exclusive_ready":"7-1"}"#
        )
    );
    let refused = Heartbeat {
        exclusive_refused: Some(ExclusiveRefusal {
            lease_id: "7-1".into(),
            code: RefusalReason::NoiseOverBound,
            detail: "p99 4ms".into(),
        }),
        taint: None,
        results: Vec::new(),
        held: Vec::new(),
        ..heartbeat()
    };
    assert_eq!(
        serde_json::to_string(&refused).unwrap(),
        concat!(
            r#"{"host_id":"mac-01","epoch":3,"session":"s3cret-0","phase":"draining","#,
            r#""held":[],"results":[],"exclusive_refused":"#,
            r#"{"lease_id":"7-1","code":"noise-over-bound","detail":"p99 4ms"}}"#
        )
    );
    let reply = HeartbeatReply {
        exclusive: Some("7-1".into()),
        ..HeartbeatReply::default()
    };
    assert_eq!(
        serde_json::to_string(&reply).unwrap(),
        r#"{"commands":[],"result_acks":[],"taint_ack":false,"exclusive":"7-1"}"#
    );
}

/// A heartbeat and a reply from before the exclusive fields (the existing fixtures carry
/// none) decode with them None and encode without them: the change is additive. It
/// catches a required new field, which would refuse every deployed agent.
#[test]
fn a_body_from_before_the_exclusive_fields_still_decodes() {
    let old_beat = serde_json::to_value(heartbeat()).unwrap();
    assert!(old_beat.get("exclusive_ready").is_none());
    assert!(old_beat.get("exclusive_refused").is_none());
    let beat: Heartbeat = serde_json::from_value(old_beat.clone()).unwrap();
    assert_eq!((beat.exclusive_ready, beat.exclusive_refused), (None, None));
    let old_reply = json!({"commands": [], "result_acks": [], "taint_ack": true});
    let reply: HeartbeatReply = serde_json::from_value(old_reply.clone()).unwrap();
    assert_eq!(reply.exclusive, None);
    assert_eq!(serde_json::to_value(&reply).unwrap(), old_reply);
}

/// Asserts the exact JSON of a shape that carries an accelerator, with the variant and the
/// measured memory, and that one with neither leaves both fields out. It catches a
/// renamed accelerator field, which a deployed server would not read, and a null written
/// where the field is absent.
#[test]
fn the_accelerator_wire_form() {
    let mut value = hello();
    value.shape.accelerator = Some(js_agent_wire::WireAccelerator {
        vendor: "nvidia".into(),
        model: "nvidia-a100".into(),
        variant_spelling: Some("nvidia-a100-sxm4-80gb".into()),
        count: 1,
        memory_per_device_bytes: Some(85899345920),
    });
    assert_eq!(
        serde_json::to_value(&value.shape).unwrap()["accelerator"],
        json!({
            "vendor": "nvidia",
            "model": "nvidia-a100",
            "variant_spelling": "nvidia-a100-sxm4-80gb",
            "count": 1,
            "memory_per_device_bytes": 85899345920u64
        })
    );
    value.shape.accelerator = Some(js_agent_wire::WireAccelerator {
        vendor: "apple".into(),
        model: "apple-m".into(),
        variant_spelling: None,
        count: 1,
        memory_per_device_bytes: None,
    });
    assert_eq!(
        serde_json::to_value(&value.shape).unwrap()["accelerator"],
        json!({"vendor": "apple", "model": "apple-m", "count": 1})
    );
}

/// Asserts the exact text of a tree input with every field set, and that the minimal one,
/// a `digest` and a non-empty `dest` only, decodes with a read-only placement and a start
/// that fails when the tree is unavailable, and is written back with those defaults
/// spelled out. It catches a renamed `tree` tag or field, a lost `snake_case` on
/// `job_stages`, and a default that would make a tree writable or let a job start without
/// its tree when it did not ask to.
#[test]
fn tree_input_wire_form() {
    let digest = format!("sha256:{HEX}");
    let full = InputRef::Tree {
        digest: digest.clone(),
        dest: String::new(),
        placement: Placement::Writable,
        unavailable: TreeUnavailable::JobStages,
    };
    let text = serde_json::to_string(&full).unwrap();
    assert_eq!(
        text,
        format!(
            r#"{{"type":"tree","digest":"{digest}","dest":"","placement":"writable","unavailable":"job_stages"}}"#
        )
    );
    assert_eq!(serde_json::from_str::<InputRef>(&text).unwrap(), full);

    let minimal = json!({"type": "tree", "digest": digest, "dest": "src"});
    let read: InputRef = serde_json::from_value(minimal).unwrap();
    let narrow = InputRef::Tree {
        digest: digest.clone(),
        dest: "src".into(),
        placement: Placement::ReadOnly,
        unavailable: TreeUnavailable::Fail,
    };
    assert_eq!(read, narrow);
    assert_eq!(
        serde_json::to_value(&narrow).unwrap(),
        json!({
            "type": "tree",
            "digest": digest,
            "dest": "src",
            "placement": "read_only",
            "unavailable": "fail"
        })
    );
    assert_eq!(TreeUnavailable::default(), TreeUnavailable::Fail);
}

/// Asserts the exact JSON of a job result that carries an input failure beside the outcome,
/// exit status and detail it keeps, and that a result without one has no such key. It
/// catches a renamed `input_failure`, and one written as `null` when absent, which a server
/// that reads the key would take for a failure.
#[test]
fn job_result_with_input_failure_wire_form() {
    let failed = JobResult {
        job_id: "job-1".into(),
        allocation_id: "0123456789abcdef0123456789abcdef".into(),
        outcome: Outcome::Succeeded,
        exit_code: Some(0),
        detail: None,
        log_tail: None,
        logs: None,
        input_failure: Some(refusal::TREE_READ_FAILED.into()),
        usage: None,
        cpu_series: None,
        memory_series: None,
        host_memory: false,
    };
    let wire = json!({
        "job_id": "job-1",
        "allocation_id": "0123456789abcdef0123456789abcdef",
        "outcome": "succeeded",
        "exit_code": 0,
        "input_failure": "tree-read-failed"
    });
    assert_eq!(serde_json::to_value(&failed).unwrap(), wire);
    assert_eq!(serde_json::from_value::<JobResult>(wire).unwrap(), failed);
    let clean = JobResult {
        input_failure: None,
        usage: None,
        ..failed
    };
    let text = serde_json::to_value(&clean).unwrap();
    assert!(text.get("input_failure").is_none(), "{text}");
}

/// Asserts the exact JSON of a heartbeat that reports a taint cleared (an agent whose host
/// passed its re-checks), that the field is left out when it is None, and that a body from
/// before the field decodes with it None. It catches a renamed field, a field sent when it
/// is None, and a required new field, which would refuse every deployed agent.
#[test]
fn taint_cleared_wire_form() {
    let cleared = Heartbeat {
        taint: None,
        taint_cleared: Some(Taint {
            reason: "residue".into(),
            run_id: Some("run-1".into()),
            check: Some("daemonised-child".into()),
        }),
        results: Vec::new(),
        held: Vec::new(),
        ..heartbeat()
    };
    assert_eq!(
        serde_json::to_string(&cleared).unwrap(),
        concat!(
            r#"{"host_id":"mac-01","epoch":3,"session":"s3cret-0","phase":"draining","#,
            r#""held":[],"results":[],"taint_cleared":"#,
            r#"{"reason":"residue","run_id":"run-1","check":"daemonised-child"}}"#
        )
    );
    assert_eq!(cleared.validate(), Ok(()));
    let plain = serde_json::to_value(heartbeat()).unwrap();
    assert!(plain.get("taint_cleared").is_none());
    let beat: Heartbeat = serde_json::from_value(plain).unwrap();
    assert_eq!(beat.taint_cleared, None);
}

/// Asserts the exact JSON of a reply that acknowledges a cleared taint, that the field is left
/// out when false, and that a reply from before the field decodes with it false. It catches a
/// renamed field, a `false` sent to every agent, and a required new field.
#[test]
fn taint_cleared_ack_wire_form() {
    let reply = HeartbeatReply {
        taint_cleared_ack: true,
        ..HeartbeatReply::default()
    };
    assert_eq!(
        serde_json::to_string(&reply).unwrap(),
        r#"{"commands":[],"result_acks":[],"taint_ack":false,"taint_cleared_ack":true}"#
    );
    assert_eq!(
        serde_json::to_string(&HeartbeatReply::default()).unwrap(),
        r#"{"commands":[],"result_acks":[],"taint_ack":false}"#
    );
    let old: HeartbeatReply =
        serde_json::from_value(json!({"commands": [], "result_acks": [], "taint_ack": true}))
            .unwrap();
    assert!(old.taint_ack && !old.taint_cleared_ack);
}

/// Asserts the exact JSON of a heartbeat that says its agent holds a taint and of one that
/// says it holds none, that the field is left out when it is None, and that a body from before
/// the field decodes with it None. It catches a renamed field, a `false` that is dropped (the
/// server then never hears that the agent holds none), a field sent when it is None, and a
/// required new field, which would refuse every deployed agent.
#[test]
fn tainted_wire_form() {
    let beat = |tainted| Heartbeat {
        taint: None,
        tainted,
        results: Vec::new(),
        held: Vec::new(),
        ..heartbeat()
    };
    let head = r#"{"host_id":"mac-01","epoch":3,"session":"s3cret-0","phase":"draining","held":[],"results":[]"#;
    assert_eq!(
        serde_json::to_string(&beat(Some(true))).unwrap(),
        format!(r#"{head},"tainted":true}}"#)
    );
    assert_eq!(
        serde_json::to_string(&beat(Some(false))).unwrap(),
        format!(r#"{head},"tainted":false}}"#)
    );
    assert_eq!(
        serde_json::to_string(&beat(None)).unwrap(),
        format!("{head}}}")
    );
    for tainted in [Some(true), Some(false), None] {
        let wire = serde_json::to_value(beat(tainted)).unwrap();
        let back: Heartbeat = serde_json::from_value(wire).unwrap();
        assert_eq!(back.tainted, tainted);
        assert_eq!(back.validate(), Ok(()));
    }
    let plain = serde_json::to_value(heartbeat()).unwrap();
    assert!(plain.get("tainted").is_none());
    let old: Heartbeat = serde_json::from_value(plain).unwrap();
    assert_eq!(old.tainted, None);
}

/// Asserts the exact JSON of a reply that carries the taint the server holds, that the field
/// is left out when None, and that a reply from before the field decodes with it None. It
/// catches a renamed field, a null sent to every agent, and a required new field.
#[test]
fn host_taint_wire_form() {
    let reply = HeartbeatReply {
        host_taint: Some(Taint {
            reason: "host-job".into(),
            run_id: Some("run-1".into()),
            check: None,
        }),
        ..HeartbeatReply::default()
    };
    assert_eq!(
        serde_json::to_string(&reply).unwrap(),
        concat!(
            r#"{"commands":[],"result_acks":[],"taint_ack":false,"#,
            r#""host_taint":{"reason":"host-job","run_id":"run-1"}}"#
        )
    );
    let back: HeartbeatReply =
        serde_json::from_str(&serde_json::to_string(&reply).unwrap()).unwrap();
    assert_eq!(back, reply);
    assert_eq!(
        serde_json::to_string(&HeartbeatReply::default()).unwrap(),
        r#"{"commands":[],"result_acks":[],"taint_ack":false}"#
    );
    let old: HeartbeatReply =
        serde_json::from_value(json!({"commands": [], "result_acks": [], "taint_ack": true}))
            .unwrap();
    assert_eq!(old.host_taint, None);
}

/// Declares `FIXTURES`: each shared fixture of `tests/fixtures/wire` by its path under that
/// directory, with the text the file holds. A file the test reads is listed here.
macro_rules! fixtures {
    ($($name:literal),* $(,)?) => {
        const FIXTURES: &[(&str, &str)] =
            &[$(($name, include_str!(concat!("fixtures/wire/", $name)))),*];
    };
}

fixtures![
    "agent/dispatch_poll.json",
    "agent/dispatch_poll_minimal.json",
    "agent/heartbeat.json",
    "agent/heartbeat_exclusive_refused.json",
    "agent/heartbeat_minimal.json",
    "agent/hello.json",
    "agent/hello_minimal.json",
    "agent/hello_native.json",
    "server/dispatch_reply.json",
    "server/dispatch_reply_minimal.json",
    "server/heartbeat_reply.json",
    "server/heartbeat_reply_minimal.json",
    "server/hello_reply_refused.json",
    "server/hello_reply_refused_minimal.json",
    "server/hello_reply_welcome.json",
    "server/hello_reply_welcome_minimal.json",
    "server/job_spec.json",
    "server/job_spec_native.json",
    "server/job_spec_run.json",
];

/// Decodes the fixture `name` into `T`, runs `check` on the decoded value, and asserts that
/// encoding it gives the file's text again, byte for byte (one line and its newline).
fn shared<T: Serialize + DeserializeOwned>(
    seen: &mut BTreeSet<&'static str>,
    name: &'static str,
    check: impl FnOnce(&T),
) {
    let (_, text) = FIXTURES
        .iter()
        .find(|(listed, _)| *listed == name)
        .unwrap_or_else(|| panic!("{name} is not listed in FIXTURES"));
    let decoded: T = serde_json::from_str(text).unwrap_or_else(|err| panic!("{name}: {err}"));
    check(&decoded);
    let encoded = serde_json::to_string(&decoded).unwrap() + "\n";
    assert_eq!(
        &encoded, text,
        "{name} is not the encoding of its own decode"
    );
    assert!(seen.insert(name), "{name} is read twice");
}

fn hello_is_valid(hello: &Hello) {
    hello.validate().unwrap();
}

fn heartbeat_is_valid(beat: &Heartbeat) {
    beat.validate().unwrap();
    if let Some(load) = &beat.load {
        let mut vetted = load.clone();
        vetted.vet().unwrap();
        assert_eq!(&vetted, load, "the load holds nothing vet would drop");
    }
}

fn reply_is_valid(reply: &HeartbeatReply) {
    let checked = reply.validate();
    assert_eq!(checked.commands.len(), reply.commands.len());
    assert_eq!(checked.refused, Vec::new());
    let verdicts = [
        checked.acks,
        checked.exclusive,
        checked.job_acks,
        checked.retired_acks,
        checked.unknown_jobs,
        checked.log_grant,
        checked.host_taint,
    ];
    assert_eq!(verdicts, [Ok(()); 7]);
    for command in &reply.commands {
        if let Command::JobStart(spec) = command {
            spec.log_sink_checked().unwrap();
        }
    }
}

fn job_spec_is_valid(spec: &JobSpec) {
    spec.validate().unwrap();
    spec.require_pinned().unwrap();
}

fn dispatch_reply_is_valid(reply: &DispatchReply) {
    reply.validate().unwrap();
    for message in &reply.messages {
        message.validate().unwrap();
    }
}

/// Decodes every message of the agent wire from the files of `tests/fixtures/wire`, both
/// ways (agent to server and server to agent), runs the type's own check on it (a hello's
/// `validate`, a heartbeat's `validate` and its load's `vet`, a reply's `validate` with every
/// start's log sink), and asserts that encoding the value gives the file's bytes again. The
/// Mojo tests of `src/js_wire` read the same files, so this is what ties the two codecs to one
/// wire. It catches a field written in another order, a skipped member written, a written
/// member skipped, and a fixture that no longer passes its check.
#[test]
fn shared_fixtures_decode_check_and_encode_to_their_own_bytes() {
    let mut seen = BTreeSet::new();
    let seen = &mut seen;
    shared(seen, "agent/hello.json", hello_is_valid);
    shared(seen, "agent/hello_minimal.json", hello_is_valid);
    shared(seen, "agent/hello_native.json", hello_is_valid);
    shared(seen, "agent/heartbeat.json", heartbeat_is_valid);
    shared(
        seen,
        "agent/heartbeat_exclusive_refused.json",
        heartbeat_is_valid,
    );
    shared(seen, "agent/heartbeat_minimal.json", heartbeat_is_valid);
    shared(seen, "agent/dispatch_poll.json", |poll: &DispatchPoll| {
        poll.validate().unwrap();
    });
    shared(
        seen,
        "agent/dispatch_poll_minimal.json",
        |poll: &DispatchPoll| {
            poll.validate().unwrap();
        },
    );
    let hello_reply_is_valid = |reply: &HelloReply| reply.validate().unwrap();
    shared(
        seen,
        "server/hello_reply_welcome.json",
        hello_reply_is_valid,
    );
    shared(
        seen,
        "server/hello_reply_welcome_minimal.json",
        hello_reply_is_valid,
    );
    shared(
        seen,
        "server/hello_reply_refused.json",
        hello_reply_is_valid,
    );
    shared(
        seen,
        "server/hello_reply_refused_minimal.json",
        hello_reply_is_valid,
    );
    shared(seen, "server/heartbeat_reply.json", reply_is_valid);
    shared(seen, "server/heartbeat_reply_minimal.json", reply_is_valid);
    shared(seen, "server/dispatch_reply.json", dispatch_reply_is_valid);
    shared(
        seen,
        "server/dispatch_reply_minimal.json",
        dispatch_reply_is_valid,
    );
    shared(seen, "server/job_spec.json", job_spec_is_valid);
    shared(seen, "server/job_spec_run.json", job_spec_is_valid);
    shared(seen, "server/job_spec_native.json", job_spec_is_valid);
    let listed: BTreeSet<&str> = FIXTURES.iter().map(|(name, _)| *name).collect();
    assert_eq!(*seen, listed, "every listed fixture is read");
}

/// Lists `tests/fixtures/wire/agent` and `tests/fixtures/wire/server` at run time and asserts
/// that the names found are exactly the names in `FIXTURES`. It catches a fixture file added
/// to a directory and left out of the list (and so out of the Rust test and, by the same
/// rule, the Mojo one), and a listed name whose file is gone.
#[test]
fn the_shared_fixture_directories_hold_the_listed_files() {
    for dir in ["agent", "server"] {
        let path = format!("{}/tests/fixtures/wire/{dir}", env!("CARGO_MANIFEST_DIR"));
        let mut found: Vec<String> = std::fs::read_dir(&path)
            .unwrap()
            .map(|entry| entry.unwrap().file_name().into_string().unwrap())
            .collect();
        found.sort();
        let prefix = format!("{dir}/");
        let mut listed: Vec<String> = FIXTURES
            .iter()
            .filter_map(|(name, _)| name.strip_prefix(prefix.as_str()))
            .map(str::to_owned)
            .collect();
        listed.sort();
        assert_eq!(found, listed, "{dir}");
    }
}
