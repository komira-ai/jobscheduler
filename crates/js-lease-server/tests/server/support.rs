//! What the tests share: scratch directories, flags, a running server and a small
//! HTTP/1.1 client.

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use js_jobs::RandomIds;
use js_lease_server::{
    Cli, Config, Limits, Running, SharedClock, StartupError, TickHandle, Ticker, channel_ticker,
    start_with_checks,
};
use js_state::Store;
use js_testkit::dir::TestDir;
use js_types::{ManualClock, Timestamp};
use serde_json::Value;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;

use crate::host_certs_support::{Client, Identity, Spec, shared_ca};

use crate::agents_support::POOL;
use crate::store_support::{sqlite_line, store_file};

/// The wall time every test clock starts at.
pub const T0: u64 = 1_000_000;

/// The bearer token of the test servers.
pub const TOKEN: &str = "test-token-0123456789-abcdefghijkl";

/// A directory under the target directory that holds one test's files and is removed
/// when the test ends.
pub struct Scratch {
    pub dir: PathBuf,
    _owner: TestDir,
}

impl Scratch {
    /// A new, empty directory named for `name`. Tests run side by side, so a name that two
    /// tests use must not be the same directory: every call gets a directory of its own.
    pub fn new(name: &str) -> Self {
        let owner = TestDir::under(
            Path::new(env!("CARGO_TARGET_TMPDIR")).join("js-lease-server"),
            name,
        );
        Self {
            dir: owner.path().to_path_buf(),
            _owner: owner,
        }
    }

    pub fn path(&self, name: &str) -> PathBuf {
        self.dir.join(name)
    }

    /// Writes `text` to the file `name` with `mode` and returns its path.
    pub fn write(&self, name: &str, text: &str, mode: u32) -> PathBuf {
        let path = self.path(name);
        fs::write(&path, text).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(mode)).unwrap();
        path
    }

    pub fn state(&self) -> PathBuf {
        self.path("leases.toml")
    }
}

/// Asserts that two scratch directories made under one name are two directories: the
/// second one's set-up does not remove the first one's files and dropping the second does
/// not remove the first. It catches a path named by the test alone, which two tests of
/// one name, or two runs of one test binary at once, would share and delete under each
/// other.
#[test]
fn scratches_of_one_name_are_separate_and_each_removes_only_itself() {
    let first = Scratch::new("same-name");
    first.write("f", "one", 0o600);
    let second = Scratch::new("same-name");
    assert_ne!(first.path("f"), second.path("f"));
    assert!(
        first.path("f").exists(),
        "a second scratch removed the first"
    );
    second.write("f", "two", 0o600);
    let kept = first.path("f");
    drop(second);
    assert_eq!(fs::read(kept).unwrap(), b"one");
}

/// Everything any test's server has logged on a thread with no capture of its own,
/// through [`quiet_logs`]'s subscriber.
static EVERYTHING: std::sync::Mutex<Vec<u8>> = std::sync::Mutex::new(Vec::new());

/// A writer into [`EVERYTHING`].
struct Everything;

impl std::io::Write for Everything {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        EVERYTHING.lock().unwrap().extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Installs the process-wide subscriber, so the log calls of the server run (a call with
/// no subscriber skips evaluating its fields) and so a line logged from any thread,
/// the pool for blocking calls included, can be read back with [`logged_with`]. A test
/// that starts a [`LogCapture`] reads its own thread's lines there instead.
pub fn quiet_logs() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let _ = tracing_subscriber::fmt()
            .with_ansi(false)
            .with_writer(|| Everything)
            .try_init();
    });
}

/// The lines logged by the process-wide subscriber that contain `needle`. Tests run side
/// by side, so a test names something only it logs (a host id of its own).
pub fn logged_with(needle: &str) -> Vec<String> {
    let all = EVERYTHING.lock().unwrap();
    String::from_utf8_lossy(&all)
        .lines()
        .filter(|line| line.contains(needle))
        .map(str::to_string)
        .collect()
}

