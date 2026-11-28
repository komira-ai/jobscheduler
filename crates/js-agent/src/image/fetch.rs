//! The registry fetch of an image in a process of its own, which a root agent starts as the
//! job user: the network, the registry's answers and every digest check of js-oci run
//! there, and the root process parses nothing a registry sent.
//!
//! Two halves:
//!
//! - [`JobFetch`], the [`ImageSource`] of js-contain's image store in the agent (and in
//!   `js-agent image-pull`). For each image it starts the hidden verb [`VERB`] of this
//!   program, hands it the request on its standard input, and reads the names of the layer
//!   files it wrote from its standard output. A root daemon starts it with js-contain's
//!   [`JobDrop`], the drop every `crun` and the keeper start with: the job user's three ids
//!   each, no supplementary group, from `/`, with `PATH` and `HOME` only. For the fetch the
//!   blobs directory is given to the job user (by descriptor, not following a link), and
//!   given back before anything in it is read; then each layer file is opened without
//!   following a link, must be a regular file, and is given back to the daemon by its
//!   descriptor. So what the unpack reads is files the job user can no longer change, by
//!   names this side checked (`<n>.tar` or `<n>.tar.gz`, `n` from 0 in order).
//! - [`run`], the verb: it reads the request (the image, its digest, the blobs directory
//!   and the allow-list with its flags and credentials), pulls with [`RegistryImages`] into
//!   the blobs directory, keeping the image's config there ([`config_path`]), and prints one
//!   layer name a line. Exit status 0 is a pull, [`INDEX`] a digest that names an image
//!   index, 2 a request it cannot read, 1 any other failure, said on standard error.
//!
//! The request travels on a pipe, never on the command line, because the allow-list may
//! carry registry credentials (`--registry-credentials`): the command line of a process
//! is readable by every user of the host. The job user's process holds the credentials
//! for as long as it pulls. No job runs as the job user: a job's processes run as an id of
//! its subordinate range.
//!
//! When the agent keeps image configs ([`JobFetch::keeping_configs`]), the config the verb
//! kept in the blobs directory is read back as a regular file of at most
//! [`CONFIG_LIMIT_BYTES`] and written to the agent's directory of configs as the
//! in-process source writes it.

use std::ffi::OsString;
use std::io::{Read, Write};
use std::os::fd::{AsFd as _, OwnedFd};
use std::path::{Path, PathBuf};
use std::process::{ExitCode, ExitStatus, Stdio};
use std::sync::Arc;

use async_trait::async_trait;
use js_contain::oci::image::{FetchError, ImageSource, PinnedImage};
use js_contain::oci::{JobDrop, OciConfig};
use js_mac_session::disclaim::Program;
use js_oci::{Allow, Client};
use rustix::fs::{FileType, Mode, OFlags};
use rustix::process::{Pid, PidfdFlags, Signal, WaitId, WaitIdOptions};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWriteExt as _};
use tokio::process::{ChildStderr, ChildStdin, ChildStdout};

use super::RegistryImages;
use super::config::{CONFIG_LIMIT_BYTES, config_path};
use super::source::{failed, keep_config};
use crate::exit;

/// The hidden verb of this program that fetches one image.
pub const VERB: &str = "__image-fetch";

/// The exit status of the verb for a digest that names an image index.
pub const INDEX: u8 = 3;

/// The most bytes of a request the verb reads.
const REQUEST_LIMIT: u64 = 1 << 20;

/// The most bytes of the verb's standard output that are kept: the layer names.
const OUTPUT_LIMIT: usize = 64 << 10;

/// The most bytes of the verb's standard error that are kept: its reason.
const REASON_LIMIT: usize = 4 << 10;

/// What the agent asks of the verb.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    /// `<repository>@sha256:<hex>`.
    reference: String,
    /// `sha256:<hex>`.
    digest: String,
    /// The directory the layers and the config are written in.
    blobs: PathBuf,
    /// The allow-list of the client, with its flags and credentials.
    allow: Vec<Allow>,
}

