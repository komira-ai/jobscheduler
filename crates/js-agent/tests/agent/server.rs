//! A server started in the test process with agent registration and the job service on,
//! and an agent run on a thread of its own whose waits the test opens one at a time.

use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

#[cfg(target_os = "linux")]
use js_agent::HEARTBEAT_PATH;
use js_agent::{Answer, Connector, Dialer, Handle, Login, Machine, Sleeper, Transport, Wake};
use js_agent_wire::ProtocolRange;
#[cfg(target_os = "linux")]
use js_client::Reply;
use js_client::{Client, ClientError};
use js_lease_server::{Cli, Config, Running, SharedClock, TickHandle, channel_ticker, start};
use js_types::{ManualClock, Timestamp};
use serde_json::{Value, json};
use tokio::runtime::Runtime;

use crate::host_certs::{Identities, server_flags};
use crate::jobs::fake::FakeMachine;
use crate::support::{Host, Lowest, Ran, Scratch, run_on, run_on_defaulted, run_on_polling};

/// The most reads of a job [`Server::left_the_queue`] makes before it fails: a guard against
/// a placement poller that never places, far above the few reads a placement takes.
#[cfg(target_os = "linux")]
const QUEUE_READS: usize = 10_000;

/// The wall time the server's clock starts at.
pub const T0: u64 = 1_000_000;

/// The client token of the server.
pub const CLIENT_TOKEN: &str = "client-token-0123456789-abcdefghijkl";

/// The architecture of the machine this test was built for, as an agent reports it
/// (`arm64`, never `aarch64`): the release platforms are `x86_64` and `arm64` machines.
#[cfg(target_arch = "aarch64")]
macro_rules! host_arch {
    () => {
        "arm64"
    };
}

/// The architecture of the machine this test was built for, as an agent reports it.
#[cfg(not(target_arch = "aarch64"))]
macro_rules! host_arch {
    () => {
        "x86_64"
    };
}

/// The pool agents join: a class of its own that asks nothing but a CPU and a little
/// memory, and the capabilities `os=macos` and `arch=arm64` (the Macs of these tests, and
/// the scheduler describes a host by its `arch`). It states no GPU, so a host with one or
/// none satisfies it.
pub const POOL_TOML: &str = r#"
name = "macs"
class = "mac"
max_machines = 4

[shape]
cpu_millis = 1000
memory_bytes = 1073741824

[capabilities]
os = "macos"
arch = "arm64"
"#;

/// A running server and the files it was started on.
pub struct Server {
    runtime: Arc<Runtime>,
    running: Running,
    pub clock: ManualClock,
    _ticks: TickHandle,
    pub scratch: Scratch,
    extra: Vec<String>,
    pool: &'static str,
}

/// A pool that asks nothing of a host but its `arch` (the scheduler describes a host by
/// it): the machine running the binary in a test fits it, being of the architecture this
/// test was built for.
pub const POOL_OPEN_TOML: &str = concat!(
    r#"
name = "macs"
class = "mac"
max_machines = 4

[shape]
cpu_millis = 1
memory_bytes = 1

[capabilities]
arch = ""#,
    host_arch!(),
    "\"\n"
);

/// The flags of a server with agents and the job service on, over `scratch`, serving TLS with
/// a pair of its own and trusting the authority of the tests for the agents' host certificates.
fn args(scratch: &Scratch, boot: &str, extra: &[String], pool_text: &str) -> Vec<String> {
    let client = scratch.write("client-token", CLIENT_TOKEN, 0o600);
    let pool = scratch.write("agent-pool.toml", pool_text, 0o644);
    let path = |p: &Path| p.to_str().unwrap().to_owned();
    let mut all: Vec<String> = [
        "js-lease-server",
        "--listen",
        "127.0.0.1:0",
        "--boot",
        boot,
        "--state-file",
        &path(&scratch.path("leases.toml")),
        "--token-file",
        &path(&client),
        "--agent-pool-config",
        &path(&pool),
        "--job-listen",
        "127.0.0.1:0",
    ]
    .map(str::to_owned)
    .into();
    all.extend(server_flags(scratch));
    all.extend_from_slice(extra);
    all
}

