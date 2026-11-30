//! The `native` body of a start: wire forms, defaults, unknown fields, and every rule.

mod common;

use std::collections::BTreeMap;

use common::{broken, expect, job, job_start, long};
use js_agent_wire::limits::*;
use js_agent_wire::refusal;
use js_agent_wire::{
    Command, HeartbeatReply, InputRef, Isolation, JobSpec, NativeSpec, NetworkLevel, OutputKind,
    OutputSpec, Placement, Rule, RunSpec, TreeUnavailable,
};
use serde_json::{Value, json};

const STAGE: &str = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

fn spec() -> JobSpec {
    let mut spec = job();
    spec.image = String::new();
    spec.args = Vec::new();
    spec.gpu_indices = Vec::new();
    spec.mounts = Vec::new();
    spec.isolation = Isolation::Contained;
    spec.native = Some(NativeSpec {
        program: "/usr/bin/clang".into(),
        args: vec!["-c".into(), "a.c".into()],
        env: BTreeMap::from([("PATH".to_owned(), "/usr/bin".to_owned())]),
        cwd: "src".into(),
        inputs: vec![
            InputRef::Stage {
                stage_id: STAGE.into(),
                dest: "src".into(),
                placement: Placement::Writable,
            },
            InputRef::Mount {
                root_name: "cache".into(),
                rel: "sdk/14".into(),
                dest: "sdk".into(),
            },
        ],
        outputs: vec![
            OutputSpec {
                path: "out/a.o".into(),
                kind: OutputKind::File,
            },
            OutputSpec {
                path: "out/logs".into(),
                kind: OutputKind::Dir,
            },
        ],
        network: NetworkLevel::Loopback,
        local_mounts: false,
        ports: Vec::new(),
    });
    spec
}

fn check(edit: impl FnOnce(&mut NativeSpec)) -> js_agent_wire::ValidationError {
    broken(
        &spec(),
        |j| edit(j.native.as_mut().unwrap()),
        JobSpec::validate,
    )
}

fn clash(edit: impl FnOnce(&mut JobSpec)) -> js_agent_wire::ValidationError {
    broken(&spec(), edit, JobSpec::validate)
}

fn path(value: &str) -> NativeSpec {
    let mut native = spec().native.unwrap();
    native.cwd = value.into();
    native
}

/// The exact JSON of a native job spec with every field set. It catches a renamed field
/// (`args` in particular, which is not `argv`), a lost `snake_case` or a changed input tag,
/// and an `image` that is dropped when empty (a reader must read it as empty, not as
/// missing).
#[test]
fn native_spec_wire_form() {
    let expected = json!({
        "run_id": "run-1",
        "lease_id": "1-1",
        "image": "",
        "native": {
            "program": "/usr/bin/clang",
            "args": ["-c", "a.c"],
            "env": {"PATH": "/usr/bin"},
            "cwd": "src",
            "inputs": [
                {"type": "stage", "stage_id": STAGE, "dest": "src", "placement": "writable"},
                {"type": "mount", "root_name": "cache", "rel": "sdk/14", "dest": "sdk"}
            ],
            "outputs": [
                {"path": "out/a.o", "kind": "file"},
                {"path": "out/logs", "kind": "dir"}
            ],
            "network": "loopback"
        },
        "args": [],
        "limits": {"cpu_millis": 2000, "memory_bytes": 1073741824u64, "pids": 512, "wall_ms": 60000},
        "gpu_indices": [],
        "mounts": [],
        "isolation": "contained",
        "labels": {"team": "infra"},
        "heartbeat_seq": 7
    });
    let spec = spec();
    assert_eq!(serde_json::to_value(&spec).unwrap(), expected);
    let decoded: JobSpec = serde_json::from_value(expected).unwrap();
    assert_eq!(decoded, spec);
    assert_eq!(spec.validate(), Ok(()));
}

/// A native body that asks for the level `loopback_unix` and for `local_mounts`.
fn unix_and_mounts() -> NativeSpec {
    let mut native = spec().native.unwrap();
    native.network = NetworkLevel::LoopbackUnix;
    native.local_mounts = true;
    native
}

/// Asserts the wire form of a native body that asks for `loopback_unix` and `local_mounts`:
/// the level is the word `loopback_unix`, the option is the member `local_mounts: true`, the
/// body reads back as itself and passes the body's checks. Catches a level spelled in
/// another case, an option that is not written when set, and one that is lost on the way
/// back.
#[test]
fn a_body_asking_for_unix_sockets_and_local_mounts_has_its_own_words() {
    let body = unix_and_mounts();
    assert_eq!(body.validate(), Ok(()));
    let wire = serde_json::to_value(&body).unwrap();
    assert_eq!(wire["network"], json!("loopback_unix"));
    assert_eq!(wire["local_mounts"], json!(true));
    let back: NativeSpec = serde_json::from_value(wire).unwrap();
    assert_eq!(back, body);
    let mut job = spec();
    job.native = Some(body);
    assert_eq!(job.validate(), Ok(()));
    let wire = serde_json::to_value(&job).unwrap();
    assert_eq!(wire["native"]["local_mounts"], json!(true));
    assert_eq!(serde_json::from_value::<JobSpec>(wire).unwrap(), job);
}

