//! `channels install-smoke`: a published release installed on a clean machine from its release
//! assets, the way the install page (`site/content/install.html`) says, and the agent heard by a
//! throwaway server. `.github/workflows/install-smoke.yml` runs it every day and after every run of
//! the release workflow on main, as root on a fresh hosted runner of each platform the release
//! ships the agent for (Linux amd64 and arm64, macOS on Apple silicon), on the assets the latest
//! release (or a named one) carries, downloaded by `gh release download`. Nothing of the
//! repository is installed: the verb is the only thing built from it, and on macOS the throwaway
//! server too, since the release ships no lease server for macOS.
//!
//! The steps, in order; the first that fails ends the run and is named in the status file:
//!
//! | step | what it does |
//! |---|---|
//! | `assets` | finds the release in `SHA256SUMS` (the one js-agent archive of the platform's target it lists) and checks every file the run installs against it ([`asset::verify`]) |
//! | `package` | (Linux) reads the `.deb`'s tmpfiles.d file and refuses one that closes a directory a job's ids walk down to its run directory ([`asset::walk_problems`]), as komira-ai/jobscheduler#1013's package did (scratch `0700`) |
//! | `unpack` | unpacks the client's archive, the lease server's (unless `--server-bin`) and, on macOS, the agent's |
//! | `install` | (Linux) the runner has the distribution's packages the agent needs and the package does not depend on ([`HOST_PACKAGES`]); then, as a farm host is set up: an XFS image with project quota mounted on the scratch mount point, `dpkg --install` of the `.deb`, then `systemd-tmpfiles --create` of its tmpfiles.d file, as boot applies it; then every directory from `/var` down to the scratch root must let others search it |
//! | `server` | starts the throwaway lease server on the loopback, with a pool the agent joins by a join token, the job service on, as the install page's "Start the server" says |
//! | `agent` | (Linux) writes the join token and the flags file the packaged `js-agent-crun.service` reads and starts that unit; (macOS) starts the archive's `js-agent --no-jobs` |
//! | `live` | within [`LIVE_WITHIN`], the released client (`js host list`) lists the host live with the release's version and the agent's health route answers 200 |
//!
//! The status file (`--status`) is written whatever the outcome: one JSON object with the
//! platform, the release's version (empty when the assets named none), whether the run passed, the
//! exit status, the step that failed and why; when the host was never live, the why ends with the
//! last lines of the run's logs (`server.log`, and `agent.log` on macOS) and, on Linux, of the
//! unit's journal. The workflow uploads it with the logs; a run is green when every platform's
//! file says it passed.
//!
//! What it does not do: run a job. The install page's "Submit a job" example needs an image the
//! agent may pull, and the agent refuses Docker Hub (its token realm is another host) while the
//! release publishes no Linux image of its own.
//!
//! The programs, the processes the run starts, the health route and the clock are behind
//! [`Machine`], so a test answers in place of them; `--root` is where the installed system is (`/`),
//! so a test points it at a scratch directory.

pub mod asset;

use std::fs::File;
use std::os::unix::fs::{OpenOptionsExt as _, PermissionsExt as _};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::Value;

use super::Error;
use super::aws::Answer;
use super::check::{self, Host as _};

/// How long after the agent is started its host must be listed live and its health route say 200.
pub const LIVE_WITHIN: Duration = Duration::from_secs(180);

/// How long between two looks at the host list.
pub const PROBE_EVERY: Duration = Duration::from_secs(2);

/// The address the server listens on for agents and the host routes.
pub const SERVER_LISTEN: &str = "127.0.0.1:7300";
/// The address of the job service, which the client asks.
pub const JOB_LISTEN: &str = "127.0.0.1:7301";
/// The agent's health route: the packaged unit's `--health-listen`, and the macOS agent's.
pub const HEALTH_LISTEN: &str = "127.0.0.1:7311";

/// The pool the agent joins, and the host id it registers under.
pub const POOL: &str = "install-smoke";
/// See [`POOL`].
pub const HOST_ID: &str = "install-smoke";

/// The client token of the throwaway server: printable ASCII of at least 32 bytes. It guards a
/// server on the loopback of a machine that is thrown away after the run.
pub const CLIENT_TOKEN: &str = "install-smoke-client-token-of-at-least-32-bytes";
/// The pool's join token, which must differ from the client token.
pub const JOIN_TOKEN: &str = "install-smoke-join-token-of-at-least-32-bytes";

