//! The component under test: the released js-lease-server, the program its package put under
//! `opt/js-server-blackbox/server`, run as a child process with the control host's command line
//! (js-blackbox's `farm/js-server.args`), its secrets, configuration and state in the driver's
//! scratch directory and its store the driver's Postgres. It keeps time by the host's clock and
//! ticks itself, as on the control host.
//!
//! Every listener of the server binds port 0 at each start, so the kernel picks its port as it
//! binds and no other program can take it first; the driver reads where each is from what the
//! server writes (`js_blackbox::server_listens`). The ports its clients dial (the agents', the
//! job service's, the metrics') are relays of the driver's ([`Relay`]), bound once when the files
//! are written and kept across restarts: once a start has said where its listeners are, the
//! driver points the relays there.

use std::collections::BTreeMap;
use std::fs::OpenOptions;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

use js_blackbox::{FARM_POOL, MAC_POOL, SERVER_ARGS, Seen, arguments, render, server_listens};
use js_server_blackbox::stall::tail;
use js_testkit::reaped::{Reaped, spawn};
use js_testkit::relay::Relay;
use rustix::process::{Pid, Signal, kill_process};

use crate::host::{directory, end_of, http_get, put, random_hex, watch, written_since};

/// Where the server's package puts its program, below the root.
const PROGRAM: &str = "opt/js-server-blackbox/server/js-lease-server";

/// The farm's Linux pool's name: the pool the stand-in hosts join.
pub const POOL: &str = "blackbox";

/// The pool file the command line's test-only line names (`pool-no-jobs.toml`): a pool no host
/// of this test joins, kept so the command line is the one the agent's black-box test runs.
const NO_JOBS_POOL: &str = "heartbeat_interval = \"1s\"
name = \"blackbox-no-jobs\"
class = \"burst-host\"
max_machines = 6

[shape]
cpu_millis = 2000
memory_bytes = 4294967296

[capabilities]
os = \"linux\"
arch = \"x86_64\"
";

/// How long a stopped server may take to drain and exit.
const EXIT_WITHIN: Duration = Duration::from_secs(120);

/// The server's files and the ports its clients dial, written once and used by every start.
pub struct Files {
    program: PathBuf,
    /// The arguments, without the program.
    args: Vec<String>,
    /// The port the agents reach the server by, on the loopback: the relay `agents`'.
    pub agent_port: u16,
    /// The port the job service is reached by, on the loopback: the relay `jobs`'.
    pub job_port: u16,
    /// The token the driver calls the job service with.
    pub client_token: PathBuf,
    /// The server's certificate (public, PEM), which the stand-ins and the client trust.
    pub pem: PathBuf,
    /// Where the server's standard output and standard error go, from every start.
    log: PathBuf,
    /// The relay in front of the agents' listener (`--listen`).
    agents: Relay,
    /// The relay in front of the job service (`--job-listen`).
    jobs: Relay,
    /// The relay in front of the metrics (`--metrics-listen`).
    metrics: Relay,
}

/// Where the listeners of one start of the server are.
struct Listeners {
    agents: SocketAddr,
    job: SocketAddr,
    metrics: SocketAddr,
    ready: SocketAddr,
}

impl Listeners {
    /// Where the server said its listeners are in `said`, what it wrote since its start; why not
    /// yet, while it has not said where each is.
    fn said(said: &str) -> Result<Listeners, String> {
        let listens = server_listens(said);
        match (listens.listen, listens.job, listens.metrics, listens.ready) {
            (Some(agents), Some(job), Some(metrics), Some(ready)) => Ok(Listeners {
                agents,
                job,
                metrics,
                ready,
            }),
            _ => Err(format!(
                "the server has not said where each of its listeners is yet: {listens:?}"
            )),
        }
    }
}

impl Files {
    /// Writes the server's files under `dir`: its private files (tokens, key, the store file
    /// naming `store`), its configuration (the pool files and `agent_ca`, the CA the hosts'
    /// certificates chain to) and its state directory, and its command line, every listener of
    /// which binds port 0. `identity` is its certificate and key. The relays its clients dial are
    /// bound here.
    pub fn write(
        root: &Path,
        dir: &Path,
        agent_ca: &str,
        identity: (&str, &str),
        store: &str,
    ) -> Files {
        let program = root.join(PROGRAM);
        assert!(
            program.is_file(),
            "the package put no js-lease-server at {}",
            program.display()
        );
        let private_files = dir.join("server-private");
        let etc = dir.join("server-etc");
        let state = dir.join("server-state");
        directory(&private_files, 0o700);
        directory(&etc, 0o755);
        directory(&state, 0o700);
        let token = random_hex();
        for (name, contents) in [
            ("tls.key", identity.1.to_owned()),
            ("token", token.clone()),
            ("join-tokens", format!("{}\n", random_hex())),
            ("store.url", format!("{store}\n")),
            ("kbf-client-token", random_hex()),
        ] {
            put(&private_files.join(name), contents, 0o400);
        }
        let pool = |shape: &str, name: &str| {
            render(shape, &BTreeMap::from([("pool", name.to_owned())]))
                .unwrap_or_else(|e| panic!("a pool file: {e}"))
        };
        for (name, contents) in [
            ("tls.pem", identity.0.to_owned()),
            ("pool.toml", pool(FARM_POOL, POOL)),
            ("pool-no-jobs.toml", NO_JOBS_POOL.to_owned()),
            ("pool-mac-build.toml", pool(MAC_POOL, "blackbox-mac")),
            ("agent-client-ca.pem", agent_ca.to_owned()),
        ] {
            put(&etc.join(name), contents, 0o444);
        }
        let client_token = dir.join("client-token");
        put(&client_token, token, 0o600);
        let pem = dir.join("server.pem");
        put(&pem, identity.0, 0o644);
        let text = |p: &Path| p.display().to_string();
        let args = render(
            SERVER_ARGS,
            &BTreeMap::from([
                ("agent_port", "0".to_owned()),
                ("job_port", "0".to_owned()),
                ("ready_port", "0".to_owned()),
                ("metrics_port", "0".to_owned()),
                ("secrets", text(&private_files)),
                ("etc", text(&etc)),
                ("state", text(&state)),
            ]),
        )
        .unwrap_or_else(|e| panic!("the server's arguments: {e}"));
        let (agents, jobs, metrics) = (Relay::start(), Relay::start(), Relay::start());
        Files {
            program,
            args: arguments(&args),
            agent_port: agents.addr().port(),
            job_port: jobs.addr().port(),
            client_token,
            pem,
            log: dir.join("js-lease-server.log"),
            agents,
            jobs,
            metrics,
        }
    }
}

