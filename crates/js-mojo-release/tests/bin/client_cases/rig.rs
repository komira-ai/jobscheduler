//! One run's server: the install page's command line of js-lease-server started as a child
//! process over files minted for the run, and the stand-in host that makes the pool admit jobs.
//!
//! The host says hello once and is then left alone: it sends no heartbeat, so it goes lost, but a
//! lost host still counts for admission. The first case cordons it, so placement never takes a
//! job onto it and every job stays queued. The placement poller then records, once, that no host
//! can take the job; the run waits for that record after the submit (`cases::settle`), so the
//! cases that read the job see it in one state whichever program runs them.

use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::Write as _;
use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

use js_blackbox::{
    INSTALL_POOL, INSTALL_POOL_NAME, INSTALL_SERVER_ARGS, arguments, render, server_listens,
};
use js_client::{Client, HostIdentity};
use js_testkit::reaped::{self, Reaped};
use serde_json::json;

use crate::pki::{SERVER_NAME, ca, host_identity, server_identity};

/// The id of the stand-in host.
pub const HOST_ID: &str = "client-cases-host";

/// The token of the client the cases call the job service with: 48 printable bytes, where the
/// server asks for 32 at least. A fixed value is enough for a server on the loopback that lives
/// for one run.
const TOKEN: &str = "client-cases-token-0123456789abcdefghijklmnop";

/// A second valid token the server does not know, for the case that is refused.
const OTHER_TOKEN: &str = "client-cases-other-9876543210zyxwvutsrqponmlk";

/// The stand-in host's memory, as the install pool's shape has it.
const HOST_MEMORY_BYTES: u64 = 17_179_869_184;

/// How many times the driver reads the server's log for its listeners, 100 ms apart.
const START_POLLS: u32 = 600;

/// How many times the driver says hello, 100 ms apart.
const HELLO_TRIES: u32 = 100;

/// What a case needs of a running server.
pub struct Rig {
    /// Where the job service listens, on the loopback.
    pub job_port: u16,
    /// The server's certificate, which the programs trust.
    pub server_pem: PathBuf,
    /// The file of the token the server knows.
    pub token: PathBuf,
    /// The file of a valid token the server does not know.
    pub other_token: PathBuf,
    _server: Reaped,
}

/// Writes `contents` to the new file `path` with `mode`, making its directory when it is not
/// there.
fn put(path: &Path, contents: &str, mode: u32) -> Result<(), String> {
    let why = |what: &str, e: std::io::Error| format!("{what} {}: {e}", path.display());
    if let Some(parent) = path.parent() {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(parent)
            .map_err(|e| why("cannot make the directory of", e))?;
    }
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(mode)
        .open(path)
        .map_err(|e| why("cannot create", e))?;
    file.write_all(contents.as_bytes())
        .map_err(|e| why("cannot write", e))
}

