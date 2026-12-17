//! The mount table: its names, how it is read, each rule of its check with the exact error,
//! and the order the mounts are made in.

use super::*;

use crate::test_dir::TestDir;

/// A mount at `target`.
fn mount(index: u32, target: &str, mode: GuestMountMode) -> GuestMount {
    GuestMount {
        index,
        target: target.to_owned(),
        mode,
        no_exec: false,
    }
}

/// A table of read-only mounts at `targets`, indexed from 0.
fn read_only_at(targets: &[&str]) -> MountTable {
    MountTable {
        mounts: targets
            .iter()
            .zip(0..)
            .map(|(t, i)| mount(i, t, GuestMountMode::ReadOnly))
            .collect(),
    }
}

/// The text of the error `table` is refused with.
fn refusal(table: &MountTable) -> String {
    table.check().expect_err("refused").to_string()
}

/// A scratch inputs directory that holds `text` as its table.
fn inputs_with(name: &str, text: &str) -> TestDir {
    let dir = TestDir::under(std::env::temp_dir(), name);
    std::fs::write(dir.join(MOUNTS_FILE), text).expect("table written");
    dir
}

/// Asserts the names the host and the guest both derive from a mount's index: the drive id
/// of its disk and the directory of the outputs disk. Catches the two sides disagreeing,
/// where the guest would look for a disk the host never attached.
#[test]
fn a_mounts_disk_and_outputs_directory_are_named_by_its_index() {
    assert_eq!(drive_id(0), "inputs-0");
    assert_eq!(drive_id(7), "inputs-7");
    assert_eq!(outputs_dir(0), "m/0");
    assert_eq!(outputs_dir(12), "m/12");
}

/// Asserts the guest's device of each place among the drives is the kernel's name for the
/// virtio block device attached at that place, across the end of each run of letters.
/// Catches a device found by a name the VMM never gives (Firecracker's serials are not drive
/// ids, so `/dev/disk/by-id/virtio-seed` never appears and the guest agent never starts) and
/// a place off by one, where the guest would read its token from the overlay.
#[test]
fn each_place_among_the_drives_is_the_kernels_device_of_that_place() {
    let named = |position| device(position).display().to_string();
    assert_eq!(named(0), "/dev/vda");
    assert_eq!(named(1), "/dev/vdb");
    assert_eq!(named(12), "/dev/vdm");
    assert_eq!(named(25), "/dev/vdz");
    assert_eq!(named(26), "/dev/vdaa");
    assert_eq!(named(27), "/dev/vdab");
    assert_eq!(named(701), "/dev/vdzz");
    assert_eq!(named(702), "/dev/vdaaa");
}

/// Asserts the fixed drives' devices, in the order the host lists them: the root, its
/// writable layer (which the image's early init mounts as `/dev/vdb`), then the seed, inputs
/// and outputs disks. Catches the list reordered on one side only.
#[test]
fn the_fixed_drives_are_the_first_five_devices() {
    let devices: Vec<String> = (0..DRIVES.len())
        .map(|p| format!("{} {}", DRIVES[p], device(p).display()))
        .collect();
    assert_eq!(
        devices,
        [
            "rootfs /dev/vda",
            "overlay /dev/vdb",
            "seed /dev/vdc",
            "inputs /dev/vdd",
            "outputs /dev/vde",
        ]
    );
}

/// Asserts a read-only mount's disk comes after the fixed drives, at its place among the
/// table's read-only mounts: not by its index, and a read-write mount between them takes no
/// place. Catches a disk found by index, which is wrong as soon as the put mount's index
/// comes first or the table lists the mounts in another order than their indexes.
#[test]
fn a_read_only_mounts_disk_is_placed_by_its_order_among_the_read_only_mounts() {
    let table = MountTable {
        mounts: vec![
            mount(2, "/work/put", GuestMountMode::ReadWrite),
            mount(1, "/work/deep", GuestMountMode::ReadOnly),
            mount(0, "/work", GuestMountMode::ReadOnly),
        ],
    };
    assert_eq!(table.position(1), 5);
    assert_eq!(table.position(0), 6);
    assert_eq!(read_only_at(&["/a", "/b", "/c"]).position(2), 7);
    assert_eq!(read_only_at(&["/a", "/b", "/c"]).position(9), 8);
}

/// Asserts a directory with no table reads as a run with no mounts. Catches an inputs disk
/// made without a table (an older helper's) refusing every run.
#[test]
fn a_directory_without_a_table_has_no_mounts() {
    let dir = TestDir::under(std::env::temp_dir(), "kg-mounts-none");
    assert_eq!(MountTable::read(&dir), Ok(MountTable::default()));
}

