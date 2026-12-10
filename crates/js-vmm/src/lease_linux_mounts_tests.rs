//! Tests of the mount table and of the sizes of the images of the mounts
//! ([`crate::lease_linux_mounts`]), over scratch directories, and over the real
//! `mkfs.ext4` where the host has it.

use std::fs::File;
use std::path::PathBuf;

use js_guest::mounts::outputs_dir;
use js_testkit::dir::TestDir;
use js_vm_lease::mount::disk_path;

use super::*;
use crate::ext4;
use crate::lease_linux_disks::{image_name, make_sparse};
use crate::lease_linux_host::{MKFS_EXT4, RealVmHost, VmHost};

fn scratch(name: &str) -> TestDir {
    TestDir::under(std::env::temp_dir(), name)
}

/// A file of `len` bytes: sparse, so only its size is spent.
fn sized(path: &Path, len: u64) {
    File::create(path)
        .and_then(|file| file.set_len(len))
        .expect("a file");
}

/// Asserts the walk counts each entry once and each block of a file rounded up, a long link
/// as a block, a short one and a socket as none, and the directories of the tree, and that
/// it does not follow a link to a directory (100 files lie beyond it) or read a file.
/// Catches an image too small for what it was made from, and a walk that leaves the tree.
#[test]
fn a_tree_is_measured_without_following_links() {
    let dir = scratch("mounts-measure");
    let root = dir.join("root");
    let outside = dir.join("outside");
    std::fs::create_dir_all(root.join("sub")).expect("tree");
    std::fs::create_dir_all(&outside).expect("outside");
    for i in 0..100 {
        sized(&outside.join(format!("o{i}")), 1 << 20);
    }
    sized(&root.join("a"), 1);
    sized(&root.join("b"), 4096);
    sized(&root.join("c"), 4097);
    sized(&root.join("e"), 0);
    sized(&root.join("sub").join("f"), 5000);
    std::os::unix::fs::symlink("../outside", root.join("out")).expect("short link");
    std::os::unix::fs::symlink("x".repeat(100), root.join("long")).expect("long link");
    drop(std::os::unix::net::UnixListener::bind(root.join("s")).expect("socket"));
    // Files 1 + 1 + 2 + 0 + 2, the long link 1, the socket none, and one block for each of
    // the two directories (the root's names take 120 bytes, `sub`'s 36).
    let want = TreeSize {
        blocks: 9,
        entries: 9,
    };
    assert_eq!(measure(&root).expect("measure"), want);
}

/// Asserts an empty directory is one block of directory and no entry, and the image made for
/// it is the 512 spare blocks, two blocks of inode tables for 32 inodes and that block.
/// Catches an image of no size for an empty mount.
#[test]
fn an_empty_directory_gets_the_spare_room_alone() {
    let dir = scratch("mounts-empty");
    let size = measure(dir.path()).expect("measure");
    assert_eq!(
        size,
        TreeSize {
            blocks: 1,
            entries: 0
        }
    );
    assert_eq!(inode_count(&size), 32);
    assert_eq!(image_bytes(&size), (1 + 2 + 512) * 4096);
}

/// Asserts a directory of 2000 files of a byte each is 2000 blocks of data and 16 of
/// directory, 2032 inodes, and an image of the data, 127 blocks of inode tables, a sixteenth
/// of the data and the spare blocks. Catches an image whose inodes run out before its blocks
/// (the tool's own count of inodes comes from the image's size).
#[test]
fn many_small_files_get_an_inode_for_each_and_room_for_their_blocks() {
    let dir = scratch("mounts-many");
    for i in 0..2000 {
        std::fs::write(dir.join(format!("f{i:04}")), "x").expect("file");
    }
    let size = measure(dir.path()).expect("measure");
    assert_eq!(
        size,
        TreeSize {
            blocks: 2016,
            entries: 2000
        }
    );
    assert_eq!(inode_count(&size), 2032);
    assert_eq!(image_bytes(&size), (2016 + 127 + 126 + 512) * 4096);
}

/// Asserts a tree that cannot be listed is an error naming its path, whether the root is
/// missing or is a file. Catches a failed walk that sizes the image from part of the tree.
#[test]
fn a_tree_that_cannot_be_listed_is_an_error_naming_the_path() {
    let dir = scratch("mounts-unlistable");
    let missing = dir.join("missing");
    let err = measure(&missing).unwrap_err();
    assert_eq!(err.kind(), io::ErrorKind::NotFound);
    assert!(
        err.to_string()
            .starts_with(&format!("{}: ", missing.display())),
        "{err}"
    );
    sized(&dir.join("file"), 1);
    assert!(measure(&dir.join("file")).is_err());
}