/// Asserts that a body without `local_mounts` reads it as false, and that a body that does
/// not ask is written without the member, for the native body and the run body alike, so a
/// start that asks for neither is the text it was before the field. Catches a default of
/// true and a member written as `false`, which would change the text of every existing start.
#[test]
fn local_mounts_is_false_when_absent_and_left_out_when_false() {
    let minimal: NativeSpec = serde_json::from_value(json!({"program": "/bin/true"})).unwrap();
    assert!(!minimal.local_mounts);
    let run: RunSpec = serde_json::from_value(json!({"program": "/bin/true"})).unwrap();
    assert!(!run.local_mounts);
    assert_eq!(
        serde_json::to_string(&minimal).unwrap(),
        concat!(
            r#"{"program":"/bin/true","args":[],"env":{},"cwd":"","inputs":[],"#,
            r#""outputs":[],"network":"off"}"#
        )
    );
    assert_eq!(
        serde_json::to_string(&run).unwrap(),
        serde_json::to_string(&minimal).unwrap()
    );
    let mut body = unix_and_mounts();
    body.local_mounts = false;
    let wire = serde_json::to_value(&body).unwrap();
    assert!(wire.get("local_mounts").is_none(), "{wire}");
    assert_eq!(wire["network"], json!("loopback_unix"));
}

/// Asserts that the two conversions between the legacy native body and the run body keep
/// `local_mounts` and the new level, in both directions, and that the run body writes the
/// member as the native body does. Catches a conversion that resets the option to false,
/// which would run a job that asked to mount with every mount denied.
#[test]
fn both_conversions_keep_the_option_and_the_level() {
    let body = unix_and_mounts();
    let run = RunSpec::from(body.clone());
    assert!(run.local_mounts);
    assert_eq!(run.network, NetworkLevel::LoopbackUnix);
    assert_eq!(run.validate(), Ok(()));
    let wire = serde_json::to_value(&run).unwrap();
    assert_eq!(wire["local_mounts"], json!(true));
    assert_eq!(wire["network"], json!("loopback_unix"));
    assert_eq!(NativeSpec::from(run), body);
}

/// Asserts that a job start whose `run` asks for both reads back whole, from the text a
/// reply carries it in. Catches a `run` that drops either member when it is a command of a
/// heartbeat reply.
#[test]
fn a_job_start_carries_both_in_its_run() {
    let mut start = job_start();
    start.command = Vec::new();
    start.run = Some(RunSpec::from(unix_and_mounts()));
    let wire = serde_json::to_value(Command::JobStart(Box::new(start))).unwrap();
    assert_eq!(wire["run"]["network"], json!("loopback_unix"));
    assert_eq!(wire["run"]["local_mounts"], json!(true));
    let reply: HeartbeatReply = serde_json::from_value(json!({"commands": [wire]})).unwrap();
    let [Command::JobStart(read)] = reply.commands.as_slice() else {
        panic!("a start reads as itself: {:?}", reply.commands);
    };
    let run = read.run.as_ref().unwrap();
    assert!(run.local_mounts);
    assert_eq!(run.network, NetworkLevel::LoopbackUnix);
}

/// A container spec encodes without a `native` key, so the existing wire form is
/// unchanged. It catches a `native: null` that a strict older reader would reject.
#[test]
fn container_start_has_no_native_key() {
    let wire = serde_json::to_value(job()).unwrap();
    assert!(wire.get("native").is_none());
}

/// A native body with only `program` decodes with no arguments, no environment, the exec
/// root as working directory, no inputs or outputs and no network; and a start without
/// `image` decodes. It catches a dropped default, which would reject a sender that leaves
/// a field out.
#[test]
fn minimal_native_start_takes_defaults() {
    let body = json!({
        "run_id": "r", "lease_id": "1-1",
        "native": {"program": "/bin/echo"},
        "limits": {"cpu_millis": 1, "memory_bytes": 1, "wall_ms": 1}
    });
    let decoded: JobSpec = serde_json::from_value(body).unwrap();
    let native = decoded.native.as_ref().unwrap();
    assert_eq!(native.program, "/bin/echo");
    assert!(native.args.is_empty() && native.env.is_empty() && native.cwd.is_empty());
    assert!(native.inputs.is_empty() && native.outputs.is_empty());
    assert_eq!(native.network, NetworkLevel::Off);
    assert_eq!(decoded.image, "");
    assert_eq!(decoded.validate(), Ok(()));
    assert_eq!(decoded.require_pinned(), Ok(()));
}

