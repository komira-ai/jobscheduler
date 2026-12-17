//! The tests of [`LinuxDriver`] that give a job its mounts and copy its outputs: the boot
//! with mounts (the table, the images, the drives), the outputs a command declares, and the
//! collect that copies them into a put mount. The host is the fake, the store and the put
//! directory are scratch directories, and the outputs disk is the fixture `tree.img.gz`.

use std::collections::BTreeMap;

use js_guest::wire::{GuestMsg, HostMsg};
use js_vm_lease::OwnerIds;

use super::guest::{exited, ready, recv, send, spawn_guest};
use super::*;
use crate::lease_linux_fake::{MkfsHook, USER, listing};
use crate::lease_linux_mounts::{image_bytes, inode_count, measure, table_of};

/// The owner ids of the copied files in these tests (the fake host runs the writes as the
/// test's own user, so these only travel).
const OWNER: OwnerIds = OwnerIds {
    uid: 1234,
    gid: 5678,
};

/// The image of the tree `m/0/pack` and the rest, as the outputs disk of a run.
pub(super) fn tree_image() -> Vec<u8> {
    gunzip(include_bytes!("../tests/fixtures/ext4/tree.img.gz"))
}

/// A directory of `files` files of one byte each, below the rig's directory.
fn source(r: &Rig, name: &str, files: usize) -> PathBuf {
    let dir = r.dir.join(name);
    std::fs::create_dir_all(&dir).expect("source");
    for i in 0..files {
        std::fs::write(dir.join(format!("f{i}")), "x").expect("file");
    }
    dir
}

fn read_only(index: u32, target: &str, no_exec: bool, from: &Path) -> VmMount {
    VmMount {
        index,
        target: target.to_owned(),
        no_exec,
        mode: VmMountMode::ReadOnly {
            source: from.to_owned(),
        },
    }
}

fn put_mount(index: u32, target: &str) -> VmMount {
    VmMount {
        index,
        target: target.to_owned(),
        no_exec: false,
        mode: VmMountMode::ReadWrite,
    }
}

/// Two read-only mounts (indexes 0 and 3, the second `noexec`) and the put mount (index 1),
/// in this order.
pub(super) fn mounts(r: &Rig) -> Vec<VmMount> {
    vec![
        read_only(0, "/work/src", false, &source(r, "tree0", 3)),
        put_mount(1, "/work/.kbf-out"),
        read_only(3, "/work/lib", true, &source(r, "tree3", 40)),
    ]
}

pub(super) fn boot_with(r: &Rig, mounts: &[VmMount]) -> Result<(), VmError> {
    r.cloned();
    r.driver
        .boot(&r.vm, Rig::size(), Some(&Rig::cgroup()), mounts)
}

/// Asserts a boot with mounts writes the table (in the order given, each mount's mode and
/// `no_exec`) into the inputs directory before the inputs image is made from it, and no
/// table when there are no mounts. Catches an inputs image that lacks the table, and a stale
/// table of another boot.
#[test]
fn the_mount_table_is_in_the_inputs_directory_before_the_inputs_image_is_made() {
    let r = Rig::new();
    boot_with(&r, &mounts(&r)).expect("boot");
    let table = r.layout().run_file(INPUTS_DIR).join("mounts.json");
    let got: Value = serde_json::from_slice(&std::fs::read(table).expect("table")).expect("json");
    assert_eq!(
        got,
        json!({"mounts": [
            {"index": 0, "target": "/work/src", "mode": "read_only", "no_exec": false},
            {"index": 1, "target": "/work/.kbf-out", "mode": "read_write", "no_exec": false},
            {"index": 3, "target": "/work/lib", "mode": "read_only", "no_exec": true},
        ]})
    );
    let run = r.layout().run();
    let filled = lock(&r.host().filled).clone();
    let inputs = filled
        .iter()
        .find(|(image, _)| *image == run.join(INPUTS_IMAGE))
        .expect("the inputs image was filled");
    assert_eq!(inputs.1, ["mounts.json"]);

    let plain = Rig::new();
    plain.booted();
    assert!(
        !plain
            .layout()
            .run_file(INPUTS_DIR)
            .join("mounts.json")
            .exists()
    );
}