/// The flags every test server gets: ephemeral loopback port, a first boot, an owner-only
/// token file, and the pool the hosts that run `js-agent` register into ([`POOL`], in
/// `agent-pool.toml`; a test may write another pool there before the server starts). No
/// host has registered, so the server lists none until a hello.
pub fn base_args(scratch: &Scratch) -> Vec<OsString> {
    let pool = scratch.write("agent-pool.toml", POOL, 0o644);
    let token = scratch.write("token", TOKEN, 0o600);
    let mut args: Vec<OsString> = vec!["js-lease-server".into()];
    let flags = [
        ("--listen", "127.0.0.1:0".into()),
        ("--state-file", scratch.state().into_os_string()),
        ("--boot", "initialise".into()),
        ("--token-file", token.into_os_string()),
        ("--agent-pool-config", pool.into_os_string()),
    ];
    for (flag, value) in flags {
        args.push(flag.into());
        args.push(value);
    }
    args
}

/// `base_args` without its `--agent-pool-config`: no source of hosts, which the server
/// refuses; for the tests of that refusal and of the flags that need the pool file.
pub fn without_agent_pool(scratch: &Scratch) -> Vec<OsString> {
    let mut args = base_args(scratch);
    let at = args
        .iter()
        .position(|arg| arg == "--agent-pool-config")
        .unwrap();
    args.drain(at..at + 2);
    args
}

/// `base_args` with `extra` flags after them. A flag that appears twice takes the later
/// value only for options clap allows to repeat, so tests use `replace` for those.
pub fn args_with(scratch: &Scratch, extra: &[&str]) -> Vec<OsString> {
    let mut args = base_args(scratch);
    args.extend(extra.iter().map(OsString::from));
    args
}

/// `base_args` with the value of `flag` replaced.
pub fn replace(mut args: Vec<OsString>, flag: &str, value: impl Into<OsString>) -> Vec<OsString> {
    let at = args.iter().position(|arg| arg == flag).unwrap();
    args[at + 1] = value.into();
    args
}

/// Checks `args` as the program does.
pub fn config(args: Vec<OsString>) -> Result<Config, StartupError> {
    Config::from_cli(Cli::try_parse_from(args).unwrap())
}

/// A running test server with its clock and ticker.
pub struct Harness {
    pub running: Running,
    pub clock: ManualClock,
    pub ticks: TickHandle,
    /// Steps the pool checks of an elastic pool; a server without one ignores it.
    pub checks: TickHandle,
    pub scratch: Scratch,
}

impl Harness {
    /// A server on the base flags.
    pub async fn new(name: &str) -> Self {
        let scratch = Scratch::new(name);
        let args = base_args(&scratch);
        Self::with(scratch, args).await
    }

    /// A server on `args`.
    pub async fn with(scratch: Scratch, args: Vec<OsString>) -> Self {
        Self::with_ids(scratch, args, Arc::new(RandomIds)).await
    }

    /// A server on `args` whose job store and Postgres store read `store_clock`, in place of
    /// the harness's clock: the times they stamp, and the moment of each call they make, are
    /// the clock's.
    pub async fn with_store_clock(
        scratch: Scratch,
        args: Vec<OsString>,
        store_clock: Arc<dyn js_state::Clock>,
    ) -> Self {
        let clock = ManualClock::new(Timestamp::from_millis(T0));
        let tls = names_tls(&args);
        let config = config(args)
            .unwrap()
            .with_job_sources(store_clock, Arc::new(RandomIds));
        Self::over_at(scratch, config, clock, tls).await
    }

    /// A server on `args` whose job store mints its ids from `ids`.
    pub async fn with_ids(
        scratch: Scratch,
        args: Vec<OsString>,
        ids: Arc<dyn js_jobs::IdSource>,
    ) -> Self {
        let clock = ManualClock::new(Timestamp::from_millis(T0));
        // The job store reads the harness's clock too, so a cordon's row lapses, and a row's
        // times are stamped, at the time the test moves the server to.
        let reads = Arc::new(StoreReads(clock.clone()));
        let tls = names_tls(&args);
        let config = config(args).unwrap().with_job_sources(reads, ids);
        Self::over_at(scratch, config, clock, tls).await
    }

