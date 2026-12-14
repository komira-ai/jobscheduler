//! `cargo xtask site-demo [--out <path>] [--bin-dir <dir>] [--port <n>] [--job-port <n>]`: records the
//! demonstration the home page of the documentation shows, the `text` block of [`PAGE`] that
//! [`recording`] reads. It builds the server and the client, starts the server on this machine with the
//! job service on, asks the job service for a GPU job and lists the jobs, and writes the transcript to
//! `--out` (default `target/demo.transcript` under `--root`, cargo's own directory of the workspace: a
//! build output, never a file of the source tree; the page's block is written by hand, and the tests
//! hold it to the verb). It needs cargo and free ports 7300 and 7301 on 127.0.0.1
//! (`--port 0` and `--job-port 0` let the server pick them; the transcript then shows the ports it
//! picked). No agent joins the pool, so no host could ever serve the job: the server refuses it as
//! `no-capable-host` (`js` exits 3) and records nothing, and the list is empty. Nothing the commands
//! print differs from run to run, so a new recording is the committed one word for word.
//!
//! The recording, in order: the pool file (a `#` line saying what it is, then the file), the command that
//! writes the token file, the server start (a command and no output), then `js job submit` with the
//! refusal it printed and `js job list` with the nothing it printed. The commands are the ones
//! [`commands`] builds and nothing else is typed in the transcript, so the test
//! `committed_transcript_shows_the_commands_this_verb_runs` compares them with the recording on
//! [`PAGE`], and a command changed here and not there fails it.
//!
//! The steps, each a piece with its own tests:
//! - [`build`] runs `cargo build --release -p js-lease-server -p js-cli` in the repository root, unless
//!   `--bin-dir` names a directory that already holds `js-lease-server` and `js`;
//! - the pool file and the token file are written into a scratch directory
//!   (`js_testkit::dir::TestDir`, removed on every way out, a failed run too);
//! - the server is started there (`js_testkit::reaped`: stopped and reaped when the verb ends) with its
//!   output in `server.log`. It prints `listening on <address>` once it is bound, and the verb reads that
//!   address from the log, and the job service's from the log line `listening for the job service
//!   addr=<address>`, so the client talks to the ports the server really holds. [`wait_ready`] asks
//!   `GET /healthz` until it answers 200 or a deadline passes, with the probe and the clock given to
//!   it so a test needs neither a server nor time;
//! - [`Recorder`] makes the transcript text, from the commands and what they printed.
//!
//! [`Error`] names each way the recording fails.

use std::fmt::Write as _;
use std::io::{BufRead as _, BufReader, Write as _};
use std::net::{SocketAddr, TcpStream};
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};
use std::time::{Duration, Instant};

use js_testkit::dir::TestDir;

/// The port the recording uses for the server's health route: its default.
pub(crate) const DEFAULT_PORT: u16 = 7300;
/// The port the recording gives the job service (`--job-listen`; the server has no default for it).
pub(crate) const DEFAULT_JOB_PORT: u16 = 7301;
/// The recording's default place, under the repository root.
pub(crate) const DEFAULT_OUT: &str = "target/demo.transcript";
/// The page of the documentation that shows the recording, from the repository root.
pub const PAGE: &str = "docs/index.md";
/// What the recording says the pool file is.
const POOL_COMMENT: &str = "# pool.toml: the pool agents would join; no agent has";
/// The pool file: one pool of hosts with eight GPUs each.
const POOL_TOML: &str = r#"name = "gpu"
class = "gpu-host"
max_machines = 1

[shape]
cpu_millis = 64000
memory_bytes = 549755813888
gpus = 8
gpu_class = "nvidia-a100"
"#;
/// The pool file's name in the scratch directory.
const POOL_FILE: &str = "pool.toml";
/// The job the recording submits: its id.
const JOB_ID: &str = "demo-1";
/// The job the recording submits: its image, pinned by digest as the server requires.
const JOB_IMAGE: &str = "registry.example/train@sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
/// The exit status of `js` for a definite refusal of the server, such as `no-capable-host`.
const REFUSED: i32 = 3;
/// The client's token: printable ASCII of at least 32 bytes, as the server requires.
const TOKEN: &str = "a-local-token-of-at-least-32-bytes";
/// The token file's name in the scratch directory.
const TOKEN_FILE: &str = "client-token";
/// How long the verb waits for the server to answer.
pub(crate) const READY_TIMEOUT: Duration = Duration::from_secs(30);
/// How long [`wait_ready`] sleeps between two probes.
const READY_INTERVAL: Duration = Duration::from_millis(100);
/// What the server prints, followed by the address it is bound to, once it can be reached.
const LISTENING: &str = "listening on ";
/// What the server's log says before the address of the job service.
const JOB_LISTENING: &str = "listening for the job service addr=";

