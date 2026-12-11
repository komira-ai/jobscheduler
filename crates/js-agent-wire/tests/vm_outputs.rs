//! A VM start's declared outputs (`vm_outputs`): the optional field, every rule `validate`
//! holds it to at both sides of its bound, and the wire's two directions (B8) with the release
//! before the field.

use std::collections::BTreeMap;

use js_agent_wire::limits::{MAX_PATH_LEN, MAX_VM_OUTPUTS};
use js_agent_wire::{
    BookedResources, Command, JobStartSpec, Rule, StartKind, ValidationError, refusal,
};
use serde::Deserialize;
use serde_json::{Value, json};

const IMAGE: &str = "vm:1@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// A VM start with no declared output.
fn start() -> JobStartSpec {
    JobStartSpec {
        egress_class: None,
        principal: None,
        job_id: "job-1".into(),
        allocation_id: "alloc-1".into(),
        image: IMAGE.into(),
        command: vec!["make".into()],
        run: None,
        os: None,
        arch: None,
        env: BTreeMap::new(),
        files: Vec::new(),
        booked: BookedResources {
            cpu_millis: 4000,
            memory_bytes: 8 << 30,
            disk_bytes: None,
            gpu_indices: Vec::new(),
            open_files: None,
        },
        wall_ms: 60_000,
        network: Default::default(),
        ports: Vec::new(),
        log_sink: None,
        kind: StartKind::Vm,
        isolation: Default::default(),
        layers: Vec::new(),
        mounts: Vec::new(),
        host_ports: Vec::new(),
        placed_at_ms: None,
        fuse: false,
        fuse_device: false,
        xcode: None,
        sizing: None,
        vm_outputs: Vec::new(),
    }
}

/// `start()` with the outputs `paths`.
fn with(paths: &[&str]) -> JobStartSpec {
    let mut spec = start();
    spec.vm_outputs = paths.iter().map(|path| (*path).to_owned()).collect();
    spec
}

/// What the agent runs on a start: `validate`, as a command.
fn validate(spec: &JobStartSpec) -> Result<(), ValidationError> {
    Command::JobStart(Box::new(spec.clone())).validate()
}

/// Asserts `spec` is refused `invalid-job` naming `vm_outputs` with `rule`.
fn refused(spec: &JobStartSpec, rule: Rule) {
    let err = validate(spec).unwrap_err();
    assert_eq!(
        (err.field(), err.rule(), err.code()),
        ("vm_outputs", rule, refusal::INVALID_JOB)
    );
}

/// The fields of a start of the release before `vm_outputs`, which reads what it knows and
/// skips the rest (a frozen copy of that release's decoding of the fields a VM start
/// uses; it must not follow later changes, because it stands for agents already deployed).
#[derive(Debug, Deserialize)]
struct PreviousJobStart {
    job_id: String,
    allocation_id: String,
    #[serde(default)]
    image: String,
    #[serde(default)]
    command: Vec<String>,
    #[serde(default)]
    kind: Option<String>,
    wall_ms: u64,
}

/// Asserts a start of a server from before the field decodes with no output and encodes back
/// to the same bytes, with no `vm_outputs` key. Catches a default that changes the bytes
/// every VM start sends, and a start of the old shape that no longer decodes.
#[test]
fn a_start_without_vm_outputs_reads_with_none_and_is_written_without_the_key() {
    let old = json!({
        "job_id": "job-1",
        "allocation_id": "alloc-1",
        "image": IMAGE,
        "command": ["make"],
        "booked": { "cpu_millis": 4000, "memory_bytes": 8u64 << 30 },
        "wall_ms": 60_000,
        "kind": "vm"
    });
    let read: JobStartSpec = serde_json::from_value(old.clone()).unwrap();
    assert!(read.vm_outputs.is_empty());
    assert_eq!(read, start());
    assert_eq!(serde_json::to_value(&read).unwrap(), old);
}

/// Asserts a start with outputs is written with the key and reads back as itself. Catches a
/// field that is dropped on the wire or renamed.
#[test]
fn a_start_with_vm_outputs_is_written_with_the_key_and_reads_back() {
    let spec = with(&["/work/.kbf-out/pack", "/work/.kbf-out/log"]);
    let value = serde_json::to_value(&spec).unwrap();
    assert_eq!(
        value["vm_outputs"],
        json!(["/work/.kbf-out/pack", "/work/.kbf-out/log"])
    );
    assert_eq!(serde_json::from_value::<JobStartSpec>(value).unwrap(), spec);
}

