//! Tests of the writes into the put mount ([`crate::lease_linux_put`]) over scratch
//! directories, as the current user: the ids of the files are the writer's own.

use std::io::Write;
use std::os::fd::AsFd;
use std::os::unix::fs::MetadataExt;
use std::path::PathBuf;

use js_testkit::dir::TestDir;

use super::*;

/// A scratch directory with a put directory `put` and a directory `outside` beside it that
/// nothing may be written in, holding the file `victim`.
struct Rig {
    dir: TestDir,
    put: PathBuf,
    outside: PathBuf,
}

impl Rig {
    fn new() -> Self {
        let dir = TestDir::under(std::env::temp_dir(), "put");
        let (put, outside) = (dir.join("put"), dir.join("outside"));
        std::fs::create_dir_all(&put).expect("put");
        std::fs::create_dir_all(&outside).expect("outside");
        std::fs::write(outside.join("victim"), "keep").expect("victim");
        Self { dir, put, outside }
    }

    fn write(&self, path: &str, text: &str) -> Result<(), String> {
        let root = open_dir(&self.put)?;
        write_in(root.as_fd(), path, |file| {
            file.write_all(text.as_bytes()).map_err(|e| e.to_string())
        })
    }

    fn read(&self, path: &str) -> String {
        std::fs::read_to_string(self.put.join(path)).expect("a file")
    }

    /// The names below the put directory, with `/` between directories, in order.
    fn tree(&self) -> Vec<String> {
        fn walk(dir: &Path, prefix: &str, out: &mut Vec<String>) {
            let mut names: Vec<_> = std::fs::read_dir(dir)
                .expect("list")
                .map(|e| e.expect("entry").file_name().to_string_lossy().into_owned())
                .collect();
            names.sort();
            for name in names {
                let shown = format!("{prefix}{name}");
                out.push(shown.clone());
                let path = dir.join(&name);
                if path.is_dir() && !path.is_symlink() {
                    walk(&path, &format!("{shown}/"), out);
                }
            }
        }
        let mut out = Vec::new();
        walk(&self.put, "", &mut out);
        out
    }
}

/// Asserts a file is written at its path with the directories made for it, owned by the
/// writer, and no temporary file is left. Catches a file written beside its directory or
/// under the temporary name, and directories made by another owner.
#[test]
fn a_file_is_written_at_its_path_with_the_directories_made_for_it() {
    let r = Rig::new();
    r.write("a/b/pack", "contents").expect("write");
    assert_eq!(r.read("a/b/pack"), "contents");
    assert_eq!(r.tree(), ["a", "a/b", "a/b/pack"]);
    let mine = std::fs::metadata(&r.put).expect("put");
    for path in ["a", "a/b", "a/b/pack"] {
        let made = std::fs::metadata(r.put.join(path)).expect("made");
        assert_eq!((made.uid(), made.gid()), (mine.uid(), mine.gid()), "{path}");
    }
}

/// Asserts a path of one name is a file directly in the put directory. Catches a path that
/// needs a directory.
#[test]
fn a_path_of_one_name_is_a_file_of_the_put_directory() {
    let r = Rig::new();
    r.write("pack", "x").expect("write");
    assert_eq!(r.tree(), ["pack"]);
}

/// Asserts a directory that is there is entered and a file that is there is replaced whole,
/// while its neighbours stay. Catches a file appended to or a directory emptied.
#[test]
fn an_existing_directory_is_entered_and_an_existing_file_is_replaced() {
    let r = Rig::new();
    std::fs::create_dir_all(r.put.join("a")).expect("dir");
    std::fs::write(r.put.join("a/pack"), "old and longer").expect("old");
    std::fs::write(r.put.join("a/other"), "neighbour").expect("other");
    r.write("a/pack", "new").expect("write");
    assert_eq!(r.read("a/pack"), "new");
    assert_eq!(r.read("a/other"), "neighbour");
    assert_eq!(r.tree(), ["a", "a/other", "a/pack"]);
}