/// The job service's word for a host it hears.
pub const LIVE: &str = "HOST_STATE_LIVE";

/// The scratch mount point below the root, and the size of the XFS image mounted on it.
pub const SCRATCH: &str = "var/lib/js-agent/scratch";
/// See [`SCRATCH`].
pub const SCRATCH_SIZE: &str = "4G";

/// The directories below the root that a crun job's ids walk down, which must let others search.
pub const DISK_WALK: [&str; 5] = [
    "var",
    "var/lib",
    "var/lib/js-agent",
    "var/lib/js-agent/scratch",
    "var/lib/js-agent/scratch/runs",
];

/// The distribution's packages the crun agent needs that the `.deb` does not depend on (the host's
/// part, `packaging/js-agent/deb/README.md`), and `xfsprogs` for the scratch image: a runner
/// image without one fails the `install` step naming it.
pub const HOST_PACKAGES: [&str; 4] = ["apparmor", "crun", "uidmap", "xfsprogs"];

/// The packaged agent unit the farm's hosts run.
pub const UNIT: &str = "js-agent-crun.service";

/// A platform the release ships the agent for, spelled as the workflow's matrix spells it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, clap::ValueEnum)]
pub enum Platform {
    /// Linux on x86_64: the `.deb` for `amd64`.
    #[value(name = "linux-amd64")]
    LinuxAmd64,
    /// Linux on arm64: the `.deb` for `arm64`.
    #[value(name = "linux-arm64")]
    LinuxArm64,
    /// macOS on Apple silicon: the archive.
    #[value(name = "macos-arm64")]
    MacosArm64,
}

impl Platform {
    /// The spelling.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Platform::LinuxAmd64 => "linux-amd64",
            Platform::LinuxArm64 => "linux-arm64",
            Platform::MacosArm64 => "macos-arm64",
        }
    }

    /// The Rust target the release's archives of the platform are named by.
    #[must_use]
    pub const fn target(self) -> &'static str {
        match self {
            Platform::LinuxAmd64 => "x86_64-unknown-linux-musl",
            Platform::LinuxArm64 => "aarch64-unknown-linux-musl",
            Platform::MacosArm64 => "aarch64-apple-darwin",
        }
    }

    /// The Debian architecture of the platform's `.deb`; none on macOS.
    #[must_use]
    pub const fn deb_arch(self) -> Option<&'static str> {
        match self {
            Platform::LinuxAmd64 => Some("amd64"),
            Platform::LinuxArm64 => Some("arm64"),
            Platform::MacosArm64 => None,
        }
    }

    /// The `arch` the agent reports, which the pool asks for.
    #[must_use]
    pub const fn arch(self) -> &'static str {
        match self {
            Platform::LinuxAmd64 => "x86_64",
            Platform::LinuxArm64 | Platform::MacosArm64 => "arm64",
        }
    }
}

/// A process the run started, stopped (killed and reaped) when dropped.
#[derive(Debug)]
pub struct Started(Option<Child>);

impl Started {
    /// A process that is not there, for a stand-in [`Machine`].
    #[must_use]
    pub const fn none() -> Started {
        Started(None)
    }
}