/// An input with no placement is read-only and an output with no kind is a file. It catches
/// a default that grants write access or a directory by omission.
#[test]
fn input_and_output_defaults_are_the_narrow_ones() {
    let input: InputRef =
        serde_json::from_value(json!({"type": "stage", "stage_id": STAGE, "dest": "d"})).unwrap();
    assert!(matches!(
        input,
        InputRef::Stage {
            placement: Placement::ReadOnly,
            ..
        }
    ));
    let output: OutputSpec = serde_json::from_value(json!({"path": "p"})).unwrap();
    assert_eq!(output.kind, OutputKind::File);
}

/// Fields a newer sender adds, at every level of the body, are ignored and a round trip
/// drops them. It catches a `deny_unknown_fields`, which would make a newer sender's spec
/// unreadable within major 1.
#[test]
fn unknown_fields_in_a_native_spec_are_ignored() {
    let mut wire = serde_json::to_value(spec()).unwrap();
    wire["extra"] = json!(1);
    wire["native"]["extra"] = json!({"a": 1});
    wire["native"]["inputs"][0]["extra"] = json!(true);
    wire["native"]["inputs"][1]["extra"] = json!(true);
    wire["native"]["outputs"][0]["extra"] = json!([]);
    let decoded: JobSpec = serde_json::from_value(wire).unwrap();
    assert_eq!(decoded, spec());
    let again = serde_json::to_value(&decoded).unwrap();
    assert!(again["native"].get("extra").is_none());
    assert!(again.get("extra").is_none());
}

/// A network level, input type, placement, output kind or tree `unavailable` value this
/// version does not know makes that one job start unreadable, and the commands beside it still
/// arrive. It catches an unknown value being read as a default (which would widen what the
/// job may do, or start it without a tree it did not agree to stage itself).
#[test]
fn an_unknown_confinement_value_reads_as_an_unknown_command() {
    let stop = json!({"type": "job_stop", "job_id": "r"});
    let mut run = job_start();
    run.command = Vec::new();
    run.run = Some(RunSpec::from(spec().native.unwrap()));
    let start = serde_json::to_value(Command::JobStart(Box::new(run))).unwrap();
    let edits: [fn(&mut Value); 5] = [
        |v| v["run"]["network"] = json!("bridge"),
        |v| v["run"]["inputs"][0]["type"] = json!("volume"),
        |v| v["run"]["inputs"][0]["placement"] = json!("shared"),
        |v| v["run"]["outputs"][0]["kind"] = json!("socket"),
        |v| {
            v["run"]["inputs"][0] =
                json!({"type": "tree", "digest": STAGE, "dest": "src", "unavailable": "retry"})
        },
    ];
    for edit in edits {
        let mut one = start.clone();
        edit(&mut one);
        let reply: HeartbeatReply =
            serde_json::from_value(json!({"commands": [one, stop.clone()]})).unwrap();
        assert_eq!(
            reply.commands,
            vec![
                Command::Unknown,
                Command::JobStop {
                    job_id: "r".into(),
                    reason: None
                }
            ]
        );
    }
    let mut known = start.clone();
    known["run"]["inputs"][0] =
        json!({"type": "tree", "digest": STAGE, "dest": "src", "unavailable": "job_stages"});
    let reply: HeartbeatReply = serde_json::from_value(json!({"commands": [known]})).unwrap();
    let [Command::JobStart(read)] = reply.commands.as_slice() else {
        panic!("a known value must decode: {:?}", reply.commands);
    };
    let inputs = &read.run.as_ref().unwrap().inputs;
    assert!(matches!(
        &inputs[0],
        InputRef::Tree {
            unavailable: TreeUnavailable::JobStages,
            ..
        }
    ));
}

/// Exactly one of the image and the native body: neither is an empty image, both is an
/// inconsistent one, both under `invalid-image`. It catches a start that names nothing to
/// run, and one that an agent from before the field would run as a container.
#[test]
fn exactly_one_of_image_and_native() {
    let neither = clash(|j| j.native = None);
    expect(neither, "image", Rule::Empty, refusal::INVALID_IMAGE);
    let both = clash(|j| j.image = job().image);
    expect(both, "image", Rule::Inconsistent, refusal::INVALID_IMAGE);
    assert_eq!(job().validate(), Ok(()));
    assert_eq!(spec().require_pinned(), Ok(()));
}

/// A native job leaves the container-only fields unused and is contained. It catches a
/// native start asking for a GPU, a container mount, host isolation or container arguments,
/// none of which has a meaning for it.
#[test]
fn a_native_job_leaves_container_fields_unused() {
    let host = clash(|j| j.isolation = Isolation::Host);
    expect(host, "isolation", Rule::Inconsistent, refusal::INVALID_JOB);
    let args = clash(|j| j.args = vec!["x".into()]);
    expect(args, "args", Rule::Inconsistent, refusal::INVALID_JOB);
    let gpu = clash(|j| j.gpu_indices = vec![0]);
    expect(gpu, "gpu_indices", Rule::Inconsistent, refusal::INVALID_JOB);
    let mounts = clash(|j| j.mounts = job().mounts);
    expect(mounts, "mounts", Rule::Inconsistent, refusal::INVALID_JOB);
}