/// The recording a Markdown page shows: the first `text` block (the lines between a fence line that is
/// exactly ```` ```text ```` and the next fence line that is exactly ```` ``` ````, each line followed by
/// a line break) whose first line is the pool comment a recording opens with. `None` when the page has
/// no such block, a block left open at the end of the page among them.
pub fn recording(page: &str) -> Option<String> {
    let opening = format!("{POOL_COMMENT}\n");
    let mut open: Option<String> = None;
    for line in page.lines() {
        match (open.take(), line) {
            (None, "```text") => open = Some(String::new()),
            (None, _) => {}
            (Some(block), "```") if block.starts_with(&opening) => return Some(block),
            (Some(_), "```") => {}
            (Some(block), line) => open = Some(block + line + "\n"),
        }
    }
    None
}

/// Why the recording failed.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// `cargo build` ran and failed.
    #[error("`{command}` ended with {status}")]
    BuildFailed {
        /// The cargo command line.
        command: String,
        /// How it ended.
        status: ExitStatus,
    },
    /// A program could not be started.
    #[error("cannot start {program}: {source}")]
    Spawn {
        /// The program that was asked for.
        program: String,
        /// Why it could not start.
        #[source]
        source: std::io::Error,
    },
    /// The directory of the programs could not be made absolute.
    #[error("cannot resolve {path}: {source}")]
    ResolveBinDir {
        /// The directory as given.
        path: PathBuf,
        /// Why.
        #[source]
        source: std::io::Error,
    },
    /// The scratch directory, or a file in it, could not be made.
    #[error("cannot prepare the scratch directory {path}: {source}")]
    Scratch {
        /// The directory.
        path: PathBuf,
        /// Why.
        #[source]
        source: std::io::Error,
    },
    /// The server ended before it answered.
    #[error("js-lease-server ended with {status} before it answered: {log}")]
    ServerExited {
        /// How it ended.
        status: ExitStatus,
        /// What it printed.
        log: String,
    },
    /// Whether the server is still running could not be asked.
    #[error("cannot ask whether js-lease-server is running: {source}")]
    ServerWait {
        /// Why.
        #[source]
        source: std::io::Error,
    },
    /// The server's log could not be read.
    #[error("cannot read the server log {path}: {source}")]
    ServerLog {
        /// The log file.
        path: PathBuf,
        /// Why.
        #[source]
        source: std::io::Error,
    },
    /// The server did not answer 200 in time.
    #[error("{url} did not answer 200 within {timeout:?}")]
    NotReady {
        /// The address that was asked (or, when the server never said where it listens, the one requested).
        url: String,
        /// The deadline.
        timeout: Duration,
    },
    /// Asking the server failed in a way that waiting does not mend.
    #[error("cannot ask {url}: {source}")]
    Probe {
        /// The address that was asked.
        url: String,
        /// Why.
        #[source]
        source: std::io::Error,
    },
    /// A client command ended with a failure status.
    #[error("`{command}` ended with {status}: {output}")]
    Client {
        /// The command line, as the recording shows it.
        command: String,
        /// How it ended.
        status: ExitStatus,
        /// What it printed.
        output: String,
    },
    /// `js job submit` succeeded where the recording needs the server's refusal.
    #[error("`{command}` was not refused, and the recording shows the refusal: {output}")]
    NotRefused {
        /// The command line, as the recording shows it.
        command: String,
        /// What it printed.
        output: String,
    },
    /// The server's log does not say where the job service listens.
    #[error("js-lease-server did not say where the job service listens: {log}")]
    NoJobAddress {
        /// What the server printed.
        log: String,
    },
    /// The directory of the transcript could not be made.
    #[error("cannot make the directory {path}: {source}")]
    CreateDir {
        /// The directory.
        path: PathBuf,
        /// Why.
        #[source]
        source: std::io::Error,
    },
    /// The transcript could not be written.
    #[error("cannot write {path}: {source}")]
    WriteTranscript {
        /// The transcript's path.
        path: PathBuf,
        /// Why.
        #[source]
        source: std::io::Error,
    },
}