/// The server's clock as the job store reads it: the time since the Unix epoch.
struct StoreReads(ManualClock);

impl js_state::Clock for StoreReads {
    fn now(&self) -> js_state::StoreTime {
        let millis = js_types::Clock::now(&self.0).millis();
        js_state::StoreTime::from_duration(Duration::from_millis(millis))
    }
}

fn launch(
    runtime: Arc<Runtime>,
    scratch: Scratch,
    clock: ManualClock,
    boot: &str,
    extra: Vec<String>,
    pool: &'static str,
) -> Server {
    let argv = args(&scratch, boot, &extra, pool);
    let config = Config::from_cli(Cli::try_parse_from(argv).unwrap());
    // The job store reads the server's clock too, so a host's row is heard, and judged live or
    // silent, at the time the test moves the server to.
    let reads = Arc::new(StoreReads(clock.clone()));
    let config = config
        .unwrap()
        .with_job_sources(reads, Arc::new(js_jobs::RandomIds));
    let (ticks, ticker) = channel_ticker();
    let started = start(config, SharedClock::new(clock.clone()), ticker);
    let running = runtime.block_on(started).unwrap();
    Server {
        runtime,
        running,
        clock,
        _ticks: ticks,
        scratch,
        extra,
        pool,
    }
}

impl Server {
    /// A server on a first boot, with `extra` flags.
    pub fn start(name: &str, extra: &[&str]) -> Self {
        Self::start_pool(name, extra, POOL_TOML)
    }

    /// A server on a first boot over the pool file `pool`.
    pub fn start_pool(name: &str, extra: &[&str], pool: &'static str) -> Self {
        let runtime = Arc::new(Runtime::new().unwrap());
        let clock = ManualClock::new(Timestamp::from_millis(T0));
        let extra = extra.iter().map(|flag| (*flag).to_owned()).collect();
        launch(
            runtime,
            Scratch::new(name),
            clock,
            "initialise",
            extra,
            pool,
        )
    }

    /// A server on a first boot over the pool file `pool` whose state store, and the job
    /// tables in it, is a SQLite file of its scratch directory (`--store`), so that
    /// [`Server::store`] gives a test the rows the server keeps.
    #[cfg(target_os = "linux")]
    pub fn start_stored(name: &str, pool: &'static str) -> Self {
        let scratch = Scratch::new(name);
        let line = format!("sqlite:{}", scratch.path("state.db").display());
        let file = scratch.write("store", &line, 0o600);
        let extra = vec![
            "--store".to_owned(),
            file.display().to_string(),
            "--allow-sqlite-store".to_owned(),
        ];
        let runtime = Arc::new(Runtime::new().unwrap());
        let clock = ManualClock::new(Timestamp::from_millis(T0));
        launch(runtime, scratch, clock, "initialise", extra, pool)
    }

    /// The state store the server keeps its rows in (a server started with `--store`).
    #[cfg(target_os = "linux")]
    pub fn store(&self) -> Arc<dyn js_state::Store> {
        self.running.store().expect("the server was given a store")
    }

    /// Stops the server and starts another over its files, as the program does after a
    /// restart: a new registry, nothing carried over but the files.
    pub fn restart(self) -> Self {
        self.restart_over(false)
    }

    /// [`Server::restart`] with the job store's files removed while the server is down: the
    /// restarted server holds no job.
    #[cfg(target_os = "linux")]
    pub fn restart_forgetting_jobs(self) -> Self {
        self.restart_over(true)
    }