/// Limits and the rest of the job are checked for a native start as for a container one.
/// It catches a native branch that returns before the limit checks.
#[test]
fn a_native_job_keeps_the_job_checks() {
    let wall = clash(|j| j.limits.wall_ms = 0);
    assert_eq!(wall.code(), refusal::WALL_TIME_NOT_POSITIVE);
    let id = clash(|j| j.run_id = "bad id".into());
    expect(id, "run_id", Rule::BadChars, refusal::INVALID_JOB);
}

/// The program must be an absolute path with clean parts and a bounded length, under
/// `invalid-program`. It catches a relative name the agent would resolve through `PATH`,
/// a `..` that leaves a tool root, and control characters in a path.
#[test]
fn program_rules() {
    let bad = |program: String| check(|n| n.program = program);
    let field = "native.program";
    let code = refusal::INVALID_PROGRAM;
    expect(bad(String::new()), field, Rule::Empty, code);
    expect(bad(long(MAX_PROGRAM_LEN + 1)), field, Rule::TooLong, code);
    expect(bad("/usr/bi\0n".into()), field, Rule::BadChars, code);
    expect(bad("/usr/bi\nn".into()), field, Rule::BadChars, code);
    expect(bad("clang".into()), field, Rule::Escapes, code);
    expect(bad("usr/bin/clang".into()), field, Rule::Escapes, code);
    expect(bad("/usr/../bin/clang".into()), field, Rule::Escapes, code);
    expect(bad("/usr//bin".into()), field, Rule::Empty, code);
    expect(bad("/usr/bin/".into()), field, Rule::Empty, code);
    expect(bad("/".into()), field, Rule::Empty, code);
    expect(bad("/usr/./bin".into()), field, Rule::Empty, code);
    let mut at_cap = spec();
    at_cap.native.as_mut().unwrap().program = format!("/{}", "a".repeat(MAX_PROGRAM_LEN - 1));
    assert_eq!(at_cap.validate(), Ok(()));
}

/// Arguments are bounded as a container job's are: count, each length, total, no NUL. The
/// caps pass. It catches an unbounded argument list on the native path.
#[test]
fn native_args_are_bounded() {
    let field = "native.args";
    let code = refusal::INVALID_JOB;
    let many = check(|n| n.args = vec!["a".into(); MAX_ARGS + 1]);
    expect(many, field, Rule::TooMany, code);
    let big = check(|n| n.args = vec![long(MAX_ARG_LEN + 1)]);
    expect(big, field, Rule::TooLong, code);
    let nul = check(|n| n.args = vec!["a\0".into()]);
    expect(nul, field, Rule::BadChars, code);
    let total = check(|n| n.args = vec![long(MAX_ARG_LEN); MAX_ARGS_TOTAL_BYTES / MAX_ARG_LEN + 1]);
    expect(total, field, Rule::TooLong, code);
    let mut ok = spec();
    ok.native.as_mut().unwrap().args = vec![long(MAX_ARG_LEN); MAX_ARGS_TOTAL_BYTES / MAX_ARG_LEN];
    assert_eq!(ok.validate(), Ok(()));
}

/// Environment names and values are bounded and clean, and the names the loader, the
/// sandbox and the agent read are refused, under `invalid-env`. It catches `DYLD_INSERT_LIBRARIES`
/// and its relatives reaching a child, and a name that would add a second variable.
#[test]
fn env_rules() {
    let field = "native.env";
    let code = refusal::INVALID_ENV;
    let one = |key: &str, value: &str| {
        let (key, value) = (key.to_owned(), value.to_owned());
        check(move |n| n.env = BTreeMap::from([(key, value)]))
    };
    let many = check(|n| {
        n.env = (0..=MAX_ENV)
            .map(|i| (format!("K{i}"), String::new()))
            .collect();
    });
    expect(many, field, Rule::TooMany, code);
    expect(one("", "v"), field, Rule::Empty, code);
    expect(
        one(&long(MAX_ENV_KEY_LEN + 1), "v"),
        field,
        Rule::TooLong,
        code,
    );
    for key in ["1A", "A-B", "A=B", "A B", "A\0", "é"] {
        expect(one(key, "v"), field, Rule::BadChars, code);
    }
    for key in [
        "DYLD_INSERT_LIBRARIES",
        "DYLD_",
        "LD_PRELOAD",
        "SANDBOX_X",
        "JS_AGENT_RUN",
        "__XPC_DYLD_LIBRARY_PATH",
        "MALLOC_CONF",
        "MALLOCX",
        "MallocStackLogging",
        "MallocLogFile",
        "OBJC_PRINT_IMAGES",
    ] {
        expect(one(key, "v"), field, Rule::Reserved, code);
    }
    expect(
        one("A", &long(MAX_ENV_VALUE_LEN + 1)),
        field,
        Rule::TooLong,
        code,
    );
    expect(one("A", "x\0y"), field, Rule::BadChars, code);
    let total = check(|n| {
        let each = MAX_ENV_VALUE_LEN;
        n.env = (0..MAX_ENV_TOTAL_BYTES / each + 1)
            .map(|i| (format!("K{i}"), long(each)))
            .collect();
    });
    expect(total, field, Rule::TooLong, code);
    let mut ok = spec();
    let env = &mut ok.native.as_mut().unwrap().env;
    env.clear();
    env.extend([
        ("_A9".to_owned(), "line one\nline two \u{202e}".to_owned()),
        ("LDX".to_owned(), String::new()),
        ("__X".to_owned(), String::new()),
        ("MALLO".to_owned(), String::new()),
        ("OBJC".to_owned(), String::new()),
        ("dyld_lower".to_owned(), long(MAX_ENV_VALUE_LEN)),
    ]);
    assert_eq!(ok.validate(), Ok(()));
}