/// The command line `program args...` as the recording shows it.
fn shown(program: &str, args: &[String]) -> String {
    let mut line = program.to_owned();
    for arg in args {
        line.push(' ');
        line.push_str(arg);
    }
    line
}

/// The command that writes the token file, as the recording shows it (the verb writes the file itself).
fn token_command() -> String {
    format!("printf '{TOKEN}\\n' > {TOKEN_FILE} && chmod 600 {TOKEN_FILE}")
}

/// The flags of the server start: `--listen` only off the default port.
fn server_args(port: u16, job_port: u16) -> Vec<String> {
    let mut args: Vec<String> = [
        "--state-file",
        "state",
        "--boot",
        "initialise",
        "--token-file",
        TOKEN_FILE,
        "--agent-pool-config",
        POOL_FILE,
        "--job-listen",
    ]
    .map(str::to_owned)
    .into();
    args.push(format!("127.0.0.1:{job_port}"));
    if port != DEFAULT_PORT {
        args.extend(["--listen".to_owned(), format!("127.0.0.1:{port}")]);
    }
    args
}

/// The arguments of `js` for `rest` (the verb and its arguments) against the job service on `job_port`.
fn client_args(job_port: u16, rest: &[&str]) -> Vec<String> {
    let mut args = vec![
        "--server".to_owned(),
        format!("http://127.0.0.1:{job_port}"),
        "--token-file".to_owned(),
        TOKEN_FILE.to_owned(),
    ];
    args.extend(rest.iter().map(|word| (*word).to_owned()));
    args
}

/// The arguments of the job the recording submits: one GPU for an hour.
fn submit_args(job_port: u16) -> Vec<String> {
    client_args(
        job_port,
        &[
            "job",
            "submit",
            "--id",
            JOB_ID,
            "--spec.image",
            JOB_IMAGE,
            "--spec.needs.gpus",
            "1",
            "--spec.needs.gpu-class",
            "nvidia-a100",
            "--spec.wall-limit-seconds",
            "1h",
        ],
    )
}

/// The arguments of `js job list`.
fn list_args(job_port: u16) -> Vec<String> {
    client_args(job_port, &["job", "list"])
}

/// Every command line the recording shows, in order: the token file, the server start (with its `&`), and
/// the two client commands.
fn commands(port: u16, job_port: u16) -> Vec<String> {
    vec![
        token_command(),
        format!(
            "{} &",
            shown("js-lease-server", &server_args(port, job_port))
        ),
        shown("js", &submit_args(job_port)),
        shown("js", &list_args(job_port)),
    ]
}

/// The address of the job service in the server's log: the first `listening for the job service
/// addr=<address>` line.
fn job_listening_addr(log: &str) -> Option<SocketAddr> {
    log.lines().find_map(|line| {
        let (_, after) = line.split_once(JOB_LISTENING)?;
        after.split_whitespace().next()?.parse().ok()
    })
}

/// The text of a transcript, built piece by piece.
#[derive(Debug)]
struct Recorder {
    text: String,
}

impl Recorder {
    /// A transcript that starts with the pool file and the line that says what it is.
    fn with_pool_file() -> Self {
        Self {
            text: format!("{POOL_COMMENT}\n{POOL_TOML}"),
        }
    }

    /// Adds a `$ ` line for `command`.
    fn command(&mut self, command: &str) {
        let _ = writeln!(self.text, "$ {command}");
    }

    /// Adds what a command printed, as it was (nothing for no output; a line end is added when missing).
    fn output(&mut self, printed: &str) {
        self.text.push_str(printed);
        if !printed.is_empty() && !printed.ends_with('\n') {
            self.text.push('\n');
        }
    }