    fn restart_over(self, forget_jobs: bool) -> Self {
        let Self {
            runtime,
            running,
            clock,
            scratch,
            extra,
            pool,
            ..
        } = self;
        let stopped =
            runtime.block_on(async { tokio::time::timeout(HANG_GUARD, running.shutdown()).await });
        stopped.expect("the server did not shut down").unwrap();
        if forget_jobs {
            let state = scratch.path("leases.toml");
            let dir = state.parent().unwrap();
            for entry in std::fs::read_dir(dir).unwrap() {
                let path = entry.unwrap().path();
                let name = path.file_name().and_then(|name| name.to_str());
                if name.is_some_and(|name| name.starts_with("leases.toml.jobs")) {
                    std::fs::remove_file(&path).unwrap();
                }
            }
        }
        launch(runtime, scratch, clock, "resume", extra, pool)
    }

    /// The server's address as `--server` takes it.
    pub fn url(&self) -> String {
        format!("https://{}", self.running.addr())
    }

    /// Where the agents of this server find their host certificates, and the server's
    /// certificate they trust.
    pub fn identities(&self) -> Identities {
        Identities::new(&self.scratch)
    }

    fn client(&self) -> Client {
        let file = self.scratch.path("client-token");
        let ca = self.identities();
        Client::connect(
            &self.url(),
            &file,
            Some(ca.server_cert()),
            Duration::from_secs(10),
        )
        .unwrap()
    }

    /// The job service's address as `--server` takes it.
    #[cfg(target_os = "linux")]
    pub fn job_url(&self) -> String {
        let addr = self.running.job_addr().expect("the job service is on");
        format!("https://{addr}")
    }

    #[cfg(target_os = "linux")]
    fn job_client(&self) -> Client {
        let file = self.scratch.path("client-token");
        let ca = self.identities();
        Client::connect(
            &self.job_url(),
            &file,
            Some(ca.server_cert()),
            Duration::from_secs(10),
        )
        .unwrap()
    }

    /// `POST /v1/jobs` of a job that runs `busybox` and needs `cpu` thousandths of a core,
    /// pinned by digest and bounded to an hour.
    #[cfg(target_os = "linux")]
    pub fn submit(&self, cpu: u64) -> Reply {
        let body = json!({
            "spec": {
                "image": "busybox:1@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                "args": ["true"],
                "needs": { "cpuMillis": cpu.to_string(), "memoryBytes": "1048576" },
                "wallLimitSeconds": "3600",
            }
        });
        self.job_post("/v1/jobs", &body)
    }

    /// `GET path` on the job port.
    #[cfg(target_os = "linux")]
    pub fn job_get(&self, path: &str) -> Reply {
        self.job_client().get(path).unwrap()
    }

    /// `POST path` on the job port with `body`.
    #[cfg(target_os = "linux")]
    pub fn job_post(&self, path: &str, body: &Value) -> Reply {
        self.job_client().post(path, body).unwrap()
    }

    /// The job `id` as `GET /v1/jobs/{id}` answers it.
    #[cfg(target_os = "linux")]
    pub fn job(&self, id: &str) -> Value {
        let reply = self.job_get(&format!("/v1/jobs/{id}"));
        assert_eq!(reply.status, 200, "{}", reply.body);
        reply.body["job"].clone()
    }

    /// The state of the job `id`, as `JOB_STATE_*`.
    #[cfg(target_os = "linux")]
    pub fn job_state(&self, id: &str) -> String {
        self.job(id)["state"].as_str().unwrap().to_owned()
    }

    /// The state of the job `id` once it has left `JOB_STATE_QUEUED`: a submit answers the job
    /// queued and pokes the server's placement poller, whose pass places it on a task of its
    /// own, so the job is read until that pass has run. Nothing is timed; a job still queued
    /// after [`QUEUE_READS`] reads fails the test rather than holding it up.
    #[cfg(target_os = "linux")]
    pub fn left_the_queue(&self, id: &str) -> String {
        for _ in 0..QUEUE_READS {
            let state = self.job_state(id);
            if state != "JOB_STATE_QUEUED" {
                return state;
            }
            std::thread::yield_now();
        }
        panic!("the job {id} is still queued after {QUEUE_READS} reads");
    }

    /// The result of the job `id` as `GET /v1/jobs/{id}/result` answers it.
    #[cfg(target_os = "linux")]
    pub fn job_result(&self, id: &str) -> Reply {
        self.job_get(&format!("/v1/jobs/{id}/result"))
    }

