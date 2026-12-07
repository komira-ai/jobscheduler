//! A file tree built entry by entry, as a table of what each path is ([`Node`]) and a staging
//! directory holding the files' bytes.
//!
//! The build runs as an ordinary user, so the staging directory cannot hold what a root file
//! system holds: other owners, device nodes, extended attributes, modes the user could not read
//! back. The table holds all of it, and the staging directory holds only what a user can make:
//! each directory (mode `0700`), each file's bytes (mode `0600`), each symbolic link and each
//! hard link. [`Tree::seal`] gives a tree's staged files and directories their own modes, for a
//! tree that is used as it is (a toolchain); a root file system is made from the staging
//! directory and then given the table's owners, modes, times, devices and attributes
//! (`crate::rootfs`).
//!
//! A path is relative, its parts joined by `/`; the root is the empty path. A path never holds
//! `..` and never goes through a symbolic link: an entry's parent must be a directory of the
//! table, so writing into the staging directory never follows a link out of it.

use std::collections::BTreeMap;
use std::fs;
use std::io::{self, Read};
use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};

use crate::{Error, io as io_error};

/// What a path is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Kind {
    /// A directory.
    Dir,
    /// A regular file, its bytes staged.
    File,
    /// A symbolic link to this target, as written.
    Symlink(String),
    /// A second name of the regular file at this path of the tree.
    HardLink(String),
    /// A character device.
    Char {
        /// Its major number.
        major: u32,
        /// Its minor number.
        minor: u32,
    },
    /// A block device.
    Block {
        /// Its major number.
        major: u32,
        /// Its minor number.
        minor: u32,
    },
    /// A named pipe.
    Fifo,
}

/// One path of the tree.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Node {
    /// What it is.
    pub kind: Kind,
    /// Its permission bits, set-id and sticky bits included (`0o7777` at most).
    pub mode: u32,
    /// Its owner.
    pub uid: u32,
    /// Its group.
    pub gid: u32,
    /// Its modification time, in seconds after the Unix epoch.
    pub mtime: u64,
    /// Its extended attributes: name and value.
    pub xattrs: Vec<(String, Vec<u8>)>,
}

impl Node {
    /// A `kind` owned by root, with `mode`, dated 0 and with no extended attribute.
    #[must_use]
    pub fn root_owned(kind: Kind, mode: u32) -> Self {
        Self {
            kind,
            mode,
            uid: 0,
            gid: 0,
            mtime: 0,
            xattrs: Vec::new(),
        }
    }
}

/// What a second entry for a path does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Policy {
    /// It must say the same: a directory again keeps the first one's attributes, the same
    /// symbolic link again changes nothing, and anything else is refused. For archives, which
    /// name each path once.
    Keep,
    /// It replaces a file, a link or a device; a directory again takes the new attributes. For
    /// what the image adds over its base on purpose.
    Replace,
}

/// The tree.
#[derive(Debug)]
pub struct Tree {
    stage: PathBuf,
    nodes: BTreeMap<String, Node>,
}

/// `raw` as a path of the tree: its leading `./` and `/` dropped, empty and `.` parts dropped,
/// parts joined by `/`; the root is `""`.
///
/// # Errors
///
/// [`Error::Malformed`] when a part is `..`.
pub fn normal(raw: &str) -> Result<String, Error> {
    let mut parts = Vec::new();
    for part in raw.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                return Err(Error::Malformed {
                    what: format!("path {raw:?}"),
                    why: "a path of the tree never holds ..".to_owned(),
                });
            }
            part => parts.push(part),
        }
    }
    Ok(parts.join("/"))
}

/// The parent of the path `path` (not the root): `""` for a path of one part.
#[must_use]
pub fn parent(path: &str) -> &str {
    path.rsplit_once('/').map_or("", |(p, _)| p)
}

