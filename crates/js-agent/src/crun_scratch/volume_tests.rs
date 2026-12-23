//! The rules of `js-agent crun-scratch` over the host in memory ([`Fake`]): what each start
//! finds, what it changes (the calls noted in order) and what it says. No real mount, mkfs,
//! losetup or systemctl runs here.

use std::path::Path;

use super::super::fake::{Fake, Node};
use super::super::{MOUNT_POINT, Volume, unit_path};
use super::{MKFS, Places, device, hand_unit, image};

/// The configured image (the groups name it).
const IMAGE: &str = "/var/lib/js-agent-scratch.img";
/// The image a build server's hand-made scratch was mounted from.
const HAND: &str = "/var/lib/js-agent-scratch-q.img";
/// The agent unit's cgroup.
const CGROUP: &str = "/sys/fs/cgroup/jobscheduler.slice/js-agent-crun.service";
/// The setting's size.
const GIB: u64 = 100;
const BYTES: u64 = GIB << 30;
/// The hand unit's link in `local-fs.target.wants`.
const WANTS: &str = "/etc/systemd/system/local-fs.target.wants/var-lib-js\\x2dagent-scratch.mount";
/// The hand unit's path.
const UNIT: &str = "/etc/systemd/system/var-lib-js\\x2dagent-scratch.mount";

/// The paths of the package unit's command line.
fn places() -> Places<'static> {
    Places {
        hand_image: Path::new(HAND),
        agent_cgroup: Path::new(CGROUP),
    }
}

fn host() -> Fake {
    let mut fake = Fake::new(None);
    fake.mounts_as = Some(Fake::loop_mount(IMAGE, "rw,relatime,prjquota"));
    fake
}

/// One start with the image setting: its result and what it said.
fn start(fake: &Fake) -> (Result<(), String>, Vec<String>) {
    let mut said = Vec::new();
    let done = image(fake, Path::new(IMAGE), GIB, &places(), &mut said);
    (done, said)
}

fn taken(source: &str) -> String {
    format!("{MOUNT_POINT} is XFS of {source} with prjquota: taken as it is")
}

fn mount_call(image: &str) -> String {
    format!("/usr/bin/mount -t xfs -o loop,prjquota {image} {MOUNT_POINT}")
}

fn mounted_line(image: &str) -> String {
    format!("mounted {image} at {MOUNT_POINT} with loop,prjquota")
}

/// The digest the verb names of a unit of `bytes`.
fn sha(bytes: &[u8]) -> String {
    use sha2::{Digest as _, Sha256};
    hex::encode(Sha256::digest(bytes))
}

/// An XFS mount with project quota at the mount point is taken as it is: nothing that changes
/// the host runs. Catches a start that remounts, formats or moves a working scratch.
#[test]
fn an_existing_prjquota_xfs_mount_is_taken_as_it_is() {
    let fake = host();
    fake.sized(IMAGE, BYTES);
    fake.mounted(Fake::loop_mount(IMAGE, "rw,prjquota"));
    let (done, said) = start(&fake);
    assert_eq!(done, Ok(()));
    assert_eq!(said, [taken("/dev/loop3")]);
    assert!(fake.calls().is_empty(), "{:?}", fake.calls());

    fake.mounted(Fake::loop_mount(IMAGE, "rw,pquota"));
    assert_eq!(start(&fake), (Ok(()), vec![taken("/dev/loop3")]));
    assert!(
        fake.calls().is_empty(),
        "the other spelling is project quota too"
    );
}

