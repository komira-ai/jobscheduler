//! The account module's privileged macOS calls, run for real: no fake host and no fake
//! runner. Each test makes the call through the code the pool uses ([`MacHost`],
//! [`AsAccount`]) and reads the outcome back from the system.
//!
//! They need root on macOS, so the ordinary test run skips them by name (each is `#[ignore]`d,
//! with the reason) and the macOS job of `beta.yml` runs exactly them under `sudo`:
//!
//! ```text
//! sudo -E env "PATH=$PATH" "HOME=$HOME" cargo test -p js-agent --lib --locked -- --ignored --test-threads=1 mac_accounts::macos::root_tests
//! ```
//!
//! What they touch is theirs alone: a uid of [`TEST_UIDS`] that no record and no process has,
//! a record name no account of a pool would take, and disk images of their own attached in
//! their own directories; each test deletes (and detaches) what it made.

use std::ffi::OsStr;
use std::io;
use std::os::unix::fs::PermissionsExt as _;
use std::os::unix::process::ExitStatusExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use js_mac_session::disclaim::Program;
use js_testkit::dir::TestDir;

use super::super::cycle::Runner;
use super::super::host::{AccountHost, NewUser};
use super::super::tests::rig::Rig;
use super::super::{Account, STAFF, generated_uid};
use super::{AsAccount, MacHost};

/// The uids a test may take: high in the range a pool may be given, so that no pool and no
/// person has them on a runner.
const TEST_UIDS: std::ops::RangeInclusive<u32> = 59_900..=59_999;

/// Fails the test unless it runs as root: these are never run as anyone else.
fn as_root() {
    assert!(
        rustix::process::geteuid().is_root(),
        "the account module's root tests run as root (beta.yml runs them under sudo)"
    );
}

/// A uid of [`TEST_UIDS`] that no record has and no process runs as.
fn free_uid(host: &MacHost) -> u32 {
    TEST_UIDS
        .clone()
        .find(|uid| {
            host.uid_taken(*uid).is_ok_and(|taken| !taken)
                && host.processes(*uid).is_ok_and(|found| found.is_empty())
        })
        .expect("a uid of 59900-59999 that nothing uses")
}

/// The record name `n` of this test run's own: the pool's prefix with a number no pool
/// reaches.
fn fresh_name(n: u32) -> String {
    format!("kbf-acct-{}{n}", 9_000_000 + std::process::id())
}

/// What `dscl` reads of the record `name`'s uid and `GeneratedUID`: `None` when it finds no
/// such record.
fn dscl_read(host: &MacHost, name: &str) -> io::Result<Option<String>> {
    let path = format!("/Users/{name}");
    let read = host.command(
        "/usr/bin/dscl",
        &[".", "-read", &path, "UniqueID", "GeneratedUID"],
    )?;
    Ok(read.success.then_some(read.stdout))
}

/// Asserts that a record made through `MacHost` is in the directory with its uid and the
/// slot's `GeneratedUID`, as the directory itself and `dscl` read it, and that its deletion
/// through `MacHost` leaves no record by its name or uid, as both read it again.
#[test]
#[ignore = "needs root on macOS: beta.yml's macOS job runs it under sudo"]
fn a_record_is_made_in_the_directory_and_deleted_from_it() {
    as_root();
    let host = MacHost;
    let uid = free_uid(&host);
    let name = fresh_name(1);
    let user = NewUser {
        name: name.clone(),
        uid,
        gid: STAFF,
        home: PathBuf::from("/var/empty"),
        generated_uid: generated_uid(uid),
    };
    host.create_account(&user).unwrap();
    let made = (
        host.in_directory(&name).unwrap(),
        host.uid_in_directory(uid).unwrap(),
        host.record_guid(&name).unwrap(),
        dscl_read(&host, &name).unwrap(),
    );
    // Deleted before anything is asserted, so a failing assertion leaves no record behind.
    let deleted = host.delete_account(&name).unwrap();
    let after = (
        host.in_directory(&name).unwrap(),
        host.uid_in_directory(uid).unwrap(),
        dscl_read(&host, &name).unwrap(),
    );
    let again = host.delete_account(&name).unwrap();

    let (named, by_uid, guid, read) = made;
    assert!(named);
    assert!(by_uid);
    assert_eq!(guid, Some(generated_uid(uid)));
    let read = read.unwrap_or_default();
    assert!(read.contains(&format!("UniqueID: {uid}")));
    assert!(read.contains(&format!("GeneratedUID: {}", generated_uid(uid))));
    assert!(deleted);
    assert_eq!(after, (false, false, None));
    assert!(!again, "a second deletion finds no record");
}

