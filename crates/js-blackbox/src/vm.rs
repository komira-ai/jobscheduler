//! What the VM suite of the released agent in jobs mode judges by and builds from: the Buck2
//! target `//crates/js-blackbox:vm_jobs`, a buildrules `blackbox_test` that books a VM of the
//! farm's (`vm_image`), unpacks the released js-agent `.deb` onto the guest's root, and runs the
//! driver tests/bin/vm_jobs.rs there as the guest's root user. The driver starts the agent with
//! its packaged unit (`js-agent-crun.service`), as a farm host runs it, and gives it jobs through
//! this repository's job service; the agent runs each with crun. What the driver decides is here,
//! so that its own tests (tests/vm.rs) run everywhere:
//!
//! - the shapes it fills in: the pool of its agent ([`VM_POOL`]) and the job runtime part of its
//!   agent's flags file ([`VM_AGENT_JOB_FLAGS`]), after the farm's connection part
//!   ([`crate::AGENT_FLAGS`]);
//! - the image its jobs name ([`shell_layer`], over [`layer`], and [`image_config`]): the
//!   guest's own shell and the two libraries it loads, in one layer, served by the driver on the
//!   guest's loopback (the guest has no network);
//! - the jobs ([`job_body`]) and what each must end as ([`Expected`], [`judge`]).
//!
//! # The pass conditions
//!
//! | scenario | passes when |
//! |---|---|
//! | the agent's start | the agent its unit started is listed live with the package's version within [`LIVE_WITHIN`] of the start |
//! | a job's exit and output | a job that prints a line and exits 0 ends `JOB_STATE_SUCCEEDED`, exit code 0 and the line as its standard output, within [`JOB_WITHIN`] of its submit |
//! | a job's failure | a job that exits 3 ends `JOB_STATE_FAILED`, `RESULT_REASON_EXIT`, exit code 3, within [`JOB_WITHIN`] |
//! | a job's cancel | a job that runs until stopped is running within [`JOB_WITHIN`], and after its cancel ends `JOB_STATE_CANCELLED`, `RESULT_REASON_CANCELLED`, within [`CANCEL_WITHIN`] |
//! | a provider's tree | a job that reads a file of the tree the stand-in provider answers prints its line and exits 0, within [`JOB_WITHIN`] |

use std::io::Write as _;
use std::time::Duration;

use base64::Engine as _;
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

/// The pool of the suite's agent, its name the placeholder `{pool}`: the farm's Linux pool
/// without its egress, which the suite's agent does not report.
pub const VM_POOL: &str = include_str!("../vm/pool.toml");

/// The job runtime part of the suite's agent flags file, its placeholders `{registry}` (the
/// driver's registry, `127.0.0.1:<port>/<prefix>`), `{trees}` (the stand-in provider's root) and
/// `{provider_socket}`.
pub const VM_AGENT_JOB_FLAGS: &str = include_str!("../vm/js-agent-jobs.flags");

/// How long after its unit's start the agent must be listed live with the package's version.
pub const LIVE_WITHIN: Duration = Duration::from_secs(120);

/// How long after its submit a job must have ended (or, for the cancel, be running): the pull
/// from the guest's loopback, crun's start of the container and the command.
pub const JOB_WITHIN: Duration = Duration::from_secs(180);

/// How long after its cancel a running job must have ended cancelled: the agent's stop grace in
/// the suite's unit is 120 s, and a shell busy in a loop takes the SIGTERM at once.
pub const CANCEL_WITHIN: Duration = Duration::from_secs(150);

/// The files of the guest's shell, relative to the root, put into the image as they are: `dash`,
/// and the C library and the loader it is linked against (Ubuntu 24.04, amd64).
pub const SHELL_FILES: [&str; 3] = [
    "usr/bin/dash",
    "usr/lib/x86_64-linux-gnu/libc.so.6",
    "usr/lib64/ld-linux-x86-64.so.2",
];