/// What the fake tool found in the directory it made `image` of.
fn filled_of(r: &Rig, image: &str) -> Vec<String> {
    let image = r.layout().run_file(image);
    let filled = lock(&r.host().filled).clone();
    let found = filled.into_iter().find(|(made, _)| *made == image);
    found.expect("the image was filled").1
}

/// What the directory `dir` holds, as the fake tool lists it.
fn listed(dir: &Path) -> Vec<String> {
    let mut out = Vec::new();
    listing(dir, "", &mut out);
    out
}

/// Asserts each read-only mount gets an image `inputs-<index>.ext4` of the size its
/// directory plans, made by `mkfs.ext4 -d` of the private copy `inputs-<index>.copy/tree`
/// of the mount's directory, which holds what the directory holds, with the planned inode
/// count, after the inputs image, in the order of the mounts; the put mount gets none, and
/// no copy is left after the boot. Catches an image made from the wrong directory, one of a
/// fixed size, one for the put mount, and a copy of a job's tree left in the run.
#[test]
fn each_read_only_mount_gets_an_image_sized_from_its_directory() {
    let r = Rig::new();
    let list = mounts(&r);
    boot_with(&r, &list).expect("boot");
    let run = r.layout().run();
    let events = r.host().events();
    let mut want = Vec::new();
    for (index, name) in [(0, "tree0"), (3, "tree3")] {
        let from = r.dir.join(name);
        let size = measure(&from).expect("measure");
        let image = run.join(format!("inputs-{index}.ext4"));
        assert_eq!(
            std::fs::metadata(&image).expect("image").len(),
            image_bytes(&size)
        );
        let copy = run.join(format!("inputs-{index}.copy"));
        assert!(!copy.exists(), "{}", copy.display());
        assert_eq!(
            filled_of(&r, &format!("inputs-{index}.ext4")),
            listed(&from)
        );
        want.push(Ev::Mkfs(image.clone(), Some(copy.join("tree"))));
        want.push(Ev::MkfsInodes(image, inode_count(&size)));
    }
    let made: Vec<Ev> = events
        .iter()
        .filter(|e| matches!(e, Ev::Mkfs(..) | Ev::MkfsInodes(..)))
        .skip(2)
        .cloned()
        .collect();
    assert_eq!(made, want);
    assert!(!run.join("inputs-1.ext4").exists());
}

/// Asserts the VMM is given the mounts' disks after the five fixed ones: `vm.json` has a
/// read-only drive `inputs-<index>` for each read-only mount, in the mounts' order, on the
/// file `inputs-<index>.ext4`, and none for the put mount; each image is linked into the
/// jail and given to the VM user. Catches a drive out of order, a writable inputs disk, and
/// an image the VMM cannot open.
#[test]
fn the_mount_images_are_drives_after_the_fixed_five_linked_and_given_to_the_vm_user() {
    let r = Rig::new();
    boot_with(&r, &mounts(&r)).expect("boot");
    let config = r.vm_json();
    let ids: Vec<(&str, &str, bool)> = config["drives"]
        .as_array()
        .expect("drives")
        .iter()
        .map(|d| {
            let id = d["drive_id"].as_str().expect("id");
            let file = d["path_on_host"].as_str().expect("file");
            (id, file, d["is_read_only"].as_bool().expect("read only"))
        })
        .collect();
    assert_eq!(
        ids[..5].iter().map(|d| d.0).collect::<Vec<_>>(),
        ["rootfs", "overlay", "seed", "inputs", "outputs"]
    );
    assert_eq!(
        ids[5..],
        [
            ("inputs-0", "inputs-0.ext4", true),
            ("inputs-3", "inputs-3.ext4", true)
        ]
    );
    let layout = r.layout();
    for name in ["inputs-0.ext4", "inputs-3.ext4"] {
        let ino = |p: PathBuf| std::fs::metadata(p).expect("metadata").ino();
        assert_eq!(ino(layout.run_file(name)), ino(layout.root_file(name)));
        assert!(
            r.host()
                .events()
                .contains(&Ev::Chown(layout.root_file(name)))
        );
    }
    assert_eq!(r.vm_json()["drives"][4]["drive_id"], json!("outputs"));
}