/// The wire check reads the one list in `js-types`: a job cannot set `MallocStackLogging`,
/// `OBJC_DEBUG`, `__XPC_X` or `JS_FOO`, nor a name the agent owns (`HOME`, `TMPDIR`), and
/// every entry of that list is refused here. It catches a copy of the list drifting from
/// the shared one.
#[test]
fn env_names_are_refused_by_the_shared_reserved_list() {
    let field = "native.env";
    let code = refusal::INVALID_ENV;
    let one = |key: &str| check(|n| n.env = BTreeMap::from([(key.to_owned(), "v".to_owned())]));
    for key in [
        "MallocStackLogging",
        "OBJC_DEBUG",
        "__XPC_X",
        "JS_FOO",
        "HOME",
        "TMPDIR",
    ] {
        expect(one(key), field, Rule::Reserved, code);
    }
    for prefix in js_types::env::RESERVED_ENV_PREFIXES {
        expect(one(&format!("{prefix}X")), field, Rule::Reserved, code);
    }
    for name in js_types::env::OWNED_ENV_NAMES {
        expect(one(name), field, Rule::Reserved, code);
    }
    for name in js_types::env::SHELL_ENV_NAMES {
        expect(one(name), field, Rule::Reserved, code);
    }
    expect(one("BASH_FUNC_ulimit"), field, Rule::Reserved, code);
    assert_eq!(MAX_ENV_KEY_LEN, js_types::env::MAX_ENV_NAME_LEN);
}

/// The working directory, an input `dest`, an output path and an input's mount path are
/// relative paths below the exec root as a mount's `rel` is; only the working directory
/// may be empty. It catches `..` and absolute paths on any of them.
#[test]
fn paths_are_relative_and_clean() {
    let code = refusal::INVALID_JOB;
    let cwd = |value: &str| check(|n| n.cwd = value.into());
    expect(
        cwd(&long(MAX_REL_LEN + 1)),
        "native.cwd",
        Rule::TooLong,
        code,
    );
    for bad in ["a:b", "a,b", "a\\b", "a\0b", "a\u{202e}"] {
        expect(cwd(bad), "native.cwd", Rule::BadChars, code);
    }
    for bad in ["/abs", "..", "a/../b", "a/.."] {
        expect(cwd(bad), "native.cwd", Rule::Escapes, code);
    }
    for bad in ["a//b", "a/", ".", "a/./b"] {
        expect(cwd(bad), "native.cwd", Rule::Empty, code);
    }
    for good in ["", "a", "a/b.c/d"] {
        assert_eq!(path(good).validate(), Ok(()), "{good}");
    }
    let dest = |value: &str| {
        let value = value.to_owned();
        check(move |n| {
            n.inputs = vec![InputRef::Stage {
                stage_id: STAGE.into(),
                dest: value,
                placement: Placement::ReadOnly,
            }]
        })
    };
    expect(dest(""), "native.inputs", Rule::Empty, code);
    expect(dest("../x"), "native.inputs", Rule::Escapes, code);
    let output = |value: &str| {
        let value = value.to_owned();
        check(move |n| {
            n.outputs = vec![OutputSpec {
                path: value,
                kind: OutputKind::File,
            }]
        })
    };
    expect(output(""), "native.outputs", Rule::Empty, code);
    expect(output("/etc"), "native.outputs", Rule::Escapes, code);
}