impl Drop for Started {
    fn drop(&mut self) {
        if let Some(child) = self.0.as_mut() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

/// What the run asks of the machine, behind a trait so a test answers in place of it.
pub trait Machine {
    /// `program <args>` to its end. A refusal is an [`Answer`] that is not `ok`.
    ///
    /// # Errors
    /// The program could not be started.
    fn run(&self, program: &Path, args: &[String]) -> Result<Answer, Error>;
    /// `program <args>`, left running with both its streams appended to `log`.
    ///
    /// # Errors
    /// The log could not be opened or the program not started.
    fn start(&self, program: &Path, args: &[String], log: &Path) -> Result<Started, Error>;
    /// Whether `GET /healthz` on `addr` answers 200.
    fn healthy(&self, addr: &str) -> bool;
    /// The time since an origin of the machine's choosing.
    fn now(&self) -> Duration;
    /// Waits `how_long`.
    fn pause(&self, how_long: Duration);
}

/// The real machine: its programs, its processes, its loopback and its clock.
pub struct RealMachine {
    origin: Instant,
}

impl RealMachine {
    /// The machine, its clock read from now on.
    #[must_use]
    pub fn new() -> RealMachine {
        RealMachine {
            origin: Instant::now(),
        }
    }
}

impl Default for RealMachine {
    fn default() -> RealMachine {
        RealMachine::new()
    }
}

impl Machine for RealMachine {
    fn run(&self, program: &Path, args: &[String]) -> Result<Answer, Error> {
        check::RealHost.run(program, args)
    }

    fn start(&self, program: &Path, args: &[String], log: &Path) -> Result<Started, Error> {
        let out = File::options()
            .create(true)
            .append(true)
            .open(log)
            .map_err(Error::spawn(format!("open {}", log.display())))?;
        let err = out
            .try_clone()
            .map_err(Error::spawn(format!("open {}", log.display())))?;
        Command::new(program)
            .args(args)
            .stdin(Stdio::null())
            .stdout(out)
            .stderr(err)
            .spawn()
            .map(|child| Started(Some(child)))
            .map_err(Error::spawn(program.display().to_string()))
    }

    fn healthy(&self, addr: &str) -> bool {
        health_status(addr).as_deref() == Some("200")
    }

    fn now(&self) -> Duration {
        self.origin.elapsed()
    }

    fn pause(&self, how_long: Duration) {
        std::thread::sleep(how_long);
    }
}

/// The status code of `GET /healthz` on `addr` (HTTP/1.0, one request, the first line read);
/// none when nothing answers or the answer is not HTTP.
fn health_status(addr: &str) -> Option<String> {
    use std::io::{Read as _, Write as _};
    let timeout = Some(Duration::from_secs(5));
    let mut stream = std::net::TcpStream::connect(addr).ok()?;
    // A failure of any of these leaves an answer that is short or empty, which is not a 200.
    let _ = stream.set_read_timeout(timeout);
    let _ = stream.write_all(b"GET /healthz HTTP/1.0\r\nHost: localhost\r\n\r\n");
    let mut answer = Vec::new();
    let _ = stream.read_to_end(&mut answer);
    let text = String::from_utf8_lossy(&answer);
    let first = text.lines().next()?;
    let mut fields = first.split(' ');
    fields
        .next()
        .filter(|version| version.starts_with("HTTP/"))?;
    fields.next().map(str::to_owned)
}

/// What `channels install-smoke` is asked.
pub struct Smoke<'a> {
    /// The platform of this machine.
    pub platform: Platform,
    /// The release's assets, as `gh release download` left them, `SHA256SUMS` among them.
    pub assets: &'a Path,
    /// A directory of the run's own: the unpacked archives, the server's files, the logs.
    pub work: &'a Path,
    /// The installed system: `/`, or a scratch directory in a test.
    pub root: &'a Path,
    /// The lease server to run, in place of the release's archive (on macOS, which it has none for).
    pub server_bin: Option<&'a Path>,
    /// Where the status file is written.
    pub status: &'a Path,
}

/// How far a run came: the step it is at and the release it found.
#[derive(Default)]
struct Progress {
    step: &'static str,
    version: String,
}

/// Runs the smoke and writes the status file: the lines to print.
///
/// # Errors
/// The failure of the step that failed (also in the status file), or [`Error::Spawn`] when the
/// status file cannot be written.
pub fn install_smoke(machine: &dyn Machine, smoke: &Smoke<'_>) -> Result<Vec<String>, Error> {
    let mut progress = Progress::default();
    let outcome = steps(machine, smoke, &mut progress);
    let status = serde_json::json!({
        "platform": smoke.platform.name(),
        "version": progress.version,
        "passed": outcome.is_ok(),
        "exit": i32::from(outcome.is_err()),
        "step": progress.step,
        "detail": outcome.as_ref().err().map(ToString::to_string).unwrap_or_default(),
    });
    write_private(smoke.status, format!("{status}\n").as_bytes(), 0o644)?;
    outcome.map_err(|e| Error::Failed(format!("install-smoke {}: {e}", progress.step)))
}

fn steps(
    machine: &dyn Machine,
    smoke: &Smoke<'_>,
    progress: &mut Progress,
) -> Result<Vec<String>, Error> {
    let platform = smoke.platform;
    progress.step = "assets";
    let version = asset::version(smoke.assets, platform)?;
    progress.version.clone_from(&version);
    let needed = asset::needed(&version, platform, smoke.server_bin.is_some());
    asset::verify(smoke.assets, &needed)?;
    let mut lines = vec![format!(
        "{} {version}: {} checked against SHA256SUMS",
        platform.name(),
        needed.join(", ")
    )];

    let deb = platform.deb_arch().map(|_| smoke.assets.join(&needed[0]));
    if let Some(deb) = &deb {
        progress.step = "package";
        asset::check_deb(deb)?;
        lines.push(format!(
            "{}: the walk to the run directory is searchable",
            asset::TMPFILES
        ));
    }

    progress.step = "unpack";
    let unpacked = smoke.work.join("unpacked");
    let unpack = |name: &str| asset::unpack(&smoke.assets.join(name), &unpacked);
    let client = unpack(&needed[1])?.join("js");
    let server = match smoke.server_bin {
        Some(bin) => bin.to_path_buf(),
        None => unpack(&needed[2])?.join("js-lease-server"),
    };
    let agent = match &deb {
        Some(_) => None,
        None => Some(unpack(&needed[0])?.join("js-agent")),
    };

    if let Some(deb) = &deb {
        progress.step = "install";
        install(machine, smoke, deb)?;
        lines.push(format!("{} installed", needed[0]));
    }

    progress.step = "server";
    let server_dir = smoke.work.join("server");
    let _server = start_server(machine, smoke, &server, &server_dir)?;
    lines.push(format!("the lease server is started on {SERVER_LISTEN}"));

    progress.step = "agent";
    let _agent = match &agent {
        None => start_unit(machine, smoke.root)?,
        Some(agent) => start_agent(machine, smoke, agent)?,
    };

    progress.step = "live";
    let token = server_dir.join("client-token");
    let seen = wait_live(machine, &client, &token, &version).map_err(|why| {
        let mut detail = why;
        let logs = ["server.log", "agent.log"].map(|name| tail(&smoke.work.join(name)));
        let journal = deb.as_ref().and_then(|_| journal(machine));
        for part in logs.into_iter().chain([journal]).flatten() {
            detail.push('\n');
            detail.push_str(&part);
        }
        Error::Failed(detail)
    })?;
    lines.push(seen);
    progress.step = "done";
    Ok(lines)
}

/// The XFS image mounted on the scratch mount point, the package installed and its tmpfiles.d file
/// applied as boot applies it; then the walk down to the scratch root read off the disk.
fn install(machine: &dyn Machine, smoke: &Smoke<'_>, deb: &Path) -> Result<(), Error> {
    let image = smoke.work.join("scratch.xfs");
    let mount_point = smoke.root.join(SCRATCH);
    std::fs::create_dir_all(&mount_point)
        .map_err(Error::spawn(format!("make {}", mount_point.display())))?;
    let tmpfiles = smoke.root.join(asset::TMPFILES.trim_start_matches('/'));
    let text = |path: &Path| path.display().to_string();
    let mut prerequisites = vec!["--show".to_owned()];
    prerequisites.extend(HOST_PACKAGES.map(str::to_owned));
    for (program, args) in [
        ("dpkg-query", prerequisites),
        (
            "truncate",
            vec!["--size".into(), SCRATCH_SIZE.into(), text(&image)],
        ),
        ("mkfs.xfs", vec!["-q".into(), text(&image)]),
        (
            "mount",
            vec![
                "-o".into(),
                "loop,prjquota".into(),
                text(&image),
                text(&mount_point),
            ],
        ),
        ("dpkg", vec!["--install".into(), text(deb)]),
        ("systemd-tmpfiles", vec!["--create".into(), text(&tmpfiles)]),
    ] {
        must(machine, Path::new(program), &args)?;
    }
    let problems: Vec<String> = DISK_WALK
        .iter()
        .filter_map(|rel| {
            let path = smoke.root.join(rel);
            match std::fs::metadata(&path).map(|meta| meta.permissions().mode() & 0o7777) {
                Ok(mode) if asset::searchable(mode) => None,
                Ok(mode) => Some(format!(
                    "{} has mode {mode:04o} after the install: a job's ids cannot search it (others need x)",
                    path.display()
                )),
                Err(e) => Some(format!("{}: {e}", path.display())),
            }
        })
        .collect();
    if problems.is_empty() {
        Ok(())
    } else {
        Err(Error::Refused(problems))
    }
}

/// The throwaway server, started with its token files and its pool in `dir` and left running until
/// the returned process is dropped. Whether it answers is the `live` step's to find out.
fn start_server(
    machine: &dyn Machine,
    smoke: &Smoke<'_>,
    server: &Path,
    dir: &Path,
) -> Result<Started, Error> {
    let client_token = dir.join("client-token");
    let join_tokens = dir.join("join-tokens");
    let pool = dir.join("pool.toml");
    write_private(&client_token, format!("{CLIENT_TOKEN}\n").as_bytes(), 0o600)?;
    write_private(&join_tokens, format!("{JOIN_TOKEN}\n").as_bytes(), 0o600)?;
    write_private(&pool, pool_toml(smoke.platform).as_bytes(), 0o644)?;
    let path = |p: &Path| p.display().to_string();
    let args = vec![
        "--listen".to_owned(),
        SERVER_LISTEN.to_owned(),
        "--job-listen".to_owned(),
        JOB_LISTEN.to_owned(),
        "--state-file".to_owned(),
        path(&dir.join("state")),
        "--boot".to_owned(),
        "initialise".to_owned(),
        "--token-file".to_owned(),
        path(&client_token),
        "--agent-pool-config".to_owned(),
        path(&pool),
        "--agent-token-file".to_owned(),
        path(&join_tokens),
    ];
    machine.start(server, &args, &smoke.work.join("server.log"))
}

/// The pool the agent joins: one host of the platform's `arch`, booked at what it reports.
#[must_use]
pub fn pool_toml(platform: Platform) -> String {
    format!(
        "name = \"{POOL}\"\nclass = \"smoke-host\"\nmax_machines = 1\n\n[shape]\ncpu_millis = 2000\nmemory_bytes = 4294967296\n\n[capabilities]\narch = \"{}\"\n",
        platform.arch()
    )
}

/// The flags file of the packaged unit: the server, the pool and the host id. The unit's own
/// command line gives the rest.
#[must_use]
pub fn unit_flags() -> String {
    format!("--server=http://{SERVER_LISTEN}\n--pool={POOL}\n--host-id={HOST_ID}\n")
}

/// The packaged unit, given its join token and flags file and started as hostkeeper starts it.
fn start_unit(machine: &dyn Machine, root: &Path) -> Result<Started, Error> {
    let etc = root.join("etc/js-agent");
    write_private(
        &etc.join("token"),
        format!("{JOIN_TOKEN}\n").as_bytes(),
        0o600,
    )?;
    write_private(&etc.join("flags"), unit_flags().as_bytes(), 0o600)?;
    must(
        machine,
        Path::new("systemctl"),
        &["daemon-reload".to_owned()],
    )?;
    must(
        machine,
        Path::new("systemctl"),
        &["start".to_owned(), UNIT.to_owned()],
    )?;
    Ok(Started::none())
}

/// The archive's agent, started with no jobs and left running until the returned process is
/// dropped.
fn start_agent(machine: &dyn Machine, smoke: &Smoke<'_>, agent: &Path) -> Result<Started, Error> {
    let token = smoke.work.join("agent-token");
    write_private(&token, format!("{JOIN_TOKEN}\n").as_bytes(), 0o600)?;
    let args = vec![
        "--server".to_owned(),
        format!("http://{SERVER_LISTEN}"),
        "--pool".to_owned(),
        POOL.to_owned(),
        "--host-id".to_owned(),
        HOST_ID.to_owned(),
        "--token-file".to_owned(),
        token.display().to_string(),
        "--health-listen".to_owned(),
        HEALTH_LISTEN.to_owned(),
        "--no-jobs".to_owned(),
    ];
    machine.start(agent, &args, &smoke.work.join("agent.log"))
}

/// What the job service lists of the host: its state and its agent's version, from the proto3 JSON
/// of `js --json host list` (a field at its default is left out). None when the host is not listed.
#[must_use]
pub fn host_seen(list: &str) -> Option<(String, String)> {
    let list: Value = serde_json::from_str(list).ok()?;
    let host = list
        .get("hosts")?
        .as_array()?
        .iter()
        .find(|host| host.get("id").and_then(Value::as_str) == Some(HOST_ID))?;
    let text = |key: &str| {
        host.get(key)
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned()
    };
    Some((text("state"), text("agentVersion")))
}

/// Waits until the client lists the host live with `version` and the health route says 200: the
/// line saying so, or what was last seen when [`LIVE_WITHIN`] has passed.
fn wait_live(
    machine: &dyn Machine,
    client: &Path,
    token: &Path,
    version: &str,
) -> Result<String, String> {
    let args = vec![
        "--server".to_owned(),
        format!("http://{JOB_LISTEN}"),
        "--token-file".to_owned(),
        token.display().to_string(),
        "--json".to_owned(),
        "host".to_owned(),
        "list".to_owned(),
    ];
    let deadline = machine.now() + LIVE_WITHIN;
    loop {
        let last = match machine.run(client, &args) {
            Ok(answer) if answer.ok => match host_seen(&answer.stdout) {
                Some((state, seen)) if state == LIVE && seen == version => {
                    if machine.healthy(HEALTH_LISTEN) {
                        return Ok(format!(
                            "{HOST_ID} is live with js-agent {version} and http://{HEALTH_LISTEN}/healthz answers 200"
                        ));
                    }
                    format!(
                        "{HOST_ID} is live, but http://{HEALTH_LISTEN}/healthz does not answer 200"
                    )
                }
                Some((state, seen)) => {
                    format!("{HOST_ID} is listed {state:?} with agent version {seen:?}")
                }
                None => format!("{HOST_ID} is not listed: {}", answer.stdout.trim_end()),
            },
            Ok(answer) => format!("js host list failed: {}", answer.stderr.trim_end()),
            Err(e) => e.to_string(),
        };
        if machine.now() >= deadline {
            return Err(format!(
                "not live within {}s of the agent's start; last seen: {last}",
                LIVE_WITHIN.as_secs()
            ));
        }
        machine.pause(PROBE_EVERY);
    }
}

/// How many of a log's last lines a failed run's detail carries.
pub const TAIL_LINES: usize = 50;

/// The last [`TAIL_LINES`] lines of the log at `path`, headed by its name; none when there is
/// no such log (the Linux agent logs to the journal).
fn tail(path: &Path) -> Option<String> {
    let text = std::fs::read_to_string(path).ok()?;
    let lines: Vec<&str> = text.lines().collect();
    let last = &lines[lines.len().saturating_sub(TAIL_LINES)..];
    Some(format!("{}:\n{}", path.display(), last.join("\n")))
}

/// The unit's last lines of journal, for a run whose host was never live; none when the journal
/// cannot be read.
fn journal(machine: &dyn Machine) -> Option<String> {
    let lines = TAIL_LINES.to_string();
    let args = ["--unit", UNIT, "--no-pager", "--lines", &lines].map(str::to_owned);
    machine
        .run(Path::new("journalctl"), &args)
        .ok()
        .filter(|answer| answer.ok)
        .map(|answer| format!("journalctl --unit {UNIT}:\n{}", answer.stdout.trim_end()))
}

/// Runs `program <args>`; why it failed when it did.
fn must(machine: &dyn Machine, program: &Path, args: &[String]) -> Result<(), Error> {
    let answer = machine.run(program, args)?;
    if answer.ok {
        return Ok(());
    }
    Err(Error::Failed(format!(
        "{} {} failed: {}",
        program.display(),
        args.join(" "),
        answer.stderr.trim_end()
    )))
}

/// Writes `bytes` to `path` (its directory made if missing), a new file made with `mode`.
fn write_private(path: &Path, bytes: &[u8], mode: u32) -> Result<(), Error> {
    use std::io::Write as _;
    let what = || format!("write {}", path.display());
    std::fs::create_dir_all(path.parent().unwrap_or(path)).map_err(Error::spawn(what()))?;
    File::options()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(mode)
        .open(path)
        .and_then(|mut file| file.write_all(bytes))
        .map_err(Error::spawn(what()))
}

#[cfg(test)]
mod tests;
