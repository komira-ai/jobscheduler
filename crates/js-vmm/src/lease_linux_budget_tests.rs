//! The tests of [`LinuxDriver`] that bound the private copies of a job's `READ_ONLY` mounts
//! ([`crate::lease_linux_snapshot`]): the budget of a boot, the start it refuses and what that
//! start leaves, and the sweep that removes a copy a crash left. The host is the fake; the
//! store and the mounts' directories are scratch directories.

use super::*;
use crate::lease_linux_fake::PLENTY;
use crate::lease_linux_host::FreeSpace;
use crate::lease_linux_snapshot::{Budget, holder_name, snapshot};

/// What one file of one written block, with its inode, is charged.
const ONE_BLOCK_FILE: u64 = 256 + 4096;

/// What the image of a small tree (one block group) is charged for its file system's own
/// bitmaps and group descriptor.
const ONE_GROUP: u64 = 2 * 4096 + 64;

fn read_only(index: u32, target: &str, from: &Path) -> VmMount {
    VmMount {
        index,
        target: target.to_owned(),
        no_exec: false,
        mode: VmMountMode::ReadOnly {
            source: from.to_owned(),
        },
    }
}

/// A directory `name` below the rig's holding the file `big` of `blocks` written blocks.
fn tree_of(r: &Rig, name: &str, blocks: usize) -> PathBuf {
    let dir = r.dir.join(name);
    std::fs::create_dir_all(&dir).expect("tree");
    std::fs::write(dir.join("big"), vec![7u8; blocks * 4096]).expect("big");
    dir
}

/// Clones the rig's VM and boots it with `mounts`, its job booking `disk`.
fn boot_booking(r: &Rig, disk: Option<u64>, mounts: &[VmMount]) -> Result<(), VmError> {
    r.cloned();
    let size = VmSize {
        disk_bytes: disk,
        ..Rig::size()
    };
    r.driver.boot(&r.vm, size, None, mounts)
}

/// The error of a boot refused at the file `big` of `tree` by `limit` of `most` bytes, the
/// copies needing `needed`.
fn refused_at(
    index: u32,
    target: &str,
    tree: &Path,
    needed: u64,
    limit: &str,
    most: u64,
) -> String {
    format!(
        "VM run-1: boot failed: vm-clone-failed: mount {index} ({target}): {}: the job's mounts would take {needed} bytes of the VM store here, more than {limit} ({most} bytes)",
        tree.join("big").display()
    )
}

/// The error of a boot refused at the image of the mount `index`, the copies and images
/// needing `needed` of `limit`'s `most` bytes.
fn refused_image(r: &Rig, index: u32, target: &str, needed: u64, most: u64) -> String {
    format!(
        "VM run-1: boot failed: vm-clone-failed: mount {index} ({target}): make {}: the job's mounts would take {needed} bytes of the VM store here, more than the job's booked disk ({most} bytes)",
        r.layout().run_file(&image_name(index)).display()
    )
}

/// Asserts what a refused start leaves in the run: no copy and no image of any mount, no
/// table, no jail; and that the tool was run on the copies of the first `imaged` mounts only
/// (those before the refused one) and the jailer never started.
fn nothing_left(r: &Rig, imaged: usize) {
    let run = r.layout().run();
    for gone in [
        "inputs-0.copy",
        "inputs-0.ext4",
        "inputs-3.copy",
        "inputs-3.ext4",
    ] {
        assert!(!run.join(gone).exists(), "{gone}");
    }
    assert!(!run.join(INPUTS_DIR).join("mounts.json").exists());
    assert!(!r.layout().jail().exists());
    let events = r.host().events();
    let trees = events.iter().filter(|e| match e {
        Ev::Mkfs(_, Some(from)) => from.ends_with("tree"),
        _ => false,
    });
    assert_eq!(trees.count(), imaged);
    assert!(!events.iter().any(|e| matches!(e, Ev::Jailer(_))));
}

/// Asserts a mount whose tree passes the disk the job books (a file of three blocks, 12544
/// bytes with its inode, against 8192, and against 12543, one byte short) refuses the start
/// as `vm-clone-failed` naming the mount, the file, the booked disk and its bytes, and what the
/// copy needed; that a booking that holds the copy but not its image's own tables (one byte
/// short) refuses it naming the image; that nothing of the copy or of an image is left and no
/// VM was started; and that the same tree boots once the job books exactly what it needs.
/// Catches a copy of a job's tree that fills the host's disk, and a start that leaves the part
/// copied behind.
#[test]
fn a_tree_that_passes_the_booked_disk_refuses_the_start_and_leaves_nothing() {
    let r = Rig::new();
    let src = tree_of(&r, "src", 3);
    let list = [read_only(0, "/work/src", &src)];
    let needed = 256 + 3 * 4096;
    for booked in [8192, needed - 1] {
        let err = err_of(boot_booking(&r, Some(booked), &list));
        let booked_disk = "the job's booked disk";
        assert_eq!(
            err,
            refused_at(0, "/work/src", &src, needed, booked_disk, booked)
        );
        nothing_left(&r, 0);
        r.driver.destroy(&r.vm).expect("destroy");
    }
    let all = needed + ONE_GROUP;
    let err = err_of(boot_booking(&r, Some(all - 1), &list));
    assert_eq!(err, refused_image(&r, 0, "/work/src", all, all - 1));
    nothing_left(&r, 0);
    r.driver.destroy(&r.vm).expect("destroy");
    boot_booking(&r, Some(all), &list).expect("the booked disk holds it");
    assert!(r.layout().run_file("inputs-0.ext4").exists());
    assert!(!r.layout().run_file("inputs-0.copy").exists());
}