/// Runs the verb: the request from `input`, the layer names to `out`, the reason of a
/// failure to `err`, with the client `client` makes for the allow-list.
///
/// It blocks the calling thread on a runtime of its own.
pub fn run(
    input: &mut dyn Read,
    out: &mut dyn Write,
    err: &mut dyn Write,
    client: &dyn Fn(Vec<Allow>) -> Client,
) -> ExitCode {
    match pull(input, client) {
        Ok(names) => {
            let _ = names.iter().try_for_each(|name| writeln!(out, "{name}"));
            ExitCode::SUCCESS
        }
        Err((code, why)) => {
            let _ = writeln!(err, "js-agent {VERB}: {why}");
            ExitCode::from(code)
        }
    }
}

/// The layer names of the pull the request on `input` asks for, or the exit status and
/// the reason it failed.
fn pull(
    input: &mut dyn Read,
    client: &dyn Fn(Vec<Allow>) -> Client,
) -> Result<Vec<String>, (u8, String)> {
    let mut text = Vec::new();
    input
        .take(REQUEST_LIMIT + 1)
        .read_to_end(&mut text)
        .map_err(|e| (exit::USAGE, format!("reading the request: {e}")))?;
    if text.len() as u64 > REQUEST_LIMIT {
        return Err((
            exit::USAGE,
            format!("the request is longer than {REQUEST_LIMIT} bytes"),
        ));
    }
    // serde's message can quote the input, which may hold credentials: only the place.
    let request: Request = serde_json::from_slice(&text).map_err(|e| {
        (
            exit::USAGE,
            format!(
                "the request is not one this program reads (line {}, column {})",
                e.line(),
                e.column()
            ),
        )
    })?;
    let source = RegistryImages::new(client(request.allow), std::env::consts::ARCH)
        .map_err(fails)?
        .keeping_configs(request.blobs.clone());
    let image = PinnedImage {
        reference: request.reference,
        digest: request.digest,
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(fails)?;
    runtime
        .block_on(source.fetch(&image, &request.blobs))
        .map_err(|e| match e {
            FetchError::Index => (INDEX, format!("{image} names an image index")),
            FetchError::Failed(why) => fails(why),
        })
}

/// The exit status and reason of a pull that failed.
fn fails(why: impl std::fmt::Display) -> (u8, String) {
    (exit::FAILED, why.to_string())
}

/// The program [`JobFetch`] starts and its arguments: this program's [`VERB`] unless a
/// test gives another.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FetchCommand {
    program: PathBuf,
    leading: Vec<OsString>,
}

impl FetchCommand {
    /// `program` with the arguments `leading`; the request goes to its standard input.
    #[must_use]
    pub fn new(program: PathBuf, leading: Vec<OsString>) -> Self {
        Self { program, leading }
    }

    /// This program's [`VERB`], started as `/proc/self/exe`: the file this process runs,
    /// even after an update replaced the file at its path. The job user may follow the
    /// link, because the process that follows it is the forked child itself.
    #[must_use]
    pub fn this_program() -> Self {
        Self::new(PathBuf::from("/proc/self/exe"), vec![VERB.into()])
    }
}

/// How a descriptor is given to a user: `fchown` in production.
pub type Chown = fn(&OwnedFd, u32, u32) -> std::io::Result<()>;

fn fchown(fd: &OwnedFd, uid: u32, gid: u32) -> std::io::Result<()> {
    use rustix::fs::{Gid, Uid};
    Ok(rustix::fs::fchown(
        fd,
        Some(Uid::from_raw(uid)),
        Some(Gid::from_raw(gid)),
    )?)
}

/// The job user a root daemon fetches as.
#[derive(Clone, Debug)]
struct JobUser {
    /// The drop the verb starts with; `None` only where a test stands in for root.
    drop: Option<JobDrop>,
    /// The job user's uid and gid: the blobs directory is theirs while the verb runs.
    ids: (u32, u32),
    /// The daemon's uid and gid: the blobs directory and the layers are given back to
    /// them.
    daemon: (u32, u32),
    chown: Chown,
}

/// The image source that fetches each image with the verb (see the module docs).
#[derive(Clone, Debug)]
pub struct JobFetch {
    allow: Vec<Allow>,
    command: FetchCommand,
    configs: Option<PathBuf>,
    job: Option<JobUser>,
}

