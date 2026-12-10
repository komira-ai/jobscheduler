//! Tests of the private copy a mount's image is made from ([`crate::lease_linux_snapshot`]),
//! over scratch directories, as the current user: the copied owners are the test's own.

use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::PathBuf;

use js_testkit::dir::TestDir;

use super::*;

/// A scratch directory with a source `src`, a directory `outside` beside it holding the
/// file `secret`, and the holder `holder` of the copy (not made).
struct Rig {
    dir: TestDir,
    src: PathBuf,
    outside: PathBuf,
    holder: PathBuf,
}

impl Rig {
    fn new() -> Self {
        let dir = TestDir::under(std::env::temp_dir(), "snapshot");
        let (src, outside) = (dir.join("src"), dir.join("outside"));
        std::fs::create_dir_all(&src).expect("src");
        std::fs::create_dir_all(&outside).expect("outside");
        std::fs::write(outside.join("secret"), "not the job's").expect("secret");
        let holder = dir.join("holder");
        Self {
            dir,
            src,
            outside,
            holder,
        }
    }
}

/// Each entry below `root`, in order, as `path kind mode mtime what`: `what` is a file's
/// content or a link's target. A directory's entries follow it.
fn describe(root: &Path) -> Vec<String> {
    fn walk(dir: &Path, prefix: &str, out: &mut Vec<String>) {
        let mut names: Vec<_> = std::fs::read_dir(dir)
            .expect("list")
            .map(|e| e.expect("entry").file_name())
            .collect();
        names.sort();
        for name in names {
            let path = dir.join(&name);
            let shown = format!("{prefix}{}", name.to_string_lossy());
            let meta = std::fs::symlink_metadata(&path).expect("metadata");
            let (kind, what) = if meta.file_type().is_symlink() {
                let target = std::fs::read_link(&path).expect("target");
                ("link", target.display().to_string())
            } else if meta.is_dir() {
                ("dir", String::new())
            } else {
                ("file", std::fs::read_to_string(&path).expect("content"))
            };
            let mode = meta.mode() & 0o7777;
            let line = format!("{shown} {kind} {mode:o} {} {what}", meta.mtime());
            out.push(line);
            if kind == "dir" {
                walk(&path, &format!("{shown}/"), out);
            }
        }
    }
    let mut out = Vec::new();
    walk(root, "", &mut out);
    out
}

/// Sets the modification time of `path` (not through a link) to `secs`.
fn set_mtime(path: &Path, secs: i64) {
    let stamp = Timespec {
        tv_sec: secs,
        tv_nsec: 0,
    };
    let times = Timestamps {
        last_access: stamp,
        last_modification: stamp,
    };
    utimensat(CWD, path, &times, AtFlags::SYMLINK_NOFOLLOW).expect("times");
}

fn chmod(path: &Path, mode: u32) {
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).expect("chmod");
}

/// Asserts the copy holds every entry of the source with its content, mode and modification
/// time: files, an empty directory, nested directories, a link to a name inside, a link out
/// of the tree as a link with its text, and two names of one file as two names of one copy;
/// the copy is `tree` below a holder only its owner can enter, owned as the source is.
/// Catches an image that differs from the tree the job was given, and a copy others could
/// write in before the image is made from it.
#[test]
fn the_copy_holds_the_tree_as_it_is() {
    let r = Rig::new();
    std::fs::create_dir_all(r.src.join("d/e")).expect("dirs");
    std::fs::create_dir_all(r.src.join("empty")).expect("empty");
    std::fs::write(r.src.join("a"), "alpha").expect("a");
    std::fs::write(r.src.join("d/e/b"), "beta").expect("b");
    std::fs::write(r.src.join("d/zero"), "").expect("zero");
    std::os::unix::fs::symlink("e/b", r.src.join("d/in")).expect("link in");
    std::os::unix::fs::symlink(r.outside.join("secret"), r.src.join("out")).expect("link out");
    std::fs::hard_link(r.src.join("a"), r.src.join("d/a2")).expect("hard link");
    chmod(&r.src.join("a"), 0o640);
    chmod(&r.src.join("d/e"), 0o750);
    chmod(&r.src.join("d/zero"), 0o4755);
    for (i, name) in ["a", "d/e/b", "d/e", "d/zero", "d/in", "d", "empty", "out"]
        .into_iter()
        .enumerate()
    {
        set_mtime(
            &r.src.join(name),
            1_000_000 + i64::try_from(i).expect("small"),
        );
    }
    set_mtime(&r.src, 999);

    let tree = snapshot(&r.src, &r.holder).expect("snapshot");
    assert_eq!(tree, r.holder.join("tree"));
    assert_eq!(describe(&tree), describe(&r.src));
    let meta = |p: PathBuf| std::fs::symlink_metadata(p).expect("metadata");
    assert_eq!(meta(tree.join("a")).ino(), meta(tree.join("d/a2")).ino());
    assert_ne!(meta(tree.join("a")).ino(), meta(r.src.join("a")).ino());
    assert_eq!(meta(tree.clone()).mtime(), 999);
    assert_eq!(meta(r.holder.clone()).mode() & 0o7777, 0o700);
    let (src, copy) = (meta(r.src.join("out")), meta(tree.join("out")));
    assert_eq!((copy.uid(), copy.gid()), (src.uid(), src.gid()));
    assert_eq!(copy.mtime(), src.mtime());
}

