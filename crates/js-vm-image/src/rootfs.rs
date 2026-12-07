//! The root file system: `rootfs.ext4`, made with no root, no mount and no loop device.
//!
//! 1. The base, a pinned Ubuntu 24.04 root archive, goes into a [`Tree`] as it is (its owners,
//!    modes, devices and extended attributes in the table; its files' bytes staged), but for the
//!    paths the image leaves out ([`Spec::drops`]).
//! 2. The packages the image adds (crun and what it needs that the base lacks) go over it; a
//!    package that would change a file of the base is refused.
//! 3. The image's own files, directories and links ([`Add`]) go over that, replacing what the
//!    base has at the same path (`/etc/fstab`, a unit masked by a link to `/dev/null`).
//! 4. `mkfs.ext4 -d` makes the file system, with no journal, from the staging directory
//!    ([`mkfs`]): every file is
//!    then owned by the build's user with the staging mode. A `debugfs` script ([`script`])
//!    gives every path the table's mode, owner, group, time and extended attributes, and makes
//!    each device and pipe. `debugfs` exits 0 whatever its commands did, so any line it writes
//!    to stderr but its banner fails the build.
//! 5. `resize2fs -M` shrinks it to the smallest size that holds it ([`shrink`]), and `e2fsck -fn`
//!    must then find nothing to fix.
//!
//! `mkfs.ext4` starts from the staged bytes in whole blocks, a quarter more, and [`SPARE`] for the
//! file system's own tables ([`blocks`]), and the shrink takes the room back: the root is shared
//! read-only by every VM of a host (section 2.6), so it needs no journal and no room of its own to
//! grow, and each byte of it is stored and sent to every host.

use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};

use crate::archive::{self, How};
use crate::exec::{Cmd, Exec};
use crate::tree::{Kind, Node, Policy, Tree, normal, parent};
use crate::{Error, MTIME, fresh, io};

/// The file system's block size.
pub const BLOCK: u64 = 4096;
/// The room, in bytes, the file system's own tables are given over the files.
pub const SPARE: u64 = 128 << 20;
/// The file system's UUID and directory hash seed: fixed, so the same tree gives the same image.
pub const UUID: &str = "6b0f3a52-1c9e-4d7a-8f25-3e4c5d6a7b80";

/// What the image adds over its base.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Add {
    /// The file `dest` with the bytes of `src` and permission bits `mode`.
    File {
        /// Its path in the image.
        dest: String,
        /// Where its bytes are.
        src: PathBuf,
        /// Its permission bits.
        mode: u32,
    },
    /// The directory `dest` with permission bits `mode`.
    Dir {
        /// Its path in the image.
        dest: String,
        /// Its permission bits.
        mode: u32,
    },
    /// The symbolic link `dest` to `target`.
    Link {
        /// Its path in the image.
        dest: String,
        /// Where it points.
        target: String,
    },
}

/// One build of the root file system.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Spec {
    /// The base root archive (`.tar.xz`).
    pub base: PathBuf,
    /// The paths of the base the image leaves out, each with everything under it.
    pub drops: Vec<String>,
    /// The packages installed over it, in order.
    pub debs: Vec<PathBuf>,
    /// The image's own files, directories and links, in order.
    pub adds: Vec<Add>,
    /// The directory holding e2fsprogs's files (a `deb-tree`).
    pub e2fsprogs: PathBuf,
    /// The file system's label.
    pub label: String,
    /// A directory the build works in (made if missing), left empty at the end.
    pub work: PathBuf,
    /// The image file to write.
    pub out: PathBuf,
}

/// The type bits of `kind` in an inode's mode.
#[must_use]
pub fn type_bits(kind: &Kind) -> u32 {
    match kind {
        Kind::Dir => 0o040_000,
        Kind::File | Kind::HardLink(_) => 0o100_000,
        Kind::Symlink(_) => 0o120_000,
        Kind::Char { .. } => 0o020_000,
        Kind::Block { .. } => 0o060_000,
        Kind::Fifo => 0o010_000,
    }
}