    /// A server on `args` whose job store mints its ids from `ids`, over a store whose notices
    /// from other servers it does not listen to ([`Config::without_notices`]): what it finds of
    /// their writes, it finds at its own ticks, rechecks and heartbeats.
    pub async fn deaf_with_ids(
        scratch: Scratch,
        args: Vec<OsString>,
        ids: Arc<dyn js_jobs::IdSource>,
    ) -> Self {
        let clock = ManualClock::new(Timestamp::from_millis(T0));
        let reads = Arc::new(StoreReads(clock.clone()));
        let tls = names_tls(&args);
        let config = config(args).unwrap().with_job_sources(reads, ids);
        Self::over_at(scratch, config.without_notices(), clock, tls).await
    }

    /// A server on the base flags with these connection limits.
    pub async fn limited(name: &str, limits: Limits) -> Self {
        let scratch = Scratch::new(name);
        let config = config(base_args(&scratch)).unwrap().with_limits(limits);
        Self::over(scratch, config).await
    }

    /// A server on `config`.
    pub async fn over(scratch: Scratch, config: Config) -> Self {
        let clock = ManualClock::new(Timestamp::from_millis(T0));
        Self::over_at(scratch, config, clock, true).await
    }

    /// A server on `config` whose stores read the harness's clock, as [`Harness::with`]'s do:
    /// the times the store stamps and the server's are one clock's.
    pub async fn over_on_one_clock(scratch: Scratch, config: Config) -> Self {
        let clock = ManualClock::new(Timestamp::from_millis(T0));
        let reads = Arc::new(StoreReads(clock.clone()));
        let config = config.with_job_sources(reads, Arc::new(RandomIds));
        Self::over_at(scratch, config, clock, true).await
    }

    /// A server on `config`, on `clock`. `tls` says whether the server may be on TLS: false
    /// for a server started on flags that name no TLS files, whose scratch directory may
    /// still hold the files of a server that was (a restart over them), true when the
    /// files `scratch` holds are to say.
    async fn over_at(scratch: Scratch, config: Config, clock: ManualClock, tls: bool) -> Self {
        quiet_logs();
        let (ticks, ticker) = channel_ticker();
        let (checks, check_ticker) = channel_ticker();
        let shared = SharedClock::new(clock.clone());
        let running = start_with_checks(config, shared, ticker, check_ticker)
            .await
            .unwrap();
        trust_server_of(&scratch, &running, tls);
        Self {
            running,
            clock,
            ticks,
            checks,
            scratch,
        }
    }

    pub fn addr(&self) -> std::net::SocketAddr {
        self.running.addr()
    }

    /// A TLS client of the server's listener that presents `identity`, or no certificate. The
    /// server must have been started with the agent TLS flags
    /// ([`crate::agents_support::agent_tls_flags`]).
    pub fn client(&self, identity: Option<Identity>) -> Client {
        client_at(self.addr(), identity)
    }

    /// An authenticated request.
    pub async fn call(&self, method: &str, path: &str, body: Option<&Value>) -> Reply {
        let body = body.map(|body| body.to_string().into_bytes());
        request(self.addr(), method, path, Some(TOKEN), body.as_deref()).await
    }
}

/// The certificate each TLS server of the tests presents, by the address it listens on: what
/// a client of that address trusts. A server started with the agent flags
/// ([`crate::agents_support::agent_tls_flags`]) is on TLS, so [`request`] reaches it over TLS.
static TRUSTED: std::sync::Mutex<BTreeMap<std::net::SocketAddr, String>> =
    std::sync::Mutex::new(BTreeMap::new());

/// Records the server certificate of `running` for every address it serves over TLS, when the
/// files `scratch` holds say that the server was started with the agent TLS flags, and forgets
/// as TLS servers the addresses it serves plain (a port an earlier TLS server had).
fn trust_server_of(scratch: &Scratch, running: &Running, tls: bool) {
    let addrs = [
        Some(running.addr()),
        running.agent_addr(),
        running.job_addr(),
    ];
    let addrs = addrs.into_iter().flatten().collect::<Vec<_>>();
    match tls {
        true => trust_addrs(scratch, &addrs),
        false => forget_addrs(&addrs),
    }
    // The readiness route and the metrics are plain HTTP whatever the other ports speak.
    let plain = [running.ready_addr(), running.metrics_addr()];
    forget_addrs(&plain.into_iter().flatten().collect::<Vec<_>>());
}