/// With nothing mounted and no file at the image's path, the image is made once: a sparse file
/// of the setting's bytes made at `<image>.new`, formatted there, renamed into place, then
/// mounted `loop,prjquota` (the mount point made first). A second start takes that mount as it
/// is and runs no mkfs. Catches a mkfs of a file that exists, and an image of the wrong size.
#[test]
fn an_absent_image_is_made_once_sparse_at_its_size_and_mounted_loop_prjquota() {
    let fake = host();
    let (done, said) = start(&fake);
    assert_eq!(done, Ok(()));
    let partial = format!("{IMAGE}.new");
    assert_eq!(
        fake.calls(),
        [
            format!("create {partial} {BYTES}"),
            format!("{MKFS} -q {partial}"),
            format!("rename {partial} {IMAGE}"),
            "mkdir /var/lib/js-agent".to_owned(),
            format!("mkdir {MOUNT_POINT}"),
            mount_call(IMAGE),
        ]
    );
    assert_eq!(
        said,
        [
            format!("made {IMAGE}: 100 GiB, sparse, XFS"),
            mounted_line(IMAGE)
        ]
    );
    assert_eq!(fake.len_of(IMAGE), Some(BYTES));
    assert_eq!(fake.len_of(&partial), None);

    let before = fake.calls().len();
    let (done, said) = start(&fake);
    assert_eq!(done, Ok(()));
    assert_eq!(said, [taken("/dev/loop3")]);
    assert_eq!(
        fake.calls().len(),
        before,
        "the second start changes nothing"
    );
}

/// An image of the setting's size that is not mounted (a boot with no mount unit) is mounted
/// as it is: no mkfs, and a mount point that is there is not made again.
#[test]
fn an_existing_image_of_the_size_is_mounted_without_mkfs() {
    let fake = host();
    fake.sized(IMAGE, BYTES);
    fake.put("/var/lib/js-agent", Node::Dir);
    fake.put(MOUNT_POINT, Node::Dir);
    let (done, said) = start(&fake);
    assert_eq!(done, Ok(()));
    assert_eq!(fake.calls(), [mount_call(IMAGE)]);
    assert_eq!(said, [mounted_line(IMAGE)]);
}

/// An image of another size than the setting is refused and left as it is: never resized,
/// formatted or mounted. Catches a start that truncates or extends an existing image.
#[test]
fn an_existing_image_of_another_size_is_refused_and_left() {
    let fake = host();
    fake.sized(IMAGE, 16 << 30);
    let (done, said) = start(&fake);
    assert_eq!(
        done,
        Err(format!(
            "{IMAGE} is 17179869184 bytes, and the setting is 100 GiB (107374182400 bytes): an \
             existing image is never resized; nothing is changed"
        ))
    );
    assert!(said.is_empty());
    assert!(fake.calls().is_empty(), "{:?}", fake.calls());
    assert_eq!(fake.len_of(IMAGE), Some(16 << 30));
}

/// Something at the image's path that is not a regular file is refused.
#[test]
fn an_image_path_that_is_not_a_file_is_refused() {
    let fake = host();
    fake.put(IMAGE, Node::Dir);
    assert_eq!(
        start(&fake).0,
        Err(format!("{IMAGE} is not a regular file: nothing is changed"))
    );
    assert!(fake.calls().is_empty());
}

/// An XFS mount without project quota fails the start and is not mounted again (jobs may run
/// on it). Catches a start that remounts under running jobs, or one that lets the agent start
/// on a scratch that refuses every job.
#[test]
fn an_xfs_mount_without_prjquota_fails_and_is_not_mounted_again() {
    let fake = host();
    fake.sized(IMAGE, BYTES);
    fake.mounted(Fake::loop_mount(IMAGE, "rw,relatime,noquota"));
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "{MOUNT_POINT} is XFS of /dev/loop3 without prjquota: it is never mounted again \
             while jobs may run on it; add prjquota to its mount and mount it again \
             (docs/runbooks/farm-node-enroll.md, \"No job starts\")"
        ))
    );
    assert!(fake.calls().is_empty(), "{:?}", fake.calls());
}

/// A mount there that is not XFS fails the start; nothing is mounted over it.
#[test]
fn a_mount_that_is_not_xfs_fails() {
    let fake = host();
    fake.mounted(super::super::fake::Mount {
        source: "tmpfs".to_owned(),
        fstype: "tmpfs".to_owned(),
        options: "rw,prjquota".to_owned(),
        backing: None,
    });
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "{MOUNT_POINT} is a tmpfs mount of tmpfs, not XFS: this unit mounts nothing over it"
        ))
    );
    assert!(fake.calls().is_empty());
}