    /// `POST /v1/jobs/{id}:cancel`.
    #[cfg(target_os = "linux")]
    pub fn cancel(&self, id: &str) -> Reply {
        self.job_post(&format!("/v1/jobs/{id}:cancel"), &json!({}))
    }

    /// `GET path` with the client token.
    pub fn get(&self, path: &str) -> Value {
        self.client().get(path).unwrap().body
    }

    /// The entry of `host` in `GET /v1/hosts`.
    pub fn host(&self, host: &str) -> Value {
        let listing = self.get("/v1/hosts");
        let hosts = listing["hosts"].as_array().unwrap();
        let found = hosts.iter().find(|entry| entry["id"] == host);
        found
            .unwrap_or_else(|| panic!("{host} is not listed: {listing}"))
            .clone()
    }
}

/// A pool that books a host as 4 CPUs and 4 GiB and asks only that it runs Linux on
/// `x86_64` (the hosts of these tests): a machine that offers more joins it, and the jobs
/// placed on it book up to that shape.
#[cfg(target_os = "linux")]
pub const POOL_RUNS_TOML: &str = r#"
name = "macs"
class = "mac"
max_machines = 4

[shape]
cpu_millis = 4000
memory_bytes = 4294967296

[capabilities]
os = "linux"
arch = "x86_64"
"#;

/// [`POOL_RUNS_TOML`] with the shortest heartbeat interval a pool takes, 250 ms (and a grace of a
/// minute): a server holds the reply of a quiet heartbeat for up to that long, so the tests that
/// beat many times against a real server hold each quiet reply for 250 ms and not for 5 s.
#[cfg(target_os = "linux")]
pub const POOL_RUNS_QUICK_TOML: &str = r#"
heartbeat_interval = "250ms"
grace = "1m"
name = "macs"
class = "mac"
max_machines = 4

[shape]
cpu_millis = 4000
memory_bytes = 4294967296

[capabilities]
os = "linux"
arch = "x86_64"
"#;

/// Opens the waits of an agent one at a time.
struct Gate {
    slept: Sender<Duration>,
    go: Receiver<Wake>,
}

/// How long a test waits for the agent, and the agent's gate for the test, before the
/// test fails. It is a guard against a hang (a regression that leaves one side waiting
/// for ever would otherwise stall the whole run), never an expectation: a healthy side
/// answers within milliseconds and the tests assert on what was said, not on how soon.
const HANG_GUARD: Duration = Duration::from_secs(120);

/// The most waits [`Agent::stop_draining`] lets a drain ask for: far more heartbeats than a
/// drain that hands over what it owes takes, so a guard against one that never ends.
#[cfg(target_os = "linux")]
const DRAIN_WAITS_MAX: usize = 100;

impl Sleeper for Gate {
    fn sleep(&mut self, duration: Duration) -> Wake {
        let _ = self.slept.send(duration);
        match self.go.recv_timeout(HANG_GUARD) {
            Ok(wake) => wake,
            Err(RecvTimeoutError::Disconnected) => Wake::Stop,
            Err(RecvTimeoutError::Timeout) => {
                panic!("the test never opened the agent's wait of {duration:?}")
            }
        }
    }
}

/// The connector of the dispatch poll's transports, when a test gives one.
type Dispatch = Arc<dyn Connector + Send + Sync>;

/// An agent running on a thread, held at each of its waits until the test lets it go.
pub struct Agent {
    slept: Receiver<Duration>,
    go: Sender<Wake>,
    handle: JoinHandle<Ran>,
    #[cfg_attr(
        not(target_os = "linux"),
        expect(
            dead_code,
            reason = "read by `worker`, which only the Linux container tests call"
        )
    )]
    worker: Receiver<Handle>,
}

