//! A scripted [`VmHost`] for the tests of the Linux driver: it records every call in order,
//! starts no process, and lets a test decide what the jailer leaves, whether Firecracker
//! runs and which removal fails. It runs the work given to [`VmHost::with_fs_ids`] on the
//! caller's thread with the caller's ids, and records which ids were asked for.

use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use js_guest::wire::TOKEN_LEN;

use crate::fake::FakeClock;
use crate::lease_linux_disks::PID_FILE;
use crate::lease_linux_host::{FreeSpace, VmHost, VmUser};
use crate::lease_system::lock;
use crate::system::Clock;

/// The pid the fake jailer writes.
pub const PID: u32 = 4242;

/// The ids of the fake VM user.
pub const USER: VmUser = VmUser { uid: 901, gid: 902 };

/// The cgroup text the fake reports for the helper.
pub const OURS: &str = "0::/jobscheduler/lease-1/vmm\n";

/// A call of the host, as the fake records it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Ev {
    /// `vm_user`.
    User,
    /// `enter_cgroup`.
    Enter(PathBuf),
    /// `token`.
    Token,
    /// `mkfs_ext4`: the image and the directory it is filled from.
    Mkfs(PathBuf, Option<PathBuf>),
    /// `mkfs_ext4` with an inode count, right after its [`Ev::Mkfs`]: the image and the
    /// count.
    MkfsInodes(PathBuf, u64),
    /// `with_fs_ids`: the ids the work was to run with.
    FsIds(VmUser),
    /// `chown`.
    Chown(PathBuf),
    /// `start_jailer`.
    Jailer(Vec<String>),
    /// `cgroup_of`.
    CgroupOf(Option<u32>),
    /// `alive`.
    Alive(u32),
    /// `kill9`.
    Kill(u32),
    /// `remove_tree`.
    Remove(PathBuf),
}

/// What a `mkfs_ext4` does first ([`Script::before_mkfs`]).
pub type MkfsHook = Box<dyn FnMut() + Send>;

/// What the fake does, which a test changes before it boots.
pub struct Script {
    /// Whether the jailer writes the pid file.
    pub pid_file: bool,
    /// The jailer's failure, when it fails.
    pub jailer_error: Option<String>,
    /// The cgroup text of Firecracker.
    pub theirs: String,
    /// How many `alive` calls answer yes before Firecracker is gone; `None` for ever.
    pub alive_polls: Option<usize>,
    /// Whether SIGKILL ends Firecracker.
    pub kill_works: bool,
    /// A removal whose path ends with this fails.
    pub remove_fails: Option<PathBuf>,
    /// The `mkfs_ext4` of an image whose path ends with this fails.
    pub mkfs_fails: Option<&'static str>,
    /// Whether `kill9` fails.
    pub kill_fails: bool,
    /// Whether `token` fails.
    pub token_fails: bool,
    /// Whether `enter_cgroup` fails.
    pub enter_fails: bool,
    /// Whether the cgroup of Firecracker cannot be read.
    pub theirs_unreadable: bool,
    /// Whether the cgroup of the helper cannot be read.
    pub ours_unreadable: bool,
    /// A `chown` of a path ending with this fails.
    pub chown_fails: Option<&'static str>,
    /// Whether `with_fs_ids` of these ids fails without running the work; `None` for none.
    pub fs_ids_fail: Option<VmUser>,
    /// What a `mkfs_ext4` of an image whose path ends with the text does first, before it
    /// looks at the directory: what a job could do while the real tool walks it.
    pub before_mkfs: Option<(&'static str, MkfsHook)>,
    /// What `free_space` says the store has free.
    pub free: FreeSpace,
    /// Whether `free_space` fails.
    pub free_space_fails: bool,
}

/// What the fake's store has free unless a test says otherwise: far more than any test's
/// tree.
pub const PLENTY: FreeSpace = FreeSpace {
    bytes: 1 << 40,
    inodes: 1 << 30,
};

/// The fake host.
pub struct FakeHost {
    /// The calls, in order.
    pub events: Mutex<Vec<Ev>>,
    /// What it does.
    pub script: Mutex<Script>,
    /// The clock: it moves only when something pauses.
    pub clock: Arc<FakeClock>,
    /// For each `mkfs_ext4` of a directory, the image and what the directory held at that
    /// moment ([`listing`]).
    pub filled: Mutex<Vec<(PathBuf, Vec<String>)>>,
    killed: Mutex<bool>,
}

impl FakeHost {
    /// A host whose jailer succeeds, whose Firecracker runs until killed and whose cgroup
    /// is the helper's own.
    pub fn new() -> Self {
        Self {
            events: Mutex::new(Vec::new()),
            script: Mutex::new(Script {
                pid_file: true,
                jailer_error: None,
                theirs: OURS.to_owned(),
                alive_polls: None,
                kill_works: true,
                remove_fails: None,
                mkfs_fails: None,
                kill_fails: false,
                token_fails: false,
                enter_fails: false,
                theirs_unreadable: false,
                ours_unreadable: false,
                chown_fails: None,
                fs_ids_fail: None,
                before_mkfs: None,
                free: PLENTY,
                free_space_fails: false,
            }),
            clock: Arc::new(FakeClock::default()),
            filled: Mutex::new(Vec::new()),
            killed: Mutex::new(false),
        }
    }