/// A build server's hand scratch, mounted from the known other path with project quota and
/// held by the known hand unit, is moved to the configured image although it is a prjquota XFS
/// mount: unmounted, renamed, its unit and the unit's link removed, systemd reloaded, and the
/// configured image mounted. A second start changes nothing. Catches a takeover that rule 1
/// would skip (leaving the scratch at the wrong path), and one that runs twice.
#[test]
fn the_hand_scratch_of_the_known_other_path_is_moved_once() {
    let fake = host();
    fake.sized(HAND, BYTES);
    fake.file(UNIT, hand_unit(Path::new(HAND)).as_bytes());
    fake.put(WANTS, Node::Link(unit_path()));
    fake.mounted(Fake::loop_mount(HAND, "rw,prjquota"));
    let (done, said) = start(&fake);
    assert_eq!(done, Ok(()));
    assert_eq!(
        fake.calls(),
        [
            format!("rename {HAND} {IMAGE}"),
            format!("remove {WANTS}"),
            format!("remove {UNIT}"),
            "/usr/bin/systemctl daemon-reload".to_owned(),
            format!("/usr/bin/umount {MOUNT_POINT}"),
            "mkdir /var/lib/js-agent".to_owned(),
            format!("mkdir {MOUNT_POINT}"),
            mount_call(IMAGE),
        ]
    );
    assert_eq!(
        said,
        [
            format!("renamed {HAND} to {IMAGE}"),
            format!("removed {UNIT}: it held the known text of a hand-made mount unit for {HAND}"),
            format!("unmounted {MOUNT_POINT} ({HAND})"),
            mounted_line(IMAGE),
        ]
    );
    assert_eq!(fake.len_of(IMAGE), Some(BYTES));
    assert!(!fake.has(HAND) && !fake.has(UNIT) && !fake.has(WANTS));

    let before = fake.calls().len();
    let (done, said) = start(&fake);
    assert_eq!((done, said), (Ok(()), vec![taken("/dev/loop3")]));
    assert_eq!(
        fake.calls().len(),
        before,
        "the second start changes nothing"
    );
}

/// A hand unit whose bytes are no known writer's makes the takeover fail, naming the file and
/// its SHA-256, with nothing changed: the mount stays, the image is not renamed.
#[test]
fn a_hand_unit_of_other_bytes_fails_the_takeover_naming_its_digest() {
    let fake = host();
    fake.sized(HAND, BYTES);
    let other = b"[Mount]\nWhat=/var/lib/js-agent-scratch-q.img\nOptions=loop,prjquota,noatime\n";
    fake.file(UNIT, other);
    fake.mounted(Fake::loop_mount(HAND, "rw,prjquota"));
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "the scratch of {HAND} is to be moved to {IMAGE}, and {UNIT} holds bytes of no known \
             hand-made mount unit (sha256 {}): nothing is changed",
            sha(other)
        ))
    );
    assert!(fake.calls().is_empty(), "{:?}", fake.calls());
    assert!(fake.has(HAND) && fake.has(UNIT));
}

/// A link or a directory at the hand unit's path fails a takeover too.
#[test]
fn a_hand_unit_that_is_not_a_file_fails_the_takeover() {
    let fake = host();
    fake.sized(HAND, BYTES);
    fake.put(UNIT, Node::Link("/dev/null".into()));
    fake.mounted(Fake::loop_mount(HAND, "rw,prjquota"));
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "the scratch of {HAND} is to be moved to {IMAGE}, and {UNIT} is not a regular file: \
             nothing is changed"
        ))
    );
    assert!(fake.calls().is_empty());
}

/// The takeover never renames over a file at the configured path, and never takes a hand image
/// of another size than the setting: each fails before anything is unmounted.
#[test]
fn the_takeover_refuses_a_file_at_the_configured_path_or_another_size() {
    let fake = host();
    fake.sized(HAND, BYTES);
    fake.sized(IMAGE, BYTES);
    fake.mounted(Fake::loop_mount(HAND, "rw,prjquota"));
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "the scratch of {HAND} is to be moved to {IMAGE}, and a file is there already: it is \
             never replaced; nothing is changed"
        ))
    );
    assert!(fake.calls().is_empty());

    let fake = host();
    fake.sized(HAND, 50 << 30);
    fake.mounted(Fake::loop_mount(HAND, "rw,prjquota"));
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "the scratch of {HAND} is 53687091200 bytes, and the setting for {IMAGE} is \
             107374182400 bytes: an image is never resized; nothing is changed"
        ))
    );
    assert!(fake.calls().is_empty());
}

