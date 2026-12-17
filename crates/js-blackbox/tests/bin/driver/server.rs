//! The agent's neighbour, js-server: this repository's js-lease-server, the same release as the
//! agent under test, run in the driver's process with the control host's command line
//! (`farm/js-server.args`), its secrets, configuration and state in the driver's scratch
//! directory. Its one neighbour, the store, is the server's own SQLite store (`--store` naming
//! `sqlite:...`, with `--allow-sqlite-store`) in place of the control host's Postgres database.
//!
//! The server keeps time by a clock the driver moves with the real time, and is ticked as a
//! real server ticks itself ([`Pump`]); nothing is judged by how long anything takes inside it.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{RecvTimeoutError, Sender, channel};
use std::thread::JoinHandle;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use js_blackbox::{FARM_POOL, MAC_POOL, SERVER_ARGS, arguments, render};
use js_lease_server::{Cli, Config, Running, SharedClock, TickHandle, channel_ticker, start};
use js_types::{ManualClock, Timestamp};
use tokio::runtime::Runtime;

use crate::host::{directory, put};

/// The farm's Linux pool's name.
pub const FARM_POOL_NAME: &str = "blackbox";

/// The pool the agent joins, which its flags name: the test's own, since an agent that runs no
/// job (`--no-jobs`) reports no runtime and none of the job capabilities the farm's pools ask for.
pub const POOL: &str = "blackbox-no-jobs";

/// The file of [`POOL`]: the farm's Linux pool (`farm/pool.toml`) without its execution mode and
/// with only the capabilities an agent that runs no job reports.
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

/// How often [`Pump`] moves the server's clock and ticks it.
const PUMP_EVERY: Duration = Duration::from_millis(250);

/// The server's files and listeners, written once and used by every start.
pub struct Files {
    /// The command line, `js-lease-server` first.
    argv: Vec<String>,
    /// The agents' port, on the loopback.
    pub agent_port: u16,
    /// The job service's port, on the loopback.
    pub job_port: u16,
    /// The client token the driver calls the job service with.
    pub client_token: PathBuf,
    /// The server's certificate (public, PEM), which the driver and the agent trust.
    pub pem: PathBuf,
    /// Where the server answers `/metrics` (plain HTTP, on the loopback), when its command line
    /// names a port for them.
    pub metrics: Option<std::net::SocketAddr>,
}

impl Files {
    /// Writes the server's files under `dir`: its private files (tokens, key, store file), its
    /// configuration (the pool files and `agent_ca`, the CA the hosts' certificates chain to),
    /// its state directory, and its command line; `pem` and `key_pem` are its own certificate and
    /// key. The ports are picked here and kept across restarts.
    pub fn write(dir: &Path, agent_ca: &str, identity: (&str, &str)) -> Files {
        Files::write_with_pool(dir, agent_ca, identity, FARM_POOL)
    }

    /// [`Files::write`], with `linux_pool` (a pool file whose name is the placeholder `{pool}`)
    /// as the control host's first pool file in place of the farm's Linux pool, under the same
    /// name, [`FARM_POOL_NAME`].
    pub fn write_with_pool(
        dir: &Path,
        agent_ca: &str,
        (pem, key_pem): (&str, &str),
        linux_pool: &str,
    ) -> Files {
        let (agent_port, job_port, ready_port, metrics_port) = (
            crate::host::free_port(),
            crate::host::free_port(),
            crate::host::free_port(),
            crate::host::free_port(),
        );
        let private_files = dir.join("server-private");
        let etc = dir.join("server-etc");
        let state = dir.join("server-state");
        directory(&private_files, 0o700);
        directory(&etc, 0o755);
        directory(&state, 0o700);
        let token = crate::host::random_hex();
        let store = format!("sqlite:{}\n", state.join("store.db").display());
        for (name, contents) in [
            ("tls.key", key_pem.to_owned()),
            ("token", token.clone()),
            ("join-tokens", format!("{}\n", crate::host::random_hex())),
            ("store.url", store),
            ("kbf-client-token", crate::host::random_hex()),
        ] {
            put(&private_files.join(name), contents, 0o400);
        }
        let pool = |shape: &str, name: &str| {
            render(shape, &BTreeMap::from([("pool", name.to_owned())]))
                .unwrap_or_else(|e| panic!("a pool file: {e}"))
        };
        for (name, contents) in [
            ("tls.pem", pem.to_owned()),
            ("pool.toml", pool(linux_pool, FARM_POOL_NAME)),
            ("pool-no-jobs.toml", NO_JOBS_POOL.to_owned()),
            ("pool-mac-build.toml", pool(MAC_POOL, "blackbox-mac")),
            ("agent-client-ca.pem", agent_ca.to_owned()),
        ] {
            put(&etc.join(name), contents, 0o444);
        }
        let client_token = dir.join("client-token");
        put(&client_token, token, 0o600);
        let server_pem = dir.join("server.pem");
        put(&server_pem, pem, 0o644);
        let text = |p: &Path| p.display().to_string();
        let args = render(
            SERVER_ARGS,
            &BTreeMap::from([
                ("agent_port", agent_port.to_string()),
                ("job_port", job_port.to_string()),
                ("ready_port", ready_port.to_string()),
                ("metrics_port", metrics_port.to_string()),
                ("secrets", text(&private_files)),
                ("etc", text(&etc)),
                ("state", text(&state)),
            ]),
        )
        .unwrap_or_else(|e| panic!("the server's arguments: {e}"));
        let mut argv = vec!["js-lease-server".to_owned()];
        argv.extend(arguments(&args));
        Files {
            metrics: Some(std::net::SocketAddr::from(([127, 0, 0, 1], metrics_port))),
            ..Files::new(argv, (agent_port, job_port), client_token, server_pem)
        }
    }