/// Asserts a link made in the source after the lookup, in the place of a directory and in
/// the place of a file, is copied as a link with its text, and nothing of where it points is
/// read: the secret beside the tree is not in the copy. Catches a copy, run as root, that
/// follows a link a job made in its own mount and puts a file it could not read in the
/// image its VM reads.
#[test]
fn a_link_made_in_the_source_is_copied_as_a_link_and_not_followed() {
    let r = Rig::new();
    std::os::unix::fs::symlink(&r.outside, r.src.join("dir")).expect("dir link");
    std::os::unix::fs::symlink(r.outside.join("secret"), r.src.join("file")).expect("link");
    let tree = snapshot(&r.src, &r.holder).expect("snapshot");
    let shown = r.outside.display();
    assert_eq!(
        describe(&tree)
            .iter()
            .map(|line| line.split(' ').next_back().expect("target").to_owned())
            .collect::<Vec<_>>(),
        [format!("{shown}"), format!("{shown}/secret")]
    );
    for name in ["dir", "file"] {
        let kind = std::fs::symlink_metadata(tree.join(name)).expect("copy");
        assert!(kind.file_type().is_symlink(), "{name}");
    }
}

/// Asserts a source that is a link, and a source with a link above it, are refused before
/// anything is made, and the error names the source. Catches an image made of the tree a
/// link points at, put in the place of the mount's directory (or of a directory above it)
/// after the agent looked it up.
#[test]
fn a_source_that_is_a_link_or_lies_below_one_is_refused() {
    let r = Rig::new();
    let at_source = r.dir.join("linked");
    std::os::unix::fs::symlink(&r.outside, &at_source).expect("link");
    let above = r.dir.join("above");
    std::os::unix::fs::symlink(&r.dir, &above).expect("link");
    for source in [at_source, above.join("outside")] {
        let err = snapshot(&source, &r.holder).unwrap_err();
        assert!(err.starts_with(&format!("{}: ", source.display())), "{err}");
        assert!(!r.holder.exists());
    }
}

/// Asserts a source that is relative, has a `..`, or is empty is refused by name, and a
/// missing source names the source. Catches a walk that starts somewhere other than the
/// root, or that climbs out of the path it was given.
#[test]
fn a_source_that_is_not_a_plain_absolute_path_is_refused() {
    let r = Rig::new();
    let parent = r.src.join("..").join("src");
    for source in [Path::new("src"), parent.as_path(), Path::new("")] {
        assert_eq!(
            snapshot(source, &r.holder),
            Err(format!("{}: not a plain absolute path", source.display()))
        );
    }
    let missing = r.dir.join("missing");
    let err = snapshot(&missing, &r.holder).unwrap_err();
    assert_eq!(
        err,
        format!(
            "{}: {}",
            missing.display(),
            io::Error::from_raw_os_error(libc::ENOENT)
        )
    );
    assert!(!r.holder.exists());
}

/// Asserts an entry that is neither a file, a directory nor a link (a pipe; a socket, which
/// cannot be opened) fails the copy with an error naming its path below the source. Catches
/// a copy that waits on a pipe a job left, and an image missing an entry with no word of it.
#[test]
fn an_entry_that_is_not_a_file_a_directory_or_a_link_is_refused() {
    let r = Rig::new();
    let pipe = r.src.join("d/pipe");
    std::fs::create_dir_all(r.src.join("d")).expect("d");
    let fifo = Mode::from_raw_mode(0o600);
    rustix::fs::mknodat(CWD, &pipe, rustix::fs::FileType::Fifo, fifo, 0).expect("pipe");
    assert_eq!(
        snapshot(&r.src, &r.holder),
        Err(format!(
            "{}: neither a file, a directory nor a link",
            pipe.display()
        ))
    );
    std::fs::remove_file(&pipe).expect("remove the pipe");
    std::fs::remove_dir_all(&r.holder).expect("remove the copy");

    let socket = r.src.join("s");
    drop(std::os::unix::net::UnixListener::bind(&socket).expect("socket"));
    assert_eq!(
        snapshot(&r.src, &r.holder),
        Err(format!(
            "{}: {}",
            socket.display(),
            io::Error::from_raw_os_error(libc::ENXIO)
        ))
    );
}

/// Asserts a holder that cannot be made (it is there already, or its parent is not) is an
/// error naming it, and the source is not copied. Catches a copy into a directory another
/// left in its place.
#[test]
fn a_holder_that_cannot_be_made_is_an_error() {
    let r = Rig::new();
    std::fs::create_dir_all(&r.holder).expect("holder");
    let err = snapshot(&r.src, &r.holder).unwrap_err();
    assert!(
        err.starts_with(&format!("make {}: ", r.holder.display())),
        "{err}"
    );
    assert!(!r.holder.join("tree").exists());
    let orphan = r.dir.join("no/holder");
    let err = snapshot(&r.src, &orphan).unwrap_err();
    assert!(
        err.starts_with(&format!("make {}: ", orphan.display())),
        "{err}"
    );
}

/// Asserts the holder of mount `index` is `inputs-<index>.copy`, beside the image
/// `inputs-<index>.ext4`. Catches two mounts whose copies share a directory.
#[test]
fn each_mount_has_a_holder_of_its_own() {
    assert_eq!(holder_name(0), "inputs-0.copy");
    assert_eq!(holder_name(17), "inputs-17.copy");
}