/// Asserts a link or a file in the place of a directory of the path is an error that names
/// the directory, nothing is written through the link, and nothing is made. Catches a write
/// that follows a link a job left in its mount and lands outside it, as the helper's owner.
#[test]
fn a_link_or_a_file_in_place_of_a_directory_is_an_error_and_nothing_is_written() {
    let r = Rig::new();
    std::os::unix::fs::symlink(&r.outside, r.put.join("link")).expect("link");
    std::os::unix::fs::symlink("../outside/victim", r.put.join("filelink")).expect("link");
    std::fs::write(r.put.join("file"), "a file").expect("file");
    for name in ["link", "filelink", "file"] {
        let err = r.write(&format!("{name}/x"), "payload").unwrap_err();
        assert!(err.starts_with(&format!("{name}: ")), "{err}");
    }
    assert_eq!(
        std::fs::read_dir(&r.outside).expect("outside").count(),
        1,
        "only the victim"
    );
    assert_eq!(
        std::fs::read_to_string(r.outside.join("victim")).expect("victim"),
        "keep"
    );
    assert_eq!(r.tree(), ["file", "filelink", "link"]);
}

/// Asserts a link in the place of the file is replaced by a regular file and its target is
/// not written. Catches a rename or a write that goes through the link.
#[test]
fn a_link_in_place_of_the_file_is_replaced_and_its_target_is_not_written() {
    let r = Rig::new();
    std::os::unix::fs::symlink("../outside/victim", r.put.join("pack")).expect("link");
    r.write("pack", "payload").expect("write");
    assert_eq!(r.read("pack"), "payload");
    assert!(!r.put.join("pack").is_symlink());
    assert_eq!(
        std::fs::read_to_string(r.outside.join("victim")).expect("victim"),
        "keep"
    );
}

/// What a test leaves at the temporary name of a rig's put directory.
type Leave = fn(&Rig);

/// Asserts what a job left at the temporary name (a link out of the mount, a socket, a
/// second name of a file outside it) is removed and never opened: the write succeeds, the
/// outside file is untouched and no temporary file stays; a directory there, which cannot be
/// removed as a file, fails the write naming it and writes nothing. Catches a temporary file
/// opened through a link or as a special file (a pipe would hang the copy), and a file
/// outside the mount truncated through its second name.
#[test]
fn what_is_left_at_the_temporary_name_is_removed_not_opened() {
    let left: [(&str, Leave); 3] = [
        ("a link", |r| {
            std::os::unix::fs::symlink("../outside/victim", r.put.join(TEMP_NAME)).expect("link");
        }),
        ("a socket", |r| {
            let bound = std::os::unix::net::UnixListener::bind(r.put.join(TEMP_NAME));
            drop(bound.expect("socket"));
        }),
        ("a second name", |r| {
            std::fs::hard_link(r.outside.join("victim"), r.put.join(TEMP_NAME)).expect("link");
        }),
    ];
    for (what, leave) in left {
        let r = Rig::new();
        leave(&r);
        r.write("pack", "payload").expect(what);
        assert_eq!(r.read("pack"), "payload", "{what}");
        assert_eq!(r.tree(), ["pack"], "{what}");
        assert_eq!(
            std::fs::read_to_string(r.outside.join("victim")).expect("victim"),
            "keep",
            "{what}"
        );
    }
    let r = Rig::new();
    std::fs::create_dir(r.put.join(TEMP_NAME)).expect("dir");
    let err = r.write("pack", "payload").unwrap_err();
    assert!(err.starts_with(&format!("clear {TEMP_NAME}: ")), "{err}");
    assert!(!r.put.join("pack").exists());
}