/// A mount from the hand image's path where that path is no regular file fails.
#[test]
fn a_hand_mount_whose_image_is_not_a_file_fails() {
    let fake = host();
    fake.put(HAND, Node::Dir);
    fake.mounted(Fake::loop_mount(HAND, "rw,prjquota"));
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "{HAND}, the image of the hand-made scratch, is not a regular file: nothing is changed"
        ))
    );
    assert!(fake.calls().is_empty());
}

/// While the agent's unit still holds processes (runs left after a crash), the hand scratch is
/// not unmounted: the start says so and takes the mount as it is. Catches an unmount under
/// running jobs.
#[test]
fn the_takeover_waits_while_the_agent_unit_holds_processes() {
    let fake = host();
    fake.sized(HAND, BYTES);
    fake.file(UNIT, hand_unit(Path::new(HAND)).as_bytes());
    fake.file(
        &format!("{CGROUP}/cgroup.events"),
        b"populated 1\nfrozen 0\n",
    );
    fake.mounted(Fake::loop_mount(HAND, "rw,prjquota"));
    let (done, said) = start(&fake);
    assert_eq!(done, Ok(()));
    assert_eq!(
        fake.calls(),
        [
            format!("rename {HAND} {IMAGE}"),
            format!("remove {UNIT}"),
            "/usr/bin/systemctl daemon-reload".to_owned(),
        ],
        "the rename and the unit's removal do not touch the mount"
    );
    assert_eq!(
        said,
        [
            format!("renamed {HAND} to {IMAGE}"),
            format!("removed {UNIT}: it held the known text of a hand-made mount unit for {HAND}"),
            format!(
                "{CGROUP} holds processes, so {MOUNT_POINT} is not unmounted at this start: the \
                 image is mounted from {IMAGE} at a later one"
            ),
            taken("/dev/loop3"),
        ]
    );
    assert!(fake.mount.borrow().is_some(), "the mount is left");

    fake.file(
        &format!("{CGROUP}/cgroup.events"),
        b"populated 0\nfrozen 0\n",
    );
    let before = fake.calls().len();
    assert_eq!(start(&fake).0, Ok(()));
    assert_eq!(
        fake.calls()[before..],
        [
            format!("/usr/bin/umount {MOUNT_POINT}"),
            "mkdir /var/lib/js-agent".to_owned(),
            format!("mkdir {MOUNT_POINT}"),
            mount_call(IMAGE),
        ],
        "a later start with no process unmounts it and mounts the moved image"
    );
}

/// A hand scratch mounted from the hand image with no hand unit (mounted by hand) is moved the
/// same way, and no unit is removed and systemd not reloaded.
#[test]
fn a_hand_scratch_without_a_unit_is_moved_without_a_reload() {
    let fake = host();
    fake.sized(HAND, BYTES);
    fake.mounted(Fake::loop_mount(HAND, "rw,prjquota"));
    assert_eq!(start(&fake).0, Ok(()));
    assert_eq!(
        fake.calls(),
        [
            format!("rename {HAND} {IMAGE}"),
            format!("/usr/bin/umount {MOUNT_POINT}"),
            "mkdir /var/lib/js-agent".to_owned(),
            format!("mkdir {MOUNT_POINT}"),
            mount_call(IMAGE),
        ]
    );
}

/// A `mkfs.xfs` that fails removes the `<image>.new` this start made (so the next start makes
/// it again) and fails the start; a removal that fails then is named too.
#[test]
fn a_failed_mkfs_removes_the_file_it_was_given() {
    let mut fake = host();
    fake.failing.insert("run /usr/sbin/mkfs.xfs".to_owned());
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "{MKFS} -q {IMAGE}.new: exit status 32; {IMAGE}.new is removed"
        ))
    );
    assert_eq!(
        fake.calls(),
        [
            format!("create {IMAGE}.new {BYTES}"),
            format!("remove {IMAGE}.new"),
        ]
    );
    assert!(!fake.has(&format!("{IMAGE}.new")));
    fake.failing.insert(format!("remove {IMAGE}.new"));
    assert_eq!(
        start(&fake).0,
        Err(format!("removing {IMAGE}.new: remove refused"))
    );
}

