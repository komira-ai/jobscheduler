//! Tests of the private copy a mount's image is made from ([`crate::lease_linux_snapshot`]),
//! over scratch directories, as the current user: the copied owners are the test's own.

use std::fs::OpenOptions;
use std::io::Write;
use std::os::unix::fs::{FileExt, MetadataExt, PermissionsExt};
use std::path::PathBuf;

use js_testkit::dir::TestDir;

use super::*;
use crate::lease_linux_fake::PLENTY;

/// A budget no test's tree comes near.
fn plenty() -> Budget {
    Budget::new(None, PLENTY)
}

/// A budget of `bytes` booked on a store with plenty free.
fn booked(bytes: u64) -> Budget {
    Budget::new(Some(bytes), PLENTY)
}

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

    let tree = snapshot(&r.src, &r.holder, &mut plenty()).expect("snapshot");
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
    let tree = snapshot(&r.src, &r.holder, &mut plenty()).expect("snapshot");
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
        let err = snapshot(&source, &r.holder, &mut plenty()).unwrap_err();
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
            snapshot(source, &r.holder, &mut plenty()),
            Err(format!("{}: not a plain absolute path", source.display()))
        );
    }
    let missing = r.dir.join("missing");
    let err = snapshot(&missing, &r.holder, &mut plenty()).unwrap_err();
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
        snapshot(&r.src, &r.holder, &mut plenty()),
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
        snapshot(&r.src, &r.holder, &mut plenty()),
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
    let err = snapshot(&r.src, &r.holder, &mut plenty()).unwrap_err();
    assert!(
        err.starts_with(&format!("make {}: ", r.holder.display())),
        "{err}"
    );
    assert!(!r.holder.join("tree").exists());
    let orphan = r.dir.join("no/holder");
    let err = snapshot(&r.src, &orphan, &mut plenty()).unwrap_err();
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

/// Asserts a sparse file (64 MiB long, one block of it written) is copied with its length,
/// its data at the same offset and its hole kept: the copy takes a few blocks, and the budget
/// is charged its inode and the one block, so a budget of one MiB holds it. Catches a copy
/// that writes a sparse file's holes out as zeros, which fills the host with a tree whose
/// files are larger than its disk, and a charge of a file's length rather than its data. The
/// scratch directory's file system reports holes by 4 KiB block, as ext4, xfs, btrfs and
/// tmpfs do.
#[test]
fn a_sparse_file_is_copied_sparse_and_charged_its_written_blocks() {
    let r = Rig::new();
    let sparse = std::fs::File::create(r.src.join("sparse")).expect("sparse");
    sparse.set_len(64 << 20).expect("length");
    sparse.write_all_at(b"middle", 32 << 20).expect("data");
    let mut budget = booked(1 << 20);
    let tree = snapshot(&r.src, &r.holder, &mut budget).expect("snapshot");
    let copy = std::fs::File::open(tree.join("sparse")).expect("copy");
    let meta = copy.metadata().expect("metadata");
    assert_eq!(meta.len(), 64 << 20);
    assert!(meta.blocks() * 512 <= 64 << 10, "{} blocks", meta.blocks());
    let mut read = [1u8; 6];
    copy.read_exact_at(&mut read, 32 << 20).expect("data");
    assert_eq!(&read, b"middle");
    copy.read_exact_at(&mut read, 0).expect("hole");
    assert_eq!(read, [0; 6]);
    assert_eq!(budget.bytes.taken, INODE_BYTES + BLOCK_BYTES);
    assert_eq!(budget.inodes.taken, 1);
}