    /// The transcript.
    fn finish(self) -> String {
        self.text
    }
}

/// The time, and sleeping, for [`wait_ready`].
trait Clock {
    /// How long since the wait began.
    fn elapsed(&self) -> Duration;
    /// Waits `for_how_long`.
    fn sleep(&mut self, for_how_long: Duration);
}

/// The wall clock.
struct SystemClock(Instant);

impl Clock for SystemClock {
    fn elapsed(&self) -> Duration {
        self.0.elapsed()
    }

    fn sleep(&mut self, for_how_long: Duration) {
        std::thread::sleep(for_how_long);
    }
}

/// Asks `probe` until it says `Some(ready)`, `interval` apart, for at most `timeout` by `clock`, and
/// returns what it said; `None` when the time ran out. A probe that says `Err` ends the wait with it.
///
/// Each round waits `interval` first (a server just started has not answered yet), notes whether the
/// deadline has passed, then asks: so every round asks the clock both things, and the probe asked at the
/// deadline is the last. The probe and the clock are trait objects, so the verb's wait and the tests'
/// are one compiled function.
fn wait_ready(
    probe: &mut dyn FnMut() -> Result<Option<SocketAddr>, Error>,
    clock: &mut dyn Clock,
    timeout: Duration,
    interval: Duration,
) -> Result<Option<SocketAddr>, Error> {
    loop {
        clock.sleep(interval);
        let late = clock.elapsed() >= timeout;
        if let Some(ready) = probe()? {
            return Ok(Some(ready));
        }
        if late {
            return Ok(None);
        }
    }
}

/// Whether the first line of an HTTP response (`HTTP/1.1 200 OK`) is a 200.
fn healthy(status_line: &str) -> bool {
    let mut words = status_line.split_whitespace();
    words.next().is_some_and(|v| v.starts_with("HTTP/")) && words.next() == Some("200")
}

/// The address a server says it listens on: the first `listening on <address>` line of its `log`.
fn listening_addr(log: &str) -> Option<SocketAddr> {
    log.lines()
        .find_map(|line| line.strip_prefix(LISTENING)?.trim().parse().ok())
}

/// What the answer to one `GET /healthz` at `addr` says: `Some(addr)` when the server is up, `None` when
/// it is not yet (a status that is not 200, a refused or reset connection, an answer that did not come in
/// time), and an error for any other failure.
fn judge(addr: SocketAddr, answer: std::io::Result<String>) -> Result<Option<SocketAddr>, Error> {
    use std::io::ErrorKind::{
        ConnectionRefused, ConnectionReset, TimedOut, UnexpectedEof, WouldBlock,
    };
    match answer {
        Ok(line) => Ok(healthy(&line).then_some(addr)),
        Err(e)
            if matches!(
                e.kind(),
                ConnectionRefused | ConnectionReset | TimedOut | UnexpectedEof | WouldBlock
            ) =>
        {
            Ok(None)
        }
        Err(source) => Err(Error::Probe {
            url: format!("http://{addr}"),
            source,
        }),
    }
}

/// One look at the starting server: `ended` is whether it has exited, `log` what it has printed so far,
/// and `probe` asks the address the log names. `Some(addr)` once that address answers 200; `None` while
/// the server is still on its way (no address printed yet, or not answering yet). The address the log
/// names is kept in `listening`, for [`settle`] to name when the time runs out.
fn look(
    ended: std::io::Result<Option<ExitStatus>>,
    log: std::io::Result<String>,
    log_path: &Path,
    listening: &mut Option<SocketAddr>,
    probe: &dyn Fn(SocketAddr) -> std::io::Result<String>,
) -> Result<Option<SocketAddr>, Error> {
    // `ended` is asked first: a server that has ended has written all it will, so the log read after
    // it is whole.
    let ended = ended.map_err(|source| Error::ServerWait { source })?;
    let log = log.map_err(|source| Error::ServerLog {
        path: log_path.to_path_buf(),
        source,
    })?;
    if let Some(status) = ended {
        return Err(Error::ServerExited {
            status,
            log: log.trim().to_owned(),
        });
    }
    // The log only grows, so the first line to say where the server listens stays the same.
    *listening = listening_addr(&log);
    match *listening {
        Some(addr) => judge(addr, probe(addr)),
        None => Ok(None),
    }
}