/// Asserts a table is read with its defaults (`mounts` absent is none, `no_exec` absent is
/// false), the modes by their snake-case names, and every field. Catches a decoder that
/// refuses a table the helper wrote with fewer fields, and a mode read as the other one.
#[test]
fn a_table_is_read_with_its_defaults() {
    let dir = inputs_with("kg-mounts-read", "{}");
    assert_eq!(MountTable::read(&dir), Ok(MountTable::default()));

    let text = r#"{"mounts":[
        {"index":0,"target":"/work","mode":"read_only","no_exec":true},
        {"index":1,"target":"/out","mode":"read_write"}]}"#;
    let dir = inputs_with("kg-mounts-read-two", text);
    let table = MountTable::read(&dir).expect("read");
    assert_eq!(
        table.mounts,
        [
            GuestMount {
                index: 0,
                target: "/work".to_owned(),
                mode: GuestMountMode::ReadOnly,
                no_exec: true,
            },
            GuestMount {
                index: 1,
                target: "/out".to_owned(),
                mode: GuestMountMode::ReadWrite,
                no_exec: false,
            },
        ]
    );
}

/// Asserts a table that cannot be read (here, a directory where the file should be) is
/// reported with the file's path. Catches a read error taken for an empty table, where the
/// command would run without the mounts the job asked for.
#[test]
fn a_table_that_cannot_be_read_is_reported_with_its_path() {
    let dir = TestDir::under(std::env::temp_dir(), "kg-mounts-unreadable");
    std::fs::create_dir(dir.join(MOUNTS_FILE)).expect("a directory in the file's place");
    let err = MountTable::read(&dir).expect_err("unreadable");
    let TableError::Read { path, why } = &err else {
        panic!("not a read error: {err:?}");
    };
    assert_eq!(*path, dir.join(MOUNTS_FILE).display().to_string());
    assert!(!why.is_empty());
    assert_eq!(err.to_string(), format!("reading {path}: {why}"));
}

/// Asserts a file that is not a table (a number, text, and a mount with a mode that does not
/// exist) is reported as such with the file's path. Catches a malformed table read as an
/// empty one.
#[test]
fn a_file_that_is_not_a_table_is_reported() {
    for text in [
        "42",
        "not json",
        r#"{"mounts":[{"index":0,"target":"/a","mode":"x"}]}"#,
    ] {
        let dir = inputs_with("kg-mounts-parse", text);
        let err = MountTable::read(&dir).expect_err(text);
        let TableError::Parse { path, why } = &err else {
            panic!("not a parse error: {err:?}");
        };
        assert_eq!(*path, dir.join(MOUNTS_FILE).display().to_string());
        assert_eq!(
            err.to_string(),
            format!("{path} is not a mount table: {why}")
        );
    }
}

/// Asserts a table that parses but breaks a rule is refused when it is read. Catches the
/// check being left to the caller, where one that forgot it would mount at `/inputs`.
#[test]
fn a_table_that_breaks_a_rule_is_refused_when_read() {
    let text = r#"{"mounts":[{"index":4,"target":"/inputs","mode":"read_only"}]}"#;
    let dir = inputs_with("kg-mounts-reserved", text);
    assert_eq!(
        MountTable::read(&dir).expect_err("refused").to_string(),
        "mount 4: target \"/inputs\" is at or below the guest's /inputs"
    );
}

/// Asserts a table with no mounts, and one with eight read-only mounts and one read-write,
/// the most the VM has disks for, are accepted. Catches a bound that is off by one.
#[test]
fn the_most_mounts_a_vm_has_are_accepted() {
    assert_eq!(MountTable::default().check(), Ok(()));
    let mut table = read_only_at(&["/a", "/b", "/c", "/d", "/e", "/f", "/g", "/h"]);
    table
        .mounts
        .push(mount(8, "/out", GuestMountMode::ReadWrite));
    assert_eq!(table.mounts.len(), MAX_READ_ONLY + 1);
    assert_eq!(table.check(), Ok(()));
}

/// Asserts a target that is not a plain absolute path is refused with the exact text: empty,
/// relative, `/` itself, a trailing or doubled slash, a `.` or `..` component, and a NUL
/// byte. Catches a target the guest would mount somewhere other than where it reads.
#[test]
fn a_target_that_is_not_a_plain_absolute_path_is_refused() {
    for target in [
        "", "work", "./work", "/", "/work/", "//work", "/a//b", "/a/./b", "/a/..", "/../a", "/a\0b",
    ] {
        assert_eq!(
            refusal(&read_only_at(&[target])),
            format!("mount 0: target {target:?} is not a plain absolute path"),
            "{target:?}"
        );
    }
}