/// The links of the image, `(path, target)`: Ubuntu's merged `/usr` (the loader's path in
/// `dash` is `/lib64/...`), and `sh`.
pub const SHELL_LINKS: [(&str, &str); 4] = [
    ("bin", "usr/bin"),
    ("lib", "usr/lib"),
    ("lib64", "usr/lib64"),
    ("usr/bin/sh", "dash"),
];

/// The directories of the image besides those [`SHELL_FILES`] lie in: where crun mounts the
/// kernel's file systems, and the command's working directory.
pub const IMAGE_DIRECTORIES: [&str; 5] = ["dev", "proc", "sys", "tmp", "work"];

/// One layer of an image: its bytes as served (gzip) and its diff id (the SHA-256 of the
/// uncompressed tar, `sha256:<hex>`), which the image's configuration names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Layer {
    /// The layer as a registry serves it, `application/vnd.oci.image.layer.v1.tar+gzip`.
    pub gzip: Vec<u8>,
    /// `sha256:<hex>` of the uncompressed tar.
    pub diff_id: String,
}

/// The one layer of the suite's image: each of [`SHELL_FILES`] with its bytes from `files` (in
/// that order), the [`SHELL_LINKS`], and the [`IMAGE_DIRECTORIES`] with every directory a file
/// lies in, as [`layer`] writes them.
///
/// # Errors
///
/// A line naming the problem when `files` does not hold one entry for each of [`SHELL_FILES`],
/// or the tar cannot be written.
pub fn shell_layer(files: &[Vec<u8>]) -> Result<Layer, String> {
    shell_layer_with(files, &[])
}

/// [`shell_layer`] with the files `extra` (each its path in the image and its bytes) and the
/// directories they lie in.
///
/// # Errors
///
/// As [`shell_layer`]'s.
pub fn shell_layer_with(files: &[Vec<u8>], extra: &[(String, Vec<u8>)]) -> Result<Layer, String> {
    if files.len() != SHELL_FILES.len() {
        return Err(format!(
            "the image needs {} files ({}), not {}",
            SHELL_FILES.len(),
            SHELL_FILES.join(", "),
            files.len()
        ));
    }
    let extra = extra
        .iter()
        .map(|(path, bytes)| (path.as_str(), bytes.as_slice()));
    let files: Vec<(&str, &[u8])> = SHELL_FILES
        .iter()
        .zip(files)
        .map(|(path, bytes)| (*path, bytes.as_slice()))
        .chain(extra)
        .collect();
    let mut directories: Vec<String> = IMAGE_DIRECTORIES.iter().map(|d| (*d).to_owned()).collect();
    for (file, _) in &files {
        let mut parent = std::path::Path::new(file).parent();
        while let Some(dir) = parent.filter(|d| !d.as_os_str().is_empty()) {
            directories.push(dir.display().to_string());
            parent = dir.parent();
        }
    }
    layer(&directories, &files, &SHELL_LINKS)
}

/// One image layer of `directories` (mode 0755, sorted, each once, so each comes before what lies
/// in it), then `files` (each `(path, bytes)`, mode 0755), then the symbolic links `links` (each
/// `(path, target)`), every entry owned by root, in the ustar format.
///
/// # Errors
///
/// A line naming the problem when the tar cannot be written: a path the format cannot hold, or one
/// with a `..` in it.
pub fn layer(
    directories: &[String],
    files: &[(&str, &[u8])],
    links: &[(&str, &str)],
) -> Result<Layer, String> {
    let mut directories = directories.to_vec();
    directories.sort();
    directories.dedup();
    let mut tar = tar::Builder::new(Vec::new());
    let fail = |e: std::io::Error| format!("write the image's layer: {e}");
    for dir in &directories {
        let mut header = root_header(tar::EntryType::Directory, 0o755, 0);
        tar.append_data(&mut header, format!("{dir}/"), std::io::empty())
            .map_err(fail)?;
    }
    for (path, bytes) in files {
        let mut header = root_header(tar::EntryType::Regular, 0o755, bytes.len() as u64);
        tar.append_data(&mut header, path, *bytes).map_err(fail)?;
    }
    for (path, target) in links {
        let mut header = root_header(tar::EntryType::Symlink, 0o777, 0);
        tar.append_link(&mut header, path, target).map_err(fail)?;
    }
    let plain = tar.into_inner().map_err(fail)?;
    Ok(Layer {
        diff_id: format!("sha256:{}", hex::encode(Sha256::digest(&plain))),
        gzip: gzip(&plain).map_err(fail)?,
    })
}