    /// The calls so far.
    pub fn events(&self) -> Vec<Ev> {
        lock(&self.events).clone()
    }

    /// The position of the first call that `pred` accepts.
    pub fn position(&self, pred: impl Fn(&Ev) -> bool) -> Option<usize> {
        self.events().iter().position(pred)
    }

    fn note(&self, ev: Ev) {
        lock(&self.events).push(ev);
    }
}

/// The value after the flag `name` in `argv`.
pub fn flag_of<'a>(argv: &'a [String], name: &str) -> Option<&'a str> {
    let at = argv.iter().position(|a| a == name)?;
    argv.get(at + 1).map(String::as_str)
}

impl VmHost for FakeHost {
    fn vm_user(&self) -> Result<VmUser, String> {
        self.note(Ev::User);
        Ok(USER)
    }

    fn start_jailer(&self, argv: &[String], _log: &Path) -> Result<(), String> {
        self.note(Ev::Jailer(argv.to_vec()));
        let script = lock(&self.script);
        if let Some(why) = &script.jailer_error {
            return Err(why.clone());
        }
        if script.pid_file {
            let base = flag_of(argv, "--chroot-base-dir").expect("the jailer has a chroot base");
            let id = flag_of(argv, "--id").expect("the jailer has an id");
            let root = Path::new(base).join("firecracker").join(id).join("root");
            std::fs::write(root.join(PID_FILE), format!("{PID}\n")).expect("write the pid file");
        }
        Ok(())
    }

    fn cgroup_of(&self, pid: Option<u32>) -> io::Result<String> {
        self.note(Ev::CgroupOf(pid));
        let script = lock(&self.script);
        match pid {
            Some(_) if script.theirs_unreadable => Err(io::ErrorKind::NotFound.into()),
            None if script.ours_unreadable => Err(io::ErrorKind::NotFound.into()),
            Some(_) => Ok(script.theirs.clone()),
            None => Ok(OURS.to_owned()),
        }
    }

    fn alive(&self, pid: u32) -> bool {
        self.note(Ev::Alive(pid));
        if *lock(&self.killed) {
            return false;
        }
        match &mut lock(&self.script).alive_polls {
            None => true,
            Some(0) => false,
            Some(left) => {
                *left -= 1;
                true
            }
        }
    }

    fn kill9(&self, pid: u32) -> io::Result<()> {
        self.note(Ev::Kill(pid));
        let script = lock(&self.script);
        if script.kill_fails {
            return Err(io::Error::new(io::ErrorKind::PermissionDenied, "denied"));
        }
        *lock(&self.killed) = script.kill_works;
        Ok(())
    }

    fn enter_cgroup(&self, dir: &Path) -> io::Result<()> {
        self.note(Ev::Enter(dir.to_owned()));
        if lock(&self.script).enter_fails {
            return Err(io::Error::new(io::ErrorKind::PermissionDenied, "denied"));
        }
        Ok(())
    }