/// What the wait came to: the address that answered, or [`Error::NotReady`] naming the address the
/// server said it listens on (or, when it never said, the one asked for with `port`).
fn settle(
    ready: Option<SocketAddr>,
    listening: Option<SocketAddr>,
    port: u16,
    timeout: Duration,
) -> Result<SocketAddr, Error> {
    ready.ok_or_else(|| {
        let at = listening.unwrap_or_else(|| SocketAddr::from(([127, 0, 0, 1], port)));
        Error::NotReady {
            url: format!("http://{at}"),
            timeout,
        }
    })
}

/// One `GET /healthz` against `addr`: the first line of the answer.
fn probe_healthz(addr: SocketAddr) -> std::io::Result<String> {
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_millis(500))?;
    let limit = Some(Duration::from_millis(500));
    stream.set_read_timeout(limit)?;
    stream.set_write_timeout(limit)?;
    let request = format!("GET /healthz HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n");
    stream.write_all(request.as_bytes())?;
    let mut status = String::new();
    BufReader::new(stream).read_line(&mut status)?;
    Ok(status)
}

/// What a run needs to know.
#[derive(Debug)]
pub struct SiteDemo<'a> {
    /// The cargo program.
    pub cargo: &'a std::ffi::OsStr,
    /// The repository root, where cargo builds.
    pub root: &'a Path,
    /// Where `js-lease-server` and `js` are, instead of building them.
    pub bin_dir: Option<&'a Path>,
    /// Where the transcript is written.
    pub out: &'a Path,
    /// The directory the scratch directory of the run is made in.
    pub scratch: &'a Path,
    /// The server's port on 127.0.0.1; 0 lets the server pick a free one.
    pub port: u16,
    /// The job service's port on 127.0.0.1; 0 lets the server pick a free one.
    pub job_port: u16,
    /// How long to wait for the server to answer.
    pub ready_timeout: Duration,
}

/// Builds the two programs in `root` and returns the directory they are in.
fn build(cargo: &std::ffi::OsStr, root: &Path) -> Result<PathBuf, Error> {
    let args = [
        "build",
        "--release",
        "-p",
        "js-lease-server",
        "-p",
        "js-cli",
    ];
    let status = Command::new(cargo)
        .args(args)
        .current_dir(root)
        .stdout(Stdio::null())
        .status()
        .map_err(|source| Error::Spawn {
            program: cargo.to_string_lossy().into_owned(),
            source,
        })?;
    if !status.success() {
        return Err(Error::BuildFailed {
            command: format!("{} {}", cargo.to_string_lossy(), args.join(" ")),
            status,
        });
    }
    Ok(root.join("target").join("release"))
}

/// Writes the pool file and the token file (owner-only) in `dir`, and makes the server's log there: two
/// handles to it, for the server's standard output and error.
fn prepare(dir: &Path) -> std::io::Result<(std::fs::File, std::fs::File)> {
    std::fs::write(dir.join(POOL_FILE), POOL_TOML)?;
    let mut token = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(dir.join(TOKEN_FILE))?;
    writeln!(token, "{TOKEN}")?;
    let log = std::fs::File::create(dir.join("server.log"))?;
    let err_log = log.try_clone()?;
    Ok((log, err_log))
}

/// Runs `js` with `args` in `dir` and returns how it ended and what it printed (standard output, then
/// standard error).
fn call_client(js: &Path, dir: &Path, args: &[String]) -> Result<(ExitStatus, String), Error> {
    let out = Command::new(js)
        .args(args)
        .current_dir(dir)
        .output()
        .map_err(|source| Error::Spawn {
            program: js.display().to_string(),
            source,
        })?;
    let mut printed = String::from_utf8_lossy(&out.stdout).into_owned();
    printed.push_str(&String::from_utf8_lossy(&out.stderr));
    Ok((out.status, printed))
}

/// Runs `js` with `args` and returns what it printed; any failure status is an error.
fn run_client(js: &Path, dir: &Path, args: &[String]) -> Result<String, Error> {
    let (status, printed) = call_client(js, dir, args)?;
    if status.success() {
        return Ok(printed);
    }
    Err(Error::Client {
        command: shown("js", args),
        status,
        output: printed.trim().to_owned(),
    })
}