/// Asserts each drive of the `vm.json` a boot with mounts writes is at the place the guest
/// looks for it: a fixed drive at its place in `DRIVES`, and the disk of each read-only
/// mount at the place the guest computes from the table the helper writes from the same
/// mounts (`MountTable::position`); that those places are the devices `/dev/vda` to
/// `/dev/vdg`; and that the kernel command line's root and writable layer are the first two.
/// Catches the helper and the guest disagreeing on the order, where the guest
/// would mount one mount's tree at another's target, or read its token from another disk.
#[test]
fn every_drive_is_at_the_place_the_guest_finds_it() {
    let r = Rig::new();
    let given = mounts(&r);
    boot_with(&r, &given).expect("boot");
    let table = table_of(&given);
    let config = r.vm_json();
    let drives = config["drives"].as_array().expect("drives");
    let placed: Vec<String> = drives
        .iter()
        .map(|d| d["drive_id"].as_str().expect("id").to_owned())
        .map(|id| {
            let fixed = js_guest::mounts::DRIVES.iter().position(|d| *d == id);
            let index = id.strip_prefix("inputs-").and_then(|i| i.parse().ok());
            let place = fixed
                .or_else(|| index.map(|i| table.position(i)))
                .expect("known");
            format!("{id} {}", js_guest::mounts::device(place).display())
        })
        .collect();
    assert_eq!(
        placed,
        [
            "rootfs /dev/vda",
            "overlay /dev/vdb",
            "seed /dev/vdc",
            "inputs /dev/vdd",
            "outputs /dev/vde",
            "inputs-0 /dev/vdf",
            "inputs-3 /dev/vdg",
        ]
    );
    let args: Vec<&str> = BOOT_ARGS.split_whitespace().collect();
    let root = format!("root={}", js_guest::mounts::device(0).display());
    let overlay = js_guest::mounts::device(1).display().to_string();
    assert!(args.contains(&root.as_str()), "{BOOT_ARGS}");
    assert!(
        args.ends_with(&["--overlay", overlay.as_str()]),
        "{BOOT_ARGS}"
    );
}

/// Asserts a table the guest would refuse (two mounts at one target, a target at the guest's
/// own `/inputs`, a relative target, nine read-only mounts, two put mounts) fails the boot
/// with `vm-clone-failed` before the helper enters the cgroup, makes a file or starts
/// anything, and the same VM then boots with a good table. Catches a boot that starts a VM
/// whose guest then refuses its run.
#[test]
fn a_table_the_guest_would_refuse_fails_the_boot_before_anything_is_made() {
    let r = Rig::new();
    r.cloned();
    let src = source(&r, "src", 1);
    let nine: Vec<VmMount> = (0..9)
        .map(|i| read_only(i, &format!("/work/m{i}"), false, &src))
        .collect();
    let cases = [
        vec![
            read_only(0, "/work/a", false, &src),
            read_only(1, "/work/a", false, &src),
        ],
        vec![read_only(0, "/inputs/x", false, &src)],
        vec![read_only(0, "work/a", false, &src)],
        nine,
        vec![put_mount(0, "/work/a"), put_mount(1, "/work/b")],
    ];
    for list in cases {
        let err = err_of(
            r.driver
                .boot(&r.vm, Rig::size(), Some(&Rig::cgroup()), &list),
        );
        assert!(
            err.starts_with("VM run-1: boot failed: vm-clone-failed: the mounts are refused: "),
            "{err}"
        );
    }
    assert_eq!(
        r.host().events(),
        [Ev::Mkfs(r.layout().run_file(OVERLAY), None)]
    );
    assert!(!r.layout().jail().exists());
    assert!(!r.layout().run_file(INPUTS_DIR).join("mounts.json").exists());
    let good = [read_only(0, "/work/a", false, &src)];
    assert_eq!(
        r.driver
            .boot(&r.vm, Rig::size(), Some(&Rig::cgroup()), &good),
        Ok(())
    );
}

