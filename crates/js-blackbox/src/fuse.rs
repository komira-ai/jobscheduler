//! The pure part of a FUSE file system a black-box driver serves on `/dev/fuse` in a Linux guest,
//! in the place of tierstore's root at `/trees`. The driver opens `/dev/fuse`, mounts it with
//! [`mount_data`], then reads one request at a time into a buffer of [`BUFFER`] bytes, passes the
//! bytes to [`Tree::answer`] and writes the reply it returns, if any. This module reads no clock
//! and does no I/O.
//!
//! The file system has the contract of tierstore's root: the root directory (node 1) can be
//! looked up beneath and answers its statfs, but listing it (`OPENDIR`) is refused with `EACCES`
//! to every caller; every other directory can be opened. Each node carries the owner and
//! permission bits the driver gave it, and the file system checks nothing itself (the mount has
//! `default_permissions`, so the kernel does). The tree is read-only (`OPEN` for writing answers
//! `EROFS`, an operation it does not serve answers `ENOSYS`), and nothing is cached: every
//! validity is 0, so a change of [`Health`] or of the tree shows at the next request. While the
//! health is [`Health::Dead`], every request but the handshake and the ones that take no
//! answer gets `EIO`.

use std::collections::BTreeMap;

/// The `max_write` the file system's `INIT` answer gives, in bytes.
pub const MAX_WRITE: u32 = 128 * 1024;

/// The size of the buffer the driver reads a request into: [`MAX_WRITE`] and 4 KiB of room for
/// the request header.
pub const BUFFER: usize = 132 * 1024;

/// The data string of the `mount(2)` of the file system served on the open `/dev/fuse` `fd`.
#[must_use]
pub fn mount_data(fd: i32) -> String {
    format!("fd={fd},rootmode=40755,user_id=0,group_id=0,allow_other,default_permissions")
}

/// Whether the file system serves.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Health {
    /// Every operation is answered as the tree says.
    Serves,
    /// Every request except `INIT` and `DESTROY` is answered `EIO`.
    Dead,
}

/// The owner and permission bits of a node.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Owner {
    /// The owning user id.
    pub uid: u32,
    /// The owning group id.
    pub gid: u32,
    /// The permission bits only, such as `0o700`.
    pub mode: u32,
}

const EIO: i32 = 5;
const ENOENT: i32 = 2;
const EACCES: i32 = 13;
const EROFS: i32 = 30;
const ENOSYS: i32 = 38;
const ENOTDIR: i32 = 20;
const EISDIR: i32 = 21;
const EPROTO: i32 = 71;

const LOOKUP: u32 = 1;
const FORGET: u32 = 2;
const GETATTR: u32 = 3;
const OPEN: u32 = 14;
const READ: u32 = 15;
const STATFS: u32 = 17;
const RELEASE: u32 = 18;
const FLUSH: u32 = 25;
const INIT: u32 = 26;
const OPENDIR: u32 = 27;
const READDIR: u32 = 28;
const RELEASEDIR: u32 = 29;
const INTERRUPT: u32 = 36;
const DESTROY: u32 = 38;
const BATCH_FORGET: u32 = 42;

const HEADER_IN: usize = 40;
const ROOT: u64 = 1;
const S_IFDIR: u32 = 0o040_000;
const S_IFREG: u32 = 0o100_000;
const DT_DIR: u32 = 4;
const DT_REG: u32 = 8;

/// One node: a directory (no bytes) or a file.
#[derive(Debug)]
struct Node {
    owner: Owner,
    parent: u64,
    /// For a directory: each child's name, node id and dirent type.
    children: BTreeMap<String, (u64, u32)>,
    file: Option<Vec<u8>>,
}

/// The tree the file system serves, and its health.
#[derive(Debug)]
pub struct Tree {
    nodes: BTreeMap<u64, Node>,
    next: u64,
    health: Health,
}

impl Default for Tree {
    fn default() -> Self {
        Self::new()
    }
}

