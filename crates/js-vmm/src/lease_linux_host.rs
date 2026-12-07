//! What the Linux VM driver ([`crate::lease_linux`]) needs of the host, behind one trait,
//! and the real implementation of it.
//!
//! [`VmHost`] holds the calls that start or end a process, change a file's owner, move the
//! helper between cgroups or make a file system. Plain file work under the store (making
//! directories and sparse files, hard links, writing `vm.json`) is done by the driver
//! itself. A test drives the driver over a fake host and never starts a process.
//!
//! [`RealVmHost`] is thin on purpose: every program it starts is named by an absolute path
//! with an empty environment, a process is ended through a pidfd (so a pid that was reused
//! is never signalled), and the only text it parses (`/etc/passwd`, `/proc/<pid>/stat`,
//! `/proc/<pid>/comm`) goes through plain functions that a test calls with literal text.

use std::fs::OpenOptions;
use std::io::{self, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;

use js_guest::wire::TOKEN_LEN;
use rustix::process::{Pid, PidfdFlags, Signal, pidfd_open, pidfd_send_signal};

use crate::system::{Clock, RealClock};

/// The name of the unprivileged account every VM runs as (`sysusers.conf` of the js-agent
/// package makes it).
pub const VM_USER: &str = "jsvm";

/// The `mkfs.ext4` the real host runs: e2fsprogs' own path on the supported hosts, where
/// `/sbin` is a link to `/usr/sbin`.
pub const MKFS_EXT4: &str = "/usr/sbin/mkfs.ext4";

/// The name Firecracker's process has, as `/proc/<pid>/comm` shows it: the jailer copies
/// the binary into the jail under its own file name.
pub const FIRECRACKER_COMM: &str = "firecracker";

/// The numeric identity the VMs run as.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VmUser {
    /// The user id.
    pub uid: u32,
    /// The group id.
    pub gid: u32,
}

/// The processes, cgroups, owners and file systems of one host, as the Linux VM driver
/// uses them.
pub trait VmHost: Send + Sync {
    /// The ids of the VM user ([`VM_USER`]).
    ///
    /// # Errors
    ///
    /// The user does not exist, or the account database cannot be read.
    fn vm_user(&self) -> Result<VmUser, String>;

    /// Runs the jailer, `argv[0]` being its path, and waits for it to return: it forks
    /// Firecracker into a PID namespace of its own and returns. The jailer's standard error
    /// is appended to `log`; its standard output is dropped (it would carry the guest's
    /// console).
    ///
    /// # Errors
    ///
    /// The jailer did not start or returned a failure status.
    fn start_jailer(&self, argv: &[String], log: &Path) -> Result<(), String>;

    /// The control groups of process `pid`, or of this process when `pid` is `None`: the
    /// text of `/proc/<pid>/cgroup`.
    ///
    /// # Errors
    ///
    /// The file cannot be read (the process is gone).
    fn cgroup_of(&self, pid: Option<u32>) -> io::Result<String>;

    /// Whether `pid` is a running Firecracker (a zombie is not running).
    fn alive(&self, pid: u32) -> bool;

    /// Sends SIGKILL to the Firecracker `pid`. A process that is gone already is not an
    /// error.
    ///
    /// # Errors
    ///
    /// The signal could not be sent to a process that is there.
    fn kill9(&self, pid: u32) -> io::Result<()>;

    /// Moves this process into the cgroup directory `dir`.
    ///
    /// # Errors
    ///
    /// The cgroup refuses the process.
    fn enter_cgroup(&self, dir: &Path) -> io::Result<()>;

    /// Makes `image`, an existing file, an ext4 file system: empty, or holding a copy of
    /// the directory `from` when given (`mkfs.ext4 -d`, which needs no mount).
    ///
    /// # Errors
    ///
    /// The tool failed; its own text is the error.
    fn mkfs_ext4(&self, image: &Path, from: Option<&Path>) -> Result<(), String>;

    /// Makes `path` owned by `user` and its group.
    ///
    /// # Errors
    ///
    /// The owner could not be changed.
    fn chown(&self, path: &Path, user: VmUser) -> io::Result<()>;