/// Asserts an image that cannot be made (the tool fails for the second mount, the source
/// directory is missing, the image's file is already there) fails the boot with
/// `vm-clone-failed` naming the mount's index and target and the cause, and the abort
/// removes every image it made, the table, the seed and the jail, so that a boot again finds
/// none of them. Catches a failed boot that leaves a disk of the job's tree or a table that
/// the next boot would read.
#[test]
fn an_image_that_cannot_be_made_fails_the_boot_naming_the_mount_and_removes_what_was_made() {
    let r = Rig::new();
    let list = mounts(&r);
    r.cloned();
    lock(&r.host().script).mkfs_fails = Some("inputs-3.ext4");
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), None, &list));
    assert_eq!(
        err,
        "VM run-1: boot failed: vm-clone-failed: mount 3 (/work/lib): make the image: mkfs refused"
    );
    let run = r.layout().run();
    for gone in ["inputs-0.ext4", "inputs-3.ext4", SEED, INPUTS_IMAGE] {
        assert!(!run.join(gone).exists(), "{gone}");
    }
    assert!(!run.join(INPUTS_DIR).join("mounts.json").exists());
    assert!(!r.layout().jail().exists());
    lock(&r.host().script).mkfs_fails = None;
    r.driver
        .boot(&r.vm, Rig::size(), None, &list)
        .expect("a boot again");

    let r = Rig::new();
    r.cloned();
    let missing = [read_only(2, "/work/x", false, &r.dir.join("absent"))];
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), None, &missing));
    let want = format!(
        "VM run-1: boot failed: vm-clone-failed: mount 2 (/work/x): {}: ",
        r.dir.join("absent").display()
    );
    assert!(err.starts_with(&want), "{err}");

    let present = [read_only(0, "/work/x", false, &source(&r, "t", 1))];
    std::fs::write(r.layout().run_file("inputs-0.ext4"), "in the way").expect("file");
    let err = err_of(r.driver.boot(&r.vm, Rig::size(), None, &present));
    assert!(
        err.starts_with("VM run-1: boot failed: vm-clone-failed: mount 0 (/work/x): make "),
        "{err}"
    );
    assert!(!r.layout().run_file("inputs-0.ext4").exists());
}

/// Asserts a link made in a mount's directory after the agent looked it up is in the image
/// as a link, and a swap of the directory itself for a link while the tool walks it (the
/// fake tool swaps it before it looks) does not reach the image: the tool walks a copy made
/// before, and nothing of the directory beside the tree, which holds a secret, is in it.
/// Catches an image, made as root, that holds a file the job could not read because the job
/// put a link in its own mount.
#[test]
fn a_link_made_in_the_source_after_the_lookup_is_not_followed_into_the_image() {
    let r = Rig::new();
    let outside = r.dir.join("outside");
    std::fs::create_dir_all(&outside).expect("outside");
    std::fs::write(outside.join("secret"), "not the job's").expect("secret");
    let src = source(&r, "tree0", 2);
    std::fs::create_dir_all(src.join("sub")).expect("sub");
    std::fs::write(src.join("sub").join("kept"), "x").expect("kept");
    let mount = [read_only(0, "/work/src", false, &src)];
    // The lookup gave `src`; the job then makes a link in it.
    std::os::unix::fs::symlink(&outside, src.join("escape")).expect("link");
    let (moved, at) = (r.dir.join("tree0.moved"), src.clone());
    let to = outside.clone();
    let swap: MkfsHook = Box::new(move || {
        std::fs::rename(&at, &moved).expect("move the source");
        std::os::unix::fs::symlink(&to, &at).expect("a link at the source");
    });
    lock(&r.host().script).before_mkfs = Some(("inputs-0.ext4", swap));
    boot_with(&r, &mount).expect("boot");
    assert_eq!(
        filled_of(&r, "inputs-0.ext4"),
        [
            format!("escape -> {}", outside.display()),
            "f0".to_owned(),
            "f1".to_owned(),
            "sub/".to_owned(),
            "sub/kept".to_owned(),
        ]
    );
}

/// Asserts a mount's directory that is a link when the boot makes its image fails the boot
/// with `vm-clone-failed` naming the mount and the directory, before an image or a copy is
/// made. Catches an image of the tree a link points at, put in the place of the directory
/// the agent looked up.
#[test]
fn a_source_that_is_a_link_fails_the_boot_before_its_image_is_made() {
    let r = Rig::new();
    r.cloned();
    let target = source(&r, "elsewhere", 1);
    let src = r.dir.join("tree0");
    std::os::unix::fs::symlink(&target, &src).expect("link");
    let err = err_of(r.driver.boot(
        &r.vm,
        Rig::size(),
        None,
        &[read_only(0, "/work/src", false, &src)],
    ));
    let want = format!(
        "VM run-1: boot failed: vm-clone-failed: mount 0 (/work/src): {}: ",
        src.display()
    );
    assert!(err.starts_with(&want), "{err}");
    let run = r.layout().run();
    assert!(!run.join("inputs-0.ext4").exists());
    assert!(!run.join("inputs-0.copy").exists());
    let image = run.join("inputs-0.ext4");
    assert!(
        !r.host()
            .events()
            .iter()
            .any(|e| matches!(e, Ev::Mkfs(made, _) if *made == image))
    );
}