impl Tree {
    /// A tree of the root alone, a directory owned by 0:0 with mode `0o755`, serving.
    #[must_use]
    pub fn new() -> Self {
        let root = Node {
            owner: default_owner(),
            parent: ROOT,
            children: BTreeMap::new(),
            file: None,
        };
        Self {
            nodes: BTreeMap::from([(ROOT, root)]),
            next: ROOT + 1,
            health: Health::Serves,
        }
    }

    /// Makes the directory `path` (components separated by `/`, relative to the root) owned by
    /// `owner`, and the directories above it that are missing, owned by 0:0 with mode `0o755`. An
    /// existing directory at `path` takes the new owner.
    ///
    /// # Errors
    ///
    /// A one-line message naming `path` when it has an empty, `.` or `..` component, or a file
    /// lies on it.
    pub fn add_dir(&mut self, path: &str, owner: &Owner) -> Result<(), String> {
        let clean = clean(path)?;
        let (dir, name) = clean.rsplit_once('/').unwrap_or(("", clean));
        let mut at = ROOT;
        for part in dir.split('/').filter(|part| !part.is_empty()) {
            at = self.child_dir(at, part, None, path)?;
        }
        self.child_dir(at, name, Some(owner), path)?;
        Ok(())
    }

    /// Makes the file `path` hold `bytes` and belong to `owner`, replacing a file already there.
    ///
    /// # Errors
    ///
    /// A one-line message naming `path` when it has an empty, `.` or `..` component, its parent
    /// is not an existing directory, or a directory lies at `path`.
    pub fn add_file(&mut self, path: &str, owner: &Owner, bytes: &[u8]) -> Result<(), String> {
        let clean = clean(path)?;
        let (dir, name) = clean.rsplit_once('/').unwrap_or(("", clean));
        let mut parent = ROOT;
        for part in dir.split('/').filter(|part| !part.is_empty()) {
            parent = match self.nodes[&parent].children.get(part) {
                Some(&(id, DT_DIR)) => id,
                _ => return Err(format!("{path}: the parent is not an existing directory")),
            };
        }
        let id = match self.nodes[&parent].children.get(name).copied() {
            Some((_, DT_DIR)) => return Err(format!("{path}: a directory is there")),
            Some((id, _)) => id,
            None => self.alloc(parent, name, DT_REG),
        };
        let node = Node {
            owner: owner.clone(),
            parent,
            children: BTreeMap::new(),
            file: Some(bytes.to_vec()),
        };
        self.nodes.insert(id, node);
        Ok(())
    }

    /// Sets whether the file system serves.
    pub fn set_health(&mut self, health: Health) {
        self.health = health;
    }

    /// Whether the file system serves.
    #[must_use]
    pub fn health(&self) -> Health {
        self.health
    }

    /// The reply to write to `/dev/fuse` for `request`, as read from it; `None` for a request
    /// that takes no reply (`FORGET`, `BATCH_FORGET`, `INTERRUPT`) and for bytes too short to hold
    /// a request header. A request whose body is too short for its opcode is answered `EIO`.
    pub fn answer(&mut self, request: &[u8]) -> Option<Vec<u8>> {
        let opcode = u32_at(request, 4).ok()?;
        let unique = u64_at(request, 8).ok()?;
        let node = u64_at(request, 16).ok()?;
        let body = request.get(HEADER_IN..)?;
        if matches!(opcode, FORGET | BATCH_FORGET | INTERRUPT) {
            return None;
        }
        let served = if self.health == Health::Dead && !matches!(opcode, INIT | DESTROY) {
            Err(EIO)
        } else {
            self.serve(opcode, node, body)
        };
        let (error, payload) = match served {
            Ok(payload) => (0, payload),
            Err(errno) => (-errno, Vec::new()),
        };
        let mut reply = Vec::with_capacity(16 + payload.len());
        put32(&mut reply, narrow(16 + payload.len()));
        reply.extend_from_slice(&error.to_le_bytes());
        put64(&mut reply, unique);
        reply.extend_from_slice(&payload);
        Some(reply)
    }