impl Tree {
    /// An empty tree whose root is a directory owned by root with mode `0755`, staging its files
    /// in `stage`, which is made and must not exist.
    ///
    /// # Errors
    ///
    /// [`Error::Io`] when `stage` cannot be made.
    pub fn new(stage: &Path) -> Result<Self, Error> {
        fs::DirBuilder::new()
            .mode(0o700)
            .create(stage)
            .map_err(io_error(format!("make {}", stage.display())))?;
        let mut nodes = BTreeMap::new();
        nodes.insert(String::new(), Node::root_owned(Kind::Dir, 0o755));
        Ok(Self {
            stage: stage.to_path_buf(),
            nodes,
        })
    }

    /// The staging directory.
    #[must_use]
    pub fn stage(&self) -> &Path {
        &self.stage
    }

    /// Every path of the tree with what it is, parents before children.
    #[must_use]
    pub fn nodes(&self) -> &BTreeMap<String, Node> {
        &self.nodes
    }

    /// Where the path `path` is staged.
    #[must_use]
    pub fn staged(&self, path: &str) -> PathBuf {
        if path.is_empty() {
            self.stage.clone()
        } else {
            self.stage.join(path)
        }
    }

    /// Adds `node` at `path` (a path from [`normal`]), staging `content` for a file; a second
    /// entry for a path does what `policy` says. The root takes a directory's attributes.
    ///
    /// # Errors
    ///
    /// [`Error::Malformed`] naming `path` when its parent is not a directory of the tree, when
    /// the entry would turn a directory into something else or the reverse, when `policy` is
    /// [`Policy::Keep`] and the path holds something else already, and when a hard link names
    /// no regular file of the tree; [`Error::Io`] when staging fails.
    pub fn add(
        &mut self,
        path: &str,
        node: Node,
        content: &mut dyn Read,
        policy: Policy,
    ) -> Result<(), Error> {
        let bad = |why: String| Error::Malformed {
            what: format!("tree entry {path:?}"),
            why,
        };
        if !path.is_empty() {
            let up = parent(path);
            if self.nodes.get(up).map(|n| &n.kind) != Some(&Kind::Dir) {
                return Err(bad(format!(
                    "its parent {up:?} is not a directory of the tree"
                )));
            }
        }
        let new_is_dir = node.kind == Kind::Dir;
        if let Some(old) = self.nodes.get(path) {
            let old_is_dir = old.kind == Kind::Dir;
            if old_is_dir != new_is_dir {
                return Err(bad(format!(
                    "it would turn {:?} into {:?}",
                    old.kind, node.kind
                )));
            }
            if new_is_dir {
                if policy == Policy::Replace || path.is_empty() {
                    self.nodes.insert(path.to_owned(), node);
                }
                return Ok(());
            }
            if policy == Policy::Keep {
                if matches!(old.kind, Kind::Symlink(_)) && old.kind == node.kind {
                    return Ok(());
                }
                return Err(bad(format!("it is in the tree already, as {:?}", old.kind)));
            }
            let staged = self.staged(path);
            if fs::symlink_metadata(&staged).is_ok() {
                fs::remove_file(&staged)
                    .map_err(io_error(format!("remove {}", staged.display())))?;
            }
        }
        if let Kind::HardLink(to) = &node.kind
            && self.nodes.get(to).map(|n| &n.kind) != Some(&Kind::File)
        {
            return Err(bad(format!(
                "it links to {to:?}, which is not a regular file of the tree"
            )));
        }
        self.put(path, &node.kind, content)?;
        self.nodes.insert(path.to_owned(), node);
        Ok(())
    }