/// Whether `args` name the TLS files of a server (`--tls-cert`).
fn names_tls(args: &[OsString]) -> bool {
    args.iter().any(|arg| arg == "--tls-cert")
}

/// Records `addr`, which a program started on `args` (the program in a child process)
/// listens on, as a TLS server whose certificate is the file `--tls-cert` names in `args`,
/// and forgets it as one when `args` name no certificate. The system can give the program a
/// port an earlier TLS server of this test binary had, which must not stay a TLS one.
pub fn trust_program(args: &[OsString], addr: std::net::SocketAddr) {
    let cert = args
        .iter()
        .position(|arg| arg == "--tls-cert")
        .and_then(|at| args.get(at + 1))
        .map(|path| fs::read_to_string(path).unwrap());
    let mut trusted = TRUSTED.lock().unwrap();
    match cert {
        Some(cert) => trusted.insert(addr, cert),
        None => trusted.remove(&addr),
    };
}

/// Forgets each of `addrs` as a TLS server: a plain server is there now.
pub fn forget_addrs(addrs: &[std::net::SocketAddr]) {
    let mut trusted = TRUSTED.lock().unwrap();
    for addr in addrs {
        trusted.remove(addr);
    }
}

/// Records, for each of `addrs`, the server certificate `scratch` holds when the files say a
/// server was started there with the agent TLS flags, and forgets the address otherwise (a
/// port an earlier server had is no longer a TLS one). For a server in a child process, whose
/// addresses the test reads from its output.
pub fn trust_addrs(scratch: &Scratch, addrs: &[std::net::SocketAddr]) {
    let cert = fs::read_to_string(scratch.path("test-only-cert.pem"));
    let tls = cert.is_ok() && scratch.path("hostkeeper-ca.pem").exists();
    let mut trusted = TRUSTED.lock().unwrap();
    for addr in addrs.iter().copied() {
        // A port of an earlier server that a plain server now has is no longer a TLS one.
        match (&cert, tls) {
            (Ok(cert), true) => trusted.insert(addr, cert.clone()),
            _ => trusted.remove(&addr),
        };
    }
}

/// The server certificate a client of `addr` trusts, when `addr` is a TLS server of the tests.
pub fn trusted(addr: std::net::SocketAddr) -> Option<String> {
    TRUSTED.lock().unwrap().get(&addr).cloned()
}

/// A TLS client of the server at `addr` that presents `identity`, or no certificate. The server
/// must have been started with the agent TLS flags
/// ([`crate::agents_support::agent_tls_flags`]).
pub fn client_at(addr: std::net::SocketAddr, identity: Option<Identity>) -> Client {
    let trusted = trusted(addr).expect("the server was started with the agent TLS flags");
    Client {
        addr,
        trusted,
        identity,
        tls12: false,
    }
}

/// A TLS client of the server at `addr` that presents the host certificate of `host`.
pub fn host_client_at(addr: std::net::SocketAddr, host: &str) -> Client {
    client_at(addr, Some(shared_ca().issue(&Spec::host(host))))
}

/// The host an agent-API call is for: the host of `/v1/hosts/<host>`, or the `host_id` of
/// the body of a message to `/v1/agent/`. A name that is no host id, and a body that names
/// none, give the host `unnamed-host`, whose certificate the call presents, so that the server
/// refuses the message itself and not the handshake. `None` for every other call (a client's).
pub fn host_of_call(path: &str, body: Option<&[u8]>) -> Option<String> {
    let named = if let Some(rest) = path.strip_prefix("/v1/hosts/") {
        rest.split(['/', '?', ':']).next().map(str::to_owned)
    } else if path.starts_with("/v1/agent/") {
        let body = body.and_then(|body| serde_json::from_slice::<Value>(body).ok());
        body.and_then(|body| body["host_id"].as_str().map(str::to_owned))
    } else {
        return None;
    };
    let valid = named.filter(|host| js_types::HostId::new(host).is_ok());
    Some(valid.unwrap_or_else(|| "unnamed-host".to_owned()))
}

