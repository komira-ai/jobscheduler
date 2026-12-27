//! The handover file: its form decides whether a stop hands over, and the hook's write and
//! removal are what the agent then reads.

use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::time::Duration;

use js_testkit::dir::TestDir;

use super::{
    HANDOVER_FILE, HANDOVER_TEMP_FILE, HANDOVER_TEXT, Handover, Left, PROCESS_FILE,
    PROCESS_TEMP_FILE, VERSION_FILE, VERSION_TEMP_FILE, leave_process, process_id, read, remove,
    take_process, take_version, write, write_stopping_vms,
};

fn scratch(name: &str) -> TestDir {
    TestDir::under(std::env::temp_dir(), name)
}

fn me() -> u32 {
    rustix::process::geteuid().as_raw()
}

#[test]
fn a_written_file_is_a_request_and_a_removed_one_is_none() {
    let dir = scratch("handover-write");
    let root = dir.path();
    assert_eq!(read(root, me()), Handover::Absent);
    write(root).unwrap();
    assert_eq!(read(root, me()), Handover::Asked);
    let file = root.join(HANDOVER_FILE);
    assert_eq!(fs::read_to_string(&file).unwrap(), HANDOVER_TEXT);
    assert_eq!(
        fs::metadata(&file).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert!(!root.join(HANDOVER_TEMP_FILE).exists());
    // Written twice, it is still one request.
    write(root).unwrap();
    assert_eq!(read(root, me()), Handover::Asked);
    assert!(remove(root).unwrap());
    assert_eq!(read(root, me()), Handover::Absent);
    // Removing none is no error, and says there was none.
    assert!(!remove(root).unwrap());
}

/// Asserts that the request that asks for the VM runs to be stopped is read as such, that it is
/// the plain request's text and one line, private as any, that the plain request written over it
/// asks for no stop, and that the line counts wherever it stands but only whole. A file whose
/// text cannot be read as text is still a request, one that stops nothing. Catches a VM run
/// stopped by a request that did not ask for it.
#[test]
fn only_the_line_that_asks_for_it_has_the_vm_runs_stopped() {
    let dir = scratch("handover-vms");
    let root = dir.path();
    let file = root.join(HANDOVER_FILE);
    write_stopping_vms(root).unwrap();
    assert_eq!(read(root, me()), Handover::AskedStoppingVms);
    let text = fs::read_to_string(&file).unwrap();
    assert_eq!(text, format!("{HANDOVER_TEXT}vm-runs: stop\n"));
    let mode = fs::metadata(&file).unwrap().permissions().mode();
    assert_eq!(mode & 0o777, 0o600);
    write(root).unwrap();
    assert_eq!(read(root, me()), Handover::Asked);

    let cases: [(&[u8], Handover); 6] = [
        (b"", Handover::Asked),
        (b"vm-runs: stop", Handover::AskedStoppingVms),
        (
            b"vm-runs: stop\nanother: line\n",
            Handover::AskedStoppingVms,
        ),
        (b"vm-runs: stopped\n", Handover::Asked),
        (b"not vm-runs: stop\n", Handover::Asked),
        (b"\xff\nvm-runs: stop\n", Handover::Asked),
    ];
    for (text, asks) in cases {
        fs::write(&file, text).unwrap();
        assert_eq!(read(root, me()), asks, "{text:?}");
    }
    fs::remove_file(&file).unwrap();
    assert!(write_stopping_vms(&root.join("nowhere")).is_err());
}

#[test]
fn a_temporary_file_a_crash_left_open_to_others_is_written_over_private() {
    let dir = scratch("handover-temp");
    let root = dir.path();
    let temp = root.join(HANDOVER_TEMP_FILE);
    fs::write(&temp, "half").unwrap();
    fs::set_permissions(&temp, fs::Permissions::from_mode(0o666)).unwrap();
    write(root).unwrap();
    assert_eq!(read(root, me()), Handover::Asked);
}

#[test]
fn a_file_that_breaks_the_form_is_no_request_and_says_why() {
    let dir = scratch("handover-form");
    let root = dir.path();
    let file = root.join(HANDOVER_FILE);

    fs::write(&file, "x").unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o640)).unwrap();
    assert_eq!(
        read(root, me()),
        Handover::Refused("group or others have permission on it (mode 0640)".to_owned())
    );

    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
    let other = me().wrapping_add(1);
    assert_eq!(
        read(root, other),
        Handover::Refused(format!(
            "it is owned by user {}, not by the user running the agent ({other})",
            me()
        ))
    );

    fs::remove_file(&file).unwrap();
    fs::create_dir(&file).unwrap();
    assert_eq!(
        read(root, me()),
        Handover::Refused("it is not a regular file (a link is not accepted)".to_owned())
    );
    fs::remove_dir(&file).unwrap();

    let target = root.join("elsewhere");
    fs::write(&target, "x").unwrap();
    fs::set_permissions(&target, fs::Permissions::from_mode(0o600)).unwrap();
    symlink(&target, &file).unwrap();
    assert_eq!(
        read(root, me()),
        Handover::Refused("it is not a regular file (a link is not accepted)".to_owned())
    );
}