/// Asserts that `kill_all` ends every process of a uid: three processes started as a free uid
/// are listed by `MacHost::processes`, each ends by `SIGKILL` once the uid is killed, and no
/// process of the uid is left.
#[test]
#[ignore = "needs root on macOS: beta.yml's macOS job runs it under sudo"]
fn every_process_of_a_uid_is_ended_by_kill_all() {
    as_root();
    let host = MacHost;
    let uid = free_uid(&host);
    let mut children: Vec<std::process::Child> = (0..3)
        .map(|_| {
            Program::new("/bin/sleep", ["600"])
                .uid(uid)
                .gid(STAFF)
                .stdin(Stdio::null())
                .spawn()
                .unwrap()
        })
        .collect();
    let mut started: Vec<i32> = children
        .iter()
        .map(|child| i32::try_from(child.id()).unwrap())
        .collect();
    started.sort_unstable();
    let mut listed: Vec<i32> = host
        .processes(uid)
        .unwrap()
        .iter()
        .map(|process| process.pid)
        .collect();
    listed.sort_unstable();
    host.kill_all(uid).unwrap();
    let signals: Vec<Option<i32>> = children
        .iter_mut()
        .map(|child| child.wait().unwrap().signal())
        .collect();
    let left = host.processes(uid).unwrap();

    assert_eq!(listed, started);
    assert_eq!(signals, [Some(libc::SIGKILL); 3]);
    assert!(left.is_empty());
}

/// A folder the account may enter, for its working directory and `HOME`.
fn open_folder(name: &str) -> TestDir {
    let dir = TestDir::under(Path::new("/private/tmp"), name);
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o755)).unwrap();
    dir
}

/// Asserts that `AsAccount` runs a program as the account and nothing more: the program reads
/// back the account's uid as its real and effective uid, the account's group as its group,
/// and that group as the only one it holds; it exits 0.
#[test]
#[ignore = "needs root on macOS: beta.yml's macOS job runs it under sudo"]
fn a_program_runs_as_the_account_with_its_ids_and_no_other_group() {
    as_root();
    let host = MacHost;
    let uid = free_uid(&host);
    let home = open_folder("kbf-mac-accounts-as-account");
    let account = Account {
        name: fresh_name(2),
        uid,
        gid: STAFF,
        generated_uid: generated_uid(uid),
    };
    let ran = AsAccount
        .run(
            &account,
            home.path(),
            &[
                "/bin/sh".to_owned(),
                "-c".to_owned(),
                "/usr/bin/id -u; /usr/bin/id -ru; /usr/bin/id -g; /usr/bin/id -G".to_owned(),
            ],
        )
        .unwrap();
    assert_eq!(ran.code, Some(0));
    assert_eq!(ran.stdout, format!("{uid}\n{uid}\n{STAFF}\n{STAFF}\n"));
}