    /// Takes `path` (a path from [`normal`]) and everything under it out of the tree and out of
    /// the staging directory. Returns how many paths it took out.
    ///
    /// # Errors
    ///
    /// [`Error::Malformed`] naming `path` when it is the root or not a path of the tree, or when
    /// a hard link left in the tree names a file it would take out; [`Error::Io`] when its staged
    /// copy cannot be removed.
    pub fn remove(&mut self, path: &str) -> Result<usize, Error> {
        let bad = |why: String| Error::Malformed {
            what: format!("tree entry {path:?}"),
            why,
        };
        if path.is_empty() {
            return Err(bad("it is the root, which is never taken out".to_owned()));
        }
        let Some(node) = self.nodes.get(path) else {
            return Err(bad("it is not a path of the tree".to_owned()));
        };
        let under = format!("{path}/");
        let gone = |p: &str| p == path || p.starts_with(&under);
        if let Some((link, _)) = self
            .nodes
            .iter()
            .find(|(p, n)| !gone(p) && matches!(&n.kind, Kind::HardLink(to) if gone(to)))
        {
            return Err(bad(format!("the hard link {link:?} names a file under it")));
        }
        let staged = self.staged(path);
        let removed = if node.kind == Kind::Dir {
            fs::remove_dir_all(&staged)
        } else if fs::symlink_metadata(&staged).is_ok() {
            fs::remove_file(&staged)
        } else {
            Ok(())
        };
        removed.map_err(io_error(format!("remove {}", staged.display())))?;
        let before = self.nodes.len();
        self.nodes.retain(|p, _| !gone(p));
        Ok(before - self.nodes.len())
    }

    /// Stages `kind` at `path`.
    fn put(&self, path: &str, kind: &Kind, content: &mut dyn Read) -> Result<(), Error> {
        let at = self.staged(path);
        let what = || format!("stage {}", at.display());
        match kind {
            Kind::Dir => fs::DirBuilder::new()
                .mode(0o700)
                .create(&at)
                .map_err(io_error(what())),
            Kind::File => {
                let mut file = fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .open(&at)
                    .map_err(io_error(what()))?;
                io::copy(content, &mut file)
                    .map(drop)
                    .map_err(io_error(what()))
            }
            Kind::Symlink(target) => {
                std::os::unix::fs::symlink(target, &at).map_err(io_error(what()))
            }
            Kind::HardLink(to) => fs::hard_link(self.staged(to), &at).map_err(io_error(what())),
            Kind::Char { .. } | Kind::Block { .. } | Kind::Fifo => Ok(()),
        }
    }

