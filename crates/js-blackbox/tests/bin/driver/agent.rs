//! The service under test: the released js-agent, the program its `.deb` ships at
//! `usr/bin/js-agent`, which the blackbox runner unpacked onto the job's root. The driver runs it
//! as the packaged unit would (its flags file, its health route on the loopback) with the farm's
//! connection and identity flags, and with `--no-jobs`: the job is an ordinary user with no
//! capabilities, so the agent's job runtime (crun, which needs root) cannot run there. A driver
//! can stop it as its unit's stop does (SIGTERM, then the wait for its exit) and start the same
//! program again with the same arguments.

use std::collections::BTreeMap;
use std::fs::File;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::Duration;

use nix::sys::signal::{Signal, kill};
use nix::unistd::Pid;

use js_blackbox::{AGENT_FLAGS, render};

use crate::host::{http_get, put};

/// The host's id: the one DNS name of its certificate and the `host_id` of its facts file.
pub const HOST_ID: &str = "blackbox-node-1";

/// The name the install smoke's agent reaches the server by (the server's certificate holds it):
/// `localhost`, in the image's /etc/hosts.
pub const SERVER_NAME: &str = "localhost";

/// The name the agent of [`start`] reaches the server by (the server's certificate holds it too).
/// It is in no file of the image: a driver that starts an agent this way first puts a hosts file
/// of its own over the job's /etc/hosts, in a mount namespace of its own (`namespace.rs`), which
/// names it, and can take the name away from it while the agent runs.
pub const NAMED_SERVER: &str = "server.blackbox.test";

/// How many looks, [`STOP_LOOK`] apart, a stopped agent has to exit before it is killed (about
/// 30 s): its stop sends one heartbeat, held to the transport's 10 s limit. A ceiling on a hung
/// stop, not a pass condition.
const STOP_LOOKS: u32 = 300;

/// The pause between two looks at a stopping agent.
const STOP_LOOK: Duration = Duration::from_millis(100);

/// The released agent, running until it is dropped.
pub struct Agent {
    child: Child,
    /// The program and its arguments, `--no-jobs` and the health route excepted, for a start of
    /// the same program again.
    program: PathBuf,
    args: Vec<String>,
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
/// key, the CA file, and the flags file of the farm's shape, at [`flags_file`]`(dir)`, which names
/// the server [`NAMED_SERVER`]) and starts `program` with them.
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
            ("server_name", NAMED_SERVER.to_owned()),
            ("agent_port", agent_port.to_string()),
            ("pool", crate::server::POOL.to_owned()),
            ("facts", text(&facts)),
            ("ca_cert", text(&ca)),
            ("host_cert", text(&crt_path)),
            ("host_key", text(&key)),
        ]),
    )
    .unwrap_or_else(|e| panic!("the agent's flags: {e}"));
    let flags_file = flags_file(dir);
    put(&flags_file, flags, 0o644);
    spawn(
        program,
        version,
        dir,
        &["--flags-file".to_owned(), flags_file.display().to_string()],
    )
}

/// The flags file [`start`] writes under `dir`.
pub fn flags_file(dir: &Path) -> PathBuf {
    dir.join("js-agent/flags")
}

/// Starts `program` with `args`, `--no-jobs` and a health route on a free loopback port, its
/// standard error in `dir`'s `js-agent.log`.
pub fn spawn(program: &Path, version: String, dir: &Path, args: &[String]) -> Agent {
    let log = dir.join("js-agent.log");
    let (child, health) = launch(program, args, &log);
    Agent {
        child,
        program: program.to_owned(),
        args: args.to_owned(),
        log,
        health,
        version,
    }
}

/// Starts `program` with `args`, `--no-jobs` and a health route on a free loopback port, its
/// standard error appended to `log`.
fn launch(program: &Path, args: &[String], log: &Path) -> (Child, SocketAddr) {
    let health = SocketAddr::from(([127, 0, 0, 1], crate::host::free_port()));
    let stderr = File::options()
        .create(true)
        .append(true)
        .open(log)
        .unwrap_or_else(|e| panic!("open {}: {e}", log.display()));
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
    (child, health)
}

impl Agent {
    /// Stops the agent as its unit's stop does: SIGTERM, then the wait for its exit, which kills
    /// it when it has not exited after [`STOP_LOOKS`] looks. How it ended, for a failure message.
    pub fn stop(&mut self) -> String {
        if let Ok(Some(status)) = self.child.try_wait() {
            return format!("it had exited already: {status}");
        }
        let pid = i32::try_from(self.child.id()).expect("a process id is an i32");
        if let Err(e) = kill(Pid::from_raw(pid), Signal::SIGTERM) {
            return format!("SIGTERM: {e}");
        }
        for _ in 0..STOP_LOOKS {
            match self.child.try_wait() {
                Ok(Some(status)) => return format!("it exited: {status}"),
                Ok(None) => std::thread::sleep(STOP_LOOK),
                Err(e) => return format!("its state: {e}"),
            }
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
        "it had not exited after SIGTERM, and was killed".to_owned()
    }

    /// Starts the same program again, with the same arguments, once the running one has
    /// stopped ([`Agent::stop`]).
    pub fn restart(&mut self) {
        let (child, health) = launch(&self.program, &self.args, &self.log);
        self.child = child;
        self.health = health;
    }

    /// Starts `program` in place of the stopped one, with the same arguments: a unit's start of
    /// the release its link names now.
    pub fn restart_with(&mut self, program: &Path) {
        program.clone_into(&mut self.program);
        self.restart();
    }

    /// How the agent exited, when it has.
    pub fn exited(&mut self) -> Option<String> {
        match self.child.try_wait() {
            Ok(Some(status)) => Some(status.to_string()),
            Ok(None) => None,
            Err(e) => Some(format!("its state cannot be read: {e}")),
        }
    }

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