/// `path` as `debugfs` reads it: absolute and in double quotes.
fn quoted(path: &str) -> Result<String, Error> {
    if path.contains(['"', '\n']) {
        return Err(Error::Malformed {
            what: format!("path {path:?}"),
            why: "debugfs cannot name a path holding a double quote or a new line".to_owned(),
        });
    }
    Ok(format!("\"/{path}\""))
}

/// The `debugfs` commands that give the file system made from `tree`'s staging directory the
/// table's modes, owners, groups, times, devices, pipes and extended attributes. Each attribute
/// value is written to a file of `values` (a directory that exists), which the command reads.
///
/// # Errors
///
/// [`Error::Malformed`] when a path or attribute name cannot be written in a command;
/// [`Error::Io`] when a value cannot be written.
pub fn script(tree: &Tree, values: &Path) -> Result<String, Error> {
    let mut out = String::new();
    for (n, (path, node)) in tree.nodes().iter().enumerate() {
        let q = quoted(path)?;
        let device = match node.kind {
            Kind::Char { major, minor } => Some(format!("c {major} {minor}")),
            Kind::Block { major, minor } => Some(format!("b {major} {minor}")),
            Kind::Fifo => Some("p".to_owned()),
            _ => None,
        };
        if let Some(device) = device {
            let name = path.rsplit('/').next().unwrap_or_default();
            let _ = writeln!(
                out,
                "cd {}\nmknod \"{name}\" {device}",
                quoted(parent(path))?
            );
        }
        if matches!(node.kind, Kind::HardLink(_)) {
            continue;
        }
        let _ = writeln!(out, "sif {q} mode 0{:o}", type_bits(&node.kind) | node.mode);
        let _ = writeln!(
            out,
            "sif {q} uid {}\nsif {q} gid {}\nsif {q} mtime @{t}\nsif {q} atime @{t}\nsif {q} ctime @{t}",
            node.uid,
            node.gid,
            t = node.mtime
        );
        for (i, (name, value)) in node.xattrs.iter().enumerate() {
            if name.is_empty() || name.contains(|c: char| c.is_whitespace() || c == '"') {
                return Err(Error::Malformed {
                    what: format!("{q}: extended attribute {name:?}"),
                    why: "debugfs cannot name it".to_owned(),
                });
            }
            let file = values.join(format!("{n}-{i}"));
            fs::write(&file, value).map_err(io(format!("write {}", file.display())))?;
            let _ = writeln!(out, "ea_set -f \"{}\" {q} {name}", file.display());
        }
    }
    Ok(out)
}

/// How many blocks the file system of `tree` gets: its files' staged bytes, each rounded up to a
/// whole block, and a block for every other path, a quarter more, and [`SPARE`].
///
/// # Errors
///
/// [`Error::Io`] when a staged file cannot be read.
pub fn blocks(tree: &Tree) -> Result<u64, Error> {
    let mut bytes = 0_u64;
    for (path, node) in tree.nodes() {
        bytes += if node.kind == Kind::File {
            let at = tree.staged(path);
            fs::metadata(&at)
                .map_err(io(format!("read {}", at.display())))?
                .len()
                .div_ceil(BLOCK)
                * BLOCK
        } else {
            BLOCK
        };
    }
    Ok((bytes + bytes / 4 + SPARE).div_ceil(BLOCK))
}

/// A program of e2fsprogs, from the directory holding its files, with its libraries.
fn e2fs(e2fsprogs: &Path, program: &str) -> Cmd {
    Cmd::new(e2fsprogs.join("usr/sbin").join(program))
        .env(
            "LD_LIBRARY_PATH",
            e2fsprogs.join("usr/lib/x86_64-linux-gnu"),
        )
        .env("MKE2FS_CONFIG", e2fsprogs.join("etc/mke2fs.conf"))
        .env("E2FSPROGS_FAKE_TIME", MTIME.to_string())
}