/// Asserts the mounts become the guest's table in their order with their modes and
/// `no_exec`, and that the table passes the guest's own check. Catches a mode swapped
/// between the driver's words and the guest's.
#[test]
fn the_mounts_become_the_guests_table() {
    let mounts = [
        VmMount {
            index: 3,
            target: "/work/src".to_owned(),
            no_exec: true,
            mode: VmMountMode::ReadOnly {
                source: PathBuf::from("/srv/a"),
            },
        },
        VmMount {
            index: 0,
            target: "/work/.kbf-out".to_owned(),
            no_exec: false,
            mode: VmMountMode::ReadWrite,
        },
    ];
    let table = table_of(&mounts);
    assert_eq!(
        table,
        MountTable {
            mounts: vec![
                GuestMount {
                    index: 3,
                    target: "/work/src".to_owned(),
                    mode: GuestMountMode::ReadOnly,
                    no_exec: true,
                },
                GuestMount {
                    index: 0,
                    target: "/work/.kbf-out".to_owned(),
                    mode: GuestMountMode::ReadWrite,
                    no_exec: false,
                },
            ]
        }
    );
    assert_eq!(table.check(), Ok(()));
}

/// Asserts the host's disk file names and the guest's drive ids are one convention
/// (`inputs-<index>.ext4` for the drive `inputs-<index>`), and that the path of an output
/// on the outputs disk that the seam gives the guest is the directory the guest binds at
/// the put mount with the output's path below it. Catches the host and the guest naming a
/// mount's disk or directory differently, which no test of either alone sees.
#[test]
fn the_disk_names_and_the_outputs_path_agree_between_host_and_guest() {
    for index in [0, 1, 7, 4000] {
        assert_eq!(
            image_name(index),
            format!("{}.ext4", js_guest::mounts::drive_id(index))
        );
        assert_eq!(
            disk_path(index, "dir/pack"),
            format!("{}/dir/pack", outputs_dir(index))
        );
    }
    assert!(disk_path(2, "x").starts_with(js_vm_lease::mount::OUTPUTS_MOUNTS_DIR));
}

/// Makes the image of `root` as the driver does, with the real `mkfs.ext4`, and opens it.
fn real_image(dir: &TestDir, name: &str, root: &Path) -> File {
    let size = measure(root).expect("measure");
    let image = dir.join(name);
    make_sparse(&image, image_bytes(&size)).expect("sparse image");
    RealVmHost::new()
        .mkfs_ext4(&image, Some(root), Some(inode_count(&size)))
        .unwrap_or_else(|e| panic!("{name}: {e}"));
    File::open(&image).expect("open the image")
}

/// Asserts `mkfs.ext4 -d` makes an image of the planned size for each shape of tree (an
/// empty directory, many small files, a large sparse file, links) and the image holds the
/// tree: a file reads back, a large file has its size, and a link is a link. It runs only
/// where `mkfs.ext4` is installed. Catches a formula that leaves the tool without room or
/// inodes, and a link that is followed into the image.
#[test]
fn the_planned_image_holds_each_shape_of_tree() {
    if !Path::new(MKFS_EXT4).exists() {
        eprintln!("skipped: {MKFS_EXT4} is not installed on this host");
        return;
    }
    let dir = scratch("mounts-real");
    let empty = dir.join("empty");
    std::fs::create_dir_all(&empty).expect("empty");
    real_image(&dir, "empty.ext4", &empty);

    let many = dir.join("many");
    std::fs::create_dir_all(&many).expect("many");
    for i in 0..3000 {
        std::fs::write(many.join(format!("f{i:05}")), format!("{i}")).expect("file");
    }
    let image = real_image(&dir, "many.ext4", &many);
    let mut out = Vec::new();
    ext4::read_file(&image, "f02999", &mut out).expect("last file");
    assert_eq!(out, b"2999");

    let large = dir.join("large");
    std::fs::create_dir_all(large.join("d")).expect("large");
    sized(&large.join("d").join("big"), 300 << 20);
    std::fs::write(large.join("d").join("small"), "tiny").expect("small");
    std::os::unix::fs::symlink("small", large.join("d").join("link")).expect("link");
    std::os::unix::fs::symlink("/nonexistent", large.join("abs")).expect("link");
    let image = real_image(&dir, "large.ext4", &large);
    assert_eq!(ext4::file_len(&image, "d/big").expect("big"), 300 << 20);
    assert!(matches!(
        ext4::file_len(&image, "d/link"),
        Err(ext4::Ext4Error::Symlink { .. })
    ));
    assert!(matches!(
        ext4::file_len(&image, "abs"),
        Err(ext4::Ext4Error::Symlink { .. })
    ));
}