/// A takeover stopped between the rename and the unit's removal (its image moved, the hand unit
/// still there and no longer mounting anything) is finished at the next start: the unit is
/// removed, and the moved image mounted without mkfs. Without a wants link none is removed.
#[test]
fn a_takeover_left_after_the_rename_is_finished() {
    let fake = host();
    fake.sized(IMAGE, BYTES);
    fake.file(UNIT, hand_unit(Path::new(HAND)).as_bytes());
    let (done, said) = start(&fake);
    assert_eq!(done, Ok(()));
    assert_eq!(
        fake.calls(),
        [
            format!("remove {UNIT}"),
            "/usr/bin/systemctl daemon-reload".to_owned(),
            "mkdir /var/lib/js-agent".to_owned(),
            format!("mkdir {MOUNT_POINT}"),
            mount_call(IMAGE),
        ]
    );
    assert_eq!(
        said,
        [
            format!("removed {UNIT}: it held the known text of a hand-made mount unit for {HAND}"),
            mounted_line(IMAGE),
        ]
    );
}

/// An old node's hand unit at the configured image, holding the known text, is removed with
/// its link, and the mount it made is left as it is (taken). A link at the wants path that
/// names another file is left.
#[test]
fn an_old_nodes_hand_unit_of_known_bytes_is_removed_and_its_mount_left() {
    let fake = host();
    fake.sized(IMAGE, BYTES);
    fake.file(UNIT, hand_unit(Path::new(IMAGE)).as_bytes());
    fake.put(
        WANTS,
        Node::Link("/usr/lib/systemd/system/other.mount".into()),
    );
    fake.mounted(Fake::loop_mount(IMAGE, "rw,prjquota"));
    let (done, said) = start(&fake);
    assert_eq!(done, Ok(()));
    assert_eq!(
        fake.calls(),
        [
            format!("remove {UNIT}"),
            "/usr/bin/systemctl daemon-reload".to_owned()
        ]
    );
    assert_eq!(
        said,
        [
            taken("/dev/loop3"),
            format!("removed {UNIT}: it held the known text of a hand-made mount unit for {IMAGE}"),
        ]
    );
    assert!(fake.mount.borrow().is_some(), "the mount is untouched");
    assert!(fake.has(WANTS));

    let fake = host();
    fake.sized(IMAGE, BYTES);
    fake.file(UNIT, hand_unit(Path::new(IMAGE)).as_bytes());
    let (done, said) = start(&fake);
    assert_eq!(done, Ok(()));
    assert_eq!(
        said,
        [
            format!("removed {UNIT}: it held the known text of a hand-made mount unit for {IMAGE}"),
            mounted_line(IMAGE),
        ],
        "a hand unit whose mount is not up is removed, and the image mounted"
    );
}

/// An old node's unit of other bytes (the machine image's own unit among them) is left and
/// named by its digest while its mount is taken; with nothing mounted it fails the start, which
/// mounts nothing beside a unit it does not know.
#[test]
fn a_unit_of_other_bytes_is_left_and_named() {
    let image_unit = b"[Mount]\nWhat=/var/lib/js-agent-scratch.xfs\nOptions=loop,prjquota\n";
    let fake = host();
    fake.file(UNIT, image_unit);
    fake.mounted(Fake::loop_mount(
        "/var/lib/js-agent-scratch.xfs",
        "rw,prjquota",
    ));
    let (done, said) = start(&fake);
    assert_eq!(done, Ok(()));
    assert_eq!(
        said,
        [
            taken("/dev/loop3"),
            format!(
                "{UNIT} holds bytes of no known hand-made mount unit (sha256 {}): left as it is",
                sha(image_unit)
            ),
        ]
    );
    assert!(fake.calls().is_empty());

    *fake.mount.borrow_mut() = None;
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "nothing is mounted at {MOUNT_POINT}, and {UNIT} holds bytes of no known hand-made \
             mount unit (sha256 {}): nothing is changed",
            sha(image_unit)
        ))
    );
    assert!(fake.calls().is_empty());
}