/// `mkfs.ext4 -d`: the file system of `blocks` blocks at `out`, labelled `label`, holding the
/// staging directory `stage`, with no journal (it is only ever mounted read-only).
#[must_use]
pub fn mkfs(e2fsprogs: &Path, stage: &Path, label: &str, out: &Path, blocks: u64) -> Cmd {
    let extended = format!("root_owner=0:0,hash_seed={UUID}");
    let mut cmd = e2fs(e2fsprogs, "mkfs.ext4");
    for arg in [
        "-q",
        "-F",
        "-t",
        "ext4",
        "-b",
        "4096",
        "-O",
        "^has_journal",
        "-L",
        label,
        "-U",
        UUID,
        "-E",
        &extended,
        "-d",
    ] {
        cmd = cmd.arg(arg);
    }
    cmd.arg(stage).arg(out).arg(blocks.to_string())
}

/// `debugfs -w -f script image`, its output kept.
#[must_use]
pub fn debugfs(e2fsprogs: &Path, script: &Path, image: &Path) -> Cmd {
    e2fs(e2fsprogs, "debugfs")
        .arg("-w")
        .arg("-f")
        .arg(script)
        .arg(image)
        .captured()
}

/// `debugfs -R request image` (read only), its output kept.
#[must_use]
pub fn debugfs_request(e2fsprogs: &Path, request: &str, image: &Path) -> Cmd {
    e2fs(e2fsprogs, "debugfs")
        .arg("-R")
        .arg(request)
        .arg(image)
        .captured()
}

/// `resize2fs -f -M image`: the file system shrunk to the smallest size that holds it, and the
/// image file cut to that size. `-f`: the check `resize2fs` wants first is [`fsck`], after it.
#[must_use]
pub fn shrink(e2fsprogs: &Path, image: &Path) -> Cmd {
    e2fs(e2fsprogs, "resize2fs")
        .arg("-f")
        .arg("-M")
        .arg(image)
        .captured()
}

/// `e2fsck -fn image`: check everything, change nothing; its output kept.
#[must_use]
pub fn fsck(e2fsprogs: &Path, image: &Path) -> Cmd {
    e2fs(e2fsprogs, "e2fsck").arg("-fn").arg(image).captured()
}

/// The lines `debugfs` wrote to `stderr` but its banner (`debugfs <version> (<date>)`): each is a
/// command that failed.
#[must_use]
pub fn debugfs_errors(stderr: &[u8]) -> Vec<String> {
    String::from_utf8_lossy(stderr)
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with("debugfs "))
        .map(str::to_owned)
        .collect()
}

/// The tree of the root file system: the base, the packages, then the image's own additions.
///
/// # Errors
///
/// As [`archive::add_tar`] and [`Tree::add`], naming the input; [`Error::Io`] when an input
/// cannot be read.
pub fn tree(spec: &Spec, stage: &Path) -> Result<Tree, Error> {
    let mut tree = Tree::new(stage)?;
    let base = archive::read(&spec.base)?;
    let name = spec.base.display().to_string();
    let tar = archive::decompress(&name, &base)?;
    drop(base);
    let root = How {
        policy: Policy::Keep,
        merged_usr: false,
        relative_links: false,
    };
    archive::add_tar(&mut tree, &name, &tar, root)?;
    drop(tar);
    for path in &spec.drops {
        tree.remove(&normal(path)?)?;
    }
    let package = How {
        merged_usr: true,
        ..root
    };
    for deb in &spec.debs {
        archive::add_deb(
            &mut tree,
            &deb.display().to_string(),
            &archive::read(deb)?,
            package,
        )?;
    }
    for add in &spec.adds {
        let (dest, kind, mode, src) = match add {
            Add::File { dest, src, mode } => (dest, Kind::File, *mode, Some(src)),
            Add::Dir { dest, mode } => (dest, Kind::Dir, *mode, None),
            Add::Link { dest, target } => (dest, Kind::Symlink(target.clone()), 0o777, None),
        };
        let mut node = Node::root_owned(kind, mode);
        node.mtime = MTIME;
        let bytes = src
            .map(|src| archive::read(src))
            .transpose()?
            .unwrap_or_default();
        tree.add(&normal(dest)?, node, &mut &bytes[..], Policy::Replace)?;
    }
    Ok(tree)
}

