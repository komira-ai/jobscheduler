//! The host directories of a VM start's mounts as the system opens them ([`SystemDirs`]): the
//! root by its path, the host path and the `sub_path` beneath it with `openat2`, so a link that
//! leads out of the root is refused. Each test works in directories of its own under a scratch
//! directory.

use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};

use js_agent::vm::{DirFault, HostDirs, SystemDirs};

use crate::support::Scratch;

/// A scratch directory with the root `root` holding `a/b/c`, the file `root/file` and a
/// directory `outside` beside the root; the scratch directory.
fn tree(name: &str) -> Scratch {
    let dir = Scratch::new(name);
    fs::create_dir_all(dir.path("root").join("a/b/c")).unwrap();
    fs::create_dir_all(dir.path("outside")).unwrap();
    dir.write("root/file", "x", 0o644);
    dir.write("root/a/leaf", "x", 0o644);
    dir
}

/// The canonical path of `path`: what the system names a directory it opened.
fn canonical(path: PathBuf) -> PathBuf {
    fs::canonicalize(path).unwrap()
}

/// Opens `rest` and `sub_path` beneath the scratch directory's `root`.
fn open(dir: &Scratch, rest: &str, sub_path: Option<&str>) -> Result<PathBuf, DirFault> {
    SystemDirs.open(&dir.path("root"), Path::new(rest), sub_path.map(Path::new))
}

/// Asserts that a path beneath the root opens to its canonical path, an empty path opens the
/// root itself, and a `sub_path` is opened beneath the path. Catches a directory named by its
/// own spelling and not the kernel's, and a `sub_path` dropped.
#[test]
fn a_path_and_its_sub_path_beneath_the_root_open_to_their_canonical_path() {
    let dir = tree("vm-dirs-beneath");
    let root = canonical(dir.path("root"));
    assert_eq!(open(&dir, "a/b", None), Ok(root.join("a/b")));
    assert_eq!(open(&dir, "", None), Ok(root.clone()));
    assert_eq!(open(&dir, "a", Some("b/c")), Ok(root.join("a/b/c")));
    assert_eq!(open(&dir, "", Some("a")), Ok(root.join("a")));
}

/// Asserts that a link inside the root that stays inside it is followed and the directory it
/// leads to is named by its canonical path, for the path and for the `sub_path`. Catches a link
/// refused that the root's own tree makes, and a canonical path that is the link's.
#[test]
fn a_link_that_stays_inside_the_root_is_followed() {
    let dir = tree("vm-dirs-inside");
    symlink("a/b", dir.path("root/inner")).unwrap();
    symlink("b", dir.path("root/a/down")).unwrap();
    symlink("../a/b", dir.path("root/a/up")).unwrap();
    let root = canonical(dir.path("root"));
    assert_eq!(open(&dir, "inner", None), Ok(root.join("a/b")));
    assert_eq!(open(&dir, "a/up", None), Ok(root.join("a/b")));
    assert_eq!(open(&dir, "a", Some("down/c")), Ok(root.join("a/b/c")));
}

/// Asserts that a link that leads out of the root (an absolute one, a relative one that climbs
/// above it) and a `..` above it are refused as escaping, in the path and in the `sub_path`.
/// Catches a tree that lets a job's mount reach what lies outside the agent's mount roots.
#[test]
fn a_link_or_a_dot_dot_that_leads_out_of_the_root_escapes() {
    let dir = tree("vm-dirs-escape");
    symlink(dir.path("outside"), dir.path("root/absolute")).unwrap();
    symlink("../outside", dir.path("root/relative")).unwrap();
    for (rest, sub_path) in [
        ("absolute", None),
        ("relative", None),
        ("../outside", None),
        ("a", Some("../../../outside")),
        ("", Some("relative")),
    ] {
        let got = open(&dir, rest, sub_path);
        assert!(
            matches!(got, Err(DirFault::Escapes(_))),
            "{rest} {sub_path:?}: {got:?}"
        );
    }
    let Err(DirFault::Escapes(why)) = open(&dir, "relative", None) else {
        panic!("a link out of the root was not refused");
    };
    assert_eq!(
        why,
        "relative leads out of the directory it is opened beneath"
    );
}

/// Asserts that a path or a `sub_path` that is missing, or is not a directory, and a root that
/// is missing or is not a directory, are unavailable, each naming what was opened. Catches a
/// file mounted as a directory and a missing tree let through to a disk of nothing.
#[test]
fn a_missing_path_and_a_file_are_unavailable() {
    let dir = tree("vm-dirs-unavailable");
    let root = dir.path("root");
    for (rest, sub_path, named) in [
        ("missing", None, "missing"),
        ("file", None, "file"),
        ("a", Some("missing"), "missing"),
        ("a", Some("leaf"), "leaf"),
    ] {
        let got = open(&dir, rest, sub_path);
        let Err(DirFault::Unavailable(why)) = got else {
            panic!("{rest} {sub_path:?}: {got:?}");
        };
        assert!(why.starts_with(&format!("{named}: ")), "{why}");
    }
    for bad in [dir.path("no-root"), root.join("file")] {
        let got = SystemDirs.open(&bad, Path::new("a"), None);
        let Err(DirFault::Unavailable(why)) = got else {
            panic!("{}: {got:?}", bad.display());
        };
        assert!(why.starts_with(&format!("{}: ", bad.display())), "{why}");
    }
}
