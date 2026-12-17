//! What the Linux VM driver ([`crate::lease_linux`]) needs of the host, behind one trait,
//! and the real implementation of it.
//!
//! [`VmHost`] holds the calls that start or end a process, change a file's owner, move the
//! helper between cgroups, make a file system, read the free space of one, or run work with
//! other file-system ids (the reads of the outputs disk as the VM user and the writes into
//! the put mount as its owner ids). Plain file work under the store (making directories and
//! sparse files, hard links, writing `vm.json`) is done by the driver itself. A test drives the driver over a fake host and never starts a process.
//!
//! [`RealVmHost`] is thin on purpose: every program it starts is named by an absolute path
//! with an empty environment, a process is ended through a pidfd (so a pid that was reused
//! is never signalled), and the only text it parses (`/etc/passwd`, `/proc/<pid>/stat`,
//! `/proc/<pid>/comm`) goes through plain functions that a test calls with literal text. The
//! paths of the account database, of `mkfs.ext4` and of `/proc` are fields of the host, so a
//! test runs it over a scratch directory and harmless programs.

use std::ffi::OsString;
use std::fs::OpenOptions;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;

use js_guest::wire::TOKEN_LEN;
use rustix::process::{Pid, PidfdFlags, Signal, pidfd_open, pidfd_send_signal};

use crate::lease_linux_disks::CONSOLE_LOG;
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

/// What a file system has free for a writer that is not root, as `statvfs` says it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FreeSpace {
    /// Bytes.
    pub bytes: u64,
    /// Inodes; [`u64::MAX`] on a file system that makes inodes as it needs them and so has
    /// no count of them (`f_files` is 0, as on btrfs).
    pub inodes: u64,
}

impl FreeSpace {
    /// The free space of the `statvfs` fields: `available` blocks of `fragment` bytes, and
    /// `available_inodes` of `inodes` in all.
    #[must_use]
    pub fn of(available: u64, fragment: u64, inodes: u64, available_inodes: u64) -> Self {
        Self {
            bytes: available.saturating_mul(fragment),
            inodes: if inodes == 0 {
                u64::MAX
            } else {
                available_inodes
            },
        }
    }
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
    /// is appended to `log`, and its standard output, which Firecracker inherits and writes
    /// the guest's console to, to the file `console.log` beside `log`, so a boot that fails
    /// can be read after it.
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
    /// the directory `from` when given (`mkfs.ext4 -d`, which needs no mount). With
    /// `inodes` the file system has at least that many inodes, 4 KiB blocks and no
    /// journal: the image of a tree the guest only reads, which `mkfs.ext4`'s own count of
    /// inodes (from its size) may be too small for.
    ///
    /// # Errors
    ///
    /// The tool failed; its own text is the error.
    fn mkfs_ext4(
        &self,
        image: &Path,
        from: Option<&Path>,
        inodes: Option<u64>,
    ) -> Result<(), String>;

    /// Makes `path` owned by `user` and its group.
    ///
    /// # Errors
    ///
    /// The owner could not be changed.
    fn chown(&self, path: &Path, user: VmUser) -> io::Result<()>;

    /// What the file system of `dir` has free.
    ///
    /// # Errors
    ///
    /// The file system cannot be asked (`dir` is missing).
    fn free_space(&self, dir: &Path) -> io::Result<FreeSpace>;

    /// Removes the directory `path` and everything in it. A directory that is not there is
    /// an error of kind `NotFound`.
    ///
    /// # Errors
    ///
    /// Something could not be removed.
    fn remove_tree(&self, path: &Path) -> io::Result<()>;