/// Builds the root file system `spec` describes, running the programs through `exec`. Returns
/// how many paths it holds.
///
/// # Errors
///
/// As [`tree`]; [`Error::Failed`] when a program fails or `debugfs` reports a failed command.
pub fn build(spec: &Spec, exec: &mut dyn Exec) -> Result<usize, Error> {
    fresh(&spec.work)?;
    let stage = spec.work.join("stage");
    let values = spec.work.join("xattrs");
    fs::create_dir(&values).map_err(io(format!("make {}", values.display())))?;
    let tree = tree(spec, &stage)?;
    let commands = spec.work.join("debugfs.cmd");
    fs::write(&commands, script(&tree, &values)?)
        .map_err(io(format!("write {}", commands.display())))?;
    exec.run(&mkfs(
        &spec.e2fsprogs,
        &stage,
        &spec.label,
        &spec.out,
        blocks(&tree)?,
    ))?;
    let out = exec.run(&debugfs(&spec.e2fsprogs, &commands, &spec.out))?;
    let failed = debugfs_errors(&out.stderr);
    if !failed.is_empty() {
        return Err(Error::Failed {
            program: "debugfs".to_owned(),
            status: format!("{} commands failed", failed.len()),
            detail: failed.join("; "),
        });
    }
    exec.run(&shrink(&spec.e2fsprogs, &spec.out))?;
    exec.run(&fsck(&spec.e2fsprogs, &spec.out))?;
    let count = tree.nodes().len();
    drop(tree);
    fresh(&spec.work)?;
    Ok(count)
}

#[cfg(test)]
mod tests {
    use js_testkit::dir::TestDir;
    use tar::EntryType;

    use super::*;
    use crate::archive::tests::{E, deb_of, tar_of};
    use crate::exec::Output;