    fn mkfs_ext4(
        &self,
        image: &Path,
        from: Option<&Path>,
        inodes: Option<u64>,
    ) -> Result<(), String> {
        self.note(Ev::Mkfs(image.to_owned(), from.map(Path::to_owned)));
        if let Some(inodes) = inodes {
            self.note(Ev::MkfsInodes(image.to_owned(), inodes));
        }
        // The real tool needs the image to exist.
        std::fs::metadata(image).expect("the image of a mkfs exists");
        if let Some((end, hook)) = &mut lock(&self.script).before_mkfs
            && image.ends_with(*end)
        {
            hook();
        }
        if let Some(from) = from {
            let mut entries = Vec::new();
            listing(from, "", &mut entries);
            lock(&self.filled).push((image.to_owned(), entries));
        }
        match lock(&self.script).mkfs_fails {
            Some(end) if image.ends_with(end) => Err("mkfs refused".to_owned()),
            _ => Ok(()),
        }
    }

    fn chown(&self, path: &Path, user: VmUser) -> io::Result<()> {
        assert_eq!(user, USER);
        self.note(Ev::Chown(path.to_owned()));
        if let Some(end) = lock(&self.script).chown_fails
            && path.ends_with(end)
        {
            return Err(io::Error::new(io::ErrorKind::PermissionDenied, "denied"));
        }
        Ok(())
    }

    fn free_space(&self, _dir: &Path) -> io::Result<FreeSpace> {
        let script = lock(&self.script);
        match script.free_space_fails {
            true => Err(io::Error::new(io::ErrorKind::NotFound, "no store")),
            false => Ok(script.free),
        }
    }

    fn remove_tree(&self, path: &Path) -> io::Result<()> {
        self.note(Ev::Remove(path.to_owned()));
        if let Some(end) = &lock(&self.script).remove_fails
            && path.ends_with(end)
        {
            return Err(io::Error::new(io::ErrorKind::PermissionDenied, "denied"));
        }
        std::fs::remove_dir_all(path)
    }

    fn with_fs_ids<R: Send>(&self, ids: VmUser, f: impl FnOnce() -> R + Send) -> io::Result<R> {
        self.note(Ev::FsIds(ids));
        if lock(&self.script).fs_ids_fail == Some(ids) {
            return Err(io::Error::new(io::ErrorKind::PermissionDenied, "denied"));
        }
        Ok(f())
    }

    fn token(&self) -> io::Result<[u8; TOKEN_LEN]> {
        self.note(Ev::Token);
        if lock(&self.script).token_fails {
            return Err(io::Error::other("no entropy"));
        }
        let mut token = [0; TOKEN_LEN];
        for (i, b) in token.iter_mut().enumerate() {
            *b = u8::try_from(i).unwrap_or(0).wrapping_mul(7).wrapping_add(3);
        }
        Ok(token)
    }

    fn clock(&self) -> Arc<dyn Clock> {
        self.clock.clone()
    }
}

/// Adds what the directory `dir` holds to `out`, as the real tool would read it (by path,
/// following a link at `dir` itself): each entry's path below the directory first walked,
/// after `prefix`, sorted by name; a directory's path ends with `/` and its entries follow
/// it, and a link is `<path> -> <target>`.
pub fn listing(dir: &Path, prefix: &str, out: &mut Vec<String>) {
    let mut entries: Vec<_> = std::fs::read_dir(dir)
        .expect("the directory of a mkfs exists")
        .map(|e| e.expect("entry"))
        .collect();
    entries.sort_by_key(std::fs::DirEntry::file_name);
    for entry in entries {
        let path = format!("{prefix}{}", entry.file_name().to_string_lossy());
        let kind = entry.file_type().expect("a type");
        if kind.is_symlink() {
            let target = std::fs::read_link(entry.path()).expect("a target");
            out.push(format!("{path} -> {}", target.display()));
        } else if kind.is_dir() {
            out.push(format!("{path}/"));
            listing(&entry.path(), &format!("{path}/"), out);
        } else {
            out.push(path);
        }
    }
}