    /// Removes the directory `path` and everything in it. A directory that is not there is
    /// an error of kind `NotFound`.
    ///
    /// # Errors
    ///
    /// Something could not be removed.
    fn remove_tree(&self, path: &Path) -> io::Result<()>;

    /// A fresh token from a random source.
    ///
    /// # Errors
    ///
    /// The source cannot be read.
    fn token(&self) -> io::Result<[u8; TOKEN_LEN]>;

    /// The clock the driver's waits read and pass time on.
    fn clock(&self) -> Arc<dyn Clock>;
}

/// The ids of `name` in the text of an `/etc/passwd`, or `None` when no line names it or
/// the line's ids are not numbers.
#[must_use]
pub fn parse_passwd(text: &str, name: &str) -> Option<VmUser> {
    text.lines().find_map(|line| {
        let mut fields = line.split(':');
        (fields.next() == Some(name)).then_some(())?;
        let uid = fields.nth(1)?.parse().ok()?;
        let gid = fields.next()?.parse().ok()?;
        Some(VmUser { uid, gid })
    })
}

/// Whether the text of `/proc/<pid>/stat` says the process is a zombie: the state letter
/// follows the last `)`, because the command name between the parentheses may hold both.
#[must_use]
pub fn is_zombie(stat: &str) -> bool {
    stat.rsplit_once(')')
        .is_some_and(|(_, rest)| rest.trim_start().starts_with('Z'))
}

/// Whether the text of `/proc/<pid>/comm` names Firecracker.
#[must_use]
pub fn is_firecracker(comm: &str) -> bool {
    comm.trim_end() == FIRECRACKER_COMM
}

/// The host this process runs on.
#[derive(Debug, Default, Clone, Copy)]
pub struct RealVmHost;

impl RealVmHost {
    /// The pidfd of `pid` when it is a live Firecracker: a process whose name differs is a
    /// pid that was reused, and one that is a zombie has ended. The name is read after the
    /// pidfd is open, so a pid reused from here on is not the one a later signal reaches.
    fn firecracker(pid: u32) -> Option<rustix::fd::OwnedFd> {
        let raw = i32::try_from(pid).ok()?;
        let fd = pidfd_open(Pid::from_raw(raw)?, PidfdFlags::empty()).ok()?;
        let comm = std::fs::read_to_string(format!("/proc/{pid}/comm")).ok()?;
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        (is_firecracker(&comm) && !is_zombie(&stat)).then_some(fd)
    }
}

/// The text of a failed tool: its status and what it wrote to standard error.
fn failure(what: &str, out: &std::process::Output) -> String {
    format!(
        "{what} failed ({}): {}",
        out.status,
        String::from_utf8_lossy(&out.stderr).trim()
    )
}

impl VmHost for RealVmHost {
    fn vm_user(&self) -> Result<VmUser, String> {
        let text =
            std::fs::read_to_string("/etc/passwd").map_err(|e| format!("read /etc/passwd: {e}"))?;
        parse_passwd(&text, VM_USER).ok_or_else(|| format!("the user {VM_USER} does not exist"))
    }

    fn start_jailer(&self, argv: &[String], log: &Path) -> Result<(), String> {
        let (program, args) = argv.split_first().ok_or("no jailer command")?;
        let log = OpenOptions::new()
            .create(true)
            .append(true)
            .open(log)
            .map_err(|e| format!("open {}: {e}", log.display()))?;
        let status = Command::new(program)
            .args(args)
            .env_clear()
            .current_dir("/")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(log)
            .status()
            .map_err(|e| format!("run {program}: {e}"))?;
        status
            .success()
            .then_some(())
            .ok_or_else(|| format!("the jailer failed ({status})"))
    }

    fn cgroup_of(&self, pid: Option<u32>) -> io::Result<String> {
        let path = pid.map_or_else(
            || "/proc/self/cgroup".to_owned(),
            |pid| format!("/proc/{pid}/cgroup"),
        );
        std::fs::read_to_string(path)
    }

    fn alive(&self, pid: u32) -> bool {
        Self::firecracker(pid).is_some()
    }

