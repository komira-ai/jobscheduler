//! A host in memory for the tests of `js-agent crun-scratch`: files, links and directories in a
//! map, one mount at the mount point at most, and every call that would change the host noted
//! in order. Nothing here touches the machine.

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::path::{Path, PathBuf};

use super::volume::{Entry, Host, MKFS, MOUNT, MOUNTINFO, SYS_BLOCK, UMOUNT};
use super::{MOUNT_POINT, Volume};

/// What is at a path of the fake.
#[derive(Clone, Debug)]
pub(super) enum Node {
    File { bytes: Vec<u8>, len: u64 },
    Link(PathBuf),
    Dir,
}

/// The mount at the mount point.
#[derive(Clone, Debug)]
pub(super) struct Mount {
    pub source: String,
    pub fstype: String,
    pub options: String,
    /// The backing file, for a loop device's mount.
    pub backing: Option<PathBuf>,
}

/// The fake host.
pub(super) struct Fake {
    pub volume: Result<Option<Volume>, String>,
    pub nodes: RefCell<BTreeMap<PathBuf, Node>>,
    pub mount: RefCell<Option<Mount>>,
    /// What a `mount` of an image makes the kernel show; `None` shows nothing.
    pub mounts_as: Option<Mount>,
    /// Every call that changes the host, in order.
    pub calls: RefCell<Vec<String>>,
    /// The calls that fail, as `<what> <path or program>`.
    pub failing: BTreeSet<String>,
}

impl Fake {
    /// A host with the mkfs program and nothing else, its setting `volume`.
    pub fn new(volume: Option<Volume>) -> Self {
        let fake = Self {
            volume: Ok(volume),
            nodes: RefCell::new(BTreeMap::new()),
            mount: RefCell::new(None),
            mounts_as: None,
            calls: RefCell::new(Vec::new()),
            failing: BTreeSet::new(),
        };
        fake.file(MKFS, b"");
        fake
    }

    /// A file of `bytes`.
    pub fn file(&self, path: &str, bytes: &[u8]) {
        let len = bytes.len() as u64;
        self.put(
            path,
            Node::File {
                bytes: bytes.to_vec(),
                len,
            },
        );
    }

    /// A sparse file of `len` bytes.
    pub fn sized(&self, path: &str, len: u64) {
        self.put(
            path,
            Node::File {
                bytes: Vec::new(),
                len,
            },
        );
    }

    pub fn put(&self, path: &str, node: Node) {
        self.nodes.borrow_mut().insert(PathBuf::from(path), node);
    }

    pub fn has(&self, path: &str) -> bool {
        self.nodes.borrow().contains_key(Path::new(path))
    }

    pub fn len_of(&self, path: &str) -> Option<u64> {
        match self.nodes.borrow().get(Path::new(path)) {
            Some(Node::File { len, .. }) => Some(*len),
            _ => None,
        }
    }

    /// A loop mount of `backing` at the mount point with the options `options`.
    pub fn loop_mount(backing: &str, options: &str) -> Mount {
        Mount {
            source: "/dev/loop3".to_owned(),
            fstype: "xfs".to_owned(),
            options: options.to_owned(),
            backing: Some(PathBuf::from(backing)),
        }
    }

    pub fn mounted(&self, mount: Mount) {
        *self.mount.borrow_mut() = Some(mount);
    }

    pub fn calls(&self) -> Vec<String> {
        self.calls.borrow().clone()
    }

    fn note(&self, call: String) {
        self.calls.borrow_mut().push(call);
    }

    fn fails(&self, what: &str, path: &Path) -> io::Result<()> {
        if self.failing.contains(&format!("{what} {}", path.display())) {
            Err(io::Error::other(format!("{what} refused")))
        } else {
            Ok(())
        }
    }

    fn mountinfo(&self) -> String {
        let root = "1 0 8:1 / / rw - ext4 /dev/sda1 rw\n";
        match &*self.mount.borrow() {
            Some(mount) => format!(
                "{root}40 1 7:3 / {MOUNT_POINT} rw - {} {} {}\n",
                mount.fstype, mount.source, mount.options
            ),
            None => root.to_owned(),
        }
    }
}

impl Host for Fake {
    fn volume(&self, _path: &Path) -> Result<Option<Volume>, String> {
        self.volume.clone()
    }

    fn read(&self, path: &Path) -> io::Result<Vec<u8>> {
        self.fails("read", path)?;
        if path == Path::new(MOUNTINFO) {
            return Ok(self.mountinfo().into_bytes());
        }
        let mount = self.mount.borrow();
        let loop_file = mount.as_ref().and_then(|mount| {
            let name = mount.source.strip_prefix("/dev/")?;
            let file = Path::new(SYS_BLOCK).join(name).join("loop/backing_file");
            (file == path).then(|| mount.backing.clone()).flatten()
        });
        if let Some(backing) = loop_file {
            return Ok(format!("{}\n", backing.display()).into_bytes());
        }
        match self.nodes.borrow().get(path) {
            Some(Node::File { bytes, .. }) => Ok(bytes.clone()),
            _ => Err(io::Error::from(io::ErrorKind::NotFound)),
        }
    }

    fn entry(&self, path: &Path) -> io::Result<Entry> {
        self.fails("entry", path)?;
        Ok(match self.nodes.borrow().get(path) {
            None => Entry::Absent,
            Some(Node::File { len, .. }) => Entry::File { len: *len },
            Some(Node::Link(target)) => Entry::Link {
                target: target.clone(),
            },
            Some(Node::Dir) => Entry::Other,
        })
    }

    fn canonical(&self, path: &Path) -> io::Result<PathBuf> {
        self.fails("canonical", path)?;
        match self.nodes.borrow().get(path) {
            Some(Node::Link(target)) => Ok(target.clone()),
            Some(_) => Ok(path.to_owned()),
            None => Err(io::Error::from(io::ErrorKind::NotFound)),
        }
    }

    fn rename(&self, from: &Path, to: &Path) -> io::Result<()> {
        self.fails("rename", from)?;
        let mut nodes = self.nodes.borrow_mut();
        let node = nodes
            .remove(from)
            .expect("the verb renames a file that is there");
        nodes.insert(to.to_owned(), node);
        self.note(format!("rename {} {}", from.display(), to.display()));
        Ok(())
    }

    fn remove(&self, path: &Path) -> io::Result<()> {
        self.fails("remove", path)?;
        let removed = self.nodes.borrow_mut().remove(path);
        removed.expect("the verb removes a file that is there");
        self.note(format!("remove {}", path.display()));
        Ok(())
    }

    fn create(&self, path: &Path, len: u64) -> io::Result<()> {
        self.fails("create", path)?;
        let mut nodes = self.nodes.borrow_mut();
        nodes.insert(
            path.to_owned(),
            Node::File {
                bytes: Vec::new(),
                len,
            },
        );
        self.note(format!("create {} {len}", path.display()));
        Ok(())
    }

    fn make_dir(&self, path: &Path) -> io::Result<()> {
        self.fails("mkdir", path)?;
        self.nodes.borrow_mut().insert(path.to_owned(), Node::Dir);
        self.note(format!("mkdir {}", path.display()));
        Ok(())
    }

    fn run(&self, program: &str, args: &[&str]) -> Result<String, String> {
        if self.failing.contains(&format!("run {program}")) {
            return Err("exit status 32".to_owned());
        }
        self.note(format!("{program} {}", args.join(" ")));
        if program == UMOUNT {
            *self.mount.borrow_mut() = None;
        } else if program == MOUNT {
            *self.mount.borrow_mut() = self.mounts_as.clone();
        }
        Ok(String::new())
    }
}