/// Runs `js` with `args` and returns what it printed, which must be the server's refusal (exit status
/// [`REFUSED`]): a success is [`Error::NotRefused`], and any other failure status is [`Error::Client`].
fn run_refused(js: &Path, dir: &Path, args: &[String]) -> Result<String, Error> {
    let (status, printed) = call_client(js, dir, args)?;
    if status.code() == Some(REFUSED) {
        return Ok(printed);
    }
    let command = shown("js", args);
    let output = printed.trim().to_owned();
    Err(if status.success() {
        Error::NotRefused { command, output }
    } else {
        Error::Client {
            command,
            status,
            output,
        }
    })
}

/// Records the demonstration and writes the transcript; returns the line to print.
///
/// # Errors
/// A step failed: the build, the scratch files, the server start or its readiness, a client command, or the
/// write of the transcript. The scratch directory and the server are gone either way.
pub fn run(demo: &SiteDemo<'_>) -> Result<String, Error> {
    let bins = match demo.bin_dir {
        Some(dir) => dir.to_path_buf(),
        None => build(demo.cargo, demo.root)?,
    };
    // The server is started from another directory: its path must not be relative to this one.
    let bins =
        std::path::absolute(&bins).map_err(|source| Error::ResolveBinDir { path: bins, source })?;
    let scratch = |source| Error::Scratch {
        path: demo.scratch.to_path_buf(),
        source,
    };
    std::fs::create_dir_all(demo.scratch).map_err(scratch)?;
    // Declared first, so it drops last: the server is stopped before its directory goes.
    let dir = TestDir::under(demo.scratch, "xtask-site-demo");
    let (log, err_log) = prepare(&dir).map_err(scratch)?;
    let server_program = bins.join("js-lease-server");
    let mut server = js_testkit::reaped::spawn(
        Command::new(&server_program)
            .args(server_args(demo.port, demo.job_port))
            .current_dir(&dir)
            .stdin(Stdio::null())
            .stdout(log)
            .stderr(err_log),
        3,
    )
    .map_err(|source| Error::Spawn {
        program: server_program.display().to_string(),
        source,
    })?;

    let log_path = dir.join("server.log");
    let mut listening = None;
    let mut probe = || {
        let ended = server.try_wait();
        look(
            ended,
            std::fs::read_to_string(&log_path),
            &log_path,
            &mut listening,
            &probe_healthz,
        )
    };
    let mut clock = SystemClock(Instant::now());
    let ready = wait_ready(&mut probe, &mut clock, demo.ready_timeout, READY_INTERVAL)?;
    let addr = settle(ready, listening, demo.port, demo.ready_timeout)?;

    // The ports the server really holds (the ones asked for, unless that was 0): the recording shows the
    // commands as typed for those ports, as if they had been asked for.
    let port = addr.port();
    // A log that cannot be read now has no address in it either.
    let log = std::fs::read_to_string(&log_path).unwrap_or_default();
    let job_addr = job_listening_addr(&log).ok_or_else(|| Error::NoJobAddress {
        log: log.trim().to_owned(),
    })?;
    let job_port = job_addr.port();
    let js = bins.join("js");
    let mut rec = Recorder::with_pool_file();
    let lines = commands(port, job_port);
    // The first two lines print nothing.
    for line in &lines[..2] {
        rec.command(line);
    }
    rec.command(&lines[2]);
    rec.output(&run_refused(&js, &dir, &submit_args(job_port))?);
    rec.command(&lines[3]);
    rec.output(&run_client(&js, &dir, &list_args(job_port))?);
    if let Some(parent) = demo.out.parent().filter(|p| !p.as_os_str().is_empty()) {
        std::fs::create_dir_all(parent).map_err(|source| Error::CreateDir {
            path: parent.to_path_buf(),
            source,
        })?;
    }
    std::fs::write(demo.out, rec.finish()).map_err(|source| Error::WriteTranscript {
        path: demo.out.to_path_buf(),
        source,
    })?;
    Ok(format!("recorded {}", demo.out.display()))
}

#[cfg(test)]
mod tests;