impl Files {
    /// Where the server's metrics are read: the relay in front of them.
    pub fn metrics_addr(&self) -> SocketAddr {
        self.metrics.addr()
    }

    /// Points each relay at the listener behind it.
    fn point(&self, listeners: &Listeners) {
        self.agents.to(listeners.agents);
        self.jobs.to(listeners.job);
        self.metrics.to(listeners.metrics);
    }
}

/// The server: its files, and its process while one runs.
pub struct Server {
    files: Files,
    child: Option<Reaped>,
    /// How many times it was started.
    starts: u32,
    /// Where in the log what the last start wrote begins.
    since: u64,
}

impl Server {
    /// Starts the server with `files`.
    pub fn start(files: Files) -> Server {
        let mut server = Server {
            files,
            child: None,
            starts: 0,
            since: 0,
        };
        server.spawn();
        server
    }

    /// Its files.
    pub fn files(&self) -> &Files {
        &self.files
    }

    /// Starts the server's program, its standard output (where it says where it listens) and its
    /// standard error appended to the log.
    fn spawn(&mut self) {
        self.since = end_of(&self.files.log);
        let log = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.files.log)
            .unwrap_or_else(|e| panic!("open {}: {e}", self.files.log.display()));
        let stdout = log
            .try_clone()
            .unwrap_or_else(|e| panic!("open {}: {e}", self.files.log.display()));
        self.starts += 1;
        let child = spawn(
            Command::new(&self.files.program)
                .args(&self.files.args)
                .stdin(Stdio::null())
                .stdout(stdout)
                .stderr(log),
            3,
        )
        .unwrap_or_else(|e| panic!("start {}: {e}", self.files.program.display()));
        self.child = Some(child);
    }

    /// Waits up to `limit` for the server's first readiness since its start: it has said where
    /// each of its listeners is (and the relays point there), and its `/readyz` answers 200.
    pub fn wait_ready(&mut self, limit: Duration) -> Result<(), String> {
        let (starts, since) = (self.starts, self.since);
        let files = &self.files;
        let mut child = self.child.as_mut();
        let mut ready: Option<SocketAddr> = None;
        watch(|w| {
            w.until(limit, &mut || {
                if let Some(Ok(Some(status))) = child.as_mut().map(|c| c.try_wait()) {
                    return Seen::No(format!("the server exited: {status}"));
                }
                let at = match ready {
                    Some(at) => at,
                    None => match Listeners::said(&written_since(&files.log, since)) {
                        Ok(listeners) => {
                            files.point(&listeners);
                            *ready.insert(listeners.ready)
                        }
                        Err(not_yet) => return Seen::No(not_yet),
                    },
                };
                match http_get(at, "/readyz") {
                    Ok((200, _)) => Seen::Yes,
                    Ok((status, body)) => {
                        Seen::No(format!("/readyz answered {status}: {}", body.trim()))
                    }
                    Err(e) => Seen::No(e),
                }
            })
        })
        .within(
            &format!("the server's readiness after start {starts}"),
            limit,
        )
        .map(|_| ())
    }

    /// The server's metrics, as Prometheus text.
    pub fn metrics(&self) -> Result<String, String> {
        match http_get(self.files.metrics_addr(), "/metrics")? {
            (200, body) => Ok(body),
            (status, body) => Err(format!("/metrics answered {status}: {}", body.trim())),
        }
    }

    /// Stops the server as its service manager does, with SIGTERM, and waits for it to exit.
    pub fn stop(&mut self) -> Result<(), String> {
        let child = self.child.as_mut().ok_or("the server is not running")?;
        kill_process(Pid::from_child(child), Signal::TERM)
            .map_err(|e| format!("SIGTERM to the server: {e}"))?;
        watch(|w| {
            w.until(EXIT_WITHIN, &mut || match child.try_wait() {
                Ok(Some(_)) => Seen::Yes,
                Ok(None) => Seen::No("running".to_owned()),
                Err(e) => Seen::No(format!("its state: {e}")),
            })
        })
        .within("the server's exit after SIGTERM", EXIT_WITHIN)?;
        self.child = None;
        Ok(())
    }

    /// Starts the server again with the same files: the start after a stop.
    pub fn start_again(&mut self) {
        self.spawn();
    }

    /// The last lines of the server's standard error, for a failure message.
    pub fn log(&self) -> String {
        let text = std::fs::read_to_string(&self.files.log).unwrap_or_default();
        format!("the server's last lines:\n{}", tail(&text, 40))
    }
}