/// Asserts a copy that a boot which crashed left in the run is removed before the image is
/// made, and the image holds the mount's directory alone. Catches a boot that fails on the
/// leftover, and an image that holds the files of the leftover.
#[test]
fn a_copy_a_crashed_boot_left_is_removed_first() {
    let r = Rig::new();
    r.cloned();
    let left = r.layout().run_file("inputs-0.copy").join("tree");
    std::fs::create_dir_all(&left).expect("leftover");
    std::fs::write(left.join("stale"), "x").expect("stale");
    let src = source(&r, "tree0", 1);
    r.driver
        .boot(
            &r.vm,
            Rig::size(),
            None,
            &[read_only(0, "/work/src", false, &src)],
        )
        .expect("boot");
    assert_eq!(filled_of(&r, "inputs-0.ext4"), ["f0"]);
    assert!(!r.layout().run_file("inputs-0.copy").exists());
}

/// Asserts a table that cannot be written (the inputs directory is gone) fails the boot
/// naming the file. Catches a boot that goes on without the table the guest needs.
#[test]
fn a_table_that_cannot_be_written_fails_the_boot() {
    let r = Rig::new();
    r.cloned();
    std::fs::remove_dir_all(r.layout().run_file(INPUTS_DIR)).expect("remove");
    let err = err_of(
        r.driver
            .boot(&r.vm, Rig::size(), None, &[put_mount(0, "/work/out")]),
    );
    let want = format!(
        "VM run-1: boot failed: write {}: ",
        r.layout()
            .run_file(INPUTS_DIR)
            .join("mounts.json")
            .display()
    );
    assert!(err.starts_with(&want), "{err}");
}

/// Asserts the outputs a command declares reach the guest as the run request's outputs,
/// as given, and the working directory stays empty (the guest's own). Catches outputs
/// dropped on the way to the guest, and a working directory the host chose.
#[test]
fn the_declared_outputs_reach_the_guest_in_the_run_request() {
    let r = Rig::new();
    r.booted();
    let guest = spawn_guest(&r, |mut s| {
        recv(&mut s);
        send(&mut s, &ready());
        let HostMsg::Run(run) = recv(&mut s) else {
            panic!("no run");
        };
        assert_eq!(run.outputs, ["m/1/pack", "m/1/dir/other"]);
        assert_eq!(run.cwd, "");
        send(&mut s, &GuestMsg::Started { pid: 5 });
        send(&mut s, &exited(End::Exited(0)));
    });
    r.driver.wait_ready(&r.vm).expect("ready");
    let mut request = shell("true");
    request.outputs = vec!["m/1/pack".to_owned(), "m/1/dir/other".to_owned()];
    assert_eq!(
        r.driver.run_command(&r.vm, &request),
        Ok(ExecEnd::Exited(0))
    );
    guest.join().expect("guest");
}

/// A run that has ended: booted, its Firecracker gone, and the fixture as its outputs disk.
pub(super) fn ended(r: &Rig, image: &[u8]) {
    r.booted();
    std::fs::write(r.layout().run_file(OUTPUTS), image).expect("image");
    lock(&r.host().script).alive_polls = Some(0);
}

pub(super) fn copy_of(r: &Rig, index: u32, outputs: &[&str]) -> OutputCopy {
    let put_dir = r.dir.join("put");
    std::fs::create_dir_all(&put_dir).expect("put");
    OutputCopy {
        index,
        outputs: outputs.iter().map(|o| (*o).to_owned()).collect(),
        put_dir,
        owner: OWNER,
    }
}