/// A stage id is `sha256:` and 64 lower case hex digits, and a mount input follows the
/// mount rules (`invalid-mount`). It catches a tree named by a short, upper-case or
/// other-algorithm digest, and a mount input that climbs out of its root.
#[test]
fn input_sources_are_checked() {
    let stage = |id: &str| {
        let id = id.to_owned();
        check(move |n| {
            n.inputs = vec![InputRef::Stage {
                stage_id: id,
                dest: "d".into(),
                placement: Placement::ReadOnly,
            }]
        })
    };
    let upper = STAGE.to_uppercase().replace("SHA256", "sha256");
    let short = &STAGE[..STAGE.len() - 1];
    let long_id = format!("{STAGE}0");
    let sha512 = STAGE.replace("sha256", "sha512");
    let bare = &STAGE["sha256:".len()..];
    for bad in [
        upper.as_str(),
        short,
        long_id.as_str(),
        sha512.as_str(),
        bare,
        "",
    ] {
        expect(
            stage(bad),
            "native.inputs",
            Rule::BadChars,
            refusal::INVALID_JOB,
        );
    }
    let mount = |root: &str, rel: &str| {
        let (root, rel) = (root.to_owned(), rel.to_owned());
        check(move |n| {
            n.inputs = vec![InputRef::Mount {
                root_name: root,
                rel,
                dest: "d".into(),
            }]
        })
    };
    expect(
        mount("cache", "../x"),
        "mounts.rel",
        Rule::Escapes,
        refusal::INVALID_MOUNT,
    );
    expect(
        mount("", "x"),
        "mounts.root_name",
        Rule::Empty,
        refusal::INVALID_MOUNT,
    );
}

/// Two inputs may not share a `dest` or nest one inside the other, and two outputs may not
/// name one path. A sibling that only shares a name prefix is fine. It catches a second
/// input cloned over the first.
#[test]
fn inputs_do_not_overlap() {
    let at = |dests: &[&str]| {
        let inputs = dests
            .iter()
            .map(|d| InputRef::Stage {
                stage_id: STAGE.into(),
                dest: (*d).into(),
                placement: Placement::ReadOnly,
            })
            .collect::<Vec<_>>();
        let mut job = spec();
        job.native.as_mut().unwrap().inputs = inputs;
        job.validate()
    };
    let field = "native.inputs";
    let code = refusal::INVALID_JOB;
    expect(at(&["a", "a"]).unwrap_err(), field, Rule::Duplicate, code);
    expect(
        at(&["a", "a/b"]).unwrap_err(),
        field,
        Rule::Inconsistent,
        code,
    );
    expect(
        at(&["a/b", "a"]).unwrap_err(),
        field,
        Rule::Inconsistent,
        code,
    );
    assert_eq!(at(&["a", "ab", "a.b", "b/a"]), Ok(()));
    let out = check(|n| {
        n.outputs.push(OutputSpec {
            path: "out/a.o".into(),
            kind: OutputKind::Dir,
        })
    });
    expect(out, "native.outputs", Rule::Duplicate, code);
}

/// The input and output counts are capped; the caps pass. It catches an unbounded list on
/// either.
#[test]
fn inputs_and_outputs_are_counted() {
    let code = refusal::INVALID_JOB;
    let inputs = |n: usize| -> Vec<InputRef> {
        (0..n)
            .map(|i| InputRef::Stage {
                stage_id: STAGE.into(),
                dest: format!("d{i}"),
                placement: Placement::ReadOnly,
            })
            .collect()
    };
    let outputs = |n: usize| -> Vec<OutputSpec> {
        (0..n)
            .map(|i| OutputSpec {
                path: format!("o{i}"),
                kind: OutputKind::File,
            })
            .collect()
    };
    let over_in = check(|n| n.inputs = inputs(MAX_INPUTS + 1));
    expect(over_in, "native.inputs", Rule::TooMany, code);
    let over_out = check(|n| n.outputs = outputs(MAX_OUTPUTS + 1));
    expect(over_out, "native.outputs", Rule::TooMany, code);
    let mut ok = spec();
    let native = ok.native.as_mut().unwrap();
    native.inputs = inputs(MAX_INPUTS);
    native.outputs = outputs(MAX_OUTPUTS);
    assert_eq!(ok.validate(), Ok(()));
}

/// Paths that APFS treats as one name are one name here: they differ by case, or by Unicode
/// normalisation. Input dests and output paths take ASCII only, so a composed and a
/// decomposed `\u{e9}` are refused outright, and the case fold of the rest is exact. It
/// catches `A` and `a` passing as two inputs that clone over one another on a Mac.
#[test]
fn paths_that_collide_on_a_case_insensitive_volume_are_refused() {
    let code = refusal::INVALID_JOB;
    let stage = |dest: &str| InputRef::Stage {
        stage_id: STAGE.into(),
        dest: dest.into(),
        placement: Placement::ReadOnly,
    };
    let inputs = |dests: &[&str]| {
        let dests: Vec<InputRef> = dests.iter().map(|d| stage(d)).collect();
        check(move |n| n.inputs = dests)
    };
    expect(inputs(&["A", "a"]), "native.inputs", Rule::Duplicate, code);
    expect(
        inputs(&["Src", "sRC/x"]),
        "native.inputs",
        Rule::Inconsistent,
        code,
    );
    let outputs = |paths: &[&str]| {
        let paths: Vec<OutputSpec> = paths
            .iter()
            .map(|p| OutputSpec {
                path: (*p).into(),
                kind: OutputKind::File,
            })
            .collect();
        check(move |n| {
            n.inputs.clear();
            n.outputs = paths;
        })
    };
    expect(
        outputs(&["A", "a"]),
        "native.outputs",
        Rule::Duplicate,
        code,
    );
    expect(
        outputs(&["A", "a/b"]),
        "native.outputs",
        Rule::Inconsistent,
        code,
    );
    let composed = "caf\u{e9}";
    let decomposed = "cafe\u{301}";
    for dest in [composed, decomposed] {
        expect(inputs(&[dest]), "native.inputs", Rule::BadChars, code);
        expect(outputs(&[dest]), "native.outputs", Rule::BadChars, code);
        expect(
            check(|n| n.cwd = dest.into()),
            "native.cwd",
            Rule::BadChars,
            code,
        );
    }
}