impl JobFetch {
    /// A source for the allow-list `allow` that runs the verb as the user this process is.
    #[must_use]
    pub fn new(allow: Vec<Allow>) -> Self {
        Self {
            allow,
            command: FetchCommand::this_program(),
            configs: None,
            job: None,
        }
    }

    /// The source a daemon whose uid and gid are `daemon` uses for the runtime `config`:
    /// for a root daemon with a job user ([`OciConfig::job_user`]) the verb runs as the job
    /// user, dropped as the runtime drops `crun` (with [`OciConfig::id_tool_path`] as its
    /// `PATH`); otherwise as this process's user.
    #[must_use]
    pub fn for_daemon(allow: Vec<Allow>, config: &OciConfig, daemon: (u32, u32)) -> Self {
        let fetch = Self::new(allow);
        let drop = JobDrop::new(config.job_user, config.id_tool_path.as_deref(), daemon.0);
        match drop.zip(config.job_user) {
            Some((drop, ids)) => fetch.as_job_user(Some(drop), ids, daemon),
            None => fetch,
        }
    }

    /// This source, running the verb with `drop` and giving the blobs directory to the job
    /// user `ids` while it runs, then back to `daemon` with every layer file. A `drop` of
    /// `None` runs the verb as this process's user with the hand-over all the same: what a
    /// test that is not root does in place of root.
    #[must_use]
    pub fn as_job_user(
        mut self,
        drop: Option<JobDrop>,
        ids: (u32, u32),
        daemon: (u32, u32),
    ) -> Self {
        self.job = Some(JobUser {
            drop,
            ids,
            daemon,
            chown: fchown,
        });
        self
    }

    /// This source, giving files away with `chown` in place of `fchown`: for a test that
    /// is not root. Nothing without [`JobFetch::as_job_user`].
    #[doc(hidden)]
    #[must_use]
    pub fn with_chown(mut self, chown: Chown) -> Self {
        if let Some(job) = &mut self.job {
            job.chown = chown;
        }
        self
    }

    /// This source, starting `command` in place of this program's verb.
    #[must_use]
    pub fn with_command(mut self, command: FetchCommand) -> Self {
        self.command = command;
        self
    }

    /// This source, keeping the config of every image it pulls in `dir` ([`config_path`]),
    /// as [`RegistryImages::keeping_configs`] does.
    #[must_use]
    pub fn keeping_configs(mut self, dir: PathBuf) -> Self {
        self.configs = Some(dir);
        self
    }

    /// The job user the verb runs as, when it is not this process's user.
    #[must_use]
    pub fn job_user(&self) -> Option<(u32, u32)> {
        self.job.as_ref().map(|job| job.ids)
    }

    /// Runs the verb for `image` into `blobs` and returns the names it printed, checked.
    async fn fetch_in(&self, image: &PinnedImage, blobs: &Path) -> Result<Vec<String>, FetchError> {
        let request = Request {
            reference: image.reference.clone(),
            digest: image.digest.clone(),
            blobs: blobs.to_owned(),
            allow: self.allow.clone(),
        };
        let request = serde_json::to_vec(&request).map_err(failed)?;
        let job = self.job.as_ref();
        if let Some(job) = job {
            give_dir(blobs, job.ids, job.chown)?;
        }
        let ran = start(
            &self.command,
            job.and_then(|job| job.drop.as_ref()),
            &request,
        )
        .await;
        if let Some(job) = job {
            give_dir(blobs, job.daemon, job.chown)?;
        }
        let names = layer_names(ran?)?;
        let daemon = job.map(|job| (job.daemon, job.chown));
        for name in &names {
            take_file(&blobs.join(name), daemon)?;
        }
        if let Some(dir) = &self.configs {
            let config = read_config(&config_path(blobs, &image.digest), daemon)?;
            keep_config(dir, &image.digest, &config).await?;
        }
        Ok(names)
    }
}

#[async_trait]
impl ImageSource for JobFetch {
    async fn fetch(&self, image: &PinnedImage, blobs: &Path) -> Result<Vec<String>, FetchError> {
        self.fetch_in(image, blobs).await
    }
}