/// The files below `dir`, as `path: length`, in order.
fn files_below(dir: &Path) -> BTreeMap<String, u64> {
    fn walk(dir: &Path, prefix: &str, out: &mut BTreeMap<String, u64>) {
        for entry in std::fs::read_dir(dir).expect("list") {
            let entry = entry.expect("entry");
            let name = format!("{prefix}{}", entry.file_name().to_string_lossy());
            let meta = entry.metadata().expect("metadata");
            if meta.is_dir() {
                out.insert(format!("{name}/"), 0);
                walk(&entry.path(), &format!("{name}/"), out);
            } else {
                out.insert(name, meta.len());
            }
        }
    }
    let mut out = BTreeMap::new();
    walk(dir, "", &mut out);
    out
}

fn ok(path: &str) -> OutputCopied {
    OutputCopied {
        path: path.to_owned(),
        error: None,
    }
}

/// Asserts a collect copies each asked output beneath the put directory at its path (the
/// directories made, the contents whole, a sparse file with its hole), reports each as
/// copied in the asked order, reads the disk as the VM user and writes as the owner, one
/// switch for each output, and leaves no temporary file. Catches an output written at
/// another path, in another order, as another user, or under the temporary name.
#[test]
fn collect_copies_each_asked_output_beneath_the_put_directory() {
    let r = Rig::new();
    ended(&r, &tree_image());
    let copy = copy_of(&r, 0, &["pack", "nested/deeper/leaf", "empty", "sparse"]);
    let got = r.driver.collect(&r.vm, 100, Some(&copy)).expect("collect");
    assert_eq!(
        got.outputs,
        [
            ok("pack"),
            ok("nested/deeper/leaf"),
            ok("empty"),
            ok("sparse")
        ]
    );
    assert_eq!(
        (got.stdout, got.stderr, got.truncated),
        (vec![], vec![], false)
    );
    let want: BTreeMap<String, u64> = [
        ("empty", 0),
        ("nested/", 0),
        ("nested/deeper/", 0),
        ("nested/deeper/leaf", 5),
        ("pack", 14),
        ("sparse", 6 << 20),
    ]
    .map(|(name, len)| (name.to_owned(), len))
    .into();
    assert_eq!(files_below(&copy.put_dir), want);
    assert_eq!(
        std::fs::read(copy.put_dir.join("pack")).expect("pack"),
        b"pack contents\n"
    );
    let sparse = std::fs::read(copy.put_dir.join("sparse")).expect("sparse");
    assert_eq!(
        (&sparse[..4], &sparse[(6 << 20) - 5..]),
        (&b"HEAD"[..], &b"TAIL\n"[..])
    );
    let owner = VmUser {
        uid: OWNER.uid,
        gid: OWNER.gid,
    };
    let switches: Vec<Ev> = r
        .host()
        .events()
        .into_iter()
        .filter(|e| matches!(e, Ev::FsIds(_)))
        .collect();
    assert_eq!(
        switches,
        [
            Ev::FsIds(USER),
            Ev::FsIds(owner),
            Ev::FsIds(owner),
            Ev::FsIds(owner),
            Ev::FsIds(owner)
        ]
    );
}

/// Asserts an output that cannot be copied (missing, a link, a link on the way, a
/// directory, a path that climbs, one of another mount's index) is reported with its reason
/// while the others are copied, creates no directory for itself, and leaves the put
/// directory with the good files alone. Catches one bad output failing the rest, and an
/// empty directory left for a missing file.
#[test]
fn an_output_that_cannot_be_copied_is_reported_and_the_others_are_copied() {
    let r = Rig::new();
    ended(&r, &tree_image());
    let copy = copy_of(
        &r,
        0,
        &[
            "missing/x",
            "link",
            "dirlink/deeper/leaf",
            "nested",
            "../x",
            "pack",
        ],
    );
    let got = r.driver.collect(&r.vm, 100, Some(&copy)).expect("collect");
    let errors: Vec<(&str, Option<&str>)> = got
        .outputs
        .iter()
        .map(|o| (o.path.as_str(), o.error.as_deref()))
        .collect();
    assert_eq!(
        errors[0],
        (
            "missing/x",
            Some("ext4 path \"m/0/missing/x\" does not exist")
        )
    );
    assert_eq!(
        errors[1],
        (
            "link",
            Some("ext4 path \"m/0/link\": \"link\" is a symbolic link")
        )
    );
    assert_eq!(
        errors[2],
        (
            "dirlink/deeper/leaf",
            Some("ext4 path \"m/0/dirlink/deeper/leaf\": \"dirlink\" is a symbolic link")
        )
    );
    assert!(
        errors[3]
            .1
            .expect("a directory")
            .contains("not a regular file")
    );
    assert_eq!(
        errors[4],
        (
            "../x",
            Some("\"m/0/../x\" is not a plain relative path of at most 16 names")
        )
    );
    assert_eq!(errors[5], ("pack", None));
    let names: Vec<String> = files_below(&copy.put_dir).into_keys().collect();
    assert_eq!(names, ["pack"]);
    let wrong_index = copy_of(&r, 1, &["pack"]);
    let got = r
        .driver
        .collect(&r.vm, 100, Some(&wrong_index))
        .expect("collect");
    assert_eq!(
        got.outputs[0].error.as_deref(),
        Some("ext4 path \"m/1/pack\" does not exist")
    );
}