    /// The out struct of `opcode` on `node`, or the errno.
    fn serve(&self, opcode: u32, node: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        match opcode {
            INIT => init(body),
            LOOKUP => self.lookup(node, body),
            GETATTR => {
                let mut out = vec![0; 16];
                out.extend(attr(node, self.node(node)?));
                Ok(out)
            }
            STATFS => Ok(self.statfs()),
            OPEN => self.open(node, body),
            READ => self.read(node, body),
            OPENDIR => self.opendir(node),
            READDIR => self.readdir(node, body),
            RELEASE | RELEASEDIR | FLUSH | DESTROY => Ok(Vec::new()),
            _ => Err(ENOSYS),
        }
    }

    fn node(&self, id: u64) -> Result<&Node, i32> {
        self.nodes.get(&id).ok_or(ENOENT)
    }

    /// A new node id, entered under `parent` as `name` of dirent type `kind`.
    fn alloc(&mut self, parent: u64, name: &str, kind: u32) -> u64 {
        let id = self.next;
        self.next += 1;
        self.nodes.entry(parent).and_modify(|node| {
            node.children.insert(name.to_owned(), (id, kind));
        });
        id
    }

    /// The directory `name` of `parent`, made when missing and given `owner` (the default owner
    /// when there is none and it is made; an existing one keeps its owner then).
    fn child_dir(
        &mut self,
        parent: u64,
        name: &str,
        owner: Option<&Owner>,
        path: &str,
    ) -> Result<u64, String> {
        if let Some(&(id, kind)) = self.nodes[&parent].children.get(name) {
            if kind != DT_DIR {
                return Err(format!("{path}: a file is in the way"));
            }
            if let Some(owner) = owner {
                self.nodes
                    .entry(id)
                    .and_modify(|node| node.owner = owner.clone());
            }
            return Ok(id);
        }
        let id = self.alloc(parent, name, DT_DIR);
        let node = Node {
            owner: owner.cloned().unwrap_or_else(default_owner),
            parent,
            children: BTreeMap::new(),
            file: None,
        };
        self.nodes.insert(id, node);
        Ok(id)
    }

    fn lookup(&self, parent: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let dir = self.node(parent)?;
        if dir.file.is_some() {
            return Err(ENOTDIR);
        }
        let end = body.iter().position(|byte| *byte == 0).ok_or(EIO)?;
        let name = std::str::from_utf8(&body[..end]).map_err(|_| ENOENT)?;
        let (id, node) = dir
            .children
            .get(name)
            .map(|&(id, _)| (id, &self.nodes[&id]))
            .ok_or(ENOENT)?;
        let mut out = Vec::with_capacity(128);
        put64(&mut out, id);
        out.resize(40, 0);
        out.extend(attr(id, node));
        Ok(out)
    }

    fn statfs(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(80);
        put64(&mut out, 1 << 20);
        put64(&mut out, 0);
        put64(&mut out, 0);
        put64(&mut out, wide(self.nodes.len()));
        put64(&mut out, 0);
        put32(&mut out, 4096);
        put32(&mut out, 255);
        put32(&mut out, 4096);
        out.resize(80, 0);
        out
    }

    fn open(&self, id: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let flags = u32_at(body, 0)?;
        if self.node(id)?.file.is_none() {
            Err(EISDIR)
        } else if flags & 3 != 0 {
            Err(EROFS)
        } else {
            Ok(open_out(id))
        }
    }

    fn read(&self, id: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let offset = u64_at(body, 8)?;
        let size = u32_at(body, 16)?;
        let bytes = self.node(id)?.file.as_ref().ok_or(EISDIR)?;
        let start = index(offset).min(bytes.len());
        let end = start
            .saturating_add(index(u64::from(size)))
            .min(bytes.len());
        Ok(bytes[start..end].to_vec())
    }

    fn opendir(&self, id: u64) -> Result<Vec<u8>, i32> {
        if self.node(id)?.file.is_some() {
            Err(ENOTDIR)
        } else if id == ROOT {
            Err(EACCES)
        } else {
            Ok(open_out(id))
        }
    }

