//! The service under test: the released js-agent, the program its `.deb` ships at
//! `usr/bin/js-agent`, which the blackbox runner unpacked onto the job's root. The driver runs it
//! as the packaged unit would (its flags file, its health route on the loopback) with the farm's
//! connection and identity flags, and with `--no-jobs`: the job is an ordinary user with no
//! capabilities, so the agent's job runtime (crun, which needs root) cannot run there.

use std::collections::BTreeMap;
use std::fs::File;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};

use js_blackbox::{AGENT_FLAGS, render};

use crate::host::{http_get, put};

/// The host's id: the one DNS name of its certificate and the `host_id` of its facts file.
pub const HOST_ID: &str = "blackbox-node-1";

/// The name the agent reaches the server by (the server's certificate holds it). The farm's
/// job cannot add a name: its /etc/hosts and /etc/resolv.conf are read-only, and the released
/// agent, a static program, reads nothing else. `localhost` is in the image's /etc/hosts.
pub const SERVER_NAME: &str = "localhost";

/// The released agent, running until it is dropped.
pub struct Agent {
    child: Child,
    /// Where its standard error goes, for a failure message.
    log: PathBuf,
    /// Its health route.
    pub health: SocketAddr,
    /// The version the program says it is (`js-agent --version`'s first line).
    pub version: String,
}

/// The program the package ships, under `root`, and the version it says it is.
///
/// # Panics
///
/// When the package put no program there, or the program does not say its version.
pub fn program(root: &Path) -> (PathBuf, String) {
    let program = root.join("usr/bin/js-agent");
    assert!(
        program.is_file(),
        "the package put no js-agent at {}",
        program.display()
    );
    let said = Command::new(&program)
        .arg("--version")
        .output()
        .unwrap_or_else(|e| panic!("{} --version: {e}", program.display()));
    let text = String::from_utf8_lossy(&said.stdout).into_owned();
    let version = text
        .lines()
        .next()
        .and_then(|l| l.strip_prefix("js-agent "))
        .unwrap_or_else(|| panic!("{} --version said {text:?}", program.display()))
        .to_owned();
    (program, version)
}

/// Writes the agent's files under `dir` (hostkeeper's facts file and the host's certificate and
/// key, the CA file, and the flags file of the farm's shape) and starts `program` with them.
/// `ca_pem` is the server's certificate, `identity` the host's certificate and key, `agent_port`
/// the port the agent reaches the server on.
pub fn start(
    program: &Path,
    version: String,
    dir: &Path,
    ca_pem: &str,
    (host_cert, host_key): (&str, &str),
    agent_port: u16,
) -> Agent {
    let facts = dir.join("hostkeeper/facts.json");
    let crt_path = dir.join("hostkeeper/identity/host.crt");
    let key = dir.join("hostkeeper/identity/host.key");
    let ca = dir.join("js-agent/ca.pem");
    put(
        &facts,
        format!("{{\"schema\":1,\"host_id\":\"{HOST_ID}\"}}\n"),
        0o644,
    );
    put(&crt_path, host_cert, 0o644);
    put(&key, host_key, 0o600);
    put(&ca, ca_pem, 0o644);
    let text = |p: &Path| p.display().to_string();
    let flags = render(
        AGENT_FLAGS,
        &BTreeMap::from([
            ("server_name", SERVER_NAME.to_owned()),
            ("agent_port", agent_port.to_string()),
            ("pool", crate::server::POOL.to_owned()),
            ("facts", text(&facts)),
            ("ca_cert", text(&ca)),
            ("host_cert", text(&crt_path)),
            ("host_key", text(&key)),
        ]),
    )
    .unwrap_or_else(|e| panic!("the agent's flags: {e}"));
    let flags_file = dir.join("js-agent/flags");
    put(&flags_file, flags, 0o644);
    spawn(
        program,
        version,
        dir,
        &["--flags-file".to_owned(), flags_file.display().to_string()],
    )
}

/// Starts `program` with `args`, `--no-jobs` and a health route on a free loopback port, its
/// standard error in `dir`'s `js-agent.log`.
pub fn spawn(program: &Path, version: String, dir: &Path, args: &[String]) -> Agent {
    let health = SocketAddr::from(([127, 0, 0, 1], crate::host::free_port()));
    let log = dir.join("js-agent.log");
    let stderr = File::create(&log).unwrap_or_else(|e| panic!("create {}: {e}", log.display()));
    let child = Command::new(program)
        .args(args)
        .arg("--no-jobs")
        .arg("--health-listen")
        .arg(health.to_string())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(stderr)
        .spawn()
        .unwrap_or_else(|e| panic!("start {}: {e}", program.display()));
    Agent {
        child,
        log,
        health,
        version,
    }
}

impl Agent {
    /// The agent's health route: `Ok` only for 200 (`placeable`: a session's welcome held).
    pub fn healthy(&self) -> Result<(), String> {
        match http_get(self.health, "/healthz")? {
            (200, _) => Ok(()),
            (status, body) => Err(format!("the agent's /healthz answered {status}: {body}")),
        }
    }

    /// The agent's last lines of standard error, and whether it has exited, for a failure
    /// message.
    pub fn log(&mut self) -> String {
        let text = std::fs::read_to_string(&self.log).unwrap_or_default();
        let tail: Vec<&str> = text.lines().rev().take(30).collect();
        let exited = match self.child.try_wait() {
            Ok(Some(status)) => format!("the agent exited: {status}"),
            Ok(None) => "the agent is running".to_owned(),
            Err(e) => format!("the agent's state: {e}"),
        };
        let mut lines: Vec<&str> = tail.into_iter().rev().collect();
        lines.push(&exited);
        lines.join("\n")
    }
}

impl Drop for Agent {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