/// The header of an entry of root's. Its ids and time are written as 0: a new header leaves them empty,
/// and the agent's unpacking refuses an entry whose owner is not a number.
fn root_header(kind: tar::EntryType, mode: u32, size: u64) -> tar::Header {
    let mut header = tar::Header::new_ustar();
    header.set_entry_type(kind);
    header.set_mode(mode);
    header.set_size(size);
    header.set_uid(0);
    header.set_gid(0);
    header.set_mtime(0);
    header
}

/// `bytes`, gzip-compressed.
fn gzip(bytes: &[u8]) -> std::io::Result<Vec<u8>> {
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    encoder.write_all(bytes)?;
    encoder.finish()
}

/// The configuration of a `linux/amd64` image of the one layer whose diff id is `diff_id`, with
/// no entrypoint, command or environment of its own: a job names its whole command.
#[must_use]
pub fn image_config(diff_id: &str) -> String {
    json!({
        "architecture": "amd64",
        "os": "linux",
        "config": {},
        "rootfs": {"type": "layers", "diff_ids": [diff_id]},
    })
    .to_string()
}

/// A tree of a mount provider a job names, and where the job sees it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderMount {
    /// The provider's name, as the agent's `--mount-provider` names it.
    pub provider: String,
    /// The tree, as the provider knows it.
    pub reference: String,
    /// Where the job sees it, read-only.
    pub target: String,
}

/// The body of `POST /v1/jobs` for the job `job_id`: the image `image` (by digest), the shell
/// running `script` (`/bin/sh -c <script>`), half a CPU and 256 MiB, a wall limit of 300 s, on
/// a crun host, and the provider's tree `mount` when there is one.
#[must_use]
pub fn job_body(job_id: &str, image: &str, script: &str, mount: Option<&ProviderMount>) -> Value {
    let mut spec = json!({
        "jobId": job_id,
        "image": image,
        "command": "/bin/sh",
        "args": ["-c", script],
        "needs": {"cpuMillis": "500", "memoryBytes": "268435456"},
        "wallLimitSeconds": "300",
        "constraints": {"exec": "EXEC_MODE_CONTAINER"},
    });
    if let Some(mount) = mount {
        spec["mounts"] = json!([{
            "provider": {"provider": mount.provider, "ref": mount.reference},
            "target": mount.target,
            "mode": "MOUNT_MODE_READ_ONLY",
        }]);
    }
    json!({ "spec": spec })
}

/// How a job of the suite must end.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Expected {
    /// Its command exited `code` with `stdout` as its whole standard output:
    /// `JOB_STATE_SUCCEEDED` for 0, `JOB_STATE_FAILED` for any other code, by
    /// `RESULT_REASON_EXIT`.
    Exit {
        /// The exit code.
        code: i32,
        /// The whole standard output.
        stdout: String,
    },
    /// It was cancelled while it ran: `JOB_STATE_CANCELLED`, by `RESULT_REASON_CANCELLED`.
    Cancelled,
}