/// Asserts a file that grows after it was opened is copied up to the size it had then: data
/// appended at its end is not copied, nor data written past a hole at its end, which leaves
/// the copy's end a hole of its own. Catches a copy that reads a file the job keeps growing
/// until the job stops, which no start can wait for.
#[test]
fn a_file_that_grows_during_the_copy_is_cut_at_its_size_when_opened() {
    let r = Rig::new();
    let path = r.src.join("log");
    std::fs::write(&path, "first").expect("log");
    let from = std::fs::File::open(&path).expect("open");
    let size = from.metadata().expect("size").len();
    let mut grower = OpenOptions::new().append(true).open(&path).expect("append");
    grower.write_all(b" and more").expect("grow");
    let copied = r.dir.join("log.copy");
    let to = std::fs::File::create(&copied).expect("copy");
    let mut budget = plenty();
    copy_data(&from, &to, size, &mut budget).expect("copy data");
    assert_eq!(std::fs::read(&copied).expect("read"), b"first");

    let path = r.src.join("holed");
    let holed = std::fs::File::create(&path).expect("holed");
    holed.write_all_at(b"x", 0).expect("data");
    holed.set_len(1 << 20).expect("hole to its end");
    let from = std::fs::File::open(&path).expect("open");
    let size = from.metadata().expect("size").len();
    holed
        .write_all_at(b"late", 1 << 20)
        .expect("grow past the hole");
    let copied = r.dir.join("holed.copy");
    let to = std::fs::File::create(&copied).expect("copy");
    let mut budget = plenty();
    copy_data(&from, &to, size, &mut budget).expect("copy data");
    let bytes = std::fs::read(&copied).expect("read");
    assert_eq!(bytes.len(), 1 << 20);
    assert_eq!(bytes[0], b'x');
    assert!(bytes[1..].iter().all(|b| *b == 0));
    assert_eq!(budget.bytes.taken, BLOCK_BYTES);
}

/// Asserts a file that shrinks after it was opened is copied as far as it goes, and its copy
/// keeps the size it was opened with, the rest a hole. Catches a copy that fails a start, or
/// waits, because a job cut a file of its mount while the copy read it.
#[test]
fn a_file_that_shrinks_during_the_copy_keeps_its_size_when_opened() {
    let r = Rig::new();
    let path = r.src.join("short");
    std::fs::write(&path, "abcdef").expect("short");
    let from = std::fs::File::open(&path).expect("open");
    let size = from.metadata().expect("size").len();
    OpenOptions::new()
        .write(true)
        .open(&path)
        .and_then(|f| f.set_len(3))
        .expect("shrink");
    let copied = r.dir.join("short.copy");
    let to = std::fs::File::create(&copied).expect("copy");
    copy_data(&from, &to, size, &mut plenty()).expect("copy data");
    assert_eq!(std::fs::read(&copied).expect("read"), b"abc\0\0\0");
}

/// Asserts the budget's bytes are the disk the job books when that is at most half of what
/// the store has free (half of it exactly included), and that half otherwise and when the
/// job books none; and its inodes half the store's free inodes. Catches copies charged
/// against more than the store can hold with their images beside them, and a job that books
/// no disk refused every mount.
#[test]
fn the_budget_is_the_booked_disk_and_never_more_than_half_the_free_store() {
    let free = FreeSpace {
        bytes: 1000,
        inodes: 11,
    };
    assert_eq!(
        Budget::new(Some(400), free),
        Budget {
            bytes: Limit::new(BOOKED, 400, "bytes"),
            inodes: Limit::new(HALF_FREE_INODES, 5, "inodes"),
        }
    );
    assert_eq!(
        Budget::new(Some(500), free).bytes,
        Limit::new(BOOKED, 500, "bytes")
    );
    assert_eq!(
        Budget::new(Some(501), free).bytes,
        Limit::new(HALF_FREE, 500, "bytes")
    );
    assert_eq!(
        Budget::new(None, free).bytes,
        Limit::new(HALF_FREE, 500, "bytes")
    );
}