    /// The server's agents' port on the loopback, where the router sends the agent.
    pub fn agent_addr(&self) -> std::net::SocketAddr {
        std::net::SocketAddr::from(([127, 0, 0, 1], self.agent_port))
    }

    /// The files of a server whose command line is `argv` (`js-lease-server` first), whose agents'
    /// and job service's ports are `ports`, and which the driver calls with `client_token`;
    /// `pem` is its certificate, empty for a server without TLS. Its metrics are not read.
    pub fn new(argv: Vec<String>, ports: (u16, u16), client_token: PathBuf, pem: PathBuf) -> Files {
        Files {
            argv,
            agent_port: ports.0,
            job_port: ports.1,
            client_token,
            pem,
            metrics: None,
        }
    }
}

/// The server, running on a runtime of its own until it is dropped.
pub struct Server {
    running: Option<Running>,
    pump: Option<Pump>,
    runtime: Runtime,
}

impl Server {
    /// Starts the server with the command line of `files`.
    pub fn start(files: &Files) -> Server {
        let cli = Cli::try_parse_from(files.argv.clone())
            .unwrap_or_else(|e| panic!("the server refuses the control host's command line: {e}"));
        let config = Config::from_cli(cli)
            .unwrap_or_else(|e| panic!("the server refuses its configuration: {e}"));
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("the host's clock is after 1970");
        let millis = u64::try_from(now.as_millis()).expect("the time in milliseconds");
        let clock = ManualClock::new(Timestamp::from_millis(millis));
        let (ticks, ticker) = channel_ticker();
        let runtime = Runtime::new().expect("the server's runtime");
        let running = runtime
            .block_on(start(config, SharedClock::new(clock.clone()), ticker))
            .unwrap_or_else(|e| panic!("the server does not start: {e}"));
        let pump = Pump::start(clock, ticks, runtime.handle().clone());
        Server {
            running: Some(running),
            pump: Some(pump),
            runtime,
        }
    }

    /// Stops the server as a SIGTERM does (its drain, then its exit), and starts it again over
    /// the same files: a restart.
    pub fn restart(&mut self, files: &Files) {
        self.stop();
        *self = Server::start(files);
    }

    fn stop(&mut self) {
        // The pump first: it ticks the server on its runtime.
        drop(self.pump.take());
        if let Some(running) = self.running.take() {
            self.runtime
                .block_on(running.shutdown())
                .unwrap_or_else(|e| panic!("the server's stop: {e}"));
        }
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        drop(self.pump.take());
        if let Some(running) = self.running.take() {
            let _ = self.runtime.block_on(running.shutdown());
        }
    }
}

/// Moves the server's clock on with the real time and ticks the server each [`PUMP_EVERY`],
/// from a thread of its own, until it is dropped.
struct Pump {
    stop: Option<Sender<()>>,
    thread: Option<JoinHandle<()>>,
}

impl Pump {
    fn start(clock: ManualClock, ticks: TickHandle, runtime: tokio::runtime::Handle) -> Pump {
        let (stop, stopped) = channel::<()>();
        let thread = std::thread::spawn(move || {
            let mut last = std::time::Instant::now();
            while let Err(RecvTimeoutError::Timeout) = stopped.recv_timeout(PUMP_EVERY) {
                let now = std::time::Instant::now();
                clock.advance(now - last);
                last = now;
                runtime.block_on(ticks.step());
            }
        });
        Pump {
            stop: Some(stop),
            thread: Some(thread),
        }
    }
}

impl Drop for Pump {
    fn drop(&mut self) {
        drop(self.stop.take());
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}
