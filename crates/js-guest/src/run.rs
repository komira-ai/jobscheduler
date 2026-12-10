//! One command: its paths checked against the shares, started as the leader of its own
//! process group, reaped with its resource usage, and its whole group killed.
//!
//! The run ends when the leader ends, however that happens. Anything left in the group
//! at that point is killed, and the run is reported only once the group is empty, so
//! nothing the command started can write to the outputs share after the host has read
//! the exit. A process that leaves the group (`setsid`, `setpgid`) is not reached; in a
//! VM the guest is destroyed after the lease, which ends it.

use std::fs::{File, OpenOptions};
use std::io;
use std::os::unix::fs::OpenOptionsExt as _;
use std::os::unix::process::CommandExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use crate::wire::{OutputEntry, OutputKind, RunRequest, Usage};

/// The names of the command's stdout and stderr in the outputs share. A requested
/// output may not be either, or lie under either.
pub const STDOUT: &str = "stdout";
/// The name of the command's stderr in the outputs share.
pub const STDERR: &str = "stderr";

/// How often the leader is polled and the group's emptiness checked.
pub const POLL: Duration = Duration::from_millis(5);

/// How long a killed group may take to empty before the run is reported with
/// stragglers.
pub const DRAIN: Duration = Duration::from_secs(5);

/// A request the shares do not allow, or that cannot be expressed to the OS.
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum RequestError {
    /// The request has no program to run.
    #[error("argv is empty")]
    NoProgram,
    /// An argument, environment entry or path holds a NUL byte, which the OS cannot take.
    #[error("{0:?} holds a NUL byte")]
    Nul(String),
    /// An environment variable name is empty or contains `=`.
    #[error("environment name {0:?} is empty or holds '='")]
    EnvName(String),
    /// A path that must be plain and relative to its share is not.
    #[error("{what} {path:?} is not a plain relative path")]
    NotRelative {
        /// Which part of the request holds the path (`output` or `cwd`).
        what: &'static str,
        /// The offending path, as the request gave it.
        path: String,
    },
    /// A requested output is named `stdout` or `stderr`, or lies under one of them.
    #[error("output {0:?} is reserved for the command's stdout or stderr")]
    Reserved(String),
    /// The working directory is not a directory inside the command's base directory (the
    /// inputs share, or the working directory the agent was given).
    #[error("cwd {0:?} is not a directory inside the command's base directory")]
    Cwd(String),
}

/// Checks `req` and returns the working directory it names.
///
/// The working directory is resolved through symlinks and must still be inside the
/// inputs share: a symlink in the share that points out of it is refused.
///
/// # Errors
/// The first rule `req` breaks.
pub fn check(req: &RunRequest, inputs: &Path) -> Result<PathBuf, RequestError> {
    check_shape(req)?;
    resolve_cwd(req, inputs)
}

/// The rules [`check`] applies to the request alone, before any directory is looked at: a
/// program, no NUL byte, plain environment names, plain relative outputs that are not the
/// command's stdout or stderr, and a plain relative `cwd`.
///
/// # Errors
/// The first rule `req` breaks.
pub fn check_shape(req: &RunRequest) -> Result<(), RequestError> {
    if req.argv.is_empty() {
        return Err(RequestError::NoProgram);
    }
    let strings = req
        .argv
        .iter()
        .chain(req.env.iter().flat_map(|(k, v)| [k, v]))
        .chain(std::iter::once(&req.cwd))
        .chain(&req.outputs);
    if let Some(s) = strings.into_iter().find(|s| s.contains('\0')) {
        return Err(RequestError::Nul(s.clone()));
    }
    if let Some((k, _)) = req
        .env
        .iter()
        .find(|(k, _)| k.is_empty() || k.contains('='))
    {
        return Err(RequestError::EnvName(k.clone()));
    }
    for o in &req.outputs {
        if !plain_relative(o) {
            return Err(RequestError::NotRelative {
                what: "output",
                path: o.clone(),
            });
        }
        if [STDOUT, STDERR].contains(&o.split('/').next().unwrap_or_default()) {
            return Err(RequestError::Reserved(o.clone()));
        }
    }
    // The empty path names the share itself.
    if !req.cwd.is_empty() && !plain_relative(&req.cwd) {
        return Err(RequestError::NotRelative {
            what: "cwd",
            path: req.cwd.clone(),
        });
    }
    Ok(())
}