#[test]
fn a_root_that_cannot_be_looked_in_is_no_request_and_a_removal_there_fails() {
    let dir = scratch("handover-root");
    // A file where the directory should be: the look and the removal fail.
    let root = dir.path().join("not-a-dir");
    fs::write(&root, "x").unwrap();
    let Handover::Refused(why) = read(&root, me()) else {
        panic!("a root that is a file is read as a request or as none");
    };
    assert!(why.starts_with("it cannot be looked at: "));
    assert!(remove(&root).is_err());
    assert!(write(&root).is_err());
}

const ID: &str = "0123456789abcdef0123456789abcdef";

/// The version the tests' processes say they run.
const VERSION: &str = "0.1.0-before";

/// The grace the tests' sessions were welcomed with.
const GRACE: Duration = Duration::from_secs(15);

/// Proves the process id a stop leaves is written private, through the temporary file, as the
/// id and the session's grace in milliseconds on lines of their own, and that the next process
/// takes it once, with the time it was written: read, removed, and gone for a later start.
/// Catches a file left world-readable or half written, and one read twice.
#[test]
fn a_left_process_id_is_taken_once() {
    let dir = scratch("handover-process");
    let root = dir.path();
    assert_eq!(take_process(root, me()), Left::Absent);
    leave_process(root, ID, GRACE, VERSION).unwrap();
    let file = root.join(PROCESS_FILE);
    assert_eq!(fs::read_to_string(&file).unwrap(), format!("{ID}\n15000\n"));
    assert_eq!(
        fs::metadata(&file).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert!(!root.join(PROCESS_TEMP_FILE).exists());
    // Left again by a later hand-over, it is the later id.
    leave_process(
        root,
        &ID.replace('0', "f"),
        Duration::from_secs(60),
        VERSION,
    )
    .unwrap();
    let written = fs::metadata(&file).unwrap().modified().ok();
    assert!(written.is_some());
    assert_eq!(
        take_process(root, me()),
        Left::Kept {
            text: format!("{}\n60000", ID.replace('0', "f")),
            written,
        }
    );
    assert!(!file.exists());
    assert_eq!(take_process(root, me()), Left::Absent);
    // The handover file is another file: the process file does not stand for it.
    leave_process(root, ID, GRACE, VERSION).unwrap();
    assert_eq!(read(root, me()), Handover::Absent);
}

/// Proves a process file that breaks the handover file's form is not used, says why, and is
/// removed all the same (a link itself, not what it names), so a later start does not meet it.
/// Catches an id taken from a file another user, or a link, put there.
#[test]
fn a_process_file_that_breaks_the_form_is_not_used_and_is_removed() {
    let dir = scratch("handover-process-form");
    let root = dir.path();
    let file = root.join(PROCESS_FILE);

    leave_process(root, ID, GRACE, VERSION).unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o644)).unwrap();
    assert_eq!(
        take_process(root, me()),
        Left::Refused("group or others have permission on it (mode 0644)".to_owned())
    );
    assert!(!file.exists());

    leave_process(root, ID, GRACE, VERSION).unwrap();
    let other = me().wrapping_add(1);
    assert_eq!(
        take_process(root, other),
        Left::Refused(format!(
            "it is owned by user {}, not by the user running the agent ({other})",
            me()
        ))
    );
    assert!(!file.exists());

    let target = root.join("elsewhere");
    fs::write(&target, format!("{ID}\n")).unwrap();
    fs::set_permissions(&target, fs::Permissions::from_mode(0o600)).unwrap();
    symlink(&target, &file).unwrap();
    assert_eq!(
        take_process(root, me()),
        Left::Refused("it is not a regular file (a link is not accepted)".to_owned())
    );
    assert!(fs::symlink_metadata(&file).is_err(), "the link is removed");
    assert!(target.exists(), "what the link named is left");
}