    /// Runs `f` with the file-system user and group ids of the thread that runs it set to
    /// `ids`, which are what the kernel checks and gives to the files it opens and makes
    /// (`setfsuid`), and returns what `f` returns. A driver whose process is root runs the
    /// reads and writes of an untrusted disk's files this way.
    ///
    /// # Errors
    ///
    /// The ids could not be set; `f` did not run.
    fn with_fs_ids<R: Send>(&self, ids: VmUser, f: impl FnOnce() -> R + Send) -> io::Result<R>;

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

/// The command line of `mkfs.ext4` for `image`: forced and quiet, with `inodes` inodes of
/// 4 KiB blocks and no journal when given, and with a copy of the directory `from` when
/// given.
#[must_use]
pub fn mkfs_args(image: &Path, from: Option<&Path>, inodes: Option<u64>) -> Vec<OsString> {
    let mut args: Vec<OsString> = vec!["-F".into(), "-q".into()];
    if let Some(inodes) = inodes {
        args.extend(["-b", "4096", "-O", "^has_journal"].map(OsString::from));
        args.push("-N".into());
        args.push(inodes.to_string().into());
    }
    if let Some(from) = from {
        args.push("-d".into());
        args.push(from.into());
    }
    args.push(image.into());
    args
}

/// The host this process runs on. The paths of the system files and tools it reads and runs
/// are fields, so a test points them at a scratch directory or a harmless program.
pub struct RealVmHost {
    accounts: PathBuf,
    mkfs: PathBuf,
    proc: PathBuf,
}

impl Default for RealVmHost {
    fn default() -> Self {
        Self::new()
    }
}

impl RealVmHost {
    /// The host with the system's own `/etc/passwd`, [`MKFS_EXT4`] and `/proc`.
    #[must_use]
    pub fn new() -> Self {
        Self::with_paths("/etc/passwd".into(), MKFS_EXT4.into(), "/proc".into())
    }

    /// A host reading the account database `accounts`, running the program `mkfs` as
    /// `mkfs.ext4` and reading process files under `proc`.
    #[must_use]
    pub fn with_paths(accounts: PathBuf, mkfs: PathBuf, proc: PathBuf) -> Self {
        Self {
            accounts,
            mkfs,
            proc,
        }
    }