/// Starts the server over fresh files under `dir` and says hello for the stand-in host, returning
/// when the job service is listening and the server admitted the host.
pub fn start(server_program: &Path, dir: &Path) -> Result<Rig, String> {
    let etc = dir.join("etc");
    let token = etc.join("client-token");
    let other_token = etc.join("other-token");
    let pool = etc.join("agent-pool.toml");
    let server_pem = etc.join("server.pem");
    let tls_key = etc.join("tls.key");
    let agent_ca = etc.join("agent-client-ca.pem");
    let host_cert = etc.join("host.crt");
    let host_key = etc.join("host.key");
    let state = dir.join("state-dir").join("state");
    let log = dir.join("server.log");

    let hosts_ca = ca();
    let (pem, key_pem) = server_identity();
    let (cert, key) = host_identity(&hosts_ca, HOST_ID);
    put(&token, TOKEN, 0o600)?;
    put(&other_token, OTHER_TOKEN, 0o600)?;
    put(&pool, INSTALL_POOL, 0o644)?;
    put(&server_pem, &pem, 0o644)?;
    put(&tls_key, &key_pem, 0o600)?;
    put(&agent_ca, &hosts_ca.pem(), 0o644)?;
    put(&host_cert, &cert, 0o644)?;
    put(&host_key, &key, 0o600)?;
    let state_dir = state.parent().ok_or("the state file has no directory")?;
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(state_dir)
        .map_err(|e| format!("cannot make {}: {e}", state_dir.display()))?;

    let text = |p: &Path| p.display().to_string();
    let args = render(
        INSTALL_SERVER_ARGS,
        &BTreeMap::from([
            ("agent_port", "0".to_owned()),
            ("job_port", "0".to_owned()),
            ("state", text(&state)),
            ("client_token", text(&token)),
            ("pool", text(&pool)),
            ("tls_cert", text(&server_pem)),
            ("tls_key", text(&tls_key)),
            ("agent_client_ca", text(&agent_ca)),
        ]),
    )
    .map_err(|e| format!("the install page's command line: {e}"))?;

    let out =
        fs::File::create(&log).map_err(|e| format!("cannot create {}: {e}", log.display()))?;
    let err = out
        .try_clone()
        .map_err(|e| format!("cannot share {}: {e}", log.display()))?;
    let mut command = Command::new(server_program);
    command
        .args(arguments(&args))
        .env_clear()
        .stdin(Stdio::null())
        .stdout(out)
        .stderr(err);
    let mut server = reaped::spawn(&mut command, 3)
        .map_err(|e| format!("cannot start {}: {e}", server_program.display()))?;

    let read_log = || fs::read_to_string(&log).unwrap_or_default();
    let mut found = None;
    for _ in 0..START_POLLS {
        let listens = server_listens(&read_log());
        // Without a separate agents' listener the agents use the one `--listen` names.
        if let (Some(agents), Some(job)) = (listens.agents.or(listens.listen), listens.job) {
            found = Some((agents.port(), job.port()));
            break;
        }
        if let Ok(Some(status)) = server.try_wait() {
            return Err(format!(
                "the server ended with {status} before it listened:\n{}",
                read_log()
            ));
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    let (agent_port, job_port) = found.ok_or_else(|| {
        format!(
            "the server did not say where it listens after {START_POLLS} reads of its log:\n{}",
            read_log()
        )
    })?;

    let client = Client::connect_with_identity(
        &format!("https://{SERVER_NAME}:{agent_port}"),
        &HostIdentity::new(host_cert, host_key),
        Some(server_pem.as_path()),
        Duration::from_secs(30),
    )
    .map_err(|e| format!("the stand-in host's client: {e}"))?;
    let mut last = String::from("no answer");
    let mut welcomed = false;
    for _ in 0..HELLO_TRIES {
        match client.post("/v1/agent/hello", &hello()) {
            Ok(reply) if reply.status == 200 => {
                welcomed = true;
                break;
            }
            Ok(reply) => last = format!("{} {}", reply.status, reply.body),
            Err(e) => last = e.to_string(),
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    if !welcomed {
        return Err(format!(
            "the server did not welcome the stand-in host after {HELLO_TRIES} hellos, the last: {last}\n{}",
            read_log()
        ));
    }
    Ok(Rig {
        job_port,
        server_pem,
        token,
        other_token,
        _server: server,
    })
}

/// The hello of the stand-in host: a host of the install pool's shape, serving, holding no job.
fn hello() -> serde_json::Value {
    json!({
        "host_id": HOST_ID,
        "pool": INSTALL_POOL_NAME,
        "agent_version": "0.1.0",
        "swap_bytes": HOST_MEMORY_BYTES,
        "zswap": true,
        "shape": { "cpu_millis": 8000, "memory_bytes": HOST_MEMORY_BYTES, "gpus": 0 },
        "capabilities": {
            "per-job": "true",
            "os": "linux",
            "arch": "x86_64",
            "runtime": "container",
            "exec": "container",
            "layered-rootfs": "true",
            "egress": "allow-list",
            "memory-cap-bytes": HOST_MEMORY_BYTES.to_string(),
        },
        "labels": {},
        "phase": "serving",
        "held": [],
        "agent_process": format!("stand-in-{HOST_ID}"),
    })
}