/// The directory `req.cwd` names below `base` (`base` itself for the empty `cwd`), resolved
/// through symlinks. It must still be inside `base` and be a directory.
///
/// # Errors
/// `base` or the directory is absent, is not a directory, or lies outside `base`.
pub fn resolve_cwd(req: &RunRequest, base: &Path) -> Result<PathBuf, RequestError> {
    let cwd_err = || RequestError::Cwd(req.cwd.clone());
    let root = base.canonicalize().map_err(|_| cwd_err())?;
    let cwd = root.join(&req.cwd).canonicalize().map_err(|_| cwd_err())?;
    if !cwd.starts_with(&root) || !cwd.is_dir() {
        return Err(cwd_err());
    }
    Ok(cwd)
}

/// Whether `p` is a non-empty relative path whose components are all names: not
/// absolute, no empty component (`a//b`, a trailing `/`), no `.` or `..`.
fn plain_relative(p: &str) -> bool {
    p.split('/').all(|c| !c.is_empty() && c != "." && c != "..")
}

/// A started command: the leader of its own process group, not yet reaped. Its pid,
/// which is also the group id, cannot be reused before [`Running::wait`] or
/// [`Running::try_reap`] reaps it.
#[derive(Debug)]
pub struct Running {
    pid: libc::pid_t,
    started: Instant,
}

/// How the leader ended, as `wait4` reported it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Reaped {
    /// `Ok(code)` for an exit, `Err(signal)` for a signal.
    pub status: Result<i32, i32>,
    /// The resource usage `wait4` reported for the leader.
    pub usage: Usage,
}

impl Running {
    /// Creates `stdout` and `stderr` in `outputs` (both must be new: a second agent on
    /// the same share cannot run a second command) and starts `req` in `cwd` with
    /// exactly `req.env`, stdin closed, as the leader of a new process group.
    ///
    /// # Errors
    /// A file already exists or cannot be created, or the program cannot be started.
    pub fn start(req: &RunRequest, cwd: &Path, outputs: &Path) -> io::Result<Self> {
        let stdout = create_new(&outputs.join(STDOUT))?;
        let stderr = create_new(&outputs.join(STDERR))?;
        let mut command = Command::new(&req.argv[0]);
        command
            .args(&req.argv[1..])
            .env_clear()
            .envs(req.env.iter().map(|(k, v)| (k, v)))
            .current_dir(cwd)
            .stdin(Stdio::null())
            .stdout(stdout)
            .stderr(stderr)
            .process_group(0);
        let started = Instant::now();
        let child = command.spawn()?;
        // Dropping a `std::process::Child` neither waits for it nor kills it: the
        // process is this type's to reap. A pid always fits `pid_t`.
        let pid = libc::pid_t::try_from(child.id()).map_err(io::Error::other)?;
        Ok(Self { pid, started })
    }

    /// The leader's pid, which is also its process group id.
    #[must_use]
    pub fn pid(&self) -> u32 {
        self.pid.unsigned_abs()
    }

    /// When the command was started.
    #[must_use]
    pub fn started(&self) -> Instant {
        self.started
    }

    /// Reaps the leader if it has ended.
    ///
    /// # Errors
    /// `wait4` failed (the leader is not this process's child).
    pub fn try_reap(&self) -> io::Result<Option<Reaped>> {
        self.reap(libc::WNOHANG)
    }

    /// Waits for the leader to end and reaps it.
    ///
    /// # Errors
    /// `wait4` failed.
    pub fn wait(&self) -> io::Result<Reaped> {
        // Without WNOHANG, `wait4` returns only once the leader is reaped, or fails.
        // This process installs no signal handler, so it is never interrupted.
        let reaped = self.reap(0)?;
        Ok(reaped.expect("wait4 without WNOHANG returns the child or an error"))
    }

    fn reap(&self, flags: libc::c_int) -> io::Result<Option<Reaped>> {
        let mut status: libc::c_int = 0;
        // SAFETY: `rusage` is a C struct of integers; all zeroes is a valid value.
        let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
        // SAFETY: both pointers are to live locals of the right types, which `wait4`
        // writes and does not keep.
        let reaped = unsafe { libc::wait4(self.pid, &raw mut status, flags, &raw mut usage) };
        match reaped {
            0 => Ok(None),
            -1 => Err(io::Error::last_os_error()),
            _ => Ok(Some(Reaped {
                status: if libc::WIFEXITED(status) {
                    Ok(libc::WEXITSTATUS(status))
                } else {
                    Err(libc::WTERMSIG(status))
                },
                usage: Usage {
                    user_micros: micros(usage.ru_utime),
                    system_micros: micros(usage.ru_stime),
                    peak_rss_bytes: rss_bytes(usage.ru_maxrss),
                    wall_micros: u64::try_from(self.started.elapsed().as_micros())
                        .unwrap_or(u64::MAX),
                },
            })),
        }
    }

    /// Sends SIGKILL to the whole process group.
    pub fn kill_group(&self) {
        kill_group(self.pid);
    }