/// A setting whose image is the hand image's path takes no takeover: the unit of that image
/// is the configured image's, removed while its mount is taken, and nothing is unmounted.
#[test]
fn a_setting_at_the_hand_path_is_no_takeover() {
    let fake = host();
    fake.sized(HAND, BYTES);
    fake.file(UNIT, hand_unit(Path::new(HAND)).as_bytes());
    fake.mounted(Fake::loop_mount(HAND, "rw,prjquota"));
    let mut said = Vec::new();
    let done = image(&fake, Path::new(HAND), GIB, &places(), &mut said);
    assert_eq!(done, Ok(()));
    assert_eq!(
        fake.calls(),
        [
            format!("remove {UNIT}"),
            "/usr/bin/systemctl daemon-reload".to_owned()
        ]
    );
}

/// An image to make on a host without `mkfs.xfs` fails naming it, before any file is made; a
/// `<image>.new` left by an earlier start fails naming it and is not removed.
#[test]
fn an_image_is_not_made_without_mkfs_or_over_a_partial_one() {
    let fake = host();
    fake.nodes.borrow_mut().remove(Path::new(MKFS));
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "{IMAGE} must be made, and {MKFS} is not there (xfsprogs): nothing is changed"
        ))
    );
    assert!(fake.calls().is_empty());

    let fake = host();
    fake.sized(&format!("{IMAGE}.new"), 3);
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "{IMAGE}.new is there, left by a start that did not finish: it is never removed by \
             this unit; remove it, and start the unit again"
        ))
    );
    assert!(fake.calls().is_empty());
    assert_eq!(fake.len_of(&format!("{IMAGE}.new")), Some(3));
}

/// A mount that the kernel then does not show, or shows without project quota, fails the start.
#[test]
fn a_mount_that_does_not_show_prjquota_fails() {
    let mut fake = host();
    fake.sized(IMAGE, BYTES);
    fake.mounts_as = None;
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "{MOUNT_POINT}: nothing is mounted there after the mount"
        ))
    );

    let mut fake = host();
    fake.sized(IMAGE, BYTES);
    fake.mounts_as = Some(Fake::loop_mount(IMAGE, "rw"));
    assert_eq!(
        start(&fake).0,
        Err(format!(
            "{MOUNT_POINT} is XFS of /dev/loop3 without prjquota: it is never mounted again \
             while jobs may run on it; add prjquota to its mount and mount it again \
             (docs/runbooks/farm-node-enroll.md, \"No job starts\")"
        ))
    );
}

/// A case of [`a_failing_port_stops_the_start_naming_it`]: the port that fails, the host it
/// fails on, and the refusal.
type Case<'a> = (String, &'a dyn Fn(&Fake), String);

/// Each port that fails stops the start where it failed, naming the path or program and what
/// the system said, with nothing after it done.
#[test]
fn a_failing_port_stops_the_start_naming_it() {
    let events = format!("{CGROUP}/cgroup.events");
    let takeover = |fake: &Fake| {
        fake.sized(HAND, BYTES);
        fake.file(UNIT, hand_unit(Path::new(HAND)).as_bytes());
        fake.put(WANTS, Node::Link(unit_path()));
        fake.mounted(Fake::loop_mount(HAND, "rw,prjquota"));
    };
    let nothing = |_: &Fake| {};
    let cases: Vec<Case<'_>> = vec![
        (
            "read /proc/self/mountinfo".to_owned(),
            &nothing,
            "/proc/self/mountinfo: read refused".to_owned(),
        ),
        (
            "read /sys/block/loop3/loop/backing_file".to_owned(),
            &takeover,
            "/sys/block/loop3/loop/backing_file: read refused".to_owned(),
        ),
        (
            format!("entry {UNIT}"),
            &nothing,
            format!("{UNIT}: entry refused"),
        ),
        (
            format!("read {UNIT}"),
            &takeover,
            format!("{UNIT}: read refused"),
        ),
        (
            format!("read {events}"),
            &takeover,
            format!("{events}: read refused"),
        ),
        (
            "run /usr/bin/umount".to_owned(),
            &takeover,
            format!("/usr/bin/umount {MOUNT_POINT}: exit status 32"),
        ),
        (
            format!("rename {HAND}"),
            &takeover,
            format!("renaming {HAND} to {IMAGE}: rename refused"),
        ),
        (
            format!("remove {WANTS}"),
            &takeover,
            format!("removing {WANTS}: remove refused"),
        ),
        (
            format!("create {IMAGE}.new"),
            &nothing,
            format!("making {IMAGE}.new: create refused"),
        ),
        (
            format!("rename {IMAGE}.new"),
            &nothing,
            format!("renaming {IMAGE}.new to {IMAGE}: rename refused"),
        ),
        (
            "mkdir /var/lib/js-agent".to_owned(),
            &nothing,
            "making /var/lib/js-agent: mkdir refused".to_owned(),
        ),
        (
            "run /usr/bin/systemctl".to_owned(),
            &takeover,
            "/usr/bin/systemctl daemon-reload: exit status 32".to_owned(),
        ),
    ];
    for (failing, set_up, want) in cases {
        let mut fake = host();
        fake.failing.insert(failing.clone());
        set_up(&fake);
        assert_eq!(start(&fake).0, Err(want), "{failing}");
    }
}