/// An output may not nest in, contain or equal another output or an input `dest`. It
/// catches `out` collected beside `out/a.o`, and a job writing into a read-only staged
/// input.
#[test]
fn outputs_do_not_overlap_each_other_or_the_inputs() {
    let code = refusal::INVALID_JOB;
    let field = "native.outputs";
    let output = |path: &str, kind| OutputSpec {
        path: path.into(),
        kind,
    };
    let with = |paths: Vec<OutputSpec>| check(move |n| n.outputs = paths);
    let nested = with(vec![
        output("out", OutputKind::Dir),
        output("out/a.o", OutputKind::File),
    ]);
    expect(nested, field, Rule::Inconsistent, code);
    let reversed = with(vec![
        output("out/a.o", OutputKind::File),
        output("out", OutputKind::Dir),
    ]);
    expect(reversed, field, Rule::Inconsistent, code);
    let same_as_input = with(vec![output("src", OutputKind::Dir)]);
    expect(same_as_input, field, Rule::Duplicate, code);
    let inside_input = with(vec![output("src/gen.o", OutputKind::File)]);
    expect(inside_input, field, Rule::Inconsistent, code);
    let over_input = check(|n| {
        n.inputs = vec![InputRef::Stage {
            stage_id: STAGE.into(),
            dest: "a/b".into(),
            placement: Placement::ReadOnly,
        }];
        n.outputs = vec![output("a", OutputKind::Dir)];
    });
    expect(over_input, field, Rule::Inconsistent, code);
    let mut siblings = spec();
    siblings.native.as_mut().unwrap().outputs = vec![
        output("out", OutputKind::Dir),
        output("outer", OutputKind::File),
        output("srcs", OutputKind::File),
    ];
    assert_eq!(siblings.validate(), Ok(()));
}

/// A job start whose `image` key is missing decodes (the field defaults to empty) and is
/// refused as `invalid-job` naming `image` instead of reading as an unknown command. It
/// catches a start that vanishes without a report.
#[test]
fn a_start_with_no_image_key_is_refused_not_skipped() {
    let body = json!({
        "type": "job_start", "job_id": "r", "allocation_id": "1-1",
        "booked": {"cpu_millis": 1, "memory_bytes": 1}, "wall_ms": 1
    });
    let reply: HeartbeatReply = serde_json::from_value(json!({"commands": [body]})).unwrap();
    let [Command::JobStart(spec)] = reply.commands.as_slice() else {
        panic!("not a job start: {:?}", reply.commands);
    };
    expect(
        spec.validate().unwrap_err(),
        "image",
        Rule::Empty,
        refusal::INVALID_JOB,
    );
}

/// A tree input at `dest`, named by `digest`.
fn tree(digest: &str, dest: &str, placement: Placement) -> InputRef {
    InputRef::Tree {
        digest: digest.into(),
        dest: dest.into(),
        placement,
        unavailable: TreeUnavailable::Fail,
    }
}

/// A `run` body whose inputs are `inputs`.
fn run_with(inputs: Vec<InputRef>) -> RunSpec {
    RunSpec {
        program: "/usr/bin/cc".into(),
        args: Vec::new(),
        env: BTreeMap::new(),
        cwd: String::new(),
        inputs,
        outputs: Vec::new(),
        network: NetworkLevel::Off,
        local_mounts: false,
    }
}