    /// Kills the group until it is empty, for at most `limit`. Call it once the leader
    /// is reaped. Returns whether the group emptied.
    #[must_use]
    pub fn drain(&self, limit: Duration) -> bool {
        let give_up = Instant::now() + limit;
        loop {
            kill_group(self.pid);
            if !group_exists(self.pid) {
                return true;
            }
            if Instant::now() >= give_up {
                return false;
            }
            std::thread::sleep(POLL);
        }
    }
}

fn kill_group(pgid: libc::pid_t) {
    // SAFETY: `kill` takes plain integers. A negative pid names a process group; one
    // that is empty makes the call fail with ESRCH, which is what a kill of finished
    // work should do: nothing.
    unsafe { libc::kill(-pgid, libc::SIGKILL) };
}

fn group_exists(pgid: libc::pid_t) -> bool {
    // SAFETY: signal 0 checks only that the group exists and may be signalled.
    let rc = unsafe { libc::kill(-pgid, 0) };
    rc == 0 || io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
}

fn create_new(path: &Path) -> io::Result<File> {
    OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o644)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
}

// `tv_usec` is an `i32` on macOS and an `i64` on Linux, where the conversion is a no-op.
#[allow(clippy::useless_conversion)]
fn micros(t: libc::timeval) -> u64 {
    let micros = i64::from(t.tv_sec) * 1_000_000 + i64::from(t.tv_usec);
    u64::try_from(micros).unwrap_or(0)
}

/// `ru_maxrss` is in bytes on macOS.
#[cfg(target_os = "macos")]
fn rss_bytes(maxrss: libc::c_long) -> u64 {
    u64::try_from(maxrss).unwrap_or(0)
}

/// `ru_maxrss` is in KiB on Linux.
#[cfg(not(target_os = "macos"))]
fn rss_bytes(maxrss: libc::c_long) -> u64 {
    u64::try_from(maxrss).unwrap_or(0) * 1024
}

/// What each of `paths` holds under `outputs`, looking at every component without
/// following a symlink: a component on the way that is not a real directory makes the
/// output missing.
#[must_use]
pub fn report_outputs(outputs: &Path, paths: &[String]) -> Vec<OutputEntry> {
    paths
        .iter()
        .map(|p| {
            let (kind, size) = examine(outputs, p);
            OutputEntry {
                path: p.clone(),
                kind,
                size,
            }
        })
        .collect()
}