/// What the verb did: how it ended, what it printed (up to [`OUTPUT_LIMIT`]) and what it
/// said on standard error (up to [`REASON_LIMIT`]).
struct Ran {
    status: ExitStatus,
    out: Vec<u8>,
    err: Vec<u8>,
}

/// A started verb, killed and reaped when dropped: killed through its pidfd, which names
/// no other process even once the verb is reaped, so the kill reaches a verb still running
/// (its pull was dropped, past the pull's time limit) and nothing else.
struct Started {
    child: std::process::Child,
    pidfd: Arc<OwnedFd>,
}

impl Drop for Started {
    fn drop(&mut self) {
        // For a verb that ended the signal is refused (no such process) and the wait gives
        // the status it already gave.
        let _ = rustix::process::pidfd_send_signal(&*self.pidfd, Signal::KILL);
        let _ = self.child.wait();
    }
}

/// Starts `command` through the agent's one spawner (`js_mac_session::disclaim`), with
/// `job_drop`'s steps and environment from `/` when there is one, writes `request` to its
/// standard input and closes it, and waits for it to end (`waitid` on its pidfd, which
/// leaves it to be reaped, on a thread that may block). The verb is killed if this is
/// dropped, which also ends that thread's wait.
async fn start(
    command: &FetchCommand,
    job_drop: Option<&JobDrop>,
    request: &[u8],
) -> Result<Ran, FetchError> {
    let mut program = match job_drop {
        Some(job_drop) => {
            // SAFETY: the drop's steps make three system calls (`setgroups`, `setresgid`,
            // `setresuid`) and nothing else, no allocation and no lock, as `with_steps`
            // requires of what runs between `fork` and `exec`.
            let mut program = unsafe {
                Program::with_steps(&command.program, &command.leading, job_drop.in_child())
            };
            program
                .env_clear()
                .envs(job_drop.environment())
                .current_dir("/");
            program
        }
        None => Program::new(&command.program, &command.leading),
    };
    program
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let starting =
        |e: std::io::Error| failed(format!("starting {}: {e}", command.program.display()));
    let mut child = program.spawn().map_err(starting)?;
    // It cannot fail on a kernel that runs the agent (5.3 and later): the verb would then
    // read an empty request once `child` is dropped, and end.
    let pidfd = rustix::process::pidfd_open(Pid::from_child(&child), PidfdFlags::empty())
        .map(Arc::new)
        .map_err(failed)?;
    let stdin = child
        .stdin
        .take()
        .map(ChildStdin::from_std)
        .transpose()
        .map_err(failed)?;
    let stdout = child
        .stdout
        .take()
        .map(ChildStdout::from_std)
        .transpose()
        .map_err(failed)?;
    let stderr = child
        .stderr
        .take()
        .map(ChildStderr::from_std)
        .transpose()
        .map_err(failed)?;
    let waited = Arc::clone(&pidfd);
    let mut started = Started { child, pidfd };
    let write = async move {
        // Dropped after the write, which closes it. A verb that ends without reading its
        // request is judged by how it ended, so a failed write is not a failure here.
        for mut stdin in stdin.into_iter() {
            let _ = stdin.write_all(request).await;
        }
    };
    let ended = tokio::task::spawn_blocking(move || {
        let exited = WaitIdOptions::EXITED | WaitIdOptions::NOWAIT;
        rustix::process::waitid(WaitId::PidFd(waited.as_fd()), exited).map(drop)
    });
    let (ended, (), out, err) = tokio::join!(
        ended,
        write,
        bounded(stdout, OUTPUT_LIMIT),
        bounded(stderr, REASON_LIMIT)
    );
    ended.map_err(failed)?.map_err(failed)?;
    // The verb has ended: the wait reaps it without blocking.
    let status = started.child.wait().map_err(failed)?;
    Ok(Ran { status, out, err })
}

/// The first `limit` bytes `pipe` gives until it closes; the rest is read and dropped, so
/// the writer never blocks on a full pipe.
async fn bounded(pipe: Option<impl AsyncRead + Unpin>, limit: usize) -> Vec<u8> {
    let mut kept = Vec::new();
    let mut buf = [0u8; 8192];
    for mut pipe in pipe.into_iter() {
        while let Ok(n @ 1..) = pipe.read(&mut buf).await {
            let room = limit.saturating_sub(kept.len()).min(n);
            kept.extend_from_slice(&buf[..room]);
        }
    }
    kept
}