    /// The pidfd of `pid` when it is a live Firecracker according to the process files under
    /// `proc`: a process whose name differs is a pid that was reused, and one that is a
    /// zombie has ended. The name is read after the pidfd is open, so a pid reused from here
    /// on is not the one a later signal reaches.
    fn firecracker(proc: &Path, pid: u32) -> Option<rustix::fd::OwnedFd> {
        let raw = i32::try_from(pid).ok()?;
        let fd = pidfd_open(Pid::from_raw(raw)?, PidfdFlags::empty()).ok()?;
        let dir = proc.join(pid.to_string());
        let comm = std::fs::read_to_string(dir.join("comm")).ok()?;
        let stat = std::fs::read_to_string(dir.join("stat")).ok()?;
        (is_firecracker(&comm) && !is_zombie(&stat)).then_some(fd)
    }
}

/// Sets the file-system group id and then the user id of the calling thread to `ids`.
/// `setfsuid` cannot say that it failed, so each id is read back (an id of `-1` changes
/// nothing and returns the current one).
fn set_fs_ids(ids: VmUser) -> io::Result<()> {
    use nix::unistd::{Gid, Uid, setfsgid, setfsuid};
    setfsgid(Gid::from_raw(ids.gid));
    let gid = setfsgid(Gid::from_raw(u32::MAX)).as_raw();
    setfsuid(Uid::from_raw(ids.uid));
    let uid = setfsuid(Uid::from_raw(u32::MAX)).as_raw();
    match (gid == ids.gid, uid == ids.uid) {
        (true, true) => Ok(()),
        (false, _) => Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!("setfsgid({}) was refused", ids.gid),
        )),
        (true, false) => Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!("setfsuid({}) was refused", ids.uid),
        )),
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
        let text = std::fs::read_to_string(&self.accounts)
            .map_err(|e| format!("read {}: {e}", self.accounts.display()))?;
        parse_passwd(&text, VM_USER).ok_or_else(|| format!("the user {VM_USER} does not exist"))
    }

    fn start_jailer(&self, argv: &[String], log: &Path) -> Result<(), String> {
        let (program, args) = argv.split_first().ok_or("no jailer command")?;
        let append = |path: &Path| {
            OpenOptions::new()
                .create(true)
                .append(true)
                .open(path)
                .map_err(|e| format!("open {}: {e}", path.display()))
        };
        let console = log.with_file_name(CONSOLE_LOG);
        let log = append(log)?;
        let console = append(&console)?;
        let status = Command::new(program)
            .args(args)
            .env_clear()
            .current_dir("/")
            .stdin(Stdio::null())
            .stdout(console)
            .stderr(log)
            .status()
            .map_err(|e| format!("run {program}: {e}"))?;
        status
            .success()
            .then_some(())
            .ok_or_else(|| format!("the jailer failed ({status})"))
    }

    fn cgroup_of(&self, pid: Option<u32>) -> io::Result<String> {
        let dir = pid.map_or_else(|| "self".to_owned(), |pid| pid.to_string());
        std::fs::read_to_string(self.proc.join(dir).join("cgroup"))
    }

    fn alive(&self, pid: u32) -> bool {
        Self::firecracker(&self.proc, pid).is_some()
    }

    fn kill9(&self, pid: u32) -> io::Result<()> {
        match Self::firecracker(&self.proc, pid) {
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

    fn mkfs_ext4(
        &self,
        image: &Path,
        from: Option<&Path>,
        inodes: Option<u64>,
    ) -> Result<(), String> {
        let out = Command::new(&self.mkfs)
            .args(mkfs_args(image, from, inodes))
            .env_clear()
            .stdin(Stdio::null())
            .output()
            .map_err(|e| format!("run {}: {e}", self.mkfs.display()))?;
        out.status
            .success()
            .then_some(())
            .ok_or_else(|| failure("mkfs.ext4", &out))
    }

    fn chown(&self, path: &Path, user: VmUser) -> io::Result<()> {
        std::os::unix::fs::chown(path, Some(user.uid), Some(user.gid))
    }

    fn free_space(&self, dir: &Path) -> io::Result<FreeSpace> {
        let stat = rustix::fs::statvfs(dir)?;
        Ok(FreeSpace::of(
            stat.f_bavail,
            stat.f_frsize,
            stat.f_files,
            stat.f_favail,
        ))
    }

    fn remove_tree(&self, path: &Path) -> io::Result<()> {
        std::fs::remove_dir_all(path)
    }

    fn with_fs_ids<R: Send>(&self, ids: VmUser, f: impl FnOnce() -> R + Send) -> io::Result<R> {
        // The ids belong to the thread, and a thread of its own ends with them: nothing has
        // to be restored, not even when `f` panics.
        std::thread::scope(|scope| {
            let run = scope.spawn(move || set_fs_ids(ids).map(|()| f()));
            run.join()
                .unwrap_or_else(|panic| std::panic::resume_unwind(panic))
        })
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

    const ACCOUNTS: &str = "root:x:0:0:root:/root:/bin/bash\n\
        jsvm:x:995:993:jobscheduler VM user:/nonexistent:/usr/sbin/nologin\n\
        jsvmx:x:1:2::/:/bin/false\n\
        broken:x:abc:def::/:/bin/false\n\
        short:x:5\n";

    /// Asserts the passwd parser finds the ids of exactly the named account. Catches a
    /// parser that matches a name prefix or reads the wrong columns.
    #[test]
    fn passwd_gives_the_ids_of_the_named_account_only() {
        assert_eq!(
            parse_passwd(ACCOUNTS, "jsvm"),
            Some(VmUser { uid: 995, gid: 993 })
        );
        assert_eq!(
            parse_passwd(ACCOUNTS, "root"),
            Some(VmUser { uid: 0, gid: 0 })
        );
        assert_eq!(parse_passwd(ACCOUNTS, "jsv"), None);
        assert_eq!(parse_passwd(ACCOUNTS, "nobody"), None);
    }

    /// Asserts a line whose ids are not numbers, or that is too short, names nobody.
    /// Catches a parser that turns a damaged line into uid 0.
    #[test]
    fn a_damaged_passwd_line_names_nobody() {
        assert_eq!(parse_passwd(ACCOUNTS, "broken"), None);
        assert_eq!(parse_passwd(ACCOUNTS, "short"), None);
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

    use std::os::unix::fs::MetadataExt;
    use std::os::unix::process::ExitStatusExt;
    use std::process::{ExitStatus, Output};
    use std::time::Duration;

    use js_testkit::dir::TestDir;

    fn scratch(name: &str) -> TestDir {
        TestDir::under(std::env::temp_dir(), name)
    }

    /// A host over a scratch directory: its own passwd file, `true` as `mkfs.ext4` and a
    /// `proc` directory of its own.
    fn host_in(dir: &TestDir) -> RealVmHost {
        RealVmHost::with_paths(dir.join("accounts"), "/bin/true".into(), dir.join("proc"))
    }

    /// A pid that no process has any more: a child that ended and was waited for.
    fn gone_pid() -> u32 {
        let mut child = Command::new("/bin/true").spawn().expect("spawn true");
        let pid = child.id();
        child.wait().expect("wait");
        pid
    }

    fn strings(args: &[&str]) -> Vec<String> {
        args.iter().map(|a| (*a).to_owned()).collect()
    }

    /// Asserts the `mkfs.ext4` command line has the `-d` directory before the image only
    /// when a directory is given, and the inode count, the block size and the missing
    /// journal only when a count is given. Catches an image argument before its options, a
    /// `-d` with nothing to copy, and an image of a tree made with the tool's own count of
    /// inodes.
    #[test]
    fn mkfs_gets_the_directory_option_only_with_a_directory() {
        let image = Path::new("/s/o.ext4");
        assert_eq!(
            mkfs_args(image, None, None),
            vec![OsString::from("-F"), "-q".into(), "/s/o.ext4".into()]
        );
        assert_eq!(
            mkfs_args(image, Some(Path::new("/s/in")), None),
            ["-F", "-q", "-d", "/s/in", "/s/o.ext4"].map(OsString::from)
        );
        assert_eq!(
            mkfs_args(image, Some(Path::new("/s/in")), Some(20_032)),
            [
                "-F",
                "-q",
                "-b",
                "4096",
                "-O",
                "^has_journal",
                "-N",
                "20032",
                "-d",
                "/s/in",
                "/s/o.ext4"
            ]
            .map(OsString::from)
        );
    }

    /// Asserts the failure text holds the status and the trimmed standard error. Catches an
    /// error that drops the tool's own words.
    #[test]
    fn a_failed_tool_is_described_by_its_status_and_its_words() {
        let out = Output {
            status: ExitStatus::from_raw(256),
            stdout: Vec::new(),
            stderr: b"no space\n".to_vec(),
        };
        assert_eq!(
            failure("mkfs.ext4", &out),
            "mkfs.ext4 failed (exit status: 1): no space"
        );
    }

    /// Asserts the user comes from the host's passwd file, and an unreadable file and a
    /// missing user are different errors. Catches a lookup of the wrong file or one that
    /// answers uid 0 when the account is absent.
    #[test]
    fn the_vm_user_is_read_from_the_hosts_passwd_file() {
        let dir = scratch("host-accounts");
        let host = host_in(&dir);
        let err = host.vm_user().unwrap_err();
        let read = format!("read {}: ", dir.join("accounts").display());
        assert!(err.starts_with(&read), "the error names the file it read");
        std::fs::write(dir.join("accounts"), "root:x:0:0::/root:/bin/sh\n").expect("accounts");
        assert_eq!(
            host.vm_user(),
            Err("the user jsvm does not exist".to_owned())
        );
        std::fs::write(dir.join("accounts"), ACCOUNTS).expect("accounts");
        assert_eq!(host.vm_user(), Ok(VmUser { uid: 995, gid: 993 }));
    }

    /// Asserts the jailer's four ends: a program that succeeds, one that fails, one that is
    /// missing and an empty command line, each with its own error. Catches a failure status
    /// taken for success or a missing program that panics.
    #[test]
    fn the_jailer_is_run_and_each_way_it_fails_is_reported() {
        let dir = scratch("host-jailer");
        let host = host_in(&dir);
        let log = dir.join("jailer.log");
        assert_eq!(
            host.start_jailer(&strings(&["/bin/true", "--id", "x"]), &log),
            Ok(())
        );
        assert!(log.exists());
        assert_eq!(
            host.start_jailer(&strings(&["/bin/false"]), &log),
            Err("the jailer failed (exit status: 1)".to_owned())
        );
        let err = host
            .start_jailer(&strings(&["/nonexistent/jailer"]), &log)
            .unwrap_err();
        assert!(err.starts_with("run /nonexistent/jailer: "), "{err}");
        assert_eq!(
            host.start_jailer(&[], &log),
            Err("no jailer command".to_owned())
        );
    }

    /// Asserts the jailer's standard output, which Firecracker inherits and writes the guest's
    /// console to, is appended to `console.log` beside the log, and its standard error to the
    /// log alone. Catches a guest console that is dropped, so a boot that fails leaves nothing
    /// of what the guest said.
    #[test]
    fn the_jailers_standard_output_is_kept_as_the_console_beside_the_log() {
        let dir = scratch("host-jailer-console");
        let host = host_in(&dir);
        let log = dir.join("jailer.log");
        for word in ["first", "second"] {
            assert_eq!(
                host.start_jailer(&strings(&["/bin/echo", word]), &log),
                Ok(())
            );
        }
        let console = std::fs::read_to_string(dir.join("console.log")).expect("console");
        assert_eq!(console, "first\nsecond\n");
        assert_eq!(std::fs::read_to_string(&log).expect("log"), "");
    }

    /// Asserts a log that cannot be opened stops the jailer from starting. Catches a jailer
    /// whose standard error is lost.
    #[test]
    fn a_jailer_log_that_cannot_be_opened_is_an_error() {
        let dir = scratch("host-jailer-log");
        let log = dir.join("missing").join("jailer.log");
        let err = host_in(&dir)
            .start_jailer(&strings(&["/bin/true"]), &log)
            .unwrap_err();
        assert!(
            err.starts_with(&format!("open {}: ", log.display())),
            "{err}"
        );
    }

    /// Asserts `mkfs.ext4` is run with and without a source directory, and its failure and
    /// a missing program are errors. Catches a failed tool taken for success.
    #[test]
    fn mkfs_is_run_with_and_without_a_directory_and_its_failure_is_reported() {
        let dir = scratch("host-mkfs");
        let host = host_in(&dir);
        assert_eq!(host.mkfs_ext4(&dir.join("a.ext4"), None, None), Ok(()));
        assert_eq!(
            host.mkfs_ext4(&dir.join("a.ext4"), Some(&dir), Some(64)),
            Ok(())
        );
        let failing =
            RealVmHost::with_paths(dir.join("accounts"), "/bin/false".into(), dir.join("proc"));
        assert_eq!(
            failing.mkfs_ext4(&dir.join("a.ext4"), None, None),
            Err("mkfs.ext4 failed (exit status: 1): ".to_owned())
        );
        let missing = RealVmHost::with_paths(
            dir.join("accounts"),
            "/nonexistent/mkfs".into(),
            dir.join("proc"),
        );
        let err = missing
            .mkfs_ext4(&dir.join("a.ext4"), None, None)
            .unwrap_err();
        assert!(err.starts_with("run /nonexistent/mkfs: "), "{err}");
    }

    /// Asserts entering a cgroup writes "0" to its `cgroup.procs`, and a directory without
    /// the file is an error. Catches a move that names a pid instead of the writer, or an
    /// error swallowed so the VM starts outside its cgroup.
    #[test]
    fn entering_a_cgroup_writes_zero_to_its_procs_file() {
        let dir = scratch("host-cgroup");
        let host = host_in(&dir);
        std::fs::write(dir.join("cgroup.procs"), "").expect("procs");
        host.enter_cgroup(&dir).expect("enter the cgroup");
        assert_eq!(
            std::fs::read_to_string(dir.join("cgroup.procs")).expect("read"),
            "0"
        );
        let err = host.enter_cgroup(&dir.join("gone")).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::NotFound);
    }

    /// Asserts a file is given to the named ids (this process's own, which any user may
    /// give) and a missing file is an error. Catches a chown of the wrong path or ids.
    #[test]
    fn chown_sets_the_ids_and_reports_a_missing_file() {
        let dir = scratch("host-chown");
        let host = host_in(&dir);
        let file = dir.join("f");
        std::fs::write(&file, "x").expect("file");
        let own = std::fs::metadata(&file).expect("metadata");
        let user = VmUser {
            uid: own.uid(),
            gid: own.gid(),
        };
        host.chown(&file, user).expect("chown");
        let now = std::fs::metadata(&file).expect("metadata");
        assert_eq!((now.uid(), now.gid()), (user.uid, user.gid));
        assert_eq!(
            host.chown(&dir.join("gone"), user).unwrap_err().kind(),
            io::ErrorKind::NotFound
        );
    }

    /// Asserts a tree is removed whole and a missing one is `NotFound`. Catches a removal
    /// that leaves files, or one that hides that nothing was there.
    #[test]
    fn a_tree_is_removed_and_a_missing_one_is_not_found() {
        let dir = scratch("host-remove");
        let host = host_in(&dir);
        let tree = dir.join("t");
        std::fs::create_dir_all(tree.join("a").join("b")).expect("tree");
        std::fs::write(tree.join("a").join("f"), "x").expect("file");
        host.remove_tree(&tree).expect("remove the tree");
        assert!(!tree.exists());
        assert_eq!(
            host.remove_tree(&tree).unwrap_err().kind(),
            io::ErrorKind::NotFound
        );
    }

    /// Asserts tokens are the protocol's length and two differ, and the clock goes forward
    /// and passes a zero pause. Catches a token source that repeats or a clock that stops.
    #[test]
    fn the_token_is_random_and_the_clock_runs() {
        let host = RealVmHost::default();
        let (a, b) = (host.token().expect("token"), host.token().expect("token"));
        assert_eq!(a.len(), TOKEN_LEN);
        assert_ne!(a, b);
        let clock = host.clock();
        let before = clock.now();
        clock.pause(Duration::ZERO);
        assert!(clock.now() >= before);
    }

    /// Asserts the cgroup text is read from this process's own `/proc` entry, by the
    /// `self` link and by pid alike, and that a pid that is gone is an error. Catches a
    /// path built from the wrong id.
    #[test]
    fn the_cgroup_of_a_process_is_read_from_proc() {
        let host = RealVmHost::new();
        let own = host.cgroup_of(None).expect("own cgroups");
        assert!(!own.is_empty());
        assert_eq!(
            host.cgroup_of(Some(std::process::id())).expect("by pid"),
            own
        );
        assert!(host.cgroup_of(Some(gone_pid())).is_err());
    }

    /// Asserts a process that is not Firecracker is neither alive nor signalled, on the real
    /// `/proc`: this test process, a pid that is gone, pid 0 and a pid too large for an
    /// `i32`. Catches a signal sent to a process of another name, or a panic on a pid
    /// that cannot exist.
    #[test]
    fn a_process_that_is_not_firecracker_is_not_alive_and_not_signalled() {
        let host = RealVmHost::new();
        for pid in [std::process::id(), gone_pid(), 0, u32::MAX] {
            assert!(!host.alive(pid), "{pid}");
            assert!(host.kill9(pid).is_ok(), "{pid}");
        }
    }

    /// Writes `comm` and `stat` for `pid` under the `proc` of `dir`.
    fn fake_proc(dir: &TestDir, pid: u32, comm: Option<&str>, stat: Option<&str>) {
        let entry = dir.join("proc").join(pid.to_string());
        std::fs::create_dir_all(&entry).expect("entry");
        for (name, text) in [("comm", comm), ("stat", stat)] {
            if let Some(text) = text {
                std::fs::write(entry.join(name), text).expect("process file");
            }
        }
    }

    /// Asserts a live process is Firecracker only when the process files say so: the right
    /// name and not a zombie, and a missing `comm` or `stat` is not. Catches a liveness test
    /// that trusts the pid alone.
    #[test]
    fn a_process_is_alive_only_when_its_files_name_firecracker_and_it_is_not_a_zombie() {
        let dir = scratch("host-alive");
        let host = host_in(&dir);
        let mut child = Command::new("/bin/cat")
            .stdin(Stdio::piped())
            .spawn()
            .expect("cat");
        let pid = child.id();
        fake_proc(&dir, pid, None, None);
        assert!(!host.alive(pid));
        fake_proc(&dir, pid, Some("firecracker\n"), None);
        assert!(!host.alive(pid));
        fake_proc(
            &dir,
            pid,
            Some("firecracker\n"),
            Some("1 (firecracker) Z 1"),
        );
        assert!(!host.alive(pid));
        fake_proc(&dir, pid, Some("bash\n"), Some("1 (bash) S 1"));
        assert!(!host.alive(pid));
        fake_proc(
            &dir,
            pid,
            Some("firecracker\n"),
            Some("1 (firecracker) S 1"),
        );
        assert!(host.alive(pid));
        drop(child.stdin.take());
        child.wait().expect("wait");
    }

    /// Asserts SIGKILL reaches a live process that the process files name Firecracker, by
    /// killing a stand-in child, and that it is not sent when the files name another
    /// program. Catches a kill that does not signal, or one that signals a reused pid.
    #[test]
    fn kill9_signals_a_firecracker_only() {
        let dir = scratch("host-kill");
        let host = host_in(&dir);
        let mut child = Command::new("/bin/cat")
            .stdin(Stdio::piped())
            .spawn()
            .expect("cat");
        let pid = child.id();
        fake_proc(&dir, pid, Some("bash\n"), Some("1 (bash) S 1"));
        host.kill9(pid).expect("kill9");
        assert_eq!(child.try_wait().expect("status"), None);
        fake_proc(
            &dir,
            pid,
            Some("firecracker\n"),
            Some("1 (firecracker) S 1"),
        );
        host.kill9(pid).expect("kill9");
        assert_eq!(child.wait().expect("wait").signal(), Some(9));
    }

    /// The user and group ids of a scratch file: this process's own.
    fn own_ids(dir: &TestDir) -> VmUser {
        let file = dir.join("own");
        std::fs::write(&file, "x").expect("file");
        let own = std::fs::metadata(&file).expect("metadata");
        VmUser {
            uid: own.uid(),
            gid: own.gid(),
        }
    }

    /// Asserts the work runs on a thread of its own with the ids set (this process's own,
    /// which any user may set), that what it makes belongs to those ids, and that its result
    /// comes back. Catches a switch that runs the work on the caller's thread, where the new
    /// ids would stay, and a result lost.
    #[test]
    fn work_runs_on_another_thread_with_the_file_system_ids_set() {
        let dir = scratch("host-fsids");
        let host = host_in(&dir);
        let ids = own_ids(&dir);
        let caller = std::thread::current().id();
        let made = dir.join("made");
        let (thread, size) = host
            .with_fs_ids(ids, || {
                std::fs::write(&made, "abc").expect("write as the ids");
                (
                    std::thread::current().id(),
                    made.metadata().expect("meta").len(),
                )
            })
            .expect("switch");
        assert_ne!(thread, caller);
        assert_eq!(size, 3);
        let meta = std::fs::metadata(&made).expect("metadata");
        assert_eq!((meta.uid(), meta.gid()), (ids.uid, ids.gid));
    }

    /// Asserts ids that cannot be set (`-1`, which no id is, for the group and for the user)
    /// are an error and the work does not run, while the same work runs once the ids can be
    /// set. Catches work that runs with the caller's ids when the switch was refused, which
    /// would write as root.
    #[test]
    fn ids_that_cannot_be_set_are_an_error_and_the_work_does_not_run() {
        let dir = scratch("host-fsids-refused");
        let host = host_in(&dir);
        let own = own_ids(&dir);
        let ran = std::sync::atomic::AtomicBool::new(false);
        let work = || ran.store(true, std::sync::atomic::Ordering::SeqCst);
        let bad_gid = VmUser {
            gid: u32::MAX,
            ..own
        };
        let err = host.with_fs_ids(bad_gid, work).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::PermissionDenied);
        assert_eq!(
            err.to_string(),
            format!("setfsgid({}) was refused", u32::MAX)
        );
        let bad_uid = VmUser {
            uid: u32::MAX,
            ..own
        };
        let err = host.with_fs_ids(bad_uid, work).unwrap_err();
        assert_eq!(
            err.to_string(),
            format!("setfsuid({}) was refused", u32::MAX)
        );
        assert!(!ran.load(std::sync::atomic::Ordering::SeqCst));
        host.with_fs_ids(own, work).expect("own ids");
        assert!(ran.load(std::sync::atomic::Ordering::SeqCst));
    }

    /// Asserts a panic of the work reaches the caller as the same panic. Catches a panic
    /// that is swallowed into a result the caller takes for success.
    #[test]
    fn a_panic_of_the_work_reaches_the_caller() {
        let dir = scratch("host-fsids-panic");
        let host = host_in(&dir);
        let ids = own_ids(&dir);
        let caught = std::panic::catch_unwind(|| {
            host.with_fs_ids(ids, || -> u8 { panic!("the work failed") })
        });
        let payload = caught.expect_err("the panic comes back");
        assert_eq!(payload.downcast_ref::<&str>(), Some(&"the work failed"));
    }

    /// Asserts the free space of a file system is its available blocks times their size, and
    /// its available inodes, or no bound on inodes when it counts none (btrfs). Catches a
    /// budget of free blocks taken as bytes, and a store on a file system without an inode
    /// count that refuses every copy for want of inodes.
    #[test]
    fn free_space_is_the_available_bytes_and_inodes() {
        assert_eq!(
            FreeSpace::of(10, 4096, 100, 7),
            FreeSpace {
                bytes: 40960,
                inodes: 7
            }
        );
        assert_eq!(
            FreeSpace::of(u64::MAX, 4096, 0, 0),
            FreeSpace {
                bytes: u64::MAX,
                inodes: u64::MAX
            }
        );
    }

    /// Asserts the real host reads the free space of a directory's file system, and that a
    /// missing directory is an error of kind `NotFound`. Catches a boot that cannot tell what
    /// its store has free.
    #[test]
    fn the_real_host_reads_the_free_space_of_a_directory() {
        let dir = scratch("host-free-space");
        let host = host_in(&dir);
        let free = host.free_space(&dir).expect("free space");
        assert!(free.bytes > 0, "{free:?}");
        let err = host.free_space(&dir.join("missing")).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::NotFound);
    }
}