    fn e<'a>(
        path: &'a str,
        kind: EntryType,
        mode: u32,
        owner: (u64, u64),
        data: &'a [u8],
    ) -> E<'a> {
        E {
            path,
            kind,
            mode,
            owner,
            data,
            pax: &[],
        }
    }

    /// A base root archive: `/`, `/etc` with a shadow file of group 42, `/etc/fstab`,
    /// `/boot/microcode.cpio`, a device, the merged `/lib` link and `/usr/lib`, and an attribute.
    fn base(dir: &Path) -> PathBuf {
        let tar = tar_of(&[
            e("./", EntryType::Directory, 0o755, (0, 0), b""),
            e("./etc/", EntryType::Directory, 0o755, (0, 0), b""),
            e(
                "./etc/shadow",
                EntryType::Regular,
                0o640,
                (0, 42),
                b"root:*:",
            ),
            e(
                "./etc/fstab",
                EntryType::Regular,
                0o644,
                (0, 0),
                b"LABEL=cloudimg-rootfs / ext4\n",
            ),
            e("./boot/", EntryType::Directory, 0o755, (0, 0), b""),
            e(
                "./boot/microcode.cpio",
                EntryType::Regular,
                0o644,
                (0, 0),
                b"ucode",
            ),
            e("./dev/", EntryType::Directory, 0o755, (0, 0), b""),
            e("./dev/null", EntryType::Char, 0o666, (0, 0), &[1, 3]),
            e("./lib", EntryType::Symlink, 0o777, (0, 0), b"usr/lib"),
            e("./usr/", EntryType::Directory, 0o755, (0, 0), b""),
            e("./usr/lib/", EntryType::Directory, 0o755, (0, 0), b""),
            E {
                path: "./usr/lib/ping",
                kind: EntryType::Regular,
                mode: 0o755,
                owner: (0, 0),
                data: b"elf",
                pax: &[("SCHILY.xattr.security.capability", b"cap")],
            },
        ]);
        let mut xz = Vec::new();
        lzma_rs::xz_compress(&mut &tar[..], &mut xz).expect("xz");
        let path = dir.join("root.tar.xz");
        fs::write(&path, xz).expect("base");
        path
    }

    fn spec(dir: &Path) -> Spec {
        let lib = tar_of(&[
            e("./lib/", EntryType::Directory, 0o755, (0, 0), b""),
            e(
                "./lib/libyajl.so.2",
                EntryType::Regular,
                0o644,
                (0, 0),
                b"yajl",
            ),
        ]);
        let deb = dir.join("libyajl2.deb");
        fs::write(&deb, deb_of(&lib)).expect("deb");
        let kbf = dir.join("kbf-guest");
        fs::write(&kbf, b"binary").expect("kbf");
        Spec {
            base: base(dir),
            drops: vec!["/boot/microcode.cpio".into()],
            debs: vec![deb],
            adds: vec![
                Add::File {
                    dest: "/etc/fstab".into(),
                    src: dir.join("fstab"),
                    mode: 0o644,
                },
                Add::Dir {
                    dest: "/inputs".into(),
                    mode: 0o755,
                },
                Add::File {
                    dest: "/usr/lib/kbf-guest".into(),
                    src: kbf,
                    mode: 0o755,
                },
                Add::Link {
                    dest: "/etc/masked.service".into(),
                    target: "/dev/null".into(),
                },
            ],
            e2fsprogs: dir.join("e2fs"),
            label: "root".into(),
            work: dir.join("work"),
            out: dir.join("rootfs.ext4"),
        }
    }

    /// Records each command and answers as the programs would: `mkfs` makes the image file,
    /// `debugfs` writes `stderr`.
    struct Fake {
        ran: Vec<Cmd>,
        stderr: Vec<u8>,
        fail: Option<&'static str>,
    }

    impl Exec for Fake {
        fn run(&mut self, cmd: &Cmd) -> Result<Output, Error> {
            self.ran.push(cmd.clone());
            let program = cmd
                .program
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned();
            if self.fail == Some(program.as_str()) {
                return Err(Error::Failed {
                    program,
                    status: "exit status: 1".into(),
                    detail: String::new(),
                });
            }
            if program == "mkfs.ext4" {
                let staged = cmd.args[cmd.args.len() - 3].clone();
                assert!(
                    Path::new(&staged).join("usr/lib/kbf-guest").is_file(),
                    "staged when mkfs runs"
                );
                fs::write(&cmd.args[cmd.args.len() - 2], b"ext4").expect("image");
            }
            let stderr = if program == "debugfs" {
                self.stderr.clone()
            } else {
                Vec::new()
            };
            Ok(Output {
                stdout: Vec::new(),
                stderr,
            })
        }
    }

    fn fake(stderr: &[u8], fail: Option<&'static str>) -> Fake {
        Fake {
            ran: Vec::new(),
            stderr: stderr.to_vec(),
            fail,
        }
    }

    /// Catches a root that loses the base's owners or keeps a path it leaves out, a package put
    /// through the merged `/lib` link, an addition that does not replace the base's file, and a
    /// script that misses a device, an owner, a time or an attribute, or sets a mode without its
    /// type.
    #[test]
    fn the_tree_and_its_script_carry_everything_the_staging_cannot() {
        let dir = TestDir::under(std::env::temp_dir(), "rootfs-tree");
        let spec = spec(&dir);
        fs::write(dir.join("fstab"), b"# none\n").expect("fstab");
        let tree = tree(&spec, &dir.join("stage")).expect("tree");
        assert_eq!(
            fs::read(tree.staged("etc/fstab")).expect("fstab"),
            b"# none\n"
        );
        assert_eq!(
            fs::read(tree.staged("usr/lib/libyajl.so.2")).expect("yajl"),
            b"yajl"
        );
        assert_eq!(tree.nodes()["etc/shadow"].gid, 42);
        assert!(tree.nodes().contains_key("boot"));
        assert!(!tree.nodes().contains_key("boot/microcode.cpio"));
        assert!(!tree.staged("boot/microcode.cpio").exists());
        let values = dir.join("values");
        fs::create_dir(&values).expect("values");
        let script = script(&tree, &values).expect("script");
        for line in [
            "sif \"/\" mode 040755\n",
            "sif \"/etc/shadow\" mode 0100640\nsif \"/etc/shadow\" uid 0\nsif \"/etc/shadow\" gid 42\nsif \"/etc/shadow\" mtime @1788220800\nsif \"/etc/shadow\" atime @1788220800\nsif \"/etc/shadow\" ctime @1788220800\n",
            "cd \"/dev\"\nmknod \"null\" c 1 3\nsif \"/dev/null\" mode 020666\n",
            "sif \"/lib\" mode 0120777\n",
            "sif \"/etc/masked.service\" mode 0120777\n",
            "sif \"/inputs\" mode 040755\nsif \"/inputs\" uid 0\nsif \"/inputs\" gid 0\nsif \"/inputs\" mtime @1788220800\nsif \"/inputs\" atime @1788220800\nsif \"/inputs\" ctime @1788220800\n",
        ] {
            assert!(script.contains(line), "{line:?} is not in the script");
        }
        let ea = script
            .lines()
            .find(|l| l.starts_with("ea_set"))
            .expect("ea_set");
        let file = ea.split('"').nth(1).expect("file");
        assert_eq!(fs::read(file).expect("value"), b"cap");
        assert!(
            ea.ends_with(" \"/usr/lib/ping\" security.capability"),
            "{ea}"
        );
    }

    /// Catches a package that silently changes a file of the base, an addition whose source is
    /// missing taken as empty, and a path to leave out that the base does not have passed over.
    #[test]
    fn the_tree_refuses_a_package_over_a_base_file_and_a_missing_source() {
        let dir = TestDir::under(std::env::temp_dir(), "rootfs-refuse");
        let mut s = spec(&dir);
        let err = tree(&s, &dir.join("stage")).expect_err("no fstab source");
        assert!(
            err.to_string()
                .starts_with(&format!("read {}", dir.join("fstab").display())),
            "{err}"
        );
        let over = tar_of(&[
            e("./etc/", EntryType::Directory, 0o755, (0, 0), b""),
            e("./etc/fstab", EntryType::Regular, 0o644, (0, 0), b"x"),
        ]);
        let deb = dir.join("over.deb");
        fs::write(&deb, deb_of(&over)).expect("deb");
        s.debs.push(deb);
        let err = tree(&s, &dir.join("stage2")).expect_err("over");
        assert!(
            err.to_string()
                .contains("tree entry \"etc/fstab\": it is in the tree already, as File"),
            "{err}"
        );
        s.debs.pop();
        s.drops.push("/boot/gone".into());
        let err = tree(&s, &dir.join("stage3")).expect_err("drop");
        assert_eq!(
            err.to_string(),
            "tree entry \"boot/gone\": it is not a path of the tree"
        );
    }

    /// Catches a size that does not grow with the files or leaves no room for the file
    /// system's own tables.
    #[test]
    fn blocks_count_whole_blocks_a_quarter_more_and_the_spare() {
        let dir = TestDir::under(std::env::temp_dir(), "rootfs-blocks");
        let mut t = Tree::new(&dir.join("t")).expect("tree");
        t.add(
            "f",
            Node::root_owned(Kind::File, 0o644),
            &mut &[0_u8; 5000][..],
            Policy::Keep,
        )
        .expect("f");
        t.add(
            "l",
            Node::root_owned(Kind::Symlink("f".into()), 0o777),
            &mut &b""[..],
            Policy::Keep,
        )
        .expect("l");
        // Root, f (two blocks) and l: four blocks, a quarter more is five, then the spare.
        assert_eq!(blocks(&t).expect("blocks"), 5 + SPARE / BLOCK);
        fs::remove_file(t.staged("f")).expect("remove");
        let err = blocks(&t).expect_err("missing");
        assert!(err.to_string().starts_with("read "), "{err}");
    }

    /// Catches a path or attribute name written so that debugfs would read another, and an
    /// attribute value that cannot be written passed over.
    #[test]
    fn script_refuses_what_debugfs_cannot_name() {
        let dir = TestDir::under(std::env::temp_dir(), "rootfs-script");
        let mut t = Tree::new(&dir.join("t")).expect("tree");
        t.add(
            "a\"b",
            Node::root_owned(Kind::Dir, 0o755),
            &mut &b""[..],
            Policy::Keep,
        )
        .expect("dir");
        let err = script(&t, &dir).expect_err("quote");
        assert_eq!(
            err.to_string(),
            "path \"a\\\"b\": debugfs cannot name a path holding a double quote or a new line"
        );

        for (n, name) in ["", "a b", "a\"b"].into_iter().enumerate() {
            let mut t = Tree::new(&dir.join(format!("x{n}"))).expect("tree");
            let mut node = Node::root_owned(Kind::Dir, 0o755);
            node.xattrs.push((name.to_owned(), b"v".to_vec()));
            t.add("d", node, &mut &b""[..], Policy::Keep).expect("dir");
            let err = script(&t, &dir).expect_err(name);
            assert!(
                err.to_string().ends_with(": debugfs cannot name it"),
                "{err}"
            );
        }
        let mut t = Tree::new(&dir.join("t9")).expect("tree");
        let mut node = Node::root_owned(Kind::Dir, 0o755);
        node.xattrs.push(("user.x".to_owned(), b"v".to_vec()));
        t.add("d", node, &mut &b""[..], Policy::Keep).expect("dir");
        let err = script(&t, &dir.join("absent")).expect_err("values");
        assert!(err.to_string().starts_with("write "), "{err}");
    }

    /// Catches a script that sets the attributes of a hard link (they are the file's), and a
    /// block device or a pipe made as something else.
    #[test]
    fn script_makes_block_devices_and_pipes_and_skips_hard_links() {
        let dir = TestDir::under(std::env::temp_dir(), "rootfs-kinds");
        let mut t = Tree::new(&dir.join("t")).expect("tree");
        t.add(
            "f",
            Node::root_owned(Kind::File, 0o644),
            &mut &b""[..],
            Policy::Keep,
        )
        .expect("f");
        t.add(
            "h",
            Node::root_owned(Kind::HardLink("f".into()), 0o644),
            &mut &b""[..],
            Policy::Keep,
        )
        .expect("h");
        t.add(
            "b",
            Node::root_owned(Kind::Block { major: 8, minor: 1 }, 0o660),
            &mut &b""[..],
            Policy::Keep,
        )
        .expect("b");
        t.add(
            "p",
            Node::root_owned(Kind::Fifo, 0o600),
            &mut &b""[..],
            Policy::Keep,
        )
        .expect("p");
        let s = script(&t, &dir).expect("script");
        assert!(
            s.contains("cd \"/\"\nmknod \"b\" b 8 1\nsif \"/b\" mode 060660\n"),
            "the script makes no block device b"
        );
        assert!(
            s.contains("cd \"/\"\nmknod \"p\" p\nsif \"/p\" mode 010600\n"),
            "the script makes no pipe p"
        );
        assert!(!s.contains("\"/h\""), "the script names the hard link h");
        assert_eq!(type_bits(&Kind::HardLink("f".into())), 0o100_000);
    }

    /// Catches a build that runs the programs out of order or with another image, keeps its
    /// working files, or passes a debugfs that reported a failed command or a failed fsck.
    #[test]
    fn build_runs_mkfs_debugfs_and_fsck_and_fails_on_any_debugfs_error() {
        let dir = TestDir::under(std::env::temp_dir(), "rootfs-build");
        fs::write(dir.join("fstab"), b"# none\n").expect("fstab");
        let s = spec(&dir);
        let mut ok = fake(b"debugfs 1.47.0\n", None);
        let count = build(&s, &mut ok).expect("build");
        assert_eq!(count, 15);
        let programs: Vec<String> = ok
            .ran
            .iter()
            .map(|c| c.program.display().to_string())
            .collect();
        let e2 = dir.join("e2fs/usr/sbin");
        assert_eq!(
            programs,
            ["mkfs.ext4", "debugfs", "resize2fs", "e2fsck"]
                .map(|p| e2.join(p).display().to_string())
        );
        let mkfs = &ok.ran[0];
        assert_eq!(
            &mkfs.args[..15],
            [
                "-q",
                "-F",
                "-t",
                "ext4",
                "-b",
                "4096",
                "-O",
                "^has_journal",
                "-L",
                "root",
                "-U",
                UUID,
                "-E",
                &format!("root_owner=0:0,hash_seed={UUID}"),
                "-d"
            ]
            .map(std::ffi::OsString::from)
        );
        assert!(mkfs.env.contains(&(
            "LD_LIBRARY_PATH".into(),
            dir.join("e2fs/usr/lib/x86_64-linux-gnu").into()
        )));
        assert!(
            mkfs.env
                .contains(&("E2FSPROGS_FAKE_TIME".into(), "1788220800".into()))
        );
        assert_eq!(
            ok.ran[1].args,
            [
                "-w".into(),
                "-f".into(),
                dir.join("work/debugfs.cmd").into_os_string(),
                s.out.clone().into_os_string()
            ]
        );
        assert_eq!(
            ok.ran[2].args,
            ["-f".into(), "-M".into(), s.out.clone().into_os_string()]
        );
        assert_eq!(
            ok.ran[3].args,
            ["-fn".into(), s.out.clone().into_os_string()]
        );
        assert_eq!(fs::read_dir(&s.work).expect("work").count(), 0);

        let mut bad = fake(
            b"debugfs 1.47.0\nsif: File not found by ext2_lookup\n\n",
            None,
        );
        let err = build(&s, &mut bad).expect_err("debugfs");
        assert_eq!(
            err.to_string(),
            "debugfs: 1 commands failed: sif: File not found by ext2_lookup"
        );
        for program in ["mkfs.ext4", "resize2fs", "e2fsck"] {
            let err = build(&s, &mut fake(b"", Some(program))).expect_err(program);
            assert_eq!(err.to_string(), format!("{program}: exit status: 1: "));
        }
    }

    /// Catches a build that goes on when its working directory cannot be emptied or made.
    #[test]
    fn build_refuses_a_work_directory_it_cannot_use() {
        let dir = TestDir::under(std::env::temp_dir(), "rootfs-work");
        fs::write(dir.join("fstab"), b"# none\n").expect("fstab");
        let mut s = spec(&dir);
        s.work = dir.join("fstab");
        let err = build(&s, &mut fake(b"", None)).expect_err("file");
        assert!(err.to_string().starts_with("empty "), "{err}");
        s.work = dir.join("fstab/w");
        let err = build(&s, &mut fake(b"", None)).expect_err("under a file");
        assert!(err.to_string().starts_with("make "), "{err}");
    }

    /// Catches a request run read-write.
    #[test]
    fn a_request_is_read_only() {
        let cmd = debugfs_request(Path::new("/e"), "cat /x", Path::new("/i"));
        assert_eq!(
            cmd.args,
            ["-R", "cat /x", "/i"].map(std::ffi::OsString::from)
        );
        assert!(cmd.capture);
    }
}