/// Both halves of a connection the tests read and write, plain or TLS.
pub trait Duplex: AsyncRead + AsyncWrite + Unpin + Send {}

impl<T: AsyncRead + AsyncWrite + Unpin + Send> Duplex for T {}

/// A new connection to `addr` for the call `method path` with `body`: over TLS presenting the
/// host certificate of the host an agent-API call is for when `addr` is a TLS server of the
/// tests, otherwise a plain one.
pub async fn connect_for(
    addr: std::net::SocketAddr,
    path: &str,
    body: Option<&[u8]>,
) -> Box<dyn Duplex> {
    let Some(trusted) = trusted(addr) else {
        return Box::new(TcpStream::connect(addr).await.unwrap());
    };
    let identity = host_of_call(path, body).map(|host| shared_ca().issue(&Spec::host(&host)));
    let client = Client {
        addr,
        trusted,
        identity,
        tls12: false,
    };
    let stream = client.open(&client.connector()).await;
    Box::new(stream.unwrap_or_else(|error| panic!("{path}: {error}")))
}

/// What a request got back.
#[derive(Debug)]
pub struct Reply {
    pub status: u16,
    /// The status line and headers, in lower case.
    pub head: String,
    pub body: String,
}

impl Reply {
    pub fn json(&self) -> Value {
        serde_json::from_str(&self.body).unwrap()
    }
}

/// Sends one HTTP/1.1 request over a new connection ([`connect_for`]) and reads the reply to
/// the end of the connection. `token` is the bearer of the call, or none; the agent routes
/// read no bearer, a host is known by the certificate the call presents.
pub async fn request(
    addr: std::net::SocketAddr,
    method: &str,
    path: &str,
    token: Option<&str>,
    body: Option<&[u8]>,
) -> Reply {
    let stream = connect_for(addr, path, body).await;
    exchange(stream, method, path, token, body).await
}

/// Sends one request over `stream` (plain or TLS) and reads the reply until the
/// server closes. A failed write or read after part of the reply was read keeps what
/// was read (a server that refuses a body over its limit closes without reading the
/// rest); one that leaves no reply at all fails the test with the error, so a lost
/// reply is not taken for a status of 0.
pub async fn exchange<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    method: &str,
    path: &str,
    token: Option<&str>,
    body: Option<&[u8]>,
) -> Reply {
    let authorization = token.map(|token| format!("Bearer {token}"));
    exchange_authorized(stream, method, path, authorization.as_deref(), body).await
}

/// Like [`exchange`], with the whole `Authorization` header value given.
pub async fn exchange_authorized<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    method: &str,
    path: &str,
    authorization: Option<&str>,
    body: Option<&[u8]>,
) -> Reply {
    let (raw, failed) = exchange_raw(stream, method, path, authorization, body).await;
    if let (true, Some(error)) = (raw.is_empty(), failed) {
        panic!("{method} {path}: no reply, the connection failed: {error}");
    }
    parse_reply(&raw)
}

/// Sends one HTTP/1.1 request over a new plain connection to a listener that is to refuse
/// it below HTTP (plain text sent to a TLS port), and reads what comes back to the end of
/// the connection, whatever error ends it: the reply, of status 0 when there was none.
pub async fn unanswered(addr: std::net::SocketAddr, method: &str, path: &str) -> Reply {
    let stream = TcpStream::connect(addr).await.unwrap();
    let (raw, _) = exchange_raw(stream, method, path, None, None).await;
    parse_reply(&raw)
}

/// Sends one request over `stream` and reads until the connection ends: the bytes read,
/// and the first error of the write, the flush and the read.
async fn exchange_raw<S: AsyncRead + AsyncWrite + Unpin>(
    mut stream: S,
    method: &str,
    path: &str,
    authorization: Option<&str>,
    body: Option<&[u8]>,
) -> (Vec<u8>, Option<std::io::Error>) {
    let mut head = format!("{method} {path} HTTP/1.1\r\nHost: test\r\nConnection: close\r\n");
    if let Some(value) = authorization {
        head.push_str(&format!("Authorization: {value}\r\n"));
    }
    let body = body.unwrap_or_default();
    head.push_str(&format!("Content-Length: {}\r\n\r\n", body.len()));
    let mut message = head.into_bytes();
    message.extend_from_slice(body);
    let sent = stream.write_all(&message).await;
    let flushed = stream.flush().await;
    let mut raw = Vec::new();
    let read = stream.read_to_end(&mut raw).await.map(drop);
    (raw, sent.and(flushed).and(read).err())
}