/// Asserts the copies and images of all the read-only mounts of a start share one budget: two
/// mounts of one block each fit a booking of both together, and one byte less refuses the
/// second mount's image, naming it, after the first mount's image was made (and then
/// removed). Catches a budget given whole to each mount, which lets a job of eight mounts take
/// eight times the disk it books.
#[test]
fn the_copies_of_all_the_mounts_share_one_budget() {
    let two = |r: &Rig| {
        let (a, b) = (tree_of(r, "a", 1), tree_of(r, "b", 1));
        [read_only(0, "/work/a", &a), read_only(3, "/work/b", &b)]
    };
    let both = 2 * (ONE_BLOCK_FILE + ONE_GROUP);
    let r = Rig::new();
    boot_booking(&r, Some(both), &two(&r)).expect("both fit");
    // A rig of its own, so that the tool and the jailer the boot above ran are not counted.
    let r = Rig::new();
    let list = two(&r);
    let err = err_of(boot_booking(&r, Some(both - 1), &list));
    assert_eq!(err, refused_image(&r, 3, "/work/b", both, both - 1));
    nothing_left(&r, 1);
}

/// Asserts a sparse file of a large length (64 GiB, one block written) is copied within a
/// booking of 1 MiB, and that its image, sized from that length, is refused for the tables its
/// file system would write for itself (545 groups of 128 MiB), before its file is made.
/// Catches an image of a sparse file whose own tables pass the job's booked disk unseen.
#[test]
fn the_image_of_a_long_sparse_file_is_charged_its_own_tables() {
    let r = Rig::new();
    let src = r.dir.join("src");
    std::fs::create_dir_all(&src).expect("src");
    let sparse = std::fs::File::create(src.join("big")).expect("big");
    sparse.set_len(64 << 30).expect("length");
    std::os::unix::fs::FileExt::write_all_at(&sparse, b"x", 1 << 30).expect("data");
    let list = [read_only(0, "/work/src", &src)];
    let err = err_of(boot_booking(&r, Some(1 << 20), &list));
    let needed = ONE_BLOCK_FILE + 545 * ONE_GROUP;
    assert_eq!(err, refused_image(&r, 0, "/work/src", needed, 1 << 20));
    nothing_left(&r, 0);
}

/// Asserts a job that books no disk, or more than half of what the store has free, is bounded
/// by that half, and the error names it. Catches a start of a job that books no disk whose
/// copy is unbounded, and one whose booking the store cannot hold beside the images.
#[test]
fn a_job_that_books_no_disk_is_bounded_by_half_the_free_store() {
    let r = Rig::new();
    let src = tree_of(&r, "src", 2);
    let list = [read_only(0, "/work/src", &src)];
    lock(&r.host().script).free = FreeSpace {
        bytes: 2 * 8192,
        inodes: 1 << 20,
    };
    let half = "half the free space of the VM store";
    for booked in [None, Some(1 << 30)] {
        let err = err_of(boot_booking(&r, booked, &list));
        assert_eq!(
            err,
            refused_at(0, "/work/src", &src, 256 + 8192, half, 8192)
        );
        nothing_left(&r, 0);
        r.driver.destroy(&r.vm).expect("destroy");
    }
}

/// Asserts a store whose free space cannot be read fails the boot as `vm-clone-failed`
/// naming the run's directory, before any copy is made. Catches a boot that copies a tree
/// with no bound when it cannot tell what is free.
#[test]
fn a_store_whose_free_space_cannot_be_read_fails_the_boot() {
    let r = Rig::new();
    let src = tree_of(&r, "src", 1);
    lock(&r.host().script).free_space_fails = true;
    let err = err_of(boot_booking(&r, None, &[read_only(0, "/work/src", &src)]));
    let run = r.layout().run();
    assert_eq!(
        err,
        format!(
            "VM run-1: boot failed: vm-clone-failed: read the free space of {}: no store",
            run.display()
        )
    );
    nothing_left(&r, 0);
}

/// Asserts the copy of a mount that a crash left in a run (between the copy and its removal)
/// is removed by what the agent's start sweep asks of a new helper: the run is listed as a
/// leftover, and its stop and destroy remove the copy with the run. Catches a copy of a job's
/// tree that outlives the process that made it.
#[test]
fn a_copy_a_crash_left_is_removed_by_the_start_sweep() {
    let r = Rig::new();
    let src = tree_of(&r, "src", 1);
    r.cloned();
    let holder = r.layout().run_file(&holder_name(0));
    snapshot(&src, &holder, &mut Budget::new(None, PLENTY)).expect("the copy a crash left");
    assert!(holder.join("tree/big").exists());

    let restarted = LinuxDriver::new(FakeHost::new(), r.dir.path().to_owned());
    assert_eq!(restarted.leftovers(), Ok(vec![r.vm.clone()]));
    restarted.stop(&r.vm).expect("stop");
    restarted.destroy(&r.vm).expect("destroy");
    assert!(!holder.exists());
    assert!(!r.layout().run().exists());
    assert_eq!(restarted.leftovers(), Ok(Vec::new()));
}