    /// Gives every staged file and directory its own permission bits (without the set-id and
    /// sticky bits), children before parents, so the staging directory can be used as it is.
    ///
    /// # Errors
    ///
    /// [`Error::Io`] when a mode cannot be set.
    pub fn seal(&self) -> Result<(), Error> {
        for (path, node) in self.nodes.iter().rev() {
            if matches!(node.kind, Kind::Dir | Kind::File) {
                let at = self.staged(path);
                fs::set_permissions(&at, fs::Permissions::from_mode(node.mode & 0o777))
                    .map_err(io_error(format!("set the mode of {}", at.display())))?;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::MetadataExt as _;

    use js_testkit::dir::TestDir;

    use super::*;

    fn tree(name: &str) -> (TestDir, Tree) {
        let dir = TestDir::under(std::env::temp_dir(), name);
        let tree = Tree::new(&dir.join("stage")).expect("tree");
        (dir, tree)
    }

    fn add(
        tree: &mut Tree,
        path: &str,
        kind: Kind,
        mode: u32,
        bytes: &[u8],
        policy: Policy,
    ) -> Result<(), Error> {
        tree.add(path, Node::root_owned(kind, mode), &mut &bytes[..], policy)
    }

    /// Catches a removal that leaves a path under the one taken out (in the table or staged),
    /// takes out a path that only starts with the same name, takes out the root or a path the
    /// tree does not have, or leaves a hard link naming a file it took out.
    #[test]
    fn remove_takes_a_path_and_everything_under_it() {
        let (_dir, mut t) = tree("tree-remove");
        add(&mut t, "a", Kind::Dir, 0o755, b"", Policy::Keep).expect("dir");
        add(&mut t, "a/f", Kind::File, 0o644, b"x", Policy::Keep).expect("file");
        let null = Kind::Char { major: 1, minor: 3 };
        add(&mut t, "a/null", null.clone(), 0o666, b"", Policy::Keep).expect("device");
        add(&mut t, "ab", Kind::File, 0o644, b"y", Policy::Keep).expect("file");
        add(
            &mut t,
            "l",
            Kind::Symlink("a/f".into()),
            0o777,
            b"",
            Policy::Keep,
        )
        .expect("link");
        add(&mut t, "null", null, 0o666, b"", Policy::Keep).expect("device");
        add(&mut t, "s", Kind::File, 0o644, b"z", Policy::Keep).expect("file");
        add(
            &mut t,
            "h",
            Kind::HardLink("s".into()),
            0o644,
            b"",
            Policy::Keep,
        )
        .expect("hard");

        assert_eq!(t.remove("a").expect("a"), 3);
        assert!(fs::symlink_metadata(t.staged("a")).is_err());
        assert_eq!(fs::read(t.staged("ab")).expect("ab"), b"y");
        assert_eq!(t.remove("l").expect("l"), 1);
        assert!(fs::symlink_metadata(t.staged("l")).is_err());
        assert_eq!(t.remove("null").expect("null"), 1);
        assert_eq!(
            t.nodes().keys().map(String::as_str).collect::<Vec<_>>(),
            ["", "ab", "h", "s"]
        );

        for (path, why) in [
            ("", "it is the root, which is never taken out"),
            ("a", "it is not a path of the tree"),
            ("s", "the hard link \"h\" names a file under it"),
        ] {
            assert_eq!(
                t.remove(path).expect_err(path).to_string(),
                format!("tree entry {path:?}: {why}")
            );
        }
        assert_eq!(fs::read(t.staged("s")).expect("s"), b"z");
    }

    /// Catches a path that keeps `..` (it would stage outside the directory), keeps an empty
    /// or `.` part, or keeps a leading `./` or `/`.
    #[test]
    fn normal_drops_dots_and_slashes_and_refuses_parent_parts() {
        assert_eq!(normal("./usr//bin/./x/").expect("normal"), "usr/bin/x");
        assert_eq!(normal("/etc").expect("normal"), "etc");
        assert_eq!(normal("./").expect("root"), "");
        let err = normal("usr/../../etc").expect_err("dotdot");
        assert_eq!(
            err.to_string(),
            "path \"usr/../../etc\": a path of the tree never holds .."
        );
        assert_eq!(parent("a/b/c"), "a/b");
        assert_eq!(parent("a"), "");
    }

    /// Catches a tree that loses an entry's kind or attributes, stages a file's bytes wrongly,
    /// or stages what a user cannot make (a device) instead of keeping it in the table only.
    #[test]
    fn add_stages_what_a_user_can_make_and_tables_the_rest() {
        let (_dir, mut t) = tree("tree-add");
        add(&mut t, "etc", Kind::Dir, 0o755, b"", Policy::Keep).expect("dir");
        add(
            &mut t,
            "etc/shadow",
            Kind::File,
            0o640,
            b"secret",
            Policy::Keep,
        )
        .expect("file");
        add(
            &mut t,
            "etc/link",
            Kind::Symlink("shadow".into()),
            0o777,
            b"",
            Policy::Keep,
        )
        .expect("link");
        add(
            &mut t,
            "etc/hard",
            Kind::HardLink("etc/shadow".into()),
            0o640,
            b"",
            Policy::Keep,
        )
        .expect("hard");
        add(
            &mut t,
            "null",
            Kind::Char { major: 1, minor: 3 },
            0o666,
            b"",
            Policy::Keep,
        )
        .expect("char");
        add(
            &mut t,
            "loop",
            Kind::Block { major: 7, minor: 0 },
            0o660,
            b"",
            Policy::Keep,
        )
        .expect("block");
        add(&mut t, "pipe", Kind::Fifo, 0o600, b"", Policy::Keep).expect("fifo");
        assert_eq!(fs::read(t.staged("etc/shadow")).expect("read"), b"secret");
        let meta = fs::metadata(t.staged("etc/shadow")).expect("meta");
        assert_eq!(meta.mode() & 0o777, 0o600);
        assert_eq!(meta.nlink(), 2);
        assert_eq!(
            fs::read_link(t.staged("etc/link")).expect("link"),
            Path::new("shadow")
        );
        for absent in ["null", "loop", "pipe"] {
            assert!(
                fs::symlink_metadata(t.staged(absent)).is_err(),
                "{absent} staged"
            );
        }
        let paths: Vec<&str> = t.nodes().keys().map(String::as_str).collect();
        assert_eq!(
            paths,
            [
                "",
                "etc",
                "etc/hard",
                "etc/link",
                "etc/shadow",
                "loop",
                "null",
                "pipe"
            ]
        );
        assert_eq!(t.nodes()["null"].kind, Kind::Char { major: 1, minor: 3 });
        assert_eq!(t.stage(), t.staged(""));
    }

    /// Catches an entry staged through a link or into a path the tree does not have as a
    /// directory, and a hard link to something that is not a file of the tree.
    #[test]
    fn add_refuses_a_parent_that_is_not_a_directory_and_a_dangling_hard_link() {
        let (_dir, mut t) = tree("tree-parent");
        add(
            &mut t,
            "lib",
            Kind::Symlink("usr/lib".into()),
            0o777,
            b"",
            Policy::Keep,
        )
        .expect("link");
        let err =
            add(&mut t, "lib/x", Kind::File, 0o644, b"", Policy::Keep).expect_err("through link");
        assert_eq!(
            err.to_string(),
            "tree entry \"lib/x\": its parent \"lib\" is not a directory of the tree"
        );
        let err = add(&mut t, "a/b", Kind::Dir, 0o755, b"", Policy::Keep).expect_err("missing");
        assert_eq!(
            err.to_string(),
            "tree entry \"a/b\": its parent \"a\" is not a directory of the tree"
        );
        let err = add(
            &mut t,
            "h",
            Kind::HardLink("lib".into()),
            0o644,
            b"",
            Policy::Keep,
        )
        .expect_err("hard");
        assert_eq!(
            err.to_string(),
            "tree entry \"h\": it links to \"lib\", which is not a regular file of the tree"
        );
    }

    /// Catches a second entry that silently wins in an archive, a directory turned into a file
    /// or back, and a replacement that leaves the old bytes or the old kind.
    #[test]
    fn second_entries_follow_the_policy() {
        let (_dir, mut t) = tree("tree-policy");
        add(&mut t, "d", Kind::Dir, 0o755, b"", Policy::Keep).expect("dir");
        add(&mut t, "d", Kind::Dir, 0o700, b"", Policy::Keep).expect("dir again");
        assert_eq!(t.nodes()["d"].mode, 0o755);
        add(&mut t, "d", Kind::Dir, 0o711, b"", Policy::Replace).expect("dir replaced");
        assert_eq!(t.nodes()["d"].mode, 0o711);
        add(&mut t, "", Kind::Dir, 0o700, b"", Policy::Keep).expect("root");
        assert_eq!(t.nodes()[""].mode, 0o700);
        let err = add(&mut t, "", Kind::File, 0o644, b"", Policy::Replace).expect_err("root file");
        assert_eq!(
            err.to_string(),
            "tree entry \"\": it would turn Dir into File"
        );
        let err =
            add(&mut t, "d", Kind::File, 0o644, b"", Policy::Replace).expect_err("dir to file");
        assert_eq!(
            err.to_string(),
            "tree entry \"d\": it would turn Dir into File"
        );

        add(
            &mut t,
            "l",
            Kind::Symlink("x".into()),
            0o777,
            b"",
            Policy::Keep,
        )
        .expect("link");
        add(
            &mut t,
            "l",
            Kind::Symlink("x".into()),
            0o777,
            b"",
            Policy::Keep,
        )
        .expect("same link");
        let err = add(
            &mut t,
            "l",
            Kind::Symlink("y".into()),
            0o777,
            b"",
            Policy::Keep,
        )
        .expect_err("other link");
        assert_eq!(
            err.to_string(),
            "tree entry \"l\": it is in the tree already, as Symlink(\"x\")"
        );
        let err = add(&mut t, "l", Kind::Dir, 0o755, b"", Policy::Keep).expect_err("link to dir");
        assert_eq!(
            err.to_string(),
            "tree entry \"l\": it would turn Symlink(\"x\") into Dir"
        );

        add(&mut t, "f", Kind::File, 0o644, b"old", Policy::Keep).expect("file");
        let err =
            add(&mut t, "f", Kind::File, 0o644, b"new", Policy::Keep).expect_err("file again");
        assert_eq!(
            err.to_string(),
            "tree entry \"f\": it is in the tree already, as File"
        );
        add(&mut t, "f", Kind::File, 0o600, b"new", Policy::Replace).expect("replaced");
        assert_eq!(fs::read(t.staged("f")).expect("read"), b"new");
        add(
            &mut t,
            "l",
            Kind::File,
            0o644,
            b"was a link",
            Policy::Replace,
        )
        .expect("link replaced");
        assert_eq!(fs::read(t.staged("l")).expect("read"), b"was a link");
        add(&mut t, "n", Kind::Fifo, 0o600, b"", Policy::Keep).expect("fifo");
        add(
            &mut t,
            "n",
            Kind::Symlink("/dev/null".into()),
            0o777,
            b"",
            Policy::Replace,
        )
        .expect("fifo replaced");
        assert_eq!(t.nodes()["n"].kind, Kind::Symlink("/dev/null".into()));
    }

    /// Catches a stage that cannot be made (it exists) going on, and a staging failure reported
    /// as success.
    #[test]
    fn staging_failures_are_errors() {
        let dir = TestDir::under(std::env::temp_dir(), "tree-fails");
        let err = Tree::new(&dir).expect_err("exists");
        assert!(err.to_string().starts_with("make "), "{err}");
        let mut t = Tree::new(&dir.join("stage")).expect("tree");
        add(&mut t, "f", Kind::File, 0o644, b"", Policy::Keep).expect("file");
        fs::remove_file(t.staged("f")).expect("remove");
        fs::create_dir(t.staged("f")).expect("dir in the way");
        let err =
            add(&mut t, "f", Kind::File, 0o644, b"", Policy::Replace).expect_err("in the way");
        assert!(err.to_string().starts_with("remove "), "{err}");
        fs::create_dir(t.staged("g")).expect("dir in the way");
        let err = add(&mut t, "g", Kind::File, 0o644, b"", Policy::Keep).expect_err("exists");
        assert!(err.to_string().starts_with("stage "), "{err}");
        let err = t
            .add(
                "h",
                Node::root_owned(Kind::File, 0o644),
                &mut FailingRead,
                Policy::Keep,
            )
            .expect_err("read");
        assert!(err.to_string().starts_with("stage "), "{err}");
        add(&mut t, "i", Kind::Dir, 0o755, b"", Policy::Keep).expect("dir");
        fs::remove_dir(t.staged("i")).expect("remove");
        let err = t.seal().expect_err("seal");
        assert!(err.to_string().starts_with("set the mode of "), "{err}");
    }

    /// A reader that fails.
    struct FailingRead;

    impl Read for FailingRead {
        fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
            Err(io::Error::other("broken"))
        }
    }

    /// Catches a sealed tree whose programs cannot run or whose directories stay private, and a
    /// seal that copies a set-id bit onto a staged file.
    #[test]
    fn seal_gives_files_and_directories_their_modes() {
        let (_dir, mut t) = tree("tree-seal");
        add(&mut t, "bin", Kind::Dir, 0o755, b"", Policy::Keep).expect("dir");
        add(&mut t, "bin/su", Kind::File, 0o4755, b"", Policy::Keep).expect("file");
        add(
            &mut t,
            "bin/sh",
            Kind::Symlink("su".into()),
            0o777,
            b"",
            Policy::Keep,
        )
        .expect("link");
        t.seal().expect("seal");
        assert_eq!(
            fs::metadata(t.staged("bin/su")).expect("meta").mode() & 0o7777,
            0o755
        );
        assert_eq!(
            fs::metadata(t.staged("bin")).expect("meta").mode() & 0o7777,
            0o755
        );
    }
}