/// Asserts only the asked outputs are written: a collect with no copy, and one with one
/// output, leave every other file of the disk out of the put directory, and the first makes
/// no switch to another user. Catches a copy of the whole put tree.
#[test]
fn only_the_asked_outputs_are_written() {
    let r = Rig::new();
    ended(&r, &tree_image());
    let none = r.driver.collect(&r.vm, 100, None).expect("collect");
    assert_eq!(none.outputs, vec![]);
    let switches = |r: &Rig| {
        let all = r.host().events();
        all.iter().filter(|e| matches!(e, Ev::FsIds(_))).count()
    };
    assert_eq!(switches(&r), 1, "the disk's open alone");
    let copy = copy_of(&r, 0, &["pack"]);
    r.driver.collect(&r.vm, 100, Some(&copy)).expect("collect");
    let names: Vec<String> = files_below(&copy.put_dir).into_keys().collect();
    assert_eq!(names, ["pack"]);
}

/// Asserts a disk the guest did not unmount (not marked valid; recording errors) copies no
/// output, reports each asked output with the reason, writes nothing and still gives the
/// streams' tails, with or without a copy asked, while a disk whose journal needs recovery,
/// which the reader cannot read, fails the collect either way and writes nothing. Catches
/// an output copied from a disk of a killed run, and a killed run's log tail dropped
/// because its disk was not clean.
#[test]
fn a_disk_that_was_not_unmounted_copies_nothing_and_says_so_for_each_output() {
    let image = tree_image();
    let streams = {
        let r = Rig::new();
        ended(&r, &image);
        r.driver.collect(&r.vm, 100, None).expect("collect")
    };
    let state = 1024 + 0x3A;
    let incompat = 1024 + 0x60;
    for (what, reason) in [(0u16, "it was not unmounted"), (3, "it records errors")] {
        let mut damaged = image.clone();
        damaged[state..state + 2].copy_from_slice(&what.to_le_bytes());
        let r = Rig::new();
        ended(&r, &damaged);
        let copy = copy_of(&r, 0, &["pack", "empty"]);
        let got = r.driver.collect(&r.vm, 100, Some(&copy)).expect("collect");
        let why = format!("not copied: ext4 disk is not clean: {reason}");
        let failed = |path: &str| OutputCopied {
            path: path.to_owned(),
            error: Some(why.clone()),
        };
        assert_eq!(got.outputs, [failed("pack"), failed("empty")], "{reason}");
        assert_eq!(
            (&got.stdout, &got.stderr, got.truncated),
            (&streams.stdout, &streams.stderr, streams.truncated),
            "{reason}"
        );
        assert!(files_below(&copy.put_dir).is_empty(), "{reason}");
        let without = r.driver.collect(&r.vm, 100, None).expect("collect");
        assert_eq!(without, streams, "{reason}");
    }
    let mut recovering = image;
    recovering[incompat] |= 0x4;
    let r = Rig::new();
    ended(&r, &recovering);
    let copy = copy_of(&r, 0, &["pack"]);
    for asked in [Some(&copy), None] {
        let error = r
            .driver
            .collect(&r.vm, 100, asked)
            .expect_err("a journal to recover");
        assert!(error.to_string().contains("needs_recovery"), "{error}");
    }
    assert!(files_below(&copy.put_dir).is_empty());
}