/// A tree's digest is `sha256:` and exactly 64 lower case hex digits, in a `run` body as in a
/// native one, each refused `invalid-job` on the body's `inputs` as a bad stage id is. It
/// catches a digest one digit short or long, in upper case, without its algorithm, or of
/// another algorithm, any of which would name no tree.
#[test]
fn a_tree_digest_is_sha256_and_64_lower_case_hex_digits() {
    let short = &STAGE[..STAGE.len() - 1];
    let long_id = format!("{STAGE}0");
    let upper = format!("sha256:{}", STAGE["sha256:".len()..].to_uppercase());
    let one_upper = format!("{}A", &STAGE[..STAGE.len() - 1]);
    let bare = &STAGE["sha256:".len()..];
    let sha512 = STAGE.replace("sha256", "sha512");
    let code = refusal::INVALID_JOB;
    for bad in [
        short,
        long_id.as_str(),
        upper.as_str(),
        one_upper.as_str(),
        bare,
        sha512.as_str(),
        "",
    ] {
        let run = run_with(vec![tree(bad, "src", Placement::ReadOnly)]);
        expect(
            run.validate().unwrap_err(),
            "run.inputs",
            Rule::BadChars,
            code,
        );
        let native = check(|n| n.inputs = vec![tree(bad, "src", Placement::ReadOnly)]);
        expect(native, "native.inputs", Rule::BadChars, code);
    }
    assert_eq!(short.len() + 1, STAGE.len());
    let good = run_with(vec![tree(STAGE, "src", Placement::ReadOnly)]);
    assert_eq!(good.validate(), Ok(()));
}

/// Only a writable tree may be the exec root (an empty `dest`), and only one input may:
/// a read-only tree, a stage or a mount there is refused as empty, and a second exec root
/// as a duplicate. A read-only tree beside a writable exec root, and an output beside it,
/// pass; a non-empty `dest` follows the rules of every input's. It catches a read-only exec
/// root, which the container has nowhere to write beside, and two trees laid over one root.
#[test]
fn only_one_writable_tree_is_the_exec_root() {
    let code = refusal::INVALID_JOB;
    let field = "run.inputs";
    let refused = |inputs: Vec<InputRef>| run_with(inputs).validate().unwrap_err();
    let root = || tree(STAGE, "", Placement::Writable);
    assert_eq!(run_with(vec![root()]).validate(), Ok(()));
    let read_only = refused(vec![tree(STAGE, "", Placement::ReadOnly)]);
    expect(read_only, field, Rule::Empty, code);
    let stage = InputRef::Stage {
        stage_id: STAGE.into(),
        dest: String::new(),
        placement: Placement::Writable,
    };
    expect(refused(vec![stage]), field, Rule::Empty, code);
    let mount = InputRef::Mount {
        root_name: "cache".into(),
        rel: "sdk".into(),
        dest: String::new(),
    };
    expect(refused(vec![mount]), field, Rule::Empty, code);
    expect(refused(vec![root(), root()]), field, Rule::Duplicate, code);
    let beside = vec![tree(STAGE, "a", Placement::ReadOnly), root()];
    assert_eq!(run_with(beside.clone()).validate(), Ok(()));
    let mut with_output = run_with(beside);
    with_output.outputs = vec![OutputSpec {
        path: "out".into(),
        kind: OutputKind::File,
    }];
    assert_eq!(with_output.validate(), Ok(()));
    let native = check(|n| n.inputs = vec![tree(STAGE, "", Placement::ReadOnly)]);
    expect(native, "native.inputs", Rule::Empty, code);
    for (bad, rule) in [
        ("../x", Rule::Escapes),
        ("a,b", Rule::BadChars),
        (".", Rule::Empty),
    ] {
        let writable = refused(vec![tree(STAGE, bad, Placement::Writable)]);
        expect(writable, field, rule, code);
    }
}

/// Two trees may not share a `dest` or lie one below the other, compared without regard to
/// case, as for every input; siblings that share a name prefix pass. It catches a second tree
/// laid over the first.
#[test]
fn trees_do_not_overlap() {
    let code = refusal::INVALID_JOB;
    let at = |dests: &[&str]| {
        let inputs = dests
            .iter()
            .map(|dest| tree(STAGE, dest, Placement::ReadOnly))
            .collect();
        run_with(inputs).validate()
    };
    expect(
        at(&["a/b", "a"]).unwrap_err(),
        "run.inputs",
        Rule::Inconsistent,
        code,
    );
    expect(
        at(&["a", "A/b"]).unwrap_err(),
        "run.inputs",
        Rule::Inconsistent,
        code,
    );
    expect(
        at(&["a", "A"]).unwrap_err(),
        "run.inputs",
        Rule::Duplicate,
        code,
    );
    assert_eq!(at(&["a", "ab", "b/a"]), Ok(()));
}

/// A body holds at most `MAX_INPUTS` inputs, trees counted with the others: 256 pass and 257
/// are refused. It catches tree inputs left out of the bound.
#[test]
fn tree_inputs_are_counted() {
    let trees = |n: usize| -> Vec<InputRef> {
        (0..n)
            .map(|i| tree(STAGE, &format!("d{i}"), Placement::ReadOnly))
            .collect()
    };
    assert_eq!(MAX_INPUTS, 256);
    assert_eq!(run_with(trees(MAX_INPUTS)).validate(), Ok(()));
    let over = run_with(trees(MAX_INPUTS + 1)).validate().unwrap_err();
    expect(over, "run.inputs", Rule::TooMany, refusal::INVALID_JOB);
}