/// Asserts a start with outputs decodes on a reader of the release before the field (a frozen
/// copy of its decoding, which skips what it does not know) with every field it knows intact,
/// and that the type has no `deny_unknown_fields`: a start with a key this release does not
/// know still decodes here. Catches a new field that makes the previous release refuse the
/// start, and a type that refuses what a later release adds.
#[test]
fn a_start_with_vm_outputs_decodes_on_the_previous_release() {
    let value = serde_json::to_value(with(&["/work/.kbf-out/pack"])).unwrap();
    let previous: PreviousJobStart = serde_json::from_value(value.clone()).unwrap();
    assert_eq!(
        (
            previous.job_id.as_str(),
            previous.allocation_id.as_str(),
            previous.image.as_str(),
            previous.command,
            previous.kind.as_deref(),
            previous.wall_ms,
        ),
        (
            "job-1",
            "alloc-1",
            IMAGE,
            vec!["make".to_owned()],
            Some("vm"),
            60_000
        )
    );
    let mut later: Value = value;
    later["a_field_of_a_later_release"] = json!(["x"]);
    let read: JobStartSpec = serde_json::from_value(later).unwrap();
    assert_eq!(read, with(&["/work/.kbf-out/pack"]));
}

/// Asserts a VM start with up to the cap of distinct plain absolute paths passes. Catches a
/// bound set one too low.
#[test]
fn a_vm_start_declares_outputs_up_to_the_cap() {
    assert_eq!(validate(&with(&["/a", "/work/.kbf-out/pack"])), Ok(()));
    let most: Vec<String> = (0..MAX_VM_OUTPUTS).map(|i| format!("/out/{i}")).collect();
    let mut spec = start();
    spec.vm_outputs = most;
    assert_eq!(validate(&spec), Ok(()));
}

/// Asserts one output more than the cap is refused `too many`. Catches an unbounded list.
#[test]
fn a_vm_start_with_one_output_over_the_cap_is_refused() {
    let mut spec = start();
    spec.vm_outputs = (0..=MAX_VM_OUTPUTS).map(|i| format!("/out/{i}")).collect();
    refused(&spec, Rule::TooMany);
}

/// Asserts a start that is not a VM one is refused when it names an output, naming the
/// field. Catches outputs an action start would silently ignore.
#[test]
fn an_action_start_that_names_an_output_is_refused() {
    let mut spec = with(&["/work/pack"]);
    spec.kind = StartKind::Action;
    refused(&spec, Rule::Inconsistent);
    spec.vm_outputs.clear();
    assert_eq!(validate(&spec), Ok(()));
}

/// Asserts each way a path is not plain is refused, and the longest path is accepted:
/// relative, empty, `..`, `.`, an empty component, a trailing slash, NUL, and one byte over
/// the path bound. Catches an output that could name a place beside the mount.
#[test]
fn a_vm_output_that_is_not_a_plain_absolute_path_is_refused() {
    let cases: [(&str, Rule); 8] = [
        ("work/pack", Rule::Escapes),
        ("", Rule::Empty),
        ("/work/../pack", Rule::Escapes),
        ("/work/./pack", Rule::Empty),
        ("/work//pack", Rule::Empty),
        ("/work/pack/", Rule::Empty),
        ("/work/pa\0ck", Rule::BadChars),
        ("/", Rule::Empty),
    ];
    for (path, rule) in cases {
        refused(&with(&[path]), rule);
    }
    let longest = format!("/{}", "a".repeat(MAX_PATH_LEN - 1));
    assert_eq!(validate(&with(&[&longest])), Ok(()));
    refused(&with(&[&format!("{longest}a")]), Rule::TooLong);
}

/// Asserts the same path twice is refused, while two paths that differ only in case are
/// both accepted (the guest's file system is case sensitive). Catches a duplicate that is
/// copied twice and a case fold that merges two files.
#[test]
fn a_vm_output_named_twice_is_refused() {
    refused(&with(&["/work/pack", "/work/pack"]), Rule::Duplicate);
    assert_eq!(validate(&with(&["/work/pack", "/work/Pack"])), Ok(()));
}