fn examine(root: &Path, rel: &str) -> (OutputKind, u64) {
    // `check` has made `rel` a plain relative path: names separated by single slashes.
    let (dirs, last) = rel.rsplit_once('/').unwrap_or(("", rel));
    let mut at = root.to_path_buf();
    for dir in dirs.split('/').filter(|d| !d.is_empty()) {
        at.push(dir);
        if !std::fs::symlink_metadata(&at).is_ok_and(|m| m.file_type().is_dir()) {
            return (OutputKind::Missing, 0);
        }
    }
    at.push(last);
    let Ok(meta) = std::fs::symlink_metadata(&at) else {
        return (OutputKind::Missing, 0);
    };
    let t = meta.file_type();
    if t.is_symlink() {
        (OutputKind::Symlink, 0)
    } else if t.is_file() {
        (OutputKind::File, meta.len())
    } else if t.is_dir() {
        (OutputKind::Directory, 0)
    } else {
        (OutputKind::Other, 0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_dir::TestDir;

    /// A request with a program and the working directory `cwd`.
    fn request_in(cwd: &str) -> RunRequest {
        RunRequest {
            argv: vec!["/bin/true".to_owned()],
            cwd: cwd.to_owned(),
            ..RunRequest::default()
        }
    }

    /// Proves the working directory is the base itself for an empty `cwd` and the directory
    /// below it otherwise, resolved to its real path, for `check` and for `resolve_cwd` over
    /// any base. Catches a working directory taken from the wrong base.
    #[test]
    fn the_working_directory_is_below_the_base_it_is_resolved_in() {
        let dir = TestDir::under(std::env::temp_dir(), "kg-run-cwd");
        let (inputs, work) = (dir.join("inputs"), dir.join("work"));
        std::fs::create_dir_all(inputs.join("sub")).expect("inputs");
        std::fs::create_dir_all(work.join("sub/deeper")).expect("work");
        let real = |p: &Path| p.canonicalize().expect("canonical");
        assert_eq!(check(&request_in(""), &inputs), Ok(real(&inputs)));
        assert_eq!(
            check(&request_in("sub"), &inputs),
            Ok(real(&inputs.join("sub")))
        );
        assert_eq!(resolve_cwd(&request_in(""), &work), Ok(real(&work)));
        let deeper = request_in("sub/deeper");
        assert_eq!(
            resolve_cwd(&deeper, &work),
            Ok(real(&work.join("sub/deeper")))
        );
        assert_eq!(
            resolve_cwd(&deeper, &inputs),
            Err(RequestError::Cwd("sub/deeper".to_owned()))
        );
    }

    /// Proves a working directory that is absent, is a file, is not plain, or reaches out of
    /// its base through a link is refused, and a base that is absent is too. Catches a command
    /// started outside the share it was meant to stay in.
    #[test]
    fn a_working_directory_outside_its_base_is_refused() {
        let dir = TestDir::under(std::env::temp_dir(), "kg-run-cwd-out");
        let base = dir.join("base");
        std::fs::create_dir_all(&base).expect("base");
        std::fs::write(base.join("file"), b"x").expect("file");
        std::os::unix::fs::symlink(&*dir, base.join("out")).expect("link");
        for cwd in ["absent", "file", "out"] {
            assert_eq!(
                check(&request_in(cwd), &base),
                Err(RequestError::Cwd(cwd.to_owned())),
                "{cwd}"
            );
        }
        assert_eq!(
            check(&request_in(""), &base.join("no-such-base")),
            Err(RequestError::Cwd(String::new()))
        );
        assert_eq!(
            check(&request_in("../x"), &base),
            Err(RequestError::NotRelative {
                what: "cwd",
                path: "../x".to_owned()
            })
        );
        assert_eq!(
            check_shape(&request_in("../x")),
            Err(RequestError::NotRelative {
                what: "cwd",
                path: "../x".to_owned()
            })
        );
        assert_eq!(check_shape(&request_in("sub")), Ok(()));
    }

    /// Catches a failed `wait4` read as "still running" (the agent would poll
    /// forever) rather than reported.
    #[test]
    fn reaping_a_process_that_is_not_a_child_fails() {
        let not_ours = Running {
            pid: libc::pid_t::try_from(std::process::id()).expect("pid"),
            started: Instant::now(),
        };
        let error = not_ours
            .try_reap()
            .expect_err("this process is not its own child");
        assert_eq!(error.raw_os_error(), Some(libc::ECHILD));
    }

    /// Catches a reap that reports a leader still running as ended, or one that ended as
    /// still running (the agent would stop waiting on a live command, or poll forever):
    /// `try_reap` is `None` while `sleep` runs, and the signal that ended it once it is
    /// killed.
    #[test]
    fn a_running_leader_is_not_reaped_until_it_ends() {
        let mut command = Command::new("/bin/sleep");
        command.arg("30").process_group(0);
        #[allow(clippy::zombie_processes)]
        let child = command.spawn().expect("spawned");
        let running = Running {
            pid: libc::pid_t::try_from(child.id()).expect("pid"),
            started: Instant::now(),
        };
        assert_eq!(running.try_reap().expect("polled"), None);
        running.kill_group();
        let reaped = running.wait().expect("reaped");
        assert_eq!(reaped.status, Err(libc::SIGKILL));
        // Reaped once, the leader is nobody's child any more: waiting again is an error,
        // not a second report.
        assert!(running.wait().is_err());
    }

    /// Catches a leader that ended by itself being reported as killed: the exit status
    /// is the one the command chose.
    #[test]
    fn a_leader_that_exits_is_reaped_with_its_status() {
        let mut command = Command::new("/bin/sleep");
        command.arg("0").process_group(0);
        #[allow(clippy::zombie_processes)]
        let child = command.spawn().expect("spawned");
        let running = Running {
            pid: libc::pid_t::try_from(child.id()).expect("pid"),
            started: Instant::now(),
        };
        assert_eq!(running.wait().expect("reaped").status, Ok(0));
    }

    /// Catches a drain that reports an empty group while a member is left (on Linux,
    /// the leader killed but not yet reaped), and one that never notices the group
    /// is gone.
    #[test]
    fn drain_waits_for_the_group_to_empty() {
        let mut command = Command::new("/bin/sleep");
        command.arg("30").process_group(0);
        // `Running::wait` below reaps it, as `Running::start` leaves it to.
        #[allow(clippy::zombie_processes)]
        let child = command.spawn().expect("spawned");
        let running = Running {
            pid: libc::pid_t::try_from(child.id()).expect("pid"),
            started: Instant::now(),
        };
        // Linux counts a zombie as a member of its group; whether macOS does is not
        // relied on, so there the drain only has to kill.
        let drained = running.drain(Duration::from_millis(50));
        #[cfg(target_os = "linux")]
        assert!(!drained, "the unreaped leader is a member");
        #[cfg(not(target_os = "linux"))]
        let _ = drained;
        let reaped = running.wait().expect("reaped");
        assert_eq!(reaped.status, Err(libc::SIGKILL));
        assert!(
            running.drain(DRAIN),
            "the group is empty once the leader is reaped"
        );
    }
}