/// A device setting takes the mount at the mount point when it is of that device (a link to it
/// followed), XFS with project quota, and changes nothing. Catches a start that mounts or
/// formats the host's own partition.
#[test]
fn a_device_setting_takes_the_hosts_own_mount() {
    let fake = Fake::new(Some(Volume::Device("/dev/disk/by-label/scratch".into())));
    fake.put("/dev/disk/by-label/scratch", Node::Link("/dev/sdb1".into()));
    fake.put("/dev/sdb1", Node::Dir);
    let mount = |options: &str| super::super::fake::Mount {
        source: "/dev/sdb1".to_owned(),
        fstype: "xfs".to_owned(),
        options: options.to_owned(),
        backing: None,
    };
    fake.mounted(mount("rw,prjquota"));
    let mut said = Vec::new();
    let done = device(&fake, Path::new("/dev/disk/by-label/scratch"), &mut said);
    assert_eq!(done, Ok(()));
    assert_eq!(said, [taken("/dev/sdb1")]);
    assert!(fake.calls().is_empty());

    fake.mounted(mount("rw"));
    let done = device(
        &fake,
        Path::new("/dev/disk/by-label/scratch"),
        &mut Vec::new(),
    );
    assert_eq!(
        done,
        Err(format!(
            "{MOUNT_POINT} is XFS of /dev/sdb1 without prjquota: it is never mounted again \
             while jobs may run on it; add prjquota to its mount and mount it again \
             (docs/runbooks/farm-node-enroll.md, \"No job starts\")"
        ))
    );
    assert!(fake.calls().is_empty());
}

/// A device setting fails, changing nothing, when nothing is mounted there, when the mount is
/// of another device, or when the device or the mount's source cannot be resolved.
#[test]
fn a_device_setting_refuses_a_missing_or_other_mount() {
    let at = |fake: &Fake, device_path: &str| device(fake, Path::new(device_path), &mut Vec::new());
    let fake = Fake::new(None);
    fake.put("/dev/sdb1", Node::Dir);
    fake.put("/dev/sdc1", Node::Dir);
    assert_eq!(
        at(&fake, "/dev/sdb1"),
        Err(format!(
            "nothing is mounted at {MOUNT_POINT}: the setting names /dev/sdb1, which the host \
             mounts itself (this unit never mounts or formats a partition)"
        ))
    );
    fake.mounted(super::super::fake::Mount {
        source: "/dev/sdc1".to_owned(),
        fstype: "xfs".to_owned(),
        options: "rw,prjquota".to_owned(),
        backing: None,
    });
    assert_eq!(
        at(&fake, "/dev/sdb1"),
        Err(format!(
            "{MOUNT_POINT} is a mount of /dev/sdc1, and the setting names /dev/sdb1: nothing is \
             changed"
        ))
    );
    assert_eq!(
        at(&fake, "/dev/sdd1"),
        Err("/dev/sdd1: entity not found".to_owned())
    );
    let mut fake = fake;
    fake.failing.insert("canonical /dev/sdc1".to_owned());
    assert_eq!(
        at(&fake, "/dev/sdb1"),
        Err("/dev/sdc1: canonical refused".to_owned())
    );
    assert!(fake.calls().is_empty());
    assert!(!fake.has("/dev/sdd1"));
}