/// Splits a raw reply into status and body.
pub fn parse_reply(raw: &[u8]) -> Reply {
    let text = String::from_utf8_lossy(raw).into_owned();
    let (head, body) = text.split_once("\r\n\r\n").unwrap_or((&text, ""));
    let status = head
        .split_whitespace()
        .nth(1)
        .map_or(0, |code| code.parse().unwrap());
    Reply {
        status,
        head: head.to_ascii_lowercase(),
        body: body.to_string(),
    }
}

/// Starts a server on `config` with a ticker for its table and a ticker for pool checks
/// that nothing steps. Every test starts its server through [`start_with_checks`], so that
/// one copy of the generic start-up code runs all of what the tests start.
pub async fn start<T: Ticker>(
    config: Config,
    clock: SharedClock,
    ticker: T,
) -> Result<Running, StartupError> {
    let (_checks, check_ticker) = channel_ticker();
    start_with_checks(config, clock, ticker, check_ticker).await
}

/// What the server logs on the calling thread, kept as text until the capture is
/// dropped. A server started inside the test's own task logs on that thread, so a test
/// on the default (current thread) runtime sees all of it.
pub struct LogCapture {
    text: Arc<std::sync::Mutex<Vec<u8>>>,
    _scope: tracing::subscriber::DefaultGuard,
}

/// A writer into the shared buffer of a [`LogCapture`].
struct Lines(Arc<std::sync::Mutex<Vec<u8>>>);

impl std::io::Write for Lines {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl LogCapture {
    pub fn start() -> Self {
        let text = Arc::new(std::sync::Mutex::new(Vec::new()));
        let sink = text.clone();
        let subscriber = tracing_subscriber::fmt()
            .with_ansi(false)
            .with_writer(move || Lines(sink.clone()))
            .finish();
        Self {
            text,
            _scope: tracing::subscriber::set_default(subscriber),
        }
    }

    /// Everything logged so far.
    pub fn text(&self) -> String {
        String::from_utf8_lossy(&self.text.lock().unwrap()).into_owned()
    }
}

/// A lease file as the previous release wrote it, at term 1 holding these leases, each
/// `(sequence, state, host)`, all acquired at `T0` and ending 7200 seconds later. The server
/// reads no lease file now: a test writes one to show that it is left as it is.
pub fn lease_file(leases: &[(u64, &str, Option<&str>)]) -> String {
    let mut text = format!(
        "version = 1\nterm = 1\nnext_sequence = {}\nlease_count = {}\n",
        leases.len() + 1,
        leases.len()
    );
    for (sequence, state, host) in leases {
        text.push_str(&format!(
            "\n[[lease]]\nterm = 1\nsequence = {sequence}\nstate = \"{state}\"\n"
        ));
        if let Some(host) = host {
            text.push_str(&format!("host = \"{host}\"\n"));
        }
        text.push_str(&format!(
            "acquired_at_ms = {T0}\nexpires_at_ms = {end}\nends_at_ms = {end}\n",
            end = T0 + 7_200_000
        ));
    }
    text
}

/// Waits for `future`, failing the test instead of hanging it if the thing it waits
/// for never happens (a bound set high enough that no healthy machine reaches it; it is
/// not an assertion about how long anything takes).
pub async fn guard<F: std::future::Future>(future: F) -> F::Output {
    let bound = std::time::Duration::from_secs(30);
    match tokio::time::timeout(bound, future).await {
        Ok(output) => output,
        Err(_) => panic!("still waiting after {bound:?}: the awaited event never happened"),
    }
}

/// Waits for every labelled task under the same bound as [`guard`]. When the bound is
/// hit, the panic names the tasks that have not finished.
pub async fn guard_tasks(mut tasks: Vec<(&'static str, tokio::task::JoinHandle<()>)>) {
    let bound = std::time::Duration::from_secs(30);
    let waited = tokio::time::timeout(bound, async {
        for (_, task) in &mut tasks {
            task.await.unwrap();
        }
    })
    .await;
    if waited.is_err() {
        let pending: Vec<&str> = tasks
            .iter()
            .filter(|(_, task)| !task.is_finished())
            .map(|(name, _)| *name)
            .collect();
        panic!("still waiting after {bound:?}: unfinished tasks: {pending:?}");
    }
}

/// Yields to the runtime until `ready` holds, under the same hang guard as [`guard`].
pub async fn until(mut ready: impl FnMut() -> bool) {
    guard(async {
        while !ready() {
            tokio::task::yield_now().await;
        }
    })
    .await;
}

/// Asserts that two scratch directories made with one name are two directories, so tests
/// that run side by side and pick one name do not share files.
#[test]
fn scratch_directories_of_one_name_differ() {
    let (first, second) = (Scratch::new("same"), Scratch::new("same"));
    assert_ne!(first.dir, second.dir);
    first.write("mine", "x", 0o600);
    assert!(!second.path("mine").exists());
}

/// Where a server keeps its host bindings: in the files beside the lease
/// file, or in a SQLite state store with the dev flag (`--store`, `--allow-sqlite-store`).
/// A restart test that touches them runs in both.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kept {
    Files,
    Store,
}

impl Kept {
    /// Both, the files first.
    pub const BOTH: [Kept; 2] = [Kept::Files, Kept::Store];