impl Agent {
    /// Runs the agent of `host` against `url`, as the host `--host-id` in `extra` names, with
    /// the certificate and key `identities` issues it, and `extra` flags. It uses the real
    /// transport, through `connector`, and a machine whose runtime is in memory.
    pub fn spawn(
        url: String,
        identities: Identities,
        extra: &[&str],
        host: fn() -> Host,
        connector: impl Connector + Send + 'static,
    ) -> Self {
        let machine = Arc::new(FakeMachine::new());
        Self::spawn_on(url, identities, extra, host, connector, machine)
    }

    /// [`Agent::spawn`] over `machine`, which the test keeps a handle to.
    pub fn spawn_on(
        url: String,
        identities: Identities,
        extra: &[&str],
        host: fn() -> Host,
        connector: impl Connector + Send + 'static,
        machine: Arc<FakeMachine>,
    ) -> Self {
        Self::launch(url, identities, extra, host, connector, machine, false)
    }

    /// [`Agent::spawn_on`] over any machine, with `extra` exactly as given: a start that names
    /// no runtime flag is a crun start (the Linux build's runtime), not the agent that runs no
    /// job.
    #[cfg(target_os = "linux")]
    pub fn spawn_machine_defaulted(
        url: String,
        identities: Identities,
        extra: &[&str],
        host: fn() -> Host,
        connector: impl Connector + Send + 'static,
        machine: Arc<dyn Machine>,
    ) -> Self {
        Self::launch(url, identities, extra, host, connector, machine, true)
    }

    /// [`Agent::spawn_on`] with the connector of the dispatch poll's transports given: the
    /// heartbeat loop uses `connector`, and the poller makes its own through `dispatch`.
    #[cfg(target_os = "linux")]
    pub fn spawn_polling(
        url: String,
        identities: Identities,
        extra: &[&str],
        host: fn() -> Host,
        connectors: (
            impl Connector + Send + 'static,
            Arc<dyn Connector + Send + Sync>,
        ),
        machine: Arc<FakeMachine>,
    ) -> Self {
        let (connector, dispatch) = connectors;
        let args = Self::flags(url, &identities, extra);
        Self::run_args(args, host, (connector, Some(dispatch)), machine, false)
    }

    /// [`Agent::spawn`] with the certificate of the host `certified` and not of the host
    /// `--host-id` names, as an agent that holds another host's pair would say hello.
    pub fn spawn_certified_as(
        certified: &str,
        url: String,
        identities: Identities,
        extra: &[&str],
        host: fn() -> Host,
        connector: impl Connector + Send + 'static,
    ) -> Self {
        let args = Self::flags_of(certified, url, &identities, extra);
        let machine = Arc::new(FakeMachine::new());
        Self::run_args(args, host, (connector, None), machine, false)
    }

    /// The command line of an agent of `url`: the server, the pool (`macs` unless `extra`
    /// names one), the certificate, key and trusted server certificate of the host that
    /// `--host-id` in `extra` names, and `extra`.
    fn flags(url: String, identities: &Identities, extra: &[&str]) -> Vec<String> {
        let host = extra
            .iter()
            .position(|flag| *flag == "--host-id")
            .and_then(|at| extra.get(at + 1))
            .expect("an agent of a real server names its host with --host-id");
        Self::flags_of(host, url, identities, extra)
    }

    /// [`Agent::flags`] with the pair of the host `certified`.
    fn flags_of(
        certified: &str,
        url: String,
        identities: &Identities,
        extra: &[&str],
    ) -> Vec<String> {
        let mut args: Vec<String> = vec!["--server".into(), url];
        args.extend(identities.flags(certified));
        if !extra.contains(&"--pool") {
            args.extend(["--pool".to_owned(), "macs".to_owned()]);
        }
        args.extend(extra.iter().map(|flag| (*flag).to_owned()));
        args
    }

    fn launch(
        url: String,
        identities: Identities,
        extra: &[&str],
        host: fn() -> Host,
        connector: impl Connector + Send + 'static,
        machine: Arc<dyn Machine>,
        defaulted: bool,
    ) -> Self {
        let args = Self::flags(url, &identities, extra);
        Self::run_args(args, host, (connector, None), machine, defaulted)
    }

