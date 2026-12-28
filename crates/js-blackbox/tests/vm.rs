//! What the VM suite judges by and builds from (`js_blackbox::vm`), on its own: the image layer
//! and configuration, the job bodies, the reader of a job's state, the judge of a result on
//! answers written out here. Nothing here starts a program, opens a socket or boots a VM.

use std::collections::BTreeMap;
use std::io::Read as _;

use base64::Engine as _;
use js_blackbox::vm::{
    CANCEL_WITHIN, Expected, IMAGE_DIRECTORIES, JOB_WITHIN, LIVE_WITHIN, ProviderMount,
    SHELL_FILES, SHELL_LINKS, VM_AGENT_JOB_FLAGS, VM_POOL, ended, held, image_config, job_body,
    judge, layer, shell_layer, state,
};
use js_blackbox::{FARM_POOL, render};
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

/// The values of a render, from pairs.
fn values<'a>(pairs: &[(&'a str, &str)]) -> BTreeMap<&'a str, String> {
    pairs.iter().map(|(k, v)| (*k, (*v).to_owned())).collect()
}

/// `bytes` in proto3 JSON's base64.
fn b64(bytes: &str) -> String {
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

/// `gzip` uncompressed.
fn gunzip(gzip: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    flate2::read::GzDecoder::new(gzip)
        .read_to_end(&mut out)
        .expect("gzip");
    out
}

/// An entry of a tar as read back: its path, kind, mode, link target and bytes.
type Read = (String, tar::EntryType, u32, Option<String>, Vec<u8>);

/// Each entry of the tar `tar`: its path, kind, mode, link target and bytes.
fn entries(tar: &[u8]) -> Vec<Read> {
    let mut archive = tar::Archive::new(tar);
    archive
        .entries()
        .expect("entries")
        .map(|e| {
            let mut e = e.expect("entry");
            let path = e.path().expect("path").display().to_string();
            let kind = e.header().entry_type();
            let mode = e.header().mode().expect("mode");
            let link = e
                .link_name()
                .expect("link")
                .map(|l| l.display().to_string());
            let mut bytes = Vec::new();
            e.read_to_end(&mut bytes).expect("bytes");
            (path, kind, mode, link, bytes)
        })
        .collect()
}

/// Asserts the three limits the header's table names, so a change to one is a change to the pass
/// conditions a reader of a failure reads.
#[test]
fn the_limits_are_those_of_the_pass_conditions() {
    assert_eq!(LIVE_WITHIN.as_secs(), 120);
    assert_eq!(JOB_WITHIN.as_secs(), 180);
    assert_eq!(CANCEL_WITHIN.as_secs(), 150);
}

/// Asserts that the suite's pool renders as the farm's Linux pool does, by the same placeholder,
/// line for line but the egress, which the suite's agent does not report: it keeps the layered
/// root and tierstore's provider, which admission reads from the pool and a job with a provider
/// mount asks for. A pool without them refuses that job `no-capable-host` at its submit.
#[test]
fn the_pool_is_the_farms_without_its_egress() {
    let pool = render(VM_POOL, &values(&[("pool", "blackbox")])).expect("the pool renders");
    let farm =
        render(FARM_POOL, &values(&[("pool", "blackbox")])).expect("the farm's pool renders");
    let lines = |text: &str| -> Vec<String> {
        text.lines()
            .filter(|l| !l.is_empty() && !l.starts_with('#'))
            .map(str::to_owned)
            .collect()
    };
    let farm: Vec<String> = lines(&farm)
        .into_iter()
        .filter(|l| !l.contains("egress"))
        .collect();
    assert_eq!(lines(&pool), farm);
    for line in [
        "name = \"blackbox\"",
        "os = \"linux\"",
        "arch = \"x86_64\"",
        "layered-rootfs = \"true\"",
        "\"mount-provider.tierstore\" = \"true\"",
    ] {
        assert!(lines(&pool).iter().any(|l| l == line), "{line} in {pool}");
    }
}

/// Asserts that the job runtime flags render with the registry, the provider's root and its
/// socket, and name each once; and that a missing value is refused, not rendered empty.
#[test]
fn the_job_flags_render_with_the_stand_ins() {
    let flags = render(
        VM_AGENT_JOB_FLAGS,
        &values(&[
            ("registry", "127.0.0.1:5000/blackbox/"),
            ("trees", "/trees"),
            ("provider_socket", "/run/js-blackbox-provider/mp.sock"),
        ]),
    )
    .expect("the flags render");
    let set: Vec<&str> = flags
        .lines()
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .collect();
    assert_eq!(
        set,
        [
            "--image-allow-loopback=127.0.0.1:5000/blackbox/",
            "--mount-root-ro=trees=/trees",
            "--mount-provider=tierstore=/run/js-blackbox-provider/mp.sock",
            "--cpu-series",
            "--host-second-samples",
            "--memory-series",
        ]
    );
    assert_eq!(
        render(
            VM_AGENT_JOB_FLAGS,
            &values(&[("registry", "r"), ("trees", "/t")])
        ),
        Err("the placeholder {provider_socket} has no value".to_owned())
    );
}

/// Asserts that the layer holds the shell's files as given, mode 0755, the links of the merged
/// `/usr` and `sh`, and every directory before what lies in it; that its diff id is the SHA-256
/// of the uncompressed tar; and that a wrong number of files is refused by a line naming them.
#[test]
fn the_shell_layer_holds_the_files_the_links_and_the_directories() {
    let files: Vec<Vec<u8>> = SHELL_FILES.iter().map(|f| f.as_bytes().to_vec()).collect();
    let layer = shell_layer(&files).expect("the layer");
    let tar = gunzip(&layer.gzip);
    assert_eq!(
        layer.diff_id,
        format!("sha256:{}", hex::encode(Sha256::digest(&tar)))
    );
    let seen = entries(&tar);
    let paths: Vec<&str> = seen.iter().map(|(p, ..)| p.as_str()).collect();
    for dir in IMAGE_DIRECTORIES.iter().chain(&[
        "usr",
        "usr/bin",
        "usr/lib",
        "usr/lib/x86_64-linux-gnu",
        "usr/lib64",
    ]) {
        let at = paths.iter().position(|p| p.trim_end_matches('/') == *dir);
        assert!(at.is_some(), "{dir} in {paths:?}");
        assert_eq!(seen[at.unwrap_or_default()].1, tar::EntryType::Directory);
    }
    for file in SHELL_FILES {
        let at = paths.iter().position(|p| *p == file).expect(file);
        let (_, kind, mode, _, bytes) = &seen[at];
        assert_eq!(*kind, tar::EntryType::Regular);
        assert_eq!(*mode, 0o755);
        assert_eq!(bytes.as_slice(), file.as_bytes());
        let parent = std::path::Path::new(file)
            .parent()
            .expect("a parent")
            .display()
            .to_string();
        let dir = paths
            .iter()
            .position(|p| p.trim_end_matches('/') == parent)
            .expect("the parent");
        assert!(dir < at, "{parent} after {file}");
    }
    for (path, target) in SHELL_LINKS {
        let at = paths.iter().position(|p| *p == path).expect(path);
        assert_eq!(seen[at].1, tar::EntryType::Symlink);
        assert_eq!(seen[at].3.as_deref(), Some(target));
    }
    assert_eq!(
        shell_layer(&files[..2]),
        Err("the image needs 3 files (usr/bin/dash, usr/lib/x86_64-linux-gnu/libc.so.6, usr/lib64/ld-linux-x86-64.so.2), not 2".to_owned())
    );
    let mut four = files.clone();
    four.push(Vec::new());
    assert!(shell_layer(&four).is_err());
}

/// Asserts that every entry of a layer, a directory, a file and a link, names its owner, group and
/// time as the number 0: an agent refuses to unpack an entry whose owner is left empty.
#[test]
fn every_entry_of_a_layer_names_root_as_its_owner() {
    let made = layer(
        &["d".to_owned()],
        &[("d/f", b"x".as_slice())],
        &[("l", "d/f")],
    );
    let tar = gunzip(&made.expect("a layer").gzip);
    let mut archive = tar::Archive::new(tar.as_slice());
    let mut kinds = Vec::new();
    for entry in archive.entries().expect("the entries") {
        let entry = entry.expect("an entry");
        let header = entry.header();
        assert_eq!(header.uid().expect("a numeric owner"), 0);
        assert_eq!(header.gid().expect("a numeric group"), 0);
        assert_eq!(header.mtime().expect("a numeric time"), 0);
        kinds.push(header.entry_type());
    }
    assert_eq!(
        kinds,
        [
            tar::EntryType::Directory,
            tar::EntryType::Regular,
            tar::EntryType::Symlink
        ]
    );
}

/// Asserts that a layer holds each directory once, sorted, before its files and links, as given;
/// that a link's target may climb (`..`); and that a path with `..` in it is refused, whether it is
/// a directory's, a file's or a link's, by a line saying the layer could not be written and why.
#[test]
fn a_layer_holds_each_directory_once_and_refuses_a_path_it_cannot_write() {
    let dirs = ["b".to_owned(), "a".to_owned(), "b".to_owned()];
    let made = layer(&dirs, &[("b/f", b"x".as_slice())], &[("a/l", "../b/f")]).expect("a layer");
    let read: Vec<(String, tar::EntryType)> = entries(&gunzip(&made.gzip))
        .into_iter()
        .map(|(path, kind, ..)| (path, kind))
        .collect();
    assert_eq!(
        read,
        [
            ("a/".to_owned(), tar::EntryType::Directory),
            ("b/".to_owned(), tar::EntryType::Directory),
            ("b/f".to_owned(), tar::EntryType::Regular),
            ("a/l".to_owned(), tar::EntryType::Symlink),
        ]
    );
    for refused in [
        layer(&["../up".to_owned()], &[], &[]),
        layer(&[], &[("../escape", b"x".as_slice())], &[]),
        layer(&[], &[], &[("../link", "target")]),
    ] {
        let why = refused.expect_err("a path with `..` is refused");
        assert!(
            why.starts_with("write the image's layer: paths in archives must not have `..`"),
            "{why}"
        );
    }
}

/// Asserts that the image's configuration is linux/amd64 with the one diff id and nothing a job
/// would inherit.
#[test]
fn the_image_config_names_the_layer_and_nothing_else() {
    let config: Value = serde_json::from_str(&image_config("sha256:ab")).expect("JSON");
    assert_eq!(
        config,
        json!({
            "architecture": "amd64",
            "os": "linux",
            "config": {},
            "rootfs": {"type": "layers", "diff_ids": ["sha256:ab"]},
        })
    );
}

/// Asserts the job body with and without a provider's tree.
#[test]
fn a_job_body_runs_the_script_in_the_image_on_a_crun_host() {
    let plain = job_body(
        "j-1",
        "127.0.0.1:1/blackbox/shell@sha256:00",
        "exit 3",
        None,
    );
    assert_eq!(
        plain,
        json!({"spec": {
            "jobId": "j-1",
            "image": "127.0.0.1:1/blackbox/shell@sha256:00",
            "command": "/bin/sh",
            "args": ["-c", "exit 3"],
            "needs": {"cpuMillis": "500", "memoryBytes": "268435456"},
            "wallLimitSeconds": "300",
            "constraints": {"exec": "EXEC_MODE_CONTAINER"},
        }})
    );
    let mount = ProviderMount {
        provider: "tierstore".to_owned(),
        reference: "tree-1".to_owned(),
        target: "/tree".to_owned(),
    };
    let mounted = job_body("j-2", "img", "cat /tree/ready", Some(&mount));
    assert_eq!(
        mounted["spec"]["mounts"],
        json!([{
            "provider": {"provider": "tierstore", "ref": "tree-1"},
            "target": "/tree",
            "mode": "MOUNT_MODE_READ_ONLY",
        }])
    );
    assert_eq!(mounted["spec"]["args"], json!(["-c", "cat /tree/ready"]));
}

/// Asserts that an answer's message is what its field holds, and that an answer without the field,
/// or with something that is no message there, is refused by a line that shows it.
#[test]
fn an_answers_message_is_what_its_field_holds() {
    let job = json!({"id": "j", "state": "JOB_STATE_RUNNING"});
    assert_eq!(held(&json!({"job": job}), "job"), Ok(job.clone()));
    assert_eq!(
        held(&json!({"id": "j"}), "job"),
        Err("an answer without a job: {\"id\":\"j\"}".to_owned())
    );
    assert_eq!(
        held(&json!({"result": 7}), "result"),
        Err("an answer without a result: {\"result\":7}".to_owned())
    );
}

/// Asserts the state read from a job, the default when proto3 JSON leaves it out, and the
/// refusal of an answer that is no job; and which states have ended.
#[test]
fn a_jobs_state_and_whether_it_ended() {
    assert_eq!(
        state(&json!({"id": "j", "state": "JOB_STATE_RUNNING"})),
        Ok("JOB_STATE_RUNNING".to_owned())
    );
    assert_eq!(
        state(&json!({"id": "j"})),
        Ok("JOB_STATE_UNSPECIFIED".to_owned())
    );
    assert_eq!(
        state(&json!({"code": 5, "message": "no such job"})),
        Err("not a job: {\"code\":5,\"message\":\"no such job\"}".to_owned())
    );
    assert_eq!(
        state(&json!({"id": 7})),
        Err("not a job: {\"id\":7}".to_owned())
    );
    for s in [
        "JOB_STATE_SUCCEEDED",
        "JOB_STATE_FAILED",
        "JOB_STATE_CANCELLED",
        "JOB_STATE_LOST",
        "JOB_STATE_FAILED_TO_START",
    ] {
        assert!(ended(s), "{s}");
    }
    for s in [
        "JOB_STATE_QUEUED",
        "JOB_STATE_RUNNING",
        "JOB_STATE_UNSPECIFIED",
        "",
    ] {
        assert!(!ended(s), "{s}");
    }
}

/// Asserts that the judge passes the result each scenario expects, and names each field that
/// differs, with what the result said, its standard error after.
#[test]
fn the_judge_passes_the_expected_end_and_names_every_difference() {
    let exit0 = Expected::Exit {
        code: 0,
        stdout: "hello\n".to_owned(),
    };
    let ok = json!({
        "state": "JOB_STATE_SUCCEEDED",
        "reason": "RESULT_REASON_EXIT",
        "exitCode": 0,
        "stdoutTail": b64("hello\n"),
    });
    assert_eq!(judge(&ok, &exit0), Ok(()));
    let exit3 = Expected::Exit {
        code: 3,
        stdout: String::new(),
    };
    let failed = json!({
        "state": "JOB_STATE_FAILED",
        "reason": "RESULT_REASON_EXIT",
        "exitCode": 3,
    });
    assert_eq!(judge(&failed, &exit3), Ok(()));
    let cancelled = json!({
        "state": "JOB_STATE_CANCELLED",
        "reason": "RESULT_REASON_CANCELLED",
        "exitCode": 143,
        "stdoutTail": b64("whatever it printed"),
    });
    assert_eq!(judge(&cancelled, &Expected::Cancelled), Ok(()));
    // Each field wrong at once, and the standard error after.
    let wrong = json!({
        "state": "JOB_STATE_FAILED",
        "reason": "RESULT_REASON_START_FAILED",
        "exitCode": 1,
        "stdoutTail": b64("hi\n"),
        "stderrTail": b64("crun: newuidmap not found\n"),
    });
    assert_eq!(
        judge(&wrong, &exit0),
        Err("state JOB_STATE_FAILED, not JOB_STATE_SUCCEEDED; reason RESULT_REASON_START_FAILED, not RESULT_REASON_EXIT; exit code 1, not 0; standard output \"hi\\n\", not \"hello\\n\"; standard error \"crun: newuidmap not found\\n\"".to_owned())
    );
    // Nothing at all: the defaults proto3 JSON stands for, and no exit code.
    assert_eq!(
        judge(&json!({}), &exit3),
        Err("state JOB_STATE_UNSPECIFIED, not JOB_STATE_FAILED; reason RESULT_REASON_UNSPECIFIED, not RESULT_REASON_EXIT; exit code none, not 3; standard error \"\"".to_owned())
    );
    // A job that ran to its end is no cancel.
    assert_eq!(
        judge(&ok, &Expected::Cancelled),
        Err("state JOB_STATE_SUCCEEDED, not JOB_STATE_CANCELLED; reason RESULT_REASON_EXIT, not RESULT_REASON_CANCELLED; standard error \"\"".to_owned())
    );
    // The right output alone wrong.
    let mut other_output = ok.clone();
    other_output["stdoutTail"] = json!(b64("hello"));
    assert_eq!(
        judge(&other_output, &exit0),
        Err("standard output \"hello\", not \"hello\\n\"; standard error \"\"".to_owned())
    );
    // The exit code alone wrong, and given as a string.
    let mut other_code = failed.clone();
    other_code["exitCode"] = json!("3");
    assert_eq!(
        judge(&other_code, &exit3),
        Err("exit code none, not 3; standard error \"\"".to_owned())
    );
}

/// Asserts that a tail that is not text or not base64 is named, whether the rest passes or not.
#[test]
fn the_judge_refuses_a_tail_it_cannot_read() {
    let exit0 = Expected::Exit {
        code: 0,
        stdout: String::new(),
    };
    let base = json!({
        "state": "JOB_STATE_SUCCEEDED",
        "reason": "RESULT_REASON_EXIT",
        "exitCode": 0,
    });
    let mut not_text = base.clone();
    not_text["stdoutTail"] = json!(5);
    assert_eq!(
        judge(&not_text, &exit0),
        Err("stdoutTail is not a string: 5".to_owned())
    );
    let mut not_b64 = base.clone();
    not_b64["stdoutTail"] = json!("%%");
    assert!(judge(&not_b64, &exit0).is_err_and(|e| e.starts_with("stdoutTail is not base64: ")),);
    // The standard error is read only for a failure.
    let mut bad_stderr = base.clone();
    bad_stderr["stderrTail"] = json!("%%");
    assert_eq!(judge(&bad_stderr, &exit0), Ok(()));
    bad_stderr["exitCode"] = json!(2);
    assert!(judge(&bad_stderr, &exit0).is_err_and(|e| e.starts_with("stderrTail is not base64: ")),);
}