/// The layer names the verb printed when it pulled, each `<n>.tar` or `<n>.tar.gz` with
/// `n` from 0 in order; the failure it said otherwise.
fn layer_names(ran: Ran) -> Result<Vec<String>, FetchError> {
    let reason = || {
        let said = String::from_utf8_lossy(&ran.err);
        let said = said.trim();
        let said = said
            .strip_prefix(&format!("js-agent {VERB}: "))
            .unwrap_or(said);
        format!("the fetch as the job user {}: {said}", ran.status)
    };
    match ran.status.code() {
        Some(0) => {}
        Some(code) if code == i32::from(INDEX) => return Err(FetchError::Index),
        _ => return Err(failed(reason())),
    }
    let text = std::str::from_utf8(&ran.out)
        .map_err(|_| failed("the fetch printed layer names that are not UTF-8"))?;
    text.lines()
        .enumerate()
        .map(|(n, name)| {
            let named = [format!("{n}.tar"), format!("{n}.tar.gz")].contains(&name.to_owned());
            named
                .then(|| name.to_owned())
                .ok_or_else(|| failed(format!("the fetch printed {name:?} as layer {n}")))
        })
        .collect()
}

/// Opens `path` without following a link or blocking (a FIFO), as a regular file with no
/// other name, gives it to the daemon when `daemon` names it, and makes it `0644` (by its
/// descriptor): writable by its owner alone, whatever mode the verb gave it.
fn take_file(path: &Path, daemon: Option<((u32, u32), Chown)>) -> Result<OwnedFd, FetchError> {
    let at = |why: String| failed(format!("{}: {why}", path.display()));
    let flags =
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC | OFlags::NOCTTY;
    let (fd, stat) = rustix::fs::open(path, flags, Mode::empty())
        .and_then(|fd| rustix::fs::fstat(&fd).map(|stat| (fd, stat)))
        .map_err(|e| at(e.to_string()))?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile {
        return Err(at("not a regular file".to_owned()));
    }
    if stat.st_nlink != 1 {
        return Err(at(format!("has {} names, not one", stat.st_nlink)));
    }
    let given = match daemon {
        Some(((uid, gid), chown)) => chown(&fd, uid, gid),
        None => Ok(()),
    };
    given
        .and_then(|()| Ok(rustix::fs::fchmod(&fd, Mode::from_raw_mode(0o644))?))
        .map_err(|e| at(e.to_string()))?;
    Ok(fd)
}

/// The config the verb kept at `path`: a regular file ([`take_file`]) of at most
/// [`CONFIG_LIMIT_BYTES`].
fn read_config(path: &Path, daemon: Option<((u32, u32), Chown)>) -> Result<Vec<u8>, FetchError> {
    let file = std::fs::File::from(take_file(path, daemon)?);
    let mut config = Vec::new();
    let limit = CONFIG_LIMIT_BYTES;
    file.take(limit + 1)
        .read_to_end(&mut config)
        .map_err(failed)?;
    if config.len() as u64 > limit {
        return Err(failed(format!(
            "{}: longer than {limit} bytes",
            path.display()
        )));
    }
    Ok(config)
}

/// Gives the directory `dir` (not following a link) to `ids` and makes it `0755` (by its
/// descriptor), the mode the image store made it: given back to the daemon, no other user
/// may write in it, whatever mode the verb gave it.
fn give_dir(dir: &Path, ids: (u32, u32), chown: Chown) -> Result<(), FetchError> {
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    rustix::fs::open(dir, flags, Mode::empty())
        .map_err(std::io::Error::from)
        .and_then(|fd| {
            chown(&fd, ids.0, ids.1)?;
            Ok(rustix::fs::fchmod(&fd, Mode::from_raw_mode(0o755))?)
        })
        .map_err(|e| {
            failed(format!(
                "giving {} to {}:{}: {e}",
                dir.display(),
                ids.0,
                ids.1
            ))
        })
}