/// Proves a process file whose text cannot be read, one that cannot be removed, and one in a
/// root that cannot be looked in are not used, each saying why. Catches an id used from a file
/// that would be met again by every later start.
#[test]
fn a_process_file_that_cannot_be_read_or_removed_is_not_used() {
    let dir = scratch("handover-process-fail");
    let root = dir.path();
    let file = root.join(PROCESS_FILE);

    fs::write(&file, [0xff_u8, 0xfe]).unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
    let Left::Refused(why) = take_process(root, me()) else {
        panic!("a file that is not text is used");
    };
    assert!(why.starts_with("it cannot be read: "));
    assert!(!file.exists());

    // A directory under the name: not of the form, and no file removal removes it.
    fs::create_dir(&file).unwrap();
    let Left::Refused(why) = take_process(root, me()) else {
        panic!("a directory is used");
    };
    assert!(why.starts_with("it cannot be removed: "));
    fs::remove_dir(&file).unwrap();

    // A file where the directory should be: the look, the removal and the write fail.
    let not_dir = root.join("not-a-dir");
    fs::write(&not_dir, "x").unwrap();
    let Left::Refused(why) = take_process(&not_dir, me()) else {
        panic!("a root that is a file is read as an id or as none");
    };
    assert!(why.starts_with("it cannot be removed: "));
    assert!(leave_process(&not_dir, ID, GRACE, VERSION).is_err());
}

/// Proves the version a stop leaves is written private, through its temporary file, as the
/// version and the process id each on a line, beside a process file whose two lines are as they were (the release
/// before this one reads the second as a number), and that the next process takes it once:
/// read, removed, and gone for a later start. Catches a version put in the process file, a file
/// left world-readable or half written, and one read twice.
#[test]
fn a_left_version_is_written_private_beside_the_process_file_and_taken_once() {
    let dir = scratch("handover-version");
    let root = dir.path();
    assert_eq!(take_version(root, me()), Left::Absent);
    leave_process(root, ID, GRACE, VERSION).unwrap();
    let file = root.join(VERSION_FILE);
    assert_eq!(
        fs::read_to_string(&file).unwrap(),
        format!("0.1.0-before\n{ID}\n")
    );
    assert_eq!(
        fs::read_to_string(root.join(PROCESS_FILE)).unwrap(),
        format!("{ID}\n15000\n")
    );
    assert_eq!(
        fs::metadata(&file).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert!(!root.join(VERSION_TEMP_FILE).exists());
    let written = fs::metadata(&file).unwrap().modified().ok();
    assert_eq!(
        take_version(root, me()),
        Left::Kept {
            text: format!("{VERSION}\n{ID}"),
            written,
        }
    );
    assert!(!file.exists());
    assert_eq!(take_version(root, me()), Left::Absent);
    // The process file is another file: taking the version leaves it.
    assert!(root.join(PROCESS_FILE).exists());
}

/// Proves the process id is read from the first line of the process file and the file is left
/// for the hello, and that there is none when no process file is there or it is empty. Catches
/// a read that takes the file the next hello needs.
#[test]
fn the_process_id_is_read_and_the_process_file_left() {
    let dir = scratch("handover-process-id");
    let root = dir.path();
    assert_eq!(process_id(root), None);
    leave_process(root, ID, GRACE, VERSION).unwrap();
    assert_eq!(process_id(root).as_deref(), Some(ID));
    assert!(root.join(PROCESS_FILE).exists());
    fs::write(root.join(PROCESS_FILE), "").unwrap();
    assert_eq!(process_id(root), None);
}

/// Proves a version file that breaks the form (open to group and others, a link, another user's)
/// is not used, says why, and is removed all the same, a link itself and not what it names.
/// Catches a version taken from a file another user or a link put there.
#[test]
fn a_version_file_that_breaks_the_form_is_not_used_and_is_removed() {
    let dir = scratch("handover-version-form");
    let root = dir.path();
    let file = root.join(VERSION_FILE);

    leave_process(root, ID, GRACE, VERSION).unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o644)).unwrap();
    assert_eq!(
        take_version(root, me()),
        Left::Refused("group or others have permission on it (mode 0644)".to_owned())
    );
    assert!(!file.exists());

    let target = root.join("elsewhere");
    fs::write(&target, "0.0.1\n").unwrap();
    fs::set_permissions(&target, fs::Permissions::from_mode(0o600)).unwrap();
    symlink(&target, &file).unwrap();
    assert_eq!(
        take_version(root, me()),
        Left::Refused("it is not a regular file (a link is not accepted)".to_owned())
    );
    assert!(fs::symlink_metadata(&file).is_err(), "the link is removed");
    assert!(target.exists(), "what the link named is left");
}

/// Proves a version that cannot be left is no error: the process file is still written and
/// leaving succeeds, and no version file is there for the next start. Catches a hand-over whose
/// process id is lost to a version file that could not be written.
#[test]
fn a_version_that_cannot_be_left_does_not_fail_leaving_the_process_id() {
    let dir = scratch("handover-version-fail");
    let root = dir.path();
    // A directory where the temporary file is written: the write fails, for root too.
    fs::create_dir(root.join(VERSION_TEMP_FILE)).unwrap();
    leave_process(root, ID, GRACE, VERSION).unwrap();
    assert_eq!(
        fs::read_to_string(root.join(PROCESS_FILE)).unwrap(),
        format!("{ID}\n15000\n")
    );
    assert_eq!(take_version(root, me()), Left::Absent);
}