    fn readdir(&self, id: u64, body: &[u8]) -> Result<Vec<u8>, i32> {
        let offset = u64_at(body, 8)?;
        let size = u32_at(body, 16)?;
        let dir = self.node(id)?;
        if dir.file.is_some() {
            return Err(ENOTDIR);
        }
        let mut entries = vec![(id, DT_DIR, "."), (dir.parent, DT_DIR, "..")];
        for (name, &(child, kind)) in &dir.children {
            entries.push((child, kind, name.as_str()));
        }
        let limit = index(u64::from(size));
        let mut out = Vec::new();
        for (position, (ino, kind, name)) in entries.iter().enumerate().skip(index(offset)) {
            let at = out.len();
            let length = (24 + name.len()).next_multiple_of(8);
            if at + length > limit {
                break;
            }
            put64(&mut out, *ino);
            put64(&mut out, wide(position + 1));
            put32(&mut out, narrow(name.len()));
            put32(&mut out, *kind);
            out.extend_from_slice(name.as_bytes());
            out.resize(at + length, 0);
        }
        Ok(out)
    }
}

fn default_owner() -> Owner {
    Owner {
        uid: 0,
        gid: 0,
        mode: 0o755,
    }
}

/// `path` without its leading and trailing `/`, when none of its components is empty, `.` or
/// `..`.
fn clean(path: &str) -> Result<&str, String> {
    let trimmed = path.trim_matches('/');
    if trimmed
        .split('/')
        .any(|part| part.is_empty() || part == "." || part == "..")
    {
        Err(format!("{path}: a component is empty, \".\" or \"..\""))
    } else {
        Ok(trimmed)
    }
}

/// The answer to `INIT`: version 7 at the kernel's minor (at most 31), nothing negotiated.
fn init(body: &[u8]) -> Result<Vec<u8>, i32> {
    let major = u32_at(body, 0)?;
    let minor = u32_at(body, 4)?;
    let readahead = u32_at(body, 8)?;
    if major != 7 {
        return Err(EPROTO);
    }
    let mut out = Vec::with_capacity(64);
    put32(&mut out, 7);
    put32(&mut out, minor.min(31));
    put32(&mut out, readahead);
    put32(&mut out, 0);
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(&12u16.to_le_bytes());
    put32(&mut out, MAX_WRITE);
    put32(&mut out, 1);
    out.resize(64, 0);
    Ok(out)
}

/// A `fuse_open_out` whose file handle is the node id.
fn open_out(id: u64) -> Vec<u8> {
    let mut out = Vec::with_capacity(16);
    put64(&mut out, id);
    out.resize(16, 0);
    out
}

/// The `fuse_attr` of `node`, which has the id `id`.
fn attr(id: u64, node: &Node) -> Vec<u8> {
    let (kind, size, nlink) = match &node.file {
        Some(bytes) => (S_IFREG, wide(bytes.len()), 1),
        None => (S_IFDIR, 4096, 2),
    };
    let mut out = Vec::with_capacity(88);
    put64(&mut out, id);
    put64(&mut out, size);
    put64(&mut out, size.div_ceil(512));
    out.resize(60, 0);
    put32(&mut out, kind | (node.owner.mode & 0o7777));
    put32(&mut out, nlink);
    put32(&mut out, node.owner.uid);
    put32(&mut out, node.owner.gid);
    put32(&mut out, 0);
    put32(&mut out, 4096);
    out.resize(88, 0);
    out
}

fn u32_at(bytes: &[u8], at: usize) -> Result<u32, i32> {
    let field = bytes.get(at..at + 4).ok_or(EIO)?;
    Ok(u32::from_le_bytes([field[0], field[1], field[2], field[3]]))
}

fn u64_at(bytes: &[u8], at: usize) -> Result<u64, i32> {
    let field = bytes.get(at..at + 8).ok_or(EIO)?;
    let mut raw = [0; 8];
    raw.copy_from_slice(field);
    Ok(u64::from_le_bytes(raw))
}

fn put32(out: &mut Vec<u8>, value: u32) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn put64(out: &mut Vec<u8>, value: u64) {
    out.extend_from_slice(&value.to_le_bytes());
}

fn wide(value: usize) -> u64 {
    u64::try_from(value).unwrap_or(u64::MAX)
}

fn narrow(value: usize) -> u32 {
    u32::try_from(value).unwrap_or(u32::MAX)
}

fn index(value: u64) -> usize {
    usize::try_from(value).unwrap_or(usize::MAX)
}