/// Asserts a `fill` that fails, after writing part of the file or before, leaves no
/// temporary file and no file at the name, keeps the files written before it and the old
/// file of the name, and returns its error. Catches a reader of the put mount that could see
/// part of a file, and a failed copy that leaves its debris.
#[test]
fn a_failed_fill_removes_the_temporary_file_and_keeps_what_was_renamed() {
    let r = Rig::new();
    r.write("done", "whole").expect("first");
    std::fs::write(r.put.join("old"), "previous").expect("old");
    let root = open_dir(&r.put).expect("root");
    for path in ["half", "old"] {
        let err = write_in(root.as_fd(), path, |file| {
            file.write_all(b"partial").map_err(|e| e.to_string())?;
            Err("the disk failed".to_owned())
        })
        .unwrap_err();
        assert_eq!(err, "the disk failed");
    }
    assert_eq!(r.tree(), ["done", "old"]);
    assert_eq!(r.read("done"), "whole");
    assert_eq!(r.read("old"), "previous");
}

/// Asserts a rename that is refused (the name is a directory with files in it) is an error
/// naming both names, the temporary file is removed and the directory is untouched. Catches
/// a temporary file left when the last step fails.
#[test]
fn a_refused_rename_removes_the_temporary_file() {
    let r = Rig::new();
    std::fs::create_dir_all(r.put.join("pack")).expect("dir");
    std::fs::write(r.put.join("pack/inner"), "x").expect("inner");
    let err = r.write("pack", "payload").unwrap_err();
    assert!(
        err.starts_with(&format!("rename {TEMP_NAME} to pack: ")),
        "{err}"
    );
    assert_eq!(r.tree(), ["pack", "pack/inner"]);
}

/// Asserts a path that is not plain is refused before anything is made: empty, absolute,
/// an empty name, `.` and `..`. Catches a path that climbs out of the put directory.
#[test]
fn a_path_that_is_not_plain_writes_nothing() {
    let r = Rig::new();
    for path in [
        "",
        "/abs",
        "a//b",
        "a/./b",
        "../outside/x",
        "a/../../x",
        "a/..",
    ] {
        let err = r.write(path, "payload").unwrap_err();
        assert!(
            err.contains("is not a plain relative path"),
            "{path}: {err}"
        );
    }
    assert_eq!(r.tree(), Vec::<String>::new());
    assert_eq!(std::fs::read_dir(&r.outside).expect("outside").count(), 1);
}

/// Asserts a put directory that is gone after it was opened is an error of the step that
/// needed it, for a directory to make and for the temporary file. Catches a write into a
/// directory that no longer exists reported as done.
#[test]
fn a_put_directory_that_is_gone_is_an_error() {
    let r = Rig::new();
    let root = open_dir(&r.put).expect("root");
    std::fs::remove_dir_all(&r.put).expect("remove");
    let err = write_in(root.as_fd(), "a/b", |_| Ok(())).unwrap_err();
    assert!(err.starts_with("a: "), "{err}");
    let err = write_in(root.as_fd(), "b", |_| Ok(())).unwrap_err();
    assert!(err.starts_with(&format!("create {TEMP_NAME}: ")), "{err}");
}

/// Asserts a put directory that is missing, or is a file, cannot be opened and the error
/// names it. Catches a copy into a directory that is not there.
#[test]
fn a_put_directory_that_is_not_a_directory_cannot_be_opened() {
    let r = Rig::new();
    let missing = r.dir.join("missing");
    let err = open_dir(&missing).unwrap_err();
    assert!(
        err.starts_with(&format!("open {}: ", missing.display())),
        "{err}"
    );
    std::fs::write(r.dir.join("file"), "x").expect("file");
    assert!(open_dir(&r.dir.join("file")).is_err());
}

/// Asserts a put directory that is itself a link (to a directory beside it) cannot be
/// opened, the error names it, and nothing is written where the link points. Catches a copy
/// that follows a link at the put directory out of the mount.
#[test]
fn a_put_directory_that_is_a_link_is_refused() {
    let r = Rig::new();
    let link = r.dir.join("put-link");
    std::os::unix::fs::symlink(&r.outside, &link).expect("link");
    let err = open_dir(&link).unwrap_err();
    assert!(
        err.starts_with(&format!("open {}: ", link.display())),
        "{err}"
    );
    assert_eq!(std::fs::read_dir(&r.outside).expect("outside").count(), 1);
}