    fn run_args(
        args: Vec<String>,
        host: fn() -> Host,
        connectors: (impl Connector + Send + 'static, Option<Dispatch>),
        machine: Arc<dyn Machine>,
        defaulted: bool,
    ) -> Self {
        let (connector, dispatch) = connectors;
        let (tell, worker) = channel();
        let (slept, waits) = channel();
        let (go, gate) = channel();
        let handle = thread::spawn(move || {
            let args: Vec<&str> = args.iter().map(String::as_str).collect();
            let mut sleeper = Gate { slept, go: gate };
            let hook = move |worker: Handle| {
                let _ = tell.send(worker);
            };
            let jobs = (machine, Some(&hook as &dyn Fn(Handle)));
            if let Some(dispatch) = dispatch {
                let dispatch: &(dyn Connector + Sync) = &*dispatch;
                let connectors = (&connector as &dyn Connector, dispatch);
                return run_on_polling(&args, &host(), connectors, &mut sleeper, jobs);
            }
            let run = if defaulted { run_on_defaulted } else { run_on };
            run(&args, &host(), &connector, &mut sleeper, &mut Lowest, jobs)
        });
        Self {
            slept: waits,
            go,
            handle,
            worker,
        }
    }

    /// The handle to the agent's job worker, once it has started: an agent started with
    /// `--container-bin` has one before its first hello.
    #[cfg(target_os = "linux")]
    pub fn worker(&self) -> Handle {
        self.worker
            .recv_timeout(HANG_GUARD)
            .expect("the agent started no job worker")
    }

    /// The handle to the agent's job worker, or `Err` when the agent ended without one.
    #[cfg(target_os = "linux")]
    pub fn try_worker(&self) -> Result<Handle, ()> {
        self.worker.recv_timeout(HANG_GUARD).map_err(|_| ())
    }

    /// Delivers a stop request, as a signal would, without waiting for the agent to end.
    #[cfg(target_os = "linux")]
    pub fn signal(&self) {
        self.go.send(Wake::Stop).unwrap();
    }

    /// Delivers a replace request, as SIGHUP to the main process would (the update hook's
    /// hand-over in place), without waiting for the agent to end.
    #[cfg(target_os = "linux")]
    pub fn replace(&self) {
        self.go.send(Wake::Replace).unwrap();
    }

    /// Waits until the agent has done its next exchange and returns the wait it asks for.
    pub fn next_wait(&self) -> Duration {
        self.slept
            .recv_timeout(HANG_GUARD)
            .expect("the agent ended, or said nothing for a long time, before it waited")
    }

    /// Lets the agent's current wait pass.
    pub fn elapse(&self) {
        self.go.send(Wake::Elapsed).unwrap();
    }

    /// Asks the agent to stop, as a signal would, and returns what it printed once it ends.
    /// It opens no wait the agent asks for after the stop: an agent with a job worker drains,
    /// and its drain asks for a wait while the worker still holds a job (one whose cleanup
    /// goes on off the worker included) or owes the server a result or a retired job id. A
    /// test that stops such an agent lets the drain's waits pass with `Agent::stop_draining`
    /// (Linux), or waits with `jobs::freed` first when no stop of a job can reach the worker
    /// after it dropped the job (a stop that does leaves a retired id that only a heartbeat
    /// clears).
    pub fn stop(self) -> Ran {
        self.go.send(Wake::Stop).unwrap();
        self.handle.join().unwrap()
    }

    /// Asks the agent to stop, as a signal would, and lets each wait of its drain pass until
    /// it ends; returns what it printed and the waits it asked for after the stop. A drain
    /// beats again while the worker owes the server something (a result, or a retired job id
    /// not yet acknowledged), so how many waits it asks for is the agent's to decide: the
    /// test answers each one and never races one. The bound on their number only ends a
    /// drain that would go on for ever.
    #[cfg(target_os = "linux")]
    pub fn stop_draining(self) -> (Ran, Vec<Duration>) {
        self.drain_from(Wake::Stop)
    }

    /// Lets the wait the agent is in pass, and then each wait it asks for, until it ends;
    /// returns what it printed and the waits it asked for after the one it was in. It is how
    /// a test ends an agent that is already draining (after [`Agent::signal`]): a drain beats
    /// again while the worker holds a job or owes the server a result or a retired job id,
    /// and a retired id can come from a stop the dispatch poll hands the worker on a thread
    /// of its own, after the job was dropped, which only the next heartbeat's reply
    /// acknowledges. So how many waits the drain asks for is the agent's to decide, and the
    /// test answers each one; the bound on their number only ends a drain that would go on
    /// for ever.
    #[cfg(target_os = "linux")]
    pub fn drain_out(self) -> (Ran, Vec<Duration>) {
        self.drain_from(Wake::Elapsed)
    }

    /// Wakes the agent's current wait with `first`, then lets each wait it asks for pass until
    /// it ends ([`Agent::stop_draining`], [`Agent::drain_out`]).
    #[cfg(target_os = "linux")]
    fn drain_from(self, first: Wake) -> (Ran, Vec<Duration>) {
        self.go.send(first).unwrap();
        let mut waits = Vec::new();
        loop {
            match self.slept.recv_timeout(HANG_GUARD) {
                Ok(wait) => {
                    waits.push(wait);
                    assert!(waits.len() <= DRAIN_WAITS_MAX, "the drain never ended");
                    self.go.send(Wake::Elapsed).unwrap();
                }
                // The agent's thread has ended, and its gate with it.
                Err(RecvTimeoutError::Disconnected) => break,
                Err(RecvTimeoutError::Timeout) => {
                    panic!("the agent neither ended nor waited while it drained")
                }
            }
        }
        (self.handle.join().unwrap(), waits)
    }

    /// Waits for an agent that ends by itself.
    pub fn finish(self) -> Ran {
        self.handle.join().unwrap()
    }
}

/// Sends every post to whatever address the test names last, so the agent follows a server
/// that restarted on another port.
#[derive(Clone)]
pub struct Redirect(pub Arc<Mutex<String>>);

struct Redirected {
    to: Arc<Mutex<String>>,
    login: Login,
    ca_cert: Option<PathBuf>,
}

impl Connector for Redirect {
    fn connect(
        &self,
        _server: &str,
        login: &Login,
        ca_cert: Option<&Path>,
    ) -> Result<Box<dyn Transport>, ClientError> {
        Ok(Box::new(Redirected {
            to: self.0.clone(),
            login: login.clone(),
            ca_cert: ca_cert.map(Path::to_owned),
        }))
    }
}

impl Transport for Redirected {
    fn post(&mut self, path: &str, body: &Value) -> Result<Answer, String> {
        let url = self.to.lock().unwrap().clone();
        Dialer
            .connect(&url, &self.login, self.ca_cert.as_deref())
            .map_err(|err| err.to_string())
            .and_then(|mut transport| transport.post(path, body))
    }
}

/// Says in every hello that the agent speaks these majors instead of its own, as an agent
/// of another version would, so a real server refuses it.
pub struct OtherMajors(pub ProtocolRange);

struct Rewriting {
    inner: Box<dyn Transport>,
    majors: ProtocolRange,
}

impl Connector for OtherMajors {
    fn connect(
        &self,
        server: &str,
        login: &Login,
        ca_cert: Option<&Path>,
    ) -> Result<Box<dyn Transport>, ClientError> {
        let inner = Dialer.connect(server, login, ca_cert)?;
        Ok(Box::new(Rewriting {
            inner,
            majors: self.0,
        }))
    }
}

impl Transport for Rewriting {
    fn post(&mut self, path: &str, body: &Value) -> Result<Answer, String> {
        let mut body = body.clone();
        body["protocol"] = json!({ "min": self.majors.min, "max": self.majors.max });
        self.inner.post(path, &body)
    }
}

/// Counts the heartbeats the agent posts.
#[derive(Clone, Default)]
#[cfg(target_os = "linux")]
pub struct Counting(pub Arc<std::sync::atomic::AtomicUsize>);

#[cfg(target_os = "linux")]
struct Counted {
    inner: Box<dyn Transport>,
    beats: Arc<std::sync::atomic::AtomicUsize>,
}

#[cfg(target_os = "linux")]
impl Connector for Counting {
    fn connect(
        &self,
        server: &str,
        login: &Login,
        ca_cert: Option<&Path>,
    ) -> Result<Box<dyn Transport>, ClientError> {
        let inner = Dialer.connect(server, login, ca_cert)?;
        Ok(Box::new(Counted {
            inner,
            beats: self.0.clone(),
        }))
    }
}

#[cfg(target_os = "linux")]
impl Transport for Counted {
    fn post(&mut self, path: &str, body: &Value) -> Result<Answer, String> {
        let beat = usize::from(path == HEARTBEAT_PATH);
        self.beats
            .fetch_add(beat, std::sync::atomic::Ordering::SeqCst);
        self.inner.post(path, body)
    }
}

/// Records the body of every answer, so a test can look for what must not be printed.
#[derive(Clone, Default)]
pub struct Spy(pub Arc<Mutex<Vec<Value>>>);

struct Spying {
    inner: Box<dyn Transport>,
    seen: Arc<Mutex<Vec<Value>>>,
}

impl Connector for Spy {
    fn connect(
        &self,
        server: &str,
        login: &Login,
        ca_cert: Option<&Path>,
    ) -> Result<Box<dyn Transport>, ClientError> {
        let inner = Dialer.connect(server, login, ca_cert)?;
        Ok(Box::new(Spying {
            inner,
            seen: self.0.clone(),
        }))
    }
}

impl Transport for Spying {
    fn post(&mut self, path: &str, body: &Value) -> Result<Answer, String> {
        let answer = self.inner.post(path, body);
        if let Ok(answer) = &answer {
            self.seen.lock().unwrap().push(answer.body.clone());
        }
        answer
    }
}

/// Records the body of every heartbeat the agent posts.
#[derive(Clone, Default)]
#[cfg(target_os = "linux")]
pub struct Recorder(pub Arc<Mutex<Vec<Value>>>);

#[cfg(target_os = "linux")]
struct Recording {
    inner: Box<dyn Transport>,
    posted: Arc<Mutex<Vec<Value>>>,
}

#[cfg(target_os = "linux")]
impl Connector for Recorder {
    fn connect(
        &self,
        server: &str,
        login: &Login,
        ca_cert: Option<&Path>,
    ) -> Result<Box<dyn Transport>, ClientError> {
        let inner = Dialer.connect(server, login, ca_cert)?;
        Ok(Box::new(Recording {
            inner,
            posted: self.0.clone(),
        }))
    }
}

#[cfg(target_os = "linux")]
impl Transport for Recording {
    fn post(&mut self, path: &str, body: &Value) -> Result<Answer, String> {
        if path == HEARTBEAT_PATH {
            self.posted.lock().unwrap().push(body.clone());
        }
        self.inner.post(path, body)
    }
}

/// The heartbeat interval of the quick pools ([`POOL_RUNS_QUICK_TOML`], [`POOL_QUOTA_TOML`]):
/// the server holds the reply of a quiet heartbeat for up to the interval, and the default
/// 5 s would hold each quiet beat of a test that long.
#[cfg(target_os = "linux")]
pub const QUICK_INTERVAL: Duration = Duration::from_millis(250);

/// The pool of an agent that bounds its runs' disk: it names the quota capability, so a host
/// joins it only by reporting one, and books 4 GiB for each host.
#[cfg(target_os = "linux")]
pub const POOL_QUOTA_TOML: &str = r#"
heartbeat_interval = "250ms"
grace = "1m"
name = "macs"
class = "mac"
max_machines = 4

[shape]
cpu_millis = 4000
memory_bytes = 4294967296
disk_bytes = 4294967296

[capabilities]
os = "linux"
arch = "x86_64"
scratch-quota = "project"
"#;