/// Asserts a target at or below the guest's own mount points is refused naming the point,
/// and one that only starts with the same letters is not. Catches a mount over `/inputs`
/// (the table itself) or `/outputs` (where the results are copied from), and a prefix test
/// by string that refuses `/inputsx`.
#[test]
fn a_target_at_or_below_a_guest_mount_point_is_refused() {
    for (target, reserved) in [
        ("/inputs", "/inputs"),
        ("/inputs/a/b", "/inputs"),
        ("/outputs", "/outputs"),
        ("/outputs/m/0", "/outputs"),
    ] {
        assert_eq!(
            refusal(&read_only_at(&["/ok", target])),
            format!("mount 1: target {target:?} is at or below the guest's {reserved}"),
        );
    }
    assert_eq!(
        read_only_at(&["/inputsx", "/outputs2", "/a/inputs"]).check(),
        Ok(())
    );
}

/// Asserts two mounts with one target, and two with one index, are refused with the second
/// one's index and target. Catches a mount made over another, whose directory the first
/// disk's files would then be hidden behind.
#[test]
fn two_mounts_with_one_index_or_one_target_are_refused() {
    assert_eq!(
        refusal(&read_only_at(&["/a", "/b", "/a"])),
        "mount 2: its index or its target \"/a\" is another mount's too"
    );
    let mut same_index = read_only_at(&["/a", "/b"]);
    same_index.mounts[1].index = 0;
    assert_eq!(
        refusal(&same_index),
        "mount 0: its index or its target \"/b\" is another mount's too"
    );
}

/// Asserts nine read-only mounts, and two read-write ones, are refused with their counts.
/// Catches a ninth disk the VM has no drive for, and a second put mount the outputs
/// directory scheme has no place for.
#[test]
fn more_mounts_than_the_vm_has_disks_for_are_refused() {
    let nine = read_only_at(&["/a", "/b", "/c", "/d", "/e", "/f", "/g", "/h", "/i"]);
    assert_eq!(
        refusal(&nine),
        "9 read-only and 0 read-write mounts: at most 8 and 1"
    );
    let two_puts = MountTable {
        mounts: vec![
            mount(0, "/a", GuestMountMode::ReadWrite),
            mount(1, "/b", GuestMountMode::ReadWrite),
            mount(2, "/c", GuestMountMode::ReadOnly),
        ],
    };
    assert_eq!(
        refusal(&two_puts),
        "1 read-only and 2 read-write mounts: at most 8 and 1"
    );
}

/// Asserts the first rule a table breaks is the one reported: a bad target in the first
/// mount hides a reserved target in the second. Catches checks reordered so that the error
/// names a later mount.
#[test]
fn the_first_mount_that_breaks_a_rule_is_the_one_reported() {
    assert_eq!(
        refusal(&read_only_at(&["rel", "/inputs"])),
        "mount 0: target \"rel\" is not a plain absolute path"
    );
}

/// Asserts the mounts are ordered by the components of their targets, so a parent comes
/// before what is below it and a name that only starts like the parent does not come
/// between them: `/work`, `/work/a`, `/work/a/b`, `/workb`, whatever order the table is in.
/// Catches a string sort, which puts `/work-x` before `/work/a`, and a table order, which
/// would mount `/work` over what `/work/a` had made.
#[test]
fn mounts_are_made_parents_first_by_path_components() {
    let table = read_only_at(&["/workb", "/work/a/b", "/work", "/work/a", "/a-b", "/a"]);
    let order: Vec<&str> = table.in_order().iter().map(|m| m.target.as_str()).collect();
    assert_eq!(
        order,
        ["/a", "/a-b", "/work", "/work/a", "/work/a/b", "/workb"]
    );
    assert!(MountTable::default().in_order().is_empty());
}

/// Asserts the put mount is the one read-write mount wherever it is in the table, and a
/// table of read-only mounts has none. Catches a put mount taken for the first mount, and
/// a run with no put mount being given one.
#[test]
fn the_put_mount_is_the_read_write_one() {
    assert_eq!(read_only_at(&["/a", "/b"]).put(), None);
    assert_eq!(MountTable::default().put(), None);
    let mut table = read_only_at(&["/a", "/b"]);
    table
        .mounts
        .push(mount(2, "/out", GuestMountMode::ReadWrite));
    assert_eq!(table.put().map(|m| m.index), Some(2));
    assert_eq!(table.put().map(|m| m.target.as_str()), Some("/out"));
}