/// Asserts what each entry is charged: a directory its inode's room and a block, a file its
/// inode's room and its data in whole blocks, an empty file and a short link their inode's
/// room only, a long link (60 bytes or more) a block more, and a second name of a file
/// nothing; and one inode for each but the second name. Catches a tree of many small entries
/// that is charged nothing, and a file of two names charged twice.
#[test]
fn each_entry_is_charged_its_inode_and_its_blocks() {
    let r = Rig::new();
    std::fs::create_dir_all(r.src.join("d")).expect("d");
    std::fs::write(r.src.join("d/f"), "x").expect("f");
    std::fs::hard_link(r.src.join("d/f"), r.src.join("d/g")).expect("g");
    std::fs::write(r.src.join("e"), "").expect("e");
    std::os::unix::fs::symlink("d", r.src.join("s")).expect("s");
    std::os::unix::fs::symlink("x".repeat(60), r.src.join("l")).expect("l");
    let mut budget = plenty();
    snapshot(&r.src, &r.holder, &mut budget).expect("snapshot");
    assert_eq!(budget.bytes.taken, 5 * INODE_BYTES + 3 * BLOCK_BYTES);
    assert_eq!(budget.inodes.taken, 5);
}

/// Asserts a copy that would pass the budget stops before it makes the entry that passes it
/// (a directory, a link, a file's data, an inode), with an error naming the entry, the limit,
/// its bytes or inodes and what the copies needed, and the budget keeps what it took before.
/// Catches a copy that runs past its budget and fills the host's disk.
#[test]
fn a_copy_that_would_pass_its_budget_stops_before_the_entry() {
    let r = Rig::new();
    std::fs::create_dir_all(r.src.join("d")).expect("d");
    let mut budget = booked(4351);
    let err = snapshot(&r.src, &r.holder, &mut budget).unwrap_err();
    let want = "the job's mounts would take 4352 bytes of the VM store here, more than the job's booked disk (4351 bytes)";
    assert_eq!(err, format!("{}: {want}", r.src.join("d").display()));
    assert!(!r.holder.join("tree/d").exists());
    assert_eq!(budget.bytes.taken, 0);
    std::fs::remove_dir_all(&r.holder).expect("remove the copy");
    std::fs::remove_dir(r.src.join("d")).expect("remove d");

    std::os::unix::fs::symlink("x".repeat(60), r.src.join("l")).expect("l");
    let err = snapshot(&r.src, &r.holder, &mut booked(4351)).unwrap_err();
    assert_eq!(err, format!("{}: {want}", r.src.join("l").display()));
    assert!(std::fs::symlink_metadata(r.holder.join("tree/l")).is_err());
    std::fs::remove_dir_all(&r.holder).expect("remove the copy");
    std::fs::remove_file(r.src.join("l")).expect("remove l");

    std::fs::write(r.src.join("f"), "x").expect("f");
    let err = snapshot(&r.src, &r.holder, &mut booked(4351)).unwrap_err();
    assert_eq!(err, format!("{}: {want}", r.src.join("f").display()));
    assert_eq!(std::fs::read(r.holder.join("tree/f")).expect("made"), b"");
    std::fs::remove_dir_all(&r.holder).expect("remove the copy");

    std::fs::write(r.src.join("g"), "").expect("g");
    let two = FreeSpace {
        bytes: PLENTY.bytes,
        inodes: 3,
    };
    let err = snapshot(&r.src, &r.holder, &mut Budget::new(None, two)).unwrap_err();
    assert_eq!(
        err,
        format!(
            "{}: the job's mounts would take 2 inodes of the VM store here, more than half the free inodes of the VM store (1 inodes)",
            r.src.join("g").display()
        )
    );
    assert!(!r.holder.join("tree/g").exists());
}

/// Asserts an image is charged, for each block group of 128 MiB its length spans (a part of
/// one counting whole), two bitmaps and a group descriptor (8256 bytes), and refused when that
/// passes the budget, which keeps what it took before. Catches the tables of the image of a
/// long sparse file left out of the budget.
#[test]
fn an_image_is_charged_its_own_tables_for_each_group() {
    let mut budget = booked(3 * 8256);
    budget.image(1).expect("one group");
    assert_eq!(budget.bytes.taken, 8256);
    budget.image(GROUP_BYTES + 1).expect("two groups");
    assert_eq!(budget.bytes.taken, 3 * 8256);
    assert_eq!(
        budget.image(1).unwrap_err().to_string(),
        "the job's mounts would take 33024 bytes of the VM store here, more than the job's booked disk (24768 bytes)"
    );
    assert_eq!(budget.bytes.taken, 3 * 8256);
}