    /// Where the server `h` keeps them.
    pub fn of(h: &Harness) -> Kept {
        match h.running.store() {
            Some(_) => Kept::Store,
            None => Kept::Files,
        }
    }

    /// `args` with, in the store, `--store` naming a SQLite store in `scratch` and the dev
    /// flag.
    pub fn args(self, scratch: &Scratch, mut args: Vec<OsString>) -> Vec<OsString> {
        if self == Kept::Store {
            let file = store_file(scratch, &sqlite_line(scratch));
            args.extend(["--store".into(), file.into_os_string()]);
            args.push("--allow-sqlite-store".into());
        }
        args
    }

    /// The `[server]` lines of a configuration file in this mode: none for the files, and for
    /// the store, `store` naming a SQLite store in `scratch` and `allow_sqlite_store`.
    pub fn keys(self, scratch: &Scratch) -> String {
        match self {
            Kept::Files => String::new(),
            Kept::Store => {
                let file = store_file(scratch, &sqlite_line(scratch));
                let file = crate::config_support::quoted(&file);
                format!("store = {file}\nallow_sqlite_store = true\n")
            }
        }
    }

    /// A scratch name of this mode: `name` for the files, with `_store` after it for the
    /// store, so the two runs of a test do not share a name.
    pub fn named(self, name: &str) -> String {
        match self {
            Kept::Files => name.to_owned(),
            Kept::Store => format!("{name}_store"),
        }
    }
}

/// What `h` keeps of its host bindings, as text: the file `<state file>.agents` (empty when
/// there is none), or, with a store, each key under `hosts/binding/` and its value, one per
/// line. A test reads it for a host id, a digest or a field.
pub fn kept_bindings(h: &Harness) -> String {
    kept(h, ".agents", "hosts/binding/")
}

fn kept(h: &Harness, suffix: &str, prefix: &str) -> String {
    let Some(store) = h.running.store() else {
        let mut path = h.scratch.state().into_os_string();
        path.push(suffix);
        return fs::read_to_string(PathBuf::from(path)).unwrap_or_default();
    };
    let rows = store.scan_prefix(prefix).unwrap().into_iter();
    let line = |(key, row): (String, js_state::Versioned)| {
        format!("{key} {}\n", String::from_utf8_lossy(&row.value))
    };
    rows.map(line).collect()
}

/// The harness's clock as the job store reads it: the time since the Unix epoch.
struct StoreReads(ManualClock);

impl js_state::Clock for StoreReads {
    fn now(&self) -> js_state::StoreTime {
        let millis = js_types::Clock::now(&self.0).millis();
        js_state::StoreTime::from_duration(Duration::from_millis(millis))
    }
}