/// Runs `program` with `args`, fails the test unless it exits 0, and returns what it
/// printed.
fn run(program: &str, args: &[&OsStr]) -> String {
    let out = Command::new(program).args(args).output().unwrap();
    assert!(
        out.status.success(),
        "{program} {args:?}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).into_owned()
}

/// A disk image of the test's, attached read-only at a mount point, as a system service
/// attaches the Metal toolchain. Its device is detached when dropped, whether or not it is
/// still mounted (an unmount does not detach the device), so a test leaves nothing behind.
struct Attached {
    device: String,
}

impl Attached {
    /// Makes a small image in `images` (outside any home) and attaches it read-only at
    /// `point`, made first.
    fn at(images: &Path, point: &Path) -> Self {
        std::fs::create_dir_all(images).unwrap();
        std::fs::create_dir_all(point).unwrap();
        let image = images.join("mounted.dmg");
        let image = image.as_os_str();
        let hdiutil = "/usr/bin/hdiutil";
        let create = [
            "create",
            "-size",
            "1m",
            "-fs",
            "HFS+",
            "-volname",
            "js-mount-test",
        ];
        let create: Vec<&OsStr> = create.iter().map(OsStr::new).chain([image]).collect();
        run(hdiutil, &create);
        let attach = ["attach", "-readonly", "-nobrowse", "-mountpoint"];
        let attach: Vec<&OsStr> = attach
            .iter()
            .map(OsStr::new)
            .chain([point.as_os_str(), image])
            .collect();
        // The first word `hdiutil attach` prints is the whole image's device.
        let printed = run(hdiutil, &attach);
        let device = printed.split_whitespace().next().unwrap_or_default();
        assert!(device.starts_with("/dev/disk"), "{printed}");
        Self {
            device: device.to_owned(),
        }
    }
}

impl Drop for Attached {
    fn drop(&mut self) {
        let _ = Command::new("/usr/bin/hdiutil")
            .args(["detach", "-force", &self.device])
            .status();
    }
}

/// The mount points of the system's table at or below `dir`.
fn mounted_in(dir: &Path) -> Vec<PathBuf> {
    super::mounted()
        .unwrap()
        .into_iter()
        .filter(|point| point.starts_with(dir))
        .collect()
}

/// Asserts that a retirement removes a home in which a read-only disk image is mounted where
/// `xcodebuild` mounted the Metal toolchain (below `CFFIXED_USER_HOME`, `exec/.home`): the
/// image is listed by the system's mount table and refuses a write, and after the
/// retirement the account is shown gone, its home is not there, and nothing is mounted in
/// it. The pool is the module's own over the real system's file calls (`tree::System`:
/// `getfsstat` and `unmount`), its records the fake host's. Catches a removal that refuses
/// to cross the image's filesystem and holds the account at `home` for good, with the image
/// still mounted.
#[test]
#[ignore = "needs root on macOS: beta.yml's macOS job runs it under sudo"]
fn a_home_with_a_read_only_image_mounted_in_it_is_removed_and_nothing_is_left_mounted() {
    as_root();
    let rig = Rig::new("mounted-home", 1, 0);
    let pool = rig.open();
    let account = pool.lend("job-1").unwrap().account;
    let home = std::fs::canonicalize(rig.home(1)).unwrap();
    let point = home.join("exec/.home/Library/Developer/DVTDownloads/MetalToolchain/mounts/m");
    let image = Attached::at(&rig.dir.join("images"), &point);
    let listed = mounted_in(&home);
    let write = std::fs::write(point.join("x"), "x");

    let retired = pool.retire(account);
    let left = mounted_in(&home);
    drop(image);

    assert_eq!(listed, [point]);
    assert_eq!(write.unwrap_err().raw_os_error(), Some(libc::EROFS));
    let retired = retired.unwrap_or_else(|held| panic!("{held}"));
    assert!(retired.gone.home);
    assert!(!home.exists());
    assert!(left.is_empty(), "still mounted: {left:?}");
    assert_eq!(rig.lines().last().unwrap(), "gone kbf-acct-1");
}

/// Asserts that the system's unmount refuses a path whose last component is a link to the
/// mount point (`ELOOP`) and leaves the filesystem mounted, and unmounts it at the mount
/// point itself. Catches an unmount that follows a link a job left in its home to a
/// filesystem outside it.
#[test]
#[ignore = "needs root on macOS: beta.yml's macOS job runs it under sudo"]
fn an_unmount_through_a_link_is_refused_and_one_at_the_mount_point_unmounts() {
    as_root();
    let dir = TestDir::under(Path::new("/private/tmp"), "kbf-mac-accounts-unmount");
    let point = dir.join("m");
    let image = Attached::at(&dir.join("images"), &point);
    let link = dir.join("link");
    std::os::unix::fs::symlink(&point, &link).unwrap();

    let through_link = super::unmount(&link);
    let after_link = mounted_in(dir.path());
    let at_point = super::unmount(&point);
    let after_point = mounted_in(dir.path());
    drop(image);

    assert_eq!(through_link.unwrap_err().raw_os_error(), Some(libc::ELOOP));
    assert_eq!(after_link, [point]);
    at_point.unwrap();
    assert!(after_point.is_empty(), "still mounted: {after_point:?}");
}