/// The message the job service's answer `answer` holds as its field `name`: the `job` of a
/// `GET /v1/jobs/{id}`, the `result` of a `GET /v1/jobs/{id}/result`.
///
/// # Errors
///
/// A line with the whole answer, when it has no such message.
pub fn held(answer: &Value, name: &str) -> Result<Value, String> {
    answer
        .get(name)
        .filter(|message| message.is_object())
        .cloned()
        .ok_or_else(|| format!("an answer without a {name}: {answer}"))
}

/// The state of a job ([`held`] of a `GET /v1/jobs/{id}` answer), `JOB_STATE_UNSPECIFIED` when it is left
/// out (proto3 JSON leaves a field at its default out).
///
/// # Errors
///
/// A line when `job` is not a job (no `id`).
pub fn state(job: &Value) -> Result<String, String> {
    if job.get("id").and_then(Value::as_str).is_none() {
        return Err(format!("not a job: {job}"));
    }
    Ok(job
        .get("state")
        .and_then(Value::as_str)
        .unwrap_or("JOB_STATE_UNSPECIFIED")
        .to_owned())
}

/// Whether a job in `state` has ended: it will not run again.
#[must_use]
pub fn ended(state: &str) -> bool {
    matches!(
        state,
        "JOB_STATE_SUCCEEDED"
            | "JOB_STATE_FAILED"
            | "JOB_STATE_CANCELLED"
            | "JOB_STATE_LOST"
            | "JOB_STATE_FAILED_TO_START"
    )
}

/// Whether the result `result` ([`held`] of a `GET /v1/jobs/{id}/result` answer) is the end `expected`.
///
/// # Errors
///
/// One line naming each field that differs, with what the result says (its standard error
/// too, for the reader of a failure).
pub fn judge(result: &Value, expected: &Expected) -> Result<(), String> {
    let text = |key: &str, absent: &str| {
        result
            .get(key)
            .and_then(Value::as_str)
            .unwrap_or(absent)
            .to_owned()
    };
    let state = text("state", "JOB_STATE_UNSPECIFIED");
    let reason = text("reason", "RESULT_REASON_UNSPECIFIED");
    let code = result
        .get("exitCode")
        .and_then(Value::as_i64)
        .map(|c| c.to_string());
    let stdout = tail(result, "stdoutTail")?;
    let (want_state, want_reason, want_code, want_stdout) = match expected {
        Expected::Exit { code, stdout } => (
            if *code == 0 {
                "JOB_STATE_SUCCEEDED"
            } else {
                "JOB_STATE_FAILED"
            },
            "RESULT_REASON_EXIT",
            Some(code.to_string()),
            Some(stdout.as_str()),
        ),
        Expected::Cancelled => ("JOB_STATE_CANCELLED", "RESULT_REASON_CANCELLED", None, None),
    };
    let mut wrong = Vec::new();
    if state != want_state {
        wrong.push(format!("state {state}, not {want_state}"));
    }
    if reason != want_reason {
        wrong.push(format!("reason {reason}, not {want_reason}"));
    }
    if let Some(want) = want_code
        && code.as_deref() != Some(want.as_str())
    {
        wrong.push(format!(
            "exit code {}, not {want}",
            code.as_deref().unwrap_or("none")
        ));
    }
    if let Some(want) = want_stdout
        && stdout != want
    {
        wrong.push(format!("standard output {stdout:?}, not {want:?}"));
    }
    if wrong.is_empty() {
        return Ok(());
    }
    Err(format!(
        "{}; standard error {:?}",
        wrong.join("; "),
        tail(result, "stderrTail")?
    ))
}

/// The bytes of the field `key` of `result` (proto3 JSON: base64), as text; empty when left out.
pub(crate) fn tail(result: &Value, key: &str) -> Result<String, String> {
    let Some(text) = result.get(key) else {
        return Ok(String::new());
    };
    let encoded = text
        .as_str()
        .ok_or_else(|| format!("{key} is not a string: {text}"))?;
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(encoded)
        .map_err(|e| format!("{key} is not base64: {e}"))?;
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}