/// Asserts an output whose blocks cannot be read (its extent tree is damaged, though its
/// size reads) is that output's error, leaves no file and no temporary file in the put
/// directory, and the outputs after it are copied. Catches a copy that fails part way and
/// leaves part of a file, or reports it as copied.
#[test]
fn an_output_that_cannot_be_read_is_its_error_and_leaves_nothing() {
    let mut image = tree_image();
    let at = crate::ext4::file_tests::inode_at(&image, "m/0/pack");
    image[at + 0x28..at + 0x2A].copy_from_slice(&0u16.to_le_bytes());
    let r = Rig::new();
    ended(&r, &image);
    let copy = copy_of(&r, 0, &["pack", "empty"]);
    let got = r.driver.collect(&r.vm, 100, Some(&copy)).expect("collect");
    let damaged = crate::ext4::Ext4Error::BadExtentMagic { found: 0 }.to_string();
    assert_eq!(
        got.outputs,
        [
            OutputCopied {
                path: "pack".to_owned(),
                error: Some(damaged),
            },
            ok("empty"),
        ]
    );
    let want: BTreeMap<String, u64> = [("empty".to_owned(), 0)].into();
    assert_eq!(files_below(&copy.put_dir), want);
}

/// Asserts a put directory that is gone fails every output with the reason, and writes
/// nothing. Catches an output reported as copied into a directory that is not there.
#[test]
fn a_put_directory_that_is_gone_fails_every_output() {
    let r = Rig::new();
    ended(&r, &tree_image());
    let mut copy = copy_of(&r, 0, &["pack", "empty"]);
    copy.put_dir = r.dir.join("gone");
    let got = r.driver.collect(&r.vm, 100, Some(&copy)).expect("collect");
    let gone = copy.put_dir.display();
    let why = format!("not copied: open {gone}: No such file or directory (os error 2)");
    assert_eq!(
        got.outputs,
        [
            OutputCopied {
                path: "pack".to_owned(),
                error: Some(why.clone()),
            },
            OutputCopied {
                path: "empty".to_owned(),
                error: Some(why),
            },
        ]
    );
}

/// Asserts a switch to the owner's ids that fails fails the outputs, not the collect, and
/// writes nothing; and one to the VM user's ids that fails fails the collect naming the
/// disk. Catches a write made with the helper's own ids because the switch failed.
#[test]
fn a_switch_of_ids_that_fails_fails_the_outputs_or_the_collect() {
    let r = Rig::new();
    ended(&r, &tree_image());
    let copy = copy_of(&r, 0, &["pack"]);
    let owner = VmUser {
        uid: OWNER.uid,
        gid: OWNER.gid,
    };
    lock(&r.host().script).fs_ids_fail = Some(owner);
    let got = r.driver.collect(&r.vm, 100, Some(&copy)).expect("collect");
    assert_eq!(
        got.outputs[0].error.as_deref(),
        Some("switch to the owner ids: denied")
    );
    assert!(files_below(&copy.put_dir).is_empty());
    lock(&r.host().script).fs_ids_fail = Some(USER);
    let err = err_of(r.driver.collect(&r.vm, 100, Some(&copy)));
    let want = format!(
        "VM run-1: collect failed: read {}: switch to the VM user: denied",
        r.layout().run_file(OUTPUTS).display()
    );
    assert_eq!(err, want);
}

/// Asserts a write into the put mount that is refused (the name of an output is a directory
/// with files in it) is that output's error, the temporary file is removed, and the outputs
/// after it are copied. Catches a failed write that stops the copy or leaves debris.
#[test]
fn a_refused_write_is_that_outputs_error_and_the_copy_goes_on() {
    let r = Rig::new();
    ended(&r, &tree_image());
    let copy = copy_of(&r, 0, &["pack", "empty"]);
    std::fs::create_dir_all(copy.put_dir.join("pack")).expect("dir");
    std::fs::write(copy.put_dir.join("pack").join("inner"), "x").expect("inner");
    let got = r.driver.collect(&r.vm, 100, Some(&copy)).expect("collect");
    let error = got.outputs[0].error.as_deref().expect("an error");
    let temp = crate::lease_linux_put::TEMP_NAME;
    assert!(
        error.starts_with(&format!("rename {temp} to pack: ")),
        "{error}"
    );
    assert_eq!(got.outputs[1], ok("empty"));
    let names: Vec<String> = files_below(&copy.put_dir).into_keys().collect();
    assert_eq!(names, ["empty", "pack/", "pack/inner"]);
}