    fn kill9(&self, pid: u32) -> io::Result<()> {
        match Self::firecracker(pid) {
            Some(fd) => pidfd_send_signal(&fd, Signal::KILL).map_err(io::Error::from),
            None => Ok(()),
        }
    }

    fn enter_cgroup(&self, dir: &Path) -> io::Result<()> {
        // "0" is the writer itself.
        OpenOptions::new()
            .write(true)
            .open(dir.join("cgroup.procs"))?
            .write_all(b"0")
    }

    fn mkfs_ext4(&self, image: &Path, from: Option<&Path>) -> Result<(), String> {
        let mut command = Command::new(MKFS_EXT4);
        command.args(["-F", "-q"]).env_clear().stdin(Stdio::null());
        if let Some(from) = from {
            command.arg("-d").arg(from);
        }
        let out = command
            .arg(image)
            .output()
            .map_err(|e| format!("run {MKFS_EXT4}: {e}"))?;
        out.status
            .success()
            .then_some(())
            .ok_or_else(|| failure("mkfs.ext4", &out))
    }

    fn chown(&self, path: &Path, user: VmUser) -> io::Result<()> {
        std::os::unix::fs::chown(path, Some(user.uid), Some(user.gid))
    }

    fn remove_tree(&self, path: &Path) -> io::Result<()> {
        std::fs::remove_dir_all(path)
    }

    fn token(&self) -> io::Result<[u8; TOKEN_LEN]> {
        crate::lease_system::random_token()
    }

    fn clock(&self) -> Arc<dyn Clock> {
        Arc::new(RealClock::new())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PASSWD: &str = "root:x:0:0:root:/root:/bin/bash\n\
        jsvm:x:995:993:jobscheduler VM user:/nonexistent:/usr/sbin/nologin\n\
        jsvmx:x:1:2::/:/bin/false\n\
        broken:x:abc:def::/:/bin/false\n\
        short:x:5\n";

    /// Asserts the passwd parser finds the ids of exactly the named account. Catches a
    /// parser that matches a name prefix or reads the wrong columns.
    #[test]
    fn passwd_gives_the_ids_of_the_named_account_only() {
        assert_eq!(
            parse_passwd(PASSWD, "jsvm"),
            Some(VmUser { uid: 995, gid: 993 })
        );
        assert_eq!(
            parse_passwd(PASSWD, "root"),
            Some(VmUser { uid: 0, gid: 0 })
        );
        assert_eq!(parse_passwd(PASSWD, "jsv"), None);
        assert_eq!(parse_passwd(PASSWD, "nobody"), None);
    }

    /// Asserts a line whose ids are not numbers, or that is too short, names nobody.
    /// Catches a parser that turns a damaged line into uid 0.
    #[test]
    fn a_damaged_passwd_line_names_nobody() {
        assert_eq!(parse_passwd(PASSWD, "broken"), None);
        assert_eq!(parse_passwd(PASSWD, "short"), None);
        assert_eq!(parse_passwd("", "jsvm"), None);
    }

    /// Asserts the zombie test reads the state after the last parenthesis. Catches a test
    /// fooled by a command name that holds a parenthesis and a `Z`.
    #[test]
    fn a_zombie_is_read_from_the_state_after_the_last_parenthesis() {
        assert!(is_zombie("42 (firecracker) Z 1 42 42 0 -1"));
        assert!(!is_zombie("42 (firecracker) S 1 42 42 0 -1"));
        assert!(!is_zombie("42 (a) Z (b) S 1 42"));
        assert!(is_zombie("42 (a) S (b)) Z 1 42"));
        assert!(!is_zombie("no parenthesis"));
    }

    /// Asserts only the exact process name counts as Firecracker. Catches a signal sent to
    /// a reused pid of another program, or to one whose name merely starts the same.
    #[test]
    fn only_the_exact_name_is_firecracker() {
        assert!(is_firecracker("firecracker\n"));
        assert!(!is_firecracker("firecracker-x\n"));
        assert!(!is_firecracker("bash\n"));
    }
}
